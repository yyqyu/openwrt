#!/usr/bin/env bash
# 在 PVE 上把 OpenWrt 做成 LXC 旁路由容器。
# 用法：把本脚本传到 PVE，root 下执行  bash install-openwrt-lxc.sh
#
# 两种固件来源（自动选择）：
#   A) Release 里现成的 LXC rootfs 模板（*-lxc-*.tar.gz）——推荐，云端已解好，PVE 端零解压
#   B) 回退：老的 combined.img.gz，本地 unsquashfs 解包（需要 squashfs-tools）
#
# 和 VM 方案的区别：
#   - 共享宿主内核，不能 sysupgrade；容器内用 apk upgrade 更新软件包（25.12 起 opkg 已退役）
#   - 必须特权容器 + 映射 /dev/net/tun（Passwall 的 TUN 模式要用）
set -euo pipefail

# ============ 按需修改 ============
HOSTNAME=OpenWrt-LXC
STORAGE=local                 # 容器磁盘存哪：pvesm status 查看（local 需先启用 "Container root directory" 内容类型）
BRIDGE=vmbr0                  # 接主路由 LAN 的网桥
MEMORY=372                    # 内存 MB
SWAP=256                      # swap MB（LXC 原生支持；VM 无此参数）
CORES=2
ROOTFS_SIZE=2                 # GB，LXC 根盘大小（overlay/日志/缓存留空间）
GATEWAY="192.168.5.1"         # 主路由网关（如不同请改这里）
TAG="${TAG:-20261221-bfa30c9a7221-r11}"   # 默认指向完整固件 r11（旧的 20261217-26f3d55 是空壳，别用）
REPO=yyqyu/openwrt
# LXC 模板名（与 build.yml 生成的一致）；留空则自动从 Release 的 assets 里匹配 *-lxc-*.tar.gz
LXC_TPL_NAME="${LXC_TPL_NAME:-}"
# 镜像加速开关：MIRROR=0 只直连；MIRROR=1 允许直连失败时自动尝试 gh-proxy 链。
# 默认交互询问；非交互/管道场景按本变量（未设则 1，PVE 在国内通常需要）
MIRROR="${MIRROR:-}"
# ==================================

echo "== 环境检查 =="
[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }
command -v pct >/dev/null || { echo "未找到 pct，请在 PVE 宿主机运行"; exit 1; }

# ---- 容器 ID：每次执行都交互询问，按输入的 ID 建（VM 201 在 qm 命名空间，不与 pct 冲突）----
# 非交互 / 管道场景用环境变量 CTID=xxx 指定，跳过询问；否则默认 210
CTID_FROM_ENV=0
if [ -n "${CTID:-}" ]; then
  CTID_FROM_ENV=1
  echo "使用环境变量指定的 CTID=$CTID"
elif [ -t 0 ]; then
  printf "请输入容器 ID（直接回车用默认 210，VM 201 不冲突）："
  read -r CTID || CTID=""
  CTID="${CTID:-210}"
else
  CTID=210
  echo "非交互环境（无 TTY），使用默认 CTID=210"
fi
case "$CTID" in
  ''|*[!0-9]*) echo "CTID 必须是纯数字"; exit 1 ;;
esac
if [ "$CTID" -lt 100 ] || [ "$CTID" -gt 999999 ]; then
  echo "CTID 应在 100-999999 之间"; exit 1
fi

# 被占用时不再自动换号：按用户指定的 ID 执行；交互环境可现场重输，非交互直接退出
while pct status "$CTID" >/dev/null 2>&1; do
  echo "CTID $CTID 已存在（pct list 可查看现有容器）"
  if [ "$CTID_FROM_ENV" -eq 0 ] && [ -t 0 ]; then
    printf "请输入其他空闲 ID（直接回车退出）："
    read -r CTID || CTID=""
    [ -z "$CTID" ] && exit 1
    case "$CTID" in ''|*[!0-9]*) echo "CTID 必须是纯数字"; exit 1;; esac
  else
    echo "环境变量指定的 CTID 被占用，请换个值：CTID=xxx bash $0"; exit 1
  fi
done
LAN_IP="192.168.5.${CTID}"
echo "将使用 CTID=$CTID（LAN IP=$LAN_IP，网关=$GATEWAY）"

# ---- 存储预检 ----
pvesm status | awk -v st="$STORAGE" 'NR>1 && $1==st {f=1} END{exit !f}' || { echo "存储 $STORAGE 不存在"; pvesm status; exit 1; }
STORAGE_CONTENT=$(awk -v st="$STORAGE" '
    /^[[:alnum:]_]+:[[:space:]]/ { in_sec = ($2 == st); next }
    in_sec && /^[[:space:]]*content[[:space:]]/ { $1=""; sub(/^[[:space:]]+/, ""); print; exit }
' /etc/pve/storage.cfg 2>/dev/null || true)
case ",${STORAGE_CONTENT}," in
    *,rootdir,*) ;;
    *) cat <<TIP
== 存储 $STORAGE 未启用容器根目录（rootdir），无法建 LXC ==

当前内容类型：${STORAGE_CONTENT:-读取失败}
两种开启方式（任选其一）：
  A) Web：数据中心 → 存储 → $STORAGE → 编辑 → 内容 → 勾选「Container root directory」→ 保存
  B) 命令行（执行后重跑本脚本）：
     cp -a /etc/pve/storage.cfg /etc/pve/storage.cfg.bak
     awk -v st="$STORAGE" '
       /^[[:alnum:]_]+:[[:space:]]/ { in_sec=(\$2 == st); print; next }
       in_sec && /^[[:alnum:]_]+:[[:space:]]/ { in_sec=(\$2 == st); print; next }
       in_sec && /^[[:space:]]*content[[:space:]]/ { print \$0 ",rootdir"; next }
       { print }
     ' /etc/pve/storage.cfg.bak > /etc/pve/storage.cfg
TIP
       exit 1 ;;
esac

# ---- 下载方式：镜像加速需显式允许（默认交互询问，回车=是；MIRROR=0/1 可跳过询问）----
if [ -z "$MIRROR" ]; then
  if [ -t 0 ]; then
    printf "下载是否允许自动尝试镜像加速（gh-proxy.com 等，直连优先）？[Y/n]："
    read -r ANS || ANS=""
    case "$ANS" in n*|N*) MIRROR=0 ;; *) MIRROR=1 ;; esac
  else
    MIRROR=1
    echo "非交互环境（无 TTY），默认允许镜像加速（设 MIRROR=0 可关闭）"
  fi
fi
if [ "$MIRROR" = "1" ]; then
  echo "下载方式：直连优先，失败自动尝试 gh-proxy.com → gh.llkk.cc → gh-proxy.net"
else
  echo "下载方式：仅直连 GitHub（不使用任何镜像）"
fi

# ---- DNS 预检：PVE 上 "Name or service not known" 多为 DNS 解析失败，先修再下 ----
ensure_dns() {
  local probe=gh-proxy.com
  if getent hosts "$probe" >/dev/null 2>&1; then
    echo "  DNS 正常（$probe 可解析）"
    return 0
  fi
  echo "  ⚠ DNS 无法解析 $probe，尝试临时追加公共 DNS..."
  [ -f /etc/resolv.conf ] && cp -a /etc/resolv.conf /etc/resolv.conf.before-openwrt-dl
  grep -q '223.5.5.5' /etc/resolv.conf 2>/dev/null || echo 'nameserver 223.5.5.5' >> /etc/resolv.conf
  grep -q '119.29.29.29' /etc/resolv.conf 2>/dev/null || echo 'nameserver 119.29.29.29' >> /etc/resolv.conf
  sleep 1
  if getent hosts "$probe" >/dev/null 2>&1; then
    echo "  DNS 修复成功（备份在 /etc/resolv.conf.before-openwrt-dl）"
    return 0
  fi
  echo "  DNS 仍不通：请在 PVE Web → 系统 → DNS 里填 223.5.5.5 / 119.29.29.29 后重试"
  return 1
}

# 国内直连 GitHub Release 常被 TLS 中断/限速，按实测排序镜像回退。
dl() {
  local url="$1" out="$2" src
  ensure_dns || true
  # 仅直连 vs 直连+镜像链：由用户显式选择（MIRROR），默认询问
  if [ "${MIRROR:-1}" = "1" ]; then
    for src in "" "https://gh-proxy.com/" "https://gh.llkk.cc/" "https://gh-proxy.net/"; do
      echo "  下载源：${src:-直连 GitHub}"
      if wget --timeout=20 --tries=1 --progress=dot:giga -O "${out}.part" "${src}${url}"; then
        if [ -s "${out}.part" ] && ! head -c 64 "${out}.part" | grep -qi '<html\|<!doctype'; then
          mv -f "${out}.part" "$out"
          echo "  下载成功（${src:-直连}）"
          return 0
        fi
        echo "  该源返回异常内容（疑似错误页），换下一个"
      fi
      rm -f "${out}.part"
    done
  else
    echo "  下载源：直连 GitHub（镜像加速未启用）"
    if wget --timeout=30 --tries=2 --progress=dot:giga -O "${out}.part" "$url"; then
      if [ -s "${out}.part" ] && ! head -c 64 "${out}.part" | grep -qi '<html\|<!doctype'; then
        mv -f "${out}.part" "$out"
        echo "  下载成功（直连）"
        return 0
      fi
    fi
    rm -f "${out}.part"
  fi
  echo "  ✗ 下载失败。"
  echo "  最稳办法：在本机浏览器打开下面地址下载，传到 PVE 的 /root 后重跑（脚本会自动复用）："
  echo "    ${url}"
  return 1
}

DL_BASE="https://github.com/${REPO}/releases/download/${TAG}"
WORK=/root/lxc-squashfs-root

# ============================================================
# 方案 A（推荐）：下载 Release 里现成的 LXC rootfs 模板
# ============================================================
if [ -z "$LXC_TPL_NAME" ]; then
  echo "== 探测 Release 里的 LXC 模板文件名 =="
  API="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
  LXC_TPL_NAME=$(ensure_dns >/dev/null 2>&1; curl -fsSL --connect-timeout 15 "$API" 2>/dev/null \
    | grep -oE '"name": "[^"]*-lxc-[^"]*\.tar\.gz"' | head -n1 | sed 's/.*: "//; s/"$//' || true)
fi

USE_TPL=0
if [ -n "$LXC_TPL_NAME" ]; then
  echo "== 使用现成 LXC 模板：$LXC_TPL_NAME =="
  if [ -s "/root/$LXC_TPL_NAME" ]; then
    echo "  复用本地模板 /root/$LXC_TPL_NAME"
  else
    dl "$DL_BASE/$LXC_TPL_NAME" "/root/$LXC_TPL_NAME" && USE_TPL=1 || echo "  模板下载失败，尝试回退方案 B"
    [ -s "/root/$LXC_TPL_NAME" ] && USE_TPL=1
  fi
  [ -s "/root/$LXC_TPL_NAME" ] && USE_TPL=1

  if [ "$USE_TPL" -eq 1 ]; then
    # 校验（若 sha256sums 可下载）
    if dl "$DL_BASE/sha256sums" /root/sha256sums-lxc >/dev/null 2>&1; then
      if ( cd /root && grep " ${LXC_TPL_NAME}\$" sha256sums-lxc | sed "s/ ${LXC_TPL_NAME}\$/  \/root\/${LXC_TPL_NAME}/" | sha256sum -c - ) 2>/dev/null; then
        echo "  SHA256 校验通过"
      else
        echo "  ⚠ SHA256 校验失败，删除模板后重跑"; rm -f "/root/$LXC_TPL_NAME"; USE_TPL=0
      fi
    fi
  fi

  if [ "$USE_TPL" -eq 1 ]; then
    rm -rf "$WORK"; mkdir -p "$WORK"
    # 模板里的设备节点已在云端剥掉，这里用 --numeric-owner 保证属主是数字 root。
    # 解包后再兜底删一次设备节点：万一模板是旧版（还带 /dev/console），
    # tar 会尝试 mknod，容器 rootfs 里这些节点本来也没用（LXC 运行时挂 devtmpfs）。
    tar xzf "/root/$LXC_TPL_NAME" -C "$WORK" --numeric-owner 2>/dev/null || \
      tar xzf "/root/$LXC_TPL_NAME" -C "$WORK"
    find "$WORK/dev" \( -type c -o -type b \) -delete 2>/dev/null || true
    # 替换 IP / 网关占位符（模板里的 /etc/config/network 已直接写好旁路由配置）
    sed -i "s/__CTID__/$CTID/g; s#__GATEWAY__#$GATEWAY#g" "$WORK/etc/config/network"
    echo "  已按 CTID=$CTID、网关=$GATEWAY 写入 /etc/config/network（IP=$LAN_IP）"
    echo "  ---- 容器内最终网络配置 ----"
    sed -n '/config interface .lan./,/^$/p' "$WORK/etc/config/network"
  fi
fi

# ============================================================
# 方案 B（回退）：下载 combined.img.gz 本地解 squashfs
# ============================================================
if [ "$USE_TPL" -ne 1 ]; then
  echo "== 回退方案 B：下载 combined.img.gz 本地解包 =="
  command -v unsquashfs >/dev/null || { echo "缺少 unsquashfs，先执行：apt update && apt install -y squashfs-tools"; exit 1; }
  FWGZ="openwrt-x86-64-generic-squashfs-combined.img.gz"
  FWIMG="openwrt-x86-64-generic-squashfs-combined.img"
  if [ ! -s "/root/$FWGZ" ]; then
    dl "$DL_BASE/$FWGZ" "/root/$FWGZ" || { echo "固件下载失败"; exit 1; }
  else
    echo "  复用本地 /root/$FWGZ"
  fi
  if dl "$DL_BASE/sha256sums" /root/sha256sums >/dev/null 2>&1; then
    ( cd /root && grep " ${FWGZ}\$" sha256sums | sha256sum -c - ) || { echo "SHA256 校验失败：删除 /root/$FWGZ 后重跑"; exit 1; }
  else
    echo "  警告：sha256sums 下载失败，跳过校验（用 squashfs magic 兜底）"
  fi
  gzip -dkf "/root/$FWGZ" || { echo "解压失败"; exit 1; }
  OFFSET=$(LC_ALL=C grep -aob 'hsqs' "/root/$FWIMG" | head -n1 | cut -d: -f1 || true)
  [ -n "$OFFSET" ] || { echo "未找到 squashfs magic"; exit 1; }
  rm -rf "$WORK"
  unsquashfs -o "$OFFSET" -d "$WORK" "/root/$FWIMG" >/dev/null
  # 方案 B 没有预置模板，同样把旁路由网络配置直接写进 /etc/config/network。
  # 这里不依赖外部 python 脚本，保证把本脚本单独传到 PVE 也能用。
  cat > "$WORK/etc/config/network" <<NETEOF
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1/8'

config globals 'globals'

config interface 'lan'
	option device 'eth0'
	option proto 'static'
	option ipaddr '$LAN_IP'
	option netmask '255.255.255.0'
	option gateway '$GATEWAY'
	option dns '$GATEWAY'
NETEOF
  # 关掉 LAN 的 DHCP；IPv6 相关项本工程已全局关闭，顺手清掉。
  # sed 写法要同时兼容 GNU sed(Linux) 与 BSD sed(macOS)：不用 \s 和 \|，
  # 改用 [[:space:]] 和 -E。
  if [ -f "$WORK/etc/config/dhcp" ]; then
    sed -i "/^config dhcp 'lan'/a\\	option ignore '1'" "$WORK/etc/config/dhcp"
    sed -i -E "/^config dhcp 'lan'/,/^config /{/^[[:space:]]*option (ra|dhcpv6|ndp|ra_management) /d}" \
      "$WORK/etc/config/dhcp"
  fi
  # 移除会覆盖 LXC 网络配置的 uci-defaults（99-bypass-router 是 VM 用的 192.168.5.201）
  rm -f "$WORK/etc/uci-defaults/99-bypass-router" "$WORK/etc/uci-defaults/99-lxc-eth0"
  echo "  已按 CTID=$CTID、网关=$GATEWAY 写入 /etc/config/network（IP=$LAN_IP）"
fi

[ -x "$WORK/bin/busybox" ] && [ -d "$WORK/etc/config" ] \
  || { echo "rootfs 结构异常（缺 bin/busybox 或 etc/config）"; exit 1; }

echo "== 打包为 PVE 可用的 LXC 模板 =="
TPL="/var/lib/vz/template/cache/openwrt-25.12-x86_64-lxc-${CTID}.tar.gz"
mkdir -p "$(dirname "$TPL")"
( cd "$WORK" && tar czf "$TPL" . )
ls -lh "$TPL"

echo "== 创建特权容器 $CTID =="
pct create "$CTID" "$TPL" \
    --rootfs "${STORAGE}:${ROOTFS_SIZE}" \
    --ostype unmanaged \
    --hostname "$HOSTNAME" \
    --arch amd64 \
    --cores "$CORES" \
    --memory "$MEMORY" \
    --swap "$SWAP" \
    --net0 "name=eth0,bridge=${BRIDGE},type=veth" \
    --features 'nesting=1,keyctl=1,fuse=1' \
    --unprivileged 0 \
    --onboot 1

echo "== 追加设备权限（TUN/PPP，Passwall 用得到）=="
CONF="/etc/pve/lxc/${CTID}.conf"
cat >> "$CONF" <<'EOF'
# OpenWrt LXC: TUN/TAP (Passwall/xray/sing-box TUN mode)
lxc.cgroup2.devices.allow: c 10:200 rwm
lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
# PPP (pppoe / wireguard 类场景备用)
lxc.cgroup2.devices.allow: c 108:0 rwm
lxc.mount.entry: /dev/ppp dev/ppp none bind,create=file
EOF

echo "== 启动容器 =="
pct start "$CTID"
sleep 3
pct status "$CTID"

cat <<EOF

==================== 下一步 ====================
1) 进容器控制台：  pct enter $CTID
   看到 openwrt 提示符即成功。

2) LAN IP 已直接写进容器的 /etc/config/network（=192.168.5.容器ID），网关 $GATEWAY。
   容器一启动就是最终配置，不依赖首次启动脚本。
   验证：进容器跑 uci show network.lan.ipaddr，应显示 $LAN_IP。
   网段不同就改脚本顶部 GATEWAY 变量后重建容器（或在容器内 uci set 后 commit）。

3) 确认 /dev/net/tun 已映射：  ls -l /dev/net/tun
   没有的话在宿主机 modprobe tun 后 pct restart $CTID

4) 软件更新用 apk（OpenWrt 25.12 已用 apk 取代 opkg）：
   apk update && apk upgrade
   ⚠️ 不能 sysupgrade（LXC 无独立内核/分区），openwrt-update 脚本别在容器里跑。

5) 浏览器打开 http://$LAN_IP 进 LuCI。

排错：
  - 容器起不来：tail -50 /var/log/pve/tasks/active / pct status $CTID
  - 容器内无网络：进容器跑 uci show network 确认 lan device=eth0、网关指向主路由；
    网络配置已直写 /etc/config/network，若确实要改：
      uci set network.lan.device=eth0 && uci commit network && /etc/init.d/network restart
  - 重来：pct stop $CTID && pct destroy $CTID --purge，再跑本脚本
================================================
EOF
