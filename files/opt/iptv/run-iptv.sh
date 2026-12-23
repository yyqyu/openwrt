#!/bin/sh
# IPTV 更新任务：由 cron 或开机首跑调用。
# 程序与配置已内置在固件 /opt/iptv，运行时不依赖 GitHub，也不需要单独上传 iptv 工程。
# 结果同步到 /www/iptv，供本机 HTTP / Cloudflare Tunnel 分发。
#
# ⚠️ 旁路由默认跑 PassWall。IPTV 源检测必须"无代理直连"，否则测到的是代理出口的
#    速度和可达性，源是否可用会被完全误判。处理分三层：
#      1) 清空环境变量代理 + NO_PROXY=*（挡住 requests 的 trust_env）
#      2) 检测进程用独立 UID 运行，main.py 的检测 Session 设 trust_env=False
#      3) noproxy.py 在 PassWall 的 nft/iptables 代理链顶部插入 "该 UID 直接放行"，
#         绕过透明代理（环境变量挡不住 TPROXY/REDIRECT）
#    GitHub URL 里内嵌的 gh-proxy 是写死在 URL 上的，不依赖环境变量，不受影响。
#
# 降权不用 su：OpenWrt 的 BusyBox 默认不编译 su/adduser，用 Python 的
# os.setuid 更可靠（见 run-detect.py）。

ROOT="/opt/iptv"
WWW="/www/iptv"
PY="$(command -v python3 || echo /usr/bin/python3)"
LOG="$ROOT/iptv-run.log"
IPTV_UID=61000
IPTV_GID=61000

export IPTV_UID IPTV_GID

# 1) 关闭环境变量级代理
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY 2>/dev/null
export NO_PROXY='*' no_proxy='*'

mkdir -p "$WWW" \
         "$ROOT/htpc/iptv/live/ipv4" "$ROOT/htpc/iptv/live/ipv6" \
         "$ROOT/htpc/iptv/tmp/fofa" "$ROOT/tmp" || exit 1

# 2) 专用 UID：检测进程走它，才能被 nft meta skuid 规则识别
# python 需要写 config/blacklist.txt、run_counter.txt 和 live/ipv4|ipv6 结果
chown -R "$IPTV_UID:$IPTV_GID" "$ROOT/htpc/iptv/live" "$ROOT/htpc/iptv/tmp" 2>/dev/null
chmod -R u+rwX "$ROOT/htpc/iptv/live" "$ROOT/htpc/iptv/tmp" 2>/dev/null

# 3) 在 PassWall 的透明代理链里放行该 UID（nft 为主，iptables 兜底）
if [ -f "$ROOT/noproxy.py" ]; then
    "$PY" "$ROOT/noproxy.py" >> "$LOG" 2>&1
else
    echo "$(date '+%F %T') 缺少 noproxy.py，本次可能走代理检测" >> "$LOG"
fi

cd "$ROOT" || exit 1
echo "===== $(date '+%F %T') 开始更新（无代理直连，uid=$IPTV_UID）=====" >> "$LOG"
"$PY" "$ROOT/run-detect.py" "$PY" htpc/iptv/live/main.py >> "$LOG" 2>&1
rc=$?

if [ "$rc" -eq 0 ]; then
    cp -f htpc/iptv/live/ipv4/result.m3u "$WWW/iptv.m3u" 2>/dev/null
    cp -f htpc/iptv/live/ipv4/result.txt "$WWW/iptv.txt" 2>/dev/null
    cp -f htpc/iptv/live/ipv6/result.m3u "$WWW/iptv-ipv6.m3u" 2>/dev/null
    cp -f htpc/iptv/live/ipv4/deduplicate_stats.txt "$WWW/stats.txt" 2>/dev/null
    [ -f "$WWW/e.xml" ] || cp "$ROOT/e.xml" "$WWW/e.xml" 2>/dev/null
    echo "$(date '+%F %T') 更新成功" >> "$LOG"
else
    echo "$(date '+%F %T') 更新失败 rc=$rc" >> "$LOG"
fi

# 日志只保留最近 500 行
if [ -f "$LOG" ]; then
    tail -n 500 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
fi
exit "$rc"
