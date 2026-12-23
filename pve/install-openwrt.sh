#!/usr/bin/env bash
# ============================================================
# 统一的 PVE 安装工具（VM / LXC 二合一，交互四步）
#   1) 选 VM 还是 LXC
#   2) 输入 ID（PVE 的 VM/CT 共用 ID 命名空间）
#   3) 自定义核心数、内存（MB）、硬盘容量（GB）
#   4) 是否默认设置为软路由（旁路由网络预配置）
#
# 一键在线安装（PVE root 下）：
#   curl -fsSL https://raw.githubusercontent.com/yyqyu/openwrt/main/pve/onekey.sh | bash
# 或下载后执行：
#   curl -fsSL .../pve/install-openwrt.sh -o /root/install-openwrt.sh && bash /root/install-openwrt.sh
#
# 非交互 / 环境变量覆盖（跳过对应提问）：
#   MODE=vm|lxc  ID=201  CORES=2  MEMORY=372  DISK=2  BYPASS=1|0
#   REPO=yyqyu/openwrt  TAG=<release tag>  STORAGE=local  BRIDGE=vmbr0
#   GATEWAY=192.168.5.1  BOOT_MODE=legacy|efi  MIRROR=0|1
#   MIRROR 默认 0（仅直连）；设为 1 才允许直连失败后尝试 gh-proxy 镜像链。
# ============================================================
set -euo pipefail

# ---------- 可覆盖默认配置 ----------
MODE="${MODE:-}"
ID="${ID:-}"
CORES="${CORES:-}"
MEMORY="${MEMORY:-}"
DISK="${DISK:-}"
BYPASS="${BYPASS:-}"
REPO="${REPO:-yyqyu/openwrt}"
TAG="${TAG:-}"
STORAGE="${STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
GATEWAY="${GATEWAY:-192.168.5.1}"
BOOT_MODE="${BOOT_MODE:-legacy}"
MIRROR="${MIRROR:-0}"
SWAP="${SWAP:-256}"
WORK=/root/openwrt-install
# ------------------------------------

echo "================ OpenWrt PVE 统一安装工具 ================"

# ---------- 环境检查 ----------
[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }
command -v qm >/dev/null || { echo "未找到 qm，请在 PVE 宿主机运行"; exit 1; }
command -v pct >/dev/null || { echo "未找到 pct，请在 PVE 宿主机运行"; exit 1; }
command -v pvesm >/dev/null || { echo "未找到 pvesm，请在 PVE 宿主机运行"; exit 1; }
case "$BOOT_MODE" in legacy|efi) ;; *) echo "BOOT_MODE 只能是 legacy 或 efi"; exit 1 ;; esac
case "$MIRROR" in 0|1) ;; *) echo "MIRROR 只能是 0 或 1"; exit 1 ;; esac

# ---------- 交互工具 ----------
ask() {
  local prompt="$1" def="$2" ans=""
  if [ -t 0 ]; then
    printf '%s [%s]：' "$prompt" "$def" >&2
    read -r ans || ans=""
  fi
  printf '%s' "${ans:-$def}"
}

valid_num() {
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}

id_taken() {
  qm status "$1" >/dev/null 2>&1 || pct status "$1" >/dev/null 2>&1
}

# ---------- 第 1 步：选 VM / LXC ----------
if [ -z "$MODE" ]; then
  SEL=$(ask "① 选择安装类型（1=VM 虚拟机 / 2=LXC 容器）" 1)
else
  SEL="$MODE"
fi
case "$SEL" in
  1|vm|VM|Vm) MODE=vm ;;
  2|lxc|LXC|Lxc) MODE=lxc ;;
  *) echo "无效选择：${SEL}（只支持 1/vm 或 2/lxc）"; exit 1 ;;
esac

# ---------- 第 2 步：输入 ID ----------
ID_FROM_ENV=0
[ -n "$ID" ] && ID_FROM_ENV=1
while :; do
  [ -n "$ID" ] || ID=$(ask "② 输入 ID（100-999999，VM 与 LXC 共用命名空间）" 201)
  if ! valid_num "$ID" 100 999999; then
    echo "ID 必须是 100-999999 的纯数字"
    [ "$ID_FROM_ENV" -eq 0 ] && [ -t 0 ] || exit 1
    ID=""; continue
  fi
  if id_taken "$ID"; then
    echo "ID $ID 已被现有的 VM 或 CT 占用（pvesh get /nodes/$(hostname)/qemu-server 等可查）"
    [ "$ID_FROM_ENV" -eq 0 ] && [ -t 0 ] || { echo "环境变量指定的 ID 被占用，请换一个"; exit 1; }
    ID=""; continue
  fi
  break
done

# ---------- 第 3 步：核心 / 内存 / 硬盘 ----------
[ -n "$CORES" ]  || CORES=$(ask "③-a 核心数" 2)
[ -n "$MEMORY" ] || MEMORY=$(ask "③-b 内存（MB）" 372)
[ -n "$DISK" ]   || DISK=$(ask "③-c 硬盘容量（GB）" 2)
valid_num "$CORES" 1 64 || { echo "核心数须为 1-64"; exit 1; }
valid_num "$MEMORY" 128 65536 || { echo "内存须为 128-65536 MB"; exit 1; }
valid_num "$DISK" 1 1024 || { echo "硬盘容量须为 1-1024 GB"; exit 1; }

# ---------- 第 4 步：是否默认设置为软路由（旁路由网络预配置） ----------
if [ -z "$BYPASS" ]; then
  ANS=$(ask "④ 是否默认设置为软路由（旁路由：静态 LAN 192.168.5.${ID}、网关 ${GATEWAY}、关 DHCP）？Y/n" Y)
else
  ANS="$BYPASS"
fi
case "$ANS" in
  n*|N*|0|false|no|NO) BYPASS=0 ;;
  *) BYPASS=1 ;;
esac
LAN_IP="192.168.5.${ID}"

echo
echo "== 安装摘要 =="
echo "  类型：        $(printf '%s' "$MODE" | tr '[:lower:]' '[:upper:]')"
echo "  ID：          $ID"
echo "  核心/内存/盘：${CORES} 核 / ${MEMORY} MB / ${DISK} GB"
echo "  软路由模式：  $([ "$BYPASS" -eq 1 ] && echo "是（旁路由 ${LAN_IP}，网关 ${GATEWAY}，关 DHCP）" || echo "否（保持 OpenWrt 出厂默认 192.168.1.1 + DHCP 开）")"
echo "  存储/网桥：   $STORAGE / $BRIDGE"
echo

# ---------- 存储预检 ----------
pvesm status | awk -v st="$STORAGE" 'NR>1 && $1==st {f=1} END{exit !f}' || {
  echo "存储 $STORAGE 不存在，可用："; pvesm status; exit 1;
}
STORAGE_CONTENT=$(awk -v st="$STORAGE" '
    /^[[:alnum:]_]+:[[:space:]]/ { in_sec = ($2 == st); next }
    in_sec && /^[[:space:]]*content[[:space:]]/ { $1=""; sub(/^[[:space:]]+/, ""); print; exit }
' /etc/pve/storage.cfg 2>/dev/null || true)
NEED_CONTENT=images
NEED_LABEL="Disk image"
if [ "$MODE" = lxc ]; then NEED_CONTENT=rootdir; NEED_LABEL="Container root directory"; fi
case ",${STORAGE_CONTENT}," in
    *,${NEED_CONTENT},*) ;;
    *) cat <<TIP
== 存储 $STORAGE 未启用「${NEED_LABEL}」($NEED_CONTENT)，无法继续 ==

当前内容类型：${STORAGE_CONTENT:-读取失败}
两种开启方式（任选其一）：
  A) Web：数据中心 → 存储 → $STORAGE → 编辑 → 内容 → 勾选「${NEED_LABEL}」→ 保存
  B) 命令行（执行后重跑本脚本）：
     cp -a /etc/pve/storage.cfg /etc/pve/storage.cfg.bak
     awk -v st="$STORAGE" -v c="$NEED_CONTENT" '
       /^[[:alnum:]_]+:[[:space:]]/ { in_sec=(\$2 == st); print; next }
       in_sec && /^[[:space:]]*content[[:space:]]/ { print \$0 "," c; next }
       { print }
     ' /etc/pve/storage.cfg.bak > /etc/pve/storage.cfg
TIP
       exit 1 ;;
esac
grep -q "$BRIDGE" /etc/network/interfaces 2>/dev/null || echo "警告：网桥 $BRIDGE 未在 /etc/network/interfaces 中找到，请确认名称"

# ---------- 公共下载基础设施 ----------
ensure_dns() {
  local probe=github.com
  if getent hosts "$probe" >/dev/null 2>&1; then return 0; fi
  echo "  ⚠ DNS 无法解析 $probe，尝试临时追加公共 DNS..."
  [ -f /etc/resolv.conf ] && cp -a /etc/resolv.conf /etc/resolv.conf.before-openwrt-dl
  grep -q '223.5.5.5' /etc/resolv.conf 2>/dev/null || echo 'nameserver 223.5.5.5' >> /etc/resolv.conf
  grep -q '119.29.29.29' /etc/resolv.conf 2>/dev/null || echo 'nameserver 119.29.29.29' >> /etc/resolv.conf
  sleep 1
  getent hosts "$probe" >/dev/null 2>&1 || { echo "  DNS 仍不通：请在 PVE Web → 系统 → DNS 填 223.5.5.5"; return 1; }
  echo "  DNS 修复成功（备份在 /etc/resolv.conf.before-openwrt-dl）"
}

dl() {
  local url="$1" out="$2" src
  ensure_dns || true
  if [ "$MIRROR" = "1" ]; then
    echo "  下载方式：直连优先，失败自动尝试 gh-proxy 镜像链（已显式 opt-in）"
    for src in "" "https://gh-proxy.com/" "https://gh.llkk.cc/" "https://gh-proxy.net/"; do
      echo "  下载源：${src:-直连 GitHub}"
      if wget --timeout=20 --tries=1 --progress=dot:giga -O "${out}.part" "${src}${url}"; then
        if [ -s "${out}.part" ] && ! head -c 64 "${out}.part" | grep -qi '<html\|<!doctype'; then
          mv -f "${out}.part" "$out"; echo "  下载成功（${src:-直连}）"; return 0
        fi
        echo "  该源返回异常内容（疑似错误页），换下一个"
      fi
      rm -f "${out}.part"
    done
  else
    echo "  下载方式：仅直连 GitHub（MIRROR=1 可启用镜像加速）"
    if wget --timeout=30 --tries=2 --progress=dot:giga -O "${out}.part" "$url"; then
      if [ -s "${out}.part" ] && ! head -c 64 "${out}.part" | grep -qi '<html\|<!doctype'; then
        mv -f "${out}.part" "$out"; echo "  下载成功（直连）"; return 0
      fi
    fi
    rm -f "${out}.part"
  fi
  echo "  ✗ 下载失败。最稳办法：本机浏览器下载后传到 PVE 的 $WORK 目录，脚本会自动复用："
  echo "    $url"
  return 1
}

api_get() {
  local url="$1"
  ensure_dns >/dev/null 2>&1 || true
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 15 "$url" 2>/dev/null
  else
    wget -qO- --timeout=20 "$url" 2>/dev/null
  fi
}

mkdir -p "$WORK"

# ---------- 确定 Release TAG 与资产清单 ----------
if [ -z "$TAG" ]; then
  echo "== 探测最新固件 Release（跳过滚动包仓库 packages）=="
  TAG=$(api_get "https://api.github.com/repos/${REPO}/releases?per_page=30" | python3 -c '
import json,sys
try: rs=json.load(sys.stdin)
except Exception: sys.exit(0)
for r in rs:
    t=r.get("tag_name","")
    if t=="packages": continue
    names=[a["name"] for a in r.get("assets",[])]
    if any("-lxc-" in n and n.endswith(".tar.gz") for n in names) or any("squashfs-combined.img.gz" in n for n in names):
        print(t); break
' || true)
fi
[ -n "$TAG" ] || { echo "未找到固件 Release，请手动指定 TAG=<tag> bash $0"; exit 1; }
DL_BASE="https://github.com/${REPO}/releases/download/${TAG}"
API_TAG="https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
echo "TAG=$TAG"

ASSETS="$WORK/assets-${TAG}.txt"
if [ ! -s "$ASSETS" ]; then
  api_get "$API_TAG" | python3 -c 'import json,sys; [print(a["name"]) for a in json.load(sys.stdin).get("assets",[])]' > "$ASSETS" || true
fi
[ -s "$ASSETS" ] || { echo "无法获取 Release 资产清单（${API_TAG}）"; exit 1; }
echo "Release 资产数：$(wc -l < "$ASSETS")"

verify_sha() {
  local file="$1" asset="$2"
  if dl "$DL_BASE/sha256sums" "$WORK/sha256sums-${TAG}" >/dev/null 2>&1; then
    ( cd "$WORK" && grep "  ${asset}\$" "sha256sums-${TAG}" | sed "s|  ${asset}\$|  ${file}|" | sha256sum -c - ) \
      || { echo "SHA256 校验失败：删除 $WORK/$file 后重跑"; exit 1; }
  else
    echo "  警告：sha256sums 下载失败，跳过校验"
  fi
}

# ============================================================
# VM 分支
# ============================================================
install_vm() {
  local IMG_NAME IMG FW_GZ
  IMG_NAME=$(grep 'squashfs-combined-efi\.img\.gz$' "$ASSETS" | head -n1 || true)
  if [ "$BOOT_MODE" = "legacy" ]; then
    IMG_NAME=$(grep 'squashfs-combined\.img\.gz$' "$ASSETS" | head -n1 || true)
  fi
  [ -n "$IMG_NAME" ] || { echo "Release 里没有 $BOOT_MODE 对应的 combined.img.gz"; exit 1; }
  FW_GZ="$WORK/$IMG_NAME"
  IMG="$WORK/${IMG_NAME%.gz}"
  echo "== VM 镜像：${IMG_NAME}（引导模式 ${BOOT_MODE}）=="

  if [ -s "$FW_GZ" ]; then echo "  复用本地 $FW_GZ"; else dl "$DL_BASE/$IMG_NAME" "$FW_GZ"; fi
  verify_sha "$IMG_NAME" "$IMG_NAME"
  gzip -dkf "$FW_GZ"
  ls -lh "$IMG"

  # ---- 按需修改固件里的旁路由初始化脚本 ----
  # 固件 99-bypass-router 默认 LAN_IP=192.168.5.201。默认 IP 已匹配且无需改网关时
  # 不必动 squashfs（也就不需要 squashfs-tools）；否则离线重打包 squashfs。
  local NEED_PATCH=0
  if [ "$BYPASS" -eq 1 ]; then
    [ "$ID" = "201" ] && [ "$GATEWAY" = "192.168.5.1" ] || NEED_PATCH=1
  else
    NEED_PATCH=1
  fi
  if [ "$NEED_PATCH" -eq 1 ]; then
    echo "== 按安装参数调整固件内网络初始化（重打包 squashfs）=="
    command -v unsquashfs >/dev/null 2>&1 && command -v mksquashfs >/dev/null 2>&1 || {
      echo "缺少 squashfs-tools，请先执行：apt update && apt install -y squashfs-tools"; exit 1;
    }
    # 从分区表找到 squashfs 起始字节（MBR/GPT 通用，校验 hsqs 魔数）
    local OFF="" line part start off magic
    while read -r part start _; do
      off=$((start * 512))
      magic=$(dd if="$IMG" bs=1 skip="$off" count=4 2>/dev/null)
      [ "$magic" = "hsqs" ] && { OFF=$off; break; }
    done < <(sfdisk -d "$IMG" | sed -nE 's|^/[^ ]+([0-9]+) : start=[[:space:]]*([0-9]+),.*|\1 \2|p')
    [ -n "$OFF" ] || { echo "未定位到固件内的 squashfs 分区"; exit 1; }
    echo "  squashfs 起始偏移：$OFF 字节"

    rm -rf "$WORK/vm-rootfs"; mkdir -p "$WORK/vm-rootfs"
    unsquashfs -o "$OFF" -d "$WORK/vm-rootfs" "$IMG" >/dev/null
    local INIT="$WORK/vm-rootfs/etc/uci-defaults/99-bypass-router"
    if [ "$BYPASS" -eq 1 ]; then
      [ -f "$INIT" ] || { echo "固件缺少 99-bypass-router，无法预置旁路由配置"; exit 1; }
      sed -i "s/^LAN_IP=.*/LAN_IP=\"${LAN_IP}\"/; s/^MAIN_ROUTER=.*/MAIN_ROUTER=\"${GATEWAY}\"/" "$INIT"
      echo "  已写：LAN_IP=${LAN_IP}，网关=${GATEWAY}，DHCP 关闭"
    else
      rm -f "$INIT"
      # 非旁路由模式：恢复 OpenWrt 出厂默认（192.168.1.1 + DHCP 开）
      cat > "$WORK/vm-rootfs/etc/config/network" <<'NETEOF'
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1/8'

config globals 'globals'

config interface 'lan'
	option device 'eth0'
	option proto 'static'
	option ipaddr '192.168.1.1'
	option netmask '255.255.255.0'
NETEOF
      echo "  已移除旁路由初始化，固件按出厂默认 192.168.1.1 + DHCP 开启动"
    fi
    mksquashfs "$WORK/vm-rootfs" "$WORK/rootfs.sqfs" \
      -comp gzip -b 262144 -all-root -noappend -no-exports >/dev/null
    dd if="$WORK/rootfs.sqfs" of="$IMG" bs=512 seek=$((OFF / 512)) conv=notrunc status=none
    echo "  新 squashfs 已写回镜像（$(du -h "$WORK/rootfs.sqfs" | cut -f1)）"
  fi

  echo "== 创建 VM $ID =="
  local BIOS_ARGS=""
  [ "$BOOT_MODE" = "efi" ] && BIOS_ARGS="--bios ovmf"
  # 不指定 --machine：PVE 各版本对 machine 简写校验不一致，默认即 i440fx
  # shellcheck disable=SC2086
  qm create "$ID" \
    --name "OpenWrt-Bypass" \
    --ostype l26 \
    $BIOS_ARGS \
    --memory "$MEMORY" \
    --cores "$CORES" \
    --sockets 1 \
    --cpu host \
    --net0 "virtio,bridge=${BRIDGE}" \
    --serial0 socket --vga serial0 \
    --onboot 1
  if [ "$BOOT_MODE" = "efi" ]; then
    qm set "$ID" --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=0"
  fi

  echo "== 导入磁盘并设为启动盘 =="
  qm importdisk "$ID" "$IMG" "$STORAGE" --format qcow2
  local DISK_ID
  DISK_ID=$(qm config "$ID" | sed -n 's/^unused[0-9]*: //p' | head -n1)
  [ -n "$DISK_ID" ] || { echo "未能识别导入的磁盘，请手动 qm config $ID"; exit 1; }
  qm set "$ID" --scsi0 "${DISK_ID},discard=on,ssd=1"
  qm set "$ID" --boot c --bootdisk scsi0
  qm resize "$ID" scsi0 "${DISK}G"

  echo "== 启动 VM $ID =="
  qm start "$ID"
  qm status "$ID"

  cat <<EOF

==================== 安装完成（VM ${ID}）====================
1) 串口控制台：qm terminal $ID   （Ctrl+O 退出）
2) 预期 LAN IP：$([ "$BYPASS" -eq 1 ] && echo "$LAN_IP" || echo "192.168.1.1（出厂默认）")
   $([ "$BYPASS" -eq 1 ] && echo "网关/DNS=${GATEWAY}，DHCP 已关闭" || echo "DHCP 开启")
3) 浏览器访问 http://$([ "$BYPASS" -eq 1 ] && echo "$LAN_IP" || echo "192.168.1.1") 进 LuCI
4) 重来：qm stop $ID && qm destroy $ID --purge 后重跑本脚本
==========================================================
EOF
}

# ============================================================
# LXC 分支
# ============================================================
install_lxc() {
  local TPL_NAME TPL TPL_PATH FWGZ FWIMG WORK_ROOT
  WORK_ROOT="$WORK/rootfs"
  TPL_NAME=$(grep -- '-lxc-.*\.tar\.gz$' "$ASSETS" | tail -n1 || true)
  USE_TPL=0
  if [ -n "$TPL_NAME" ]; then
    echo "== 使用 Release 现成 LXC 模板：$TPL_NAME =="
    TPL_PATH="/root/$TPL_NAME"
    if [ -s "$TPL_PATH" ]; then echo "  复用本地 $TPL_PATH"; else dl "$DL_BASE/$TPL_NAME" "$TPL_PATH"; fi
    verify_sha "$TPL_NAME" "$TPL_NAME"
    USE_TPL=1
  else
    echo "== Release 无 LXC 模板，回退下载 combined.img.gz 本地解包 =="
    command -v unsquashfs >/dev/null 2>&1 || {
      echo "缺少 unsquashfs，先执行：apt update && apt install -y squashfs-tools"; exit 1;
    }
    FWGZ=$(grep 'squashfs-combined\.img\.gz$' "$ASSETS" | head -n1 || true)
    [ -n "$FWGZ" ] || { echo "Release 里没有 combined.img.gz"; exit 1; }
    if [ -s "$WORK/$FWGZ" ]; then echo "  复用本地 $WORK/$FWGZ"; else dl "$DL_BASE/$FWGZ" "$WORK/$FWGZ"; fi
    verify_sha "$FWGZ" "$FWGZ"
    gzip -dkf "$WORK/$FWGZ"
    FWIMG="$WORK/${FWGZ%.gz}"
    local OFF
    OFF=$(LC_ALL=C grep -aob 'hsqs' "$FWIMG" | head -n1 | cut -d: -f1 || true)
    [ -n "$OFF" ] || { echo "未找到 squashfs magic"; exit 1; }
    rm -rf "$WORK_ROOT"; mkdir -p "$WORK_ROOT"
    unsquashfs -o "$OFF" -d "$WORK_ROOT" "$FWIMG" >/dev/null
  fi

  if [ "$USE_TPL" -eq 1 ]; then
    rm -rf "$WORK_ROOT"; mkdir -p "$WORK_ROOT"
    tar xzf "$TPL_PATH" -C "$WORK_ROOT" --numeric-owner 2>/dev/null || tar xzf "$TPL_PATH" -C "$WORK_ROOT"
    find "$WORK_ROOT/dev" \( -type c -o -type b \) -delete 2>/dev/null || true
  fi

  [ -x "$WORK_ROOT/bin/busybox" ] && [ -d "$WORK_ROOT/etc/config" ] \
    || { echo "rootfs 结构异常（缺 bin/busybox 或 etc/config）"; exit 1; }
  # 清除固件里给 VM 用的旁路由初始化，避免与容器内直写配置冲突
  rm -f "$WORK_ROOT/etc/uci-defaults/99-bypass-router" "$WORK_ROOT/etc/uci-defaults/99-lxc-eth0"

  if [ "$BYPASS" -eq 1 ]; then
    if [ -f "$WORK_ROOT/etc/config/network" ] && grep -q '__CTID__' "$WORK_ROOT/etc/config/network"; then
      sed -i "s/__CTID__/${ID}/g; s#__GATEWAY__#${GATEWAY}#g" "$WORK_ROOT/etc/config/network"
    else
      cat > "$WORK_ROOT/etc/config/network" <<NETEOF
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1/8'

config globals 'globals'

config interface 'lan'
	option device 'eth0'
	option proto 'static'
	option ipaddr '${LAN_IP}'
	option netmask '255.255.255.0'
	option gateway '${GATEWAY}'
	option dns '${GATEWAY}'
NETEOF
    fi
    if [ -f "$WORK_ROOT/etc/config/dhcp" ]; then
      sed -i "/^config dhcp 'lan'/a\\	option ignore '1'" "$WORK_ROOT/etc/config/dhcp"
    fi
    echo "  已写旁路由配置：IP=${LAN_IP}，网关=${GATEWAY}，DHCP 关闭"
  else
    cat > "$WORK_ROOT/etc/config/network" <<'NETEOF'
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1/8'

config globals 'globals'

config interface 'lan'
	option device 'eth0'
	option proto 'static'
	option ipaddr '192.168.1.1'
	option netmask '255.255.255.0'
NETEOF
    if [ -f "$WORK_ROOT/etc/config/dhcp" ]; then
      sed -i "/^config dhcp 'lan'/,/^config /{/^[[:space:]]*option ignore /d}" "$WORK_ROOT/etc/config/dhcp"
    fi
    echo "  已写出厂默认网络：192.168.1.1 + DHCP 开"
  fi

  echo "== 打包为 PVE LXC 模板 =="
  TPL="/var/lib/vz/template/cache/openwrt-25.12-x86_64-lxc-${ID}.tar.gz"
  mkdir -p "$(dirname "$TPL")"
  ( cd "$WORK_ROOT" && tar czf "$TPL" . )
  ls -lh "$TPL"

  echo "== 创建特权容器 $ID =="
  pct create "$ID" "$TPL" \
    --rootfs "${STORAGE}:${DISK}" \
    --ostype unmanaged \
    --hostname "OpenWrt-LXC" \
    --arch amd64 \
    --cores "$CORES" \
    --memory "$MEMORY" \
    --swap "$SWAP" \
    --net0 "name=eth0,bridge=${BRIDGE},type=veth" \
    --features 'nesting=1,keyctl=1,fuse=1' \
    --unprivileged 0 \
    --onboot 1

  echo "== 追加设备权限（TUN/PPP，Passwall 用得到）=="
  cat >> "/etc/pve/lxc/${ID}.conf" <<'EOF'
# OpenWrt LXC: TUN/TAP (Passwall/xray/sing-box TUN mode)
lxc.cgroup2.devices.allow: c 10:200 rwm
lxc.mount.entry: /dev/net/tun dev/net/tun none bind,create=file
# PPP (pppoe / wireguard 类场景备用)
lxc.cgroup2.devices.allow: c 108:0 rwm
lxc.mount.entry: /dev/ppp dev/ppp none bind,create=file
EOF

  echo "== 启动容器 $ID =="
  pct start "$ID"
  sleep 3
  pct status "$ID"

  cat <<EOF

==================== 安装完成（LXC ${ID}）====================
1) 进容器控制台：pct enter $ID
2) 预期 LAN IP：$([ "$BYPASS" -eq 1 ] && echo "$LAN_IP" || echo "192.168.1.1（出厂默认）")
   $([ "$BYPASS" -eq 1 ] && echo "网关/DNS=${GATEWAY}，DHCP 已关闭" || echo "DHCP 开启")
3) 浏览器访问 http://$([ "$BYPASS" -eq 1 ] && echo "$LAN_IP" || echo "192.168.1.1") 进 LuCI
4) 容器内更新用 apk update && apk upgrade（不能 sysupgrade）
5) 重来：pct stop $ID && pct destroy $ID --purge 后重跑本脚本
============================================================
EOF
}

case "$MODE" in
  vm)  install_vm ;;
  lxc) install_lxc ;;
esac
