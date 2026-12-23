#!/bin/sh
# 在 OpenWrt 旁路由（LXC/VM）上部署 yyqyu/web 的 IPTV 工具（改造版：逐频道检测 + 黑名单复检）
# 用法：ssh 到旁路由，把本脚本与 web-iptv/ 目录传上去，执行 sh install-iptv-openwrt.sh
# 依赖：python3 / python3-requests / python3-urllib3 / ffmpeg（需先编进固件，见 README）
# 设计：代码与配置放在 /opt/iptv，保持 main.py 写死的相对路径 htpc/iptv/...
#       结果同步到 /www/iptv 供 LuCI 静态服务 / Cloudflare Tunnel 分发。

set -u

ROOT="/opt/iptv"
SRC_DIR="$(cd "$(dirname "$0")/.." && pwd)"     # web-iptv/ 目录
WWW_DIR="/www/iptv"
CONF_URL="https://raw.githubusercontent.com/yyqyu/web/main/htpc/iptv/live/config"
PY_BIN="$(command -v python3 || echo /usr/bin/python3)"

log() { echo "[iptv] $*"; }
die() { echo "[iptv] ERROR: $*" >&2; exit 1; }

log "=== 部署 IPTV 工具到 OpenWrt 旁路由 ==="

# 1) 依赖检查
[ -x "$PY_BIN" ] || die "未找到 python3，请先在固件里编译 python3 + python3-requests + python3-urllib3 + ffmpeg"
"$PY_BIN" -c "import requests, urllib3" 2>/dev/null || die "python3 缺少 requests/urllib3，请编译 python3-requests + python3-urllib3"
command -v ffmpeg >/dev/null 2>&1 || log "⚠ 未找到 ffmpeg：RTMP/分辨率检测会跳过，HTTP 源不受影响"

# 2) 建目录（保持 main.py 的相对路径结构）
mkdir -p "$ROOT/htpc/iptv/live/config" "$ROOT/htpc/iptv/live/ipv4" "$ROOT/htpc/iptv/live/ipv6" \
         "$ROOT/htpc/iptv/tmp/fofa" "$ROOT/htpc/iptv/tools" "$ROOT/htpc/iptv/tmp" \
         "$WWW_DIR"

# 3) 拷贝程序（改造后的 main.py + 工具脚本）
log "拷贝程序到 $ROOT ..."
cp "$SRC_DIR/live/main.py" "$ROOT/htpc/iptv/live/main.py"
for f in m3u_txt.py txt_m3u.py m3u_fulltxt.py; do
    [ -f "$SRC_DIR/tools/$f" ] && cp "$SRC_DIR/tools/$f" "$ROOT/htpc/iptv/tools/$f"
done
[ -f "$SRC_DIR/fofa.py" ] && cp "$SRC_DIR/fofa.py" "$ROOT/htpc/iptv/fofa.py"

# 4) 拉取配置（以 yyqyu/web 仓库为准）
log "从 yyqyu/web 拉取配置 ..."
for f in subscribe.txt demo.txt templates.txt blacklist.txt resolution_blacklist.txt local.txt; do
    if curl -fsSL --connect-timeout 20 "$CONF_URL/$f" -o "$ROOT/htpc/iptv/live/config/$f"; then
        log "  OK $f"
    elif [ -f "$SRC_DIR/live/config/$f" ]; then
        log "  下载失败，用随包副本 $f"
        cp "$SRC_DIR/live/config/$f" "$ROOT/htpc/iptv/live/config/$f"
    else
        log "  ⚠ 跳过 $f（下载失败且无副本）"
    fi
done
# 黑名单/计数器若不存在则建空，避免首次运行报错
[ -f "$ROOT/htpc/iptv/live/config/blacklist.txt" ] || : > "$ROOT/htpc/iptv/live/config/blacklist.txt"
[ -f "$ROOT/htpc/iptv/live/config/run_counter.txt" ] || echo '{"run_count": 0, "last_run": null}' > "$ROOT/htpc/iptv/live/config/run_counter.txt"
# 本地源留空（你仓库里就是空的）
[ -f "$ROOT/htpc/iptv/live/config/local.txt" ] || : > "$ROOT/htpc/iptv/live/config/local.txt"

# 5) 写运行包装脚本：跑 main.py → 同步结果到 /www/iptv
cat > "$ROOT/run-iptv.sh" <<'RUNNER'
#!/bin/sh
# 由定时任务调用：更新 IPTV 结果并同步到 /www/iptv
ROOT="/opt/iptv"
WWW="/www/iptv"
PY="$(command -v python3 || echo /usr/bin/python3)"
LOG="$ROOT/iptv-run.log"
cd "$ROOT" || exit 1
echo "===== $(date '+%F %T') 开始更新 =====" >> "$LOG"
"$PY" htpc/iptv/live/main.py >> "$LOG" 2>&1
rc=$?
if [ $rc -eq 0 ]; then
    # 同步 ipv4 结果（主用）到 /www/iptv
    cp -f htpc/iptv/live/ipv4/result.m3u "$WWW/iptv.m3u" 2>/dev/null
    cp -f htpc/iptv/live/ipv4/result.txt "$WWW/iptv.txt" 2>/dev/null
    cp -f htpc/iptv/live/ipv6/result.m3u "$WWW/iptv-ipv6.m3u" 2>/dev/null
    cp -f htpc/iptv/live/ipv4/deduplicate_stats.txt "$WWW/stats.txt" 2>/dev/null
    # EPG：优先用仓库现成 e.xml（main.py 只解析 ID 映射不下载 e.xml）
    [ -f "$WWW/e.xml" ] || cp "$ROOT/e.xml" "$WWW/e.xml" 2>/dev/null
    echo "$(date '+%F %T') 更新成功" >> "$LOG"
else
    echo "$(date '+%F %T') 更新失败 rc=$rc" >> "$LOG"
fi
# 日志只留最近 500 行
[ -f "$LOG" ] && tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
exit $rc
RUNNER
chmod +x "$ROOT/run-iptv.sh"

# 6) 写 procd 服务（可选，用 /etc/init.d 托管定时任务，避免依赖 crontab）
cat > /etc/init.d/iptv-update <<'INITD'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
    procd_open_instance
    procd_set_param command /bin/sh -c 'sleep 60; /opt/iptv/run-iptv.sh'
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
INITD
chmod +x /etc/init.d/iptv-update
# 说明：procd 的定时需配合 /etc/crontabs/root，这里仅做开机后延迟首跑；定时用 crontab

# 7) 设定时任务（默认每天 6/12/18 点，对齐你仓库 Actions 的 0/6/12 UTC）
CRON_TAB="/etc/crontabs/root"
mkdir -p /etc/crontabs
touch "$CRON_TAB"
if ! grep -q 'run-iptv.sh' "$CRON_TAB"; then
    echo "0 6,12,18 * * * /opt/iptv/run-iptv.sh # iptv-update" >> "$CRON_TAB"
    log "已添加定时任务：每天 6/12/18 点"
else
    log "定时任务已存在，跳过"
fi
/etc/init.d/cron enable 2>/dev/null
/etc/init.d/cron restart 2>/dev/null

# 8) 立即跑一次
log "立即执行首次更新（逐频道测速，约几分钟）..."
"$ROOT/run-iptv.sh" || log "⚠ 首次更新返回非零，查看 $ROOT/iptv-run.log"

log "=== 部署完成 ==="
log "结果文件：$WWW/iptv.m3u / iptv.txt / e.xml"
log "订阅地址：http://<旁路由IP>/iptv/iptv.m3u"
log "运行日志：$ROOT/iptv-run.log"
log "如需 Cloudflare 外网访问，见 iptv/cloudflare-tunnel/README.md"
