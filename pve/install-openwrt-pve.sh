#!/usr/bin/env bash
# 在 PVE 宿主机上把 OpenWrt x86_64 固件导入为旁路由虚拟机
# 用法：把本脚本传到 PVE，root 下执行  bash install-openwrt-pve.sh
#
# Release 里有两个镜像，都能用，只要引导模式配对：
#   combined.img.gz        -> MBR  + SeaBIOS（传统 BIOS，默认，最省事）
#   combined-efi.img.gz    -> GPT  + OVMF（UEFI）
# 用 BOOT_MODE 切换，脚本会自动选镜像并配好 BIOS。
set -euo pipefail

# ============ 按需修改这几个变量 ============
BOOT_MODE=legacy              # legacy = 用 combined.img.gz + SeaBIOS；efi = 用 combined-efi.img.gz + OVMF
VMID=201                      # 虚拟机 ID，别和已有 VM/CT 冲突
VMNAME=OpenWrt-Bypass
MEMORY=372                    # 内存 MB（qemu 无 swap 参数，swap 由 guest 系统内部管理）
CORES=1
STORAGE=local                 # 存盘位置：pvesm status 查看（local 需先启用 "Disk image" 内容类型）
BRIDGE=vmbr0                  # 桥接：旁路由接在哪个网桥（通常是接主路由 LAN 的那个，一般 vmbr0）
TAG=20261217-26f3d55          # Release tag
REPO=yyqyu/openwrt
DISK_SIZE=2G                  # 导入后把系统盘扩到多大（镜像本身约 1G，留空间给 overlay/缓存）
LAN_IP="192.168.5.${VMID}"    # 旁路由 IP（固件默认值，VMID=201 时为 192.168.5.201）
GATEWAY="192.168.5.1"         # 主路由网关（如不同请改这里，同时改固件里的 99-bypass-router 后重编）
# ==========================================

if [ "$BOOT_MODE" = "efi" ]; then
    IMG_NAME="openwrt-x86-64-generic-squashfs-combined-efi.img.gz"
else
    IMG_NAME="openwrt-x86-64-generic-squashfs-combined.img.gz"
fi
FW_URL="https://github.com/${REPO}/releases/download/${TAG}/${IMG_NAME}"
FW_FILE="openwrt-fw.img.gz"
IMG_FILE="openwrt-fw.img"

echo "== 环境检查 =="
[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行"; exit 1; }
command -v qm >/dev/null || { echo "未找到 qm，请在 PVE 宿主机运行"; exit 1; }
case "$BOOT_MODE" in legacy|efi) ;; *) echo "BOOT_MODE 只能是 legacy 或 efi"; exit 1;; esac
qm status "$VMID" >/dev/null 2>&1 && { echo "VMID $VMID 已存在，请修改脚本里的 VMID"; exit 1; }
pvesm status | awk -v st="$STORAGE" 'NR>1 && $1==st {f=1} END{exit !f}' || { echo "存储 $STORAGE 不存在，可用："; pvesm status; exit 1; }

# local（dir 存储）默认不含 images，importdisk 会失败，提前拦住并给出开启方法
STORAGE_CONTENT=$(awk -v st="$STORAGE" '
    /^[[:alnum:]_]+:[[:space:]]/ { in_sec = ($2 == st); next }
    in_sec && /^[[:space:]]*content[[:space:]]/ { $1=""; sub(/^[[:space:]]+/, ""); print; exit }
' /etc/pve/storage.cfg 2>/dev/null || true)
case ",${STORAGE_CONTENT}," in
    *,images,*) ;;
    *) cat <<TIP
== 存储 $STORAGE 未启用磁盘映像（images），无法 importdisk ==

当前内容类型：${STORAGE_CONTENT:-读取失败}
两种开启方式（任选其一）：
  A) Web：数据中心 → 存储 → $STORAGE → 编辑 → 内容 → 勾选「Disk image」→ 保存
  B) 命令行（执行后重跑本脚本）：
     cp -a /etc/pve/storage.cfg /etc/pve/storage.cfg.bak
     awk -v st="$STORAGE" '
       /^[[:alnum:]_]+:[[:space:]]/ { in_sec=(\$2 == st); print; next }
       in_sec && /^[[:space:]]*content[[:space:]]/ { print \$0 ",images"; next }
       { print }
     ' /etc/pve/storage.cfg.bak > /etc/pve/storage.cfg
TIP
       exit 1 ;;
esac

grep -q "$BRIDGE" /etc/network/interfaces 2>/dev/null || echo "警告：网桥 $BRIDGE 未在 /etc/network/interfaces 中找到，请确认名称"
echo "引导模式：$BOOT_MODE  ($IMG_NAME)"

echo "== 下载固件 =="
if [ ! -f "$FW_FILE" ]; then
    wget -O "$FW_FILE" "$FW_URL"
fi
ls -lh "$FW_FILE"

echo "== 校验 SHA256（从同一 Release 拉 sha256sums）=="
if wget -q -O sha256sums "https://github.com/${REPO}/releases/download/${TAG}/sha256sums"; then
    grep " ${IMG_NAME}\$" sha256sums | sed "s/${IMG_NAME}/${FW_FILE}/" | sha256sum -c - || exit 1
else
    echo "警告：无法下载 sha256sums，跳过校验"
fi

echo "== 解压（保留 gz 便于复用）=="
gzip -dkf "$FW_FILE"
ls -lh "$IMG_FILE"

echo "== 创建 VM $VMID =="
# 不指定 --machine：PVE 默认就是 i440fx，各版本对 machine 别名(i440fx/q35)的校验不一致，
# 传简写容易报 "machine.type: value does not match the regex pattern"。
# legacy 用 SeaBIOS；efi 用 OVMF，OVMF 在默认 machine 上也能正常引导 OpenWrt。
if [ "$BOOT_MODE" = "efi" ]; then
    QM_BIOS_ARGS="--bios ovmf"
else
    QM_BIOS_ARGS=""          # 默认即 SeaBIOS，无需显式指定
fi
# shellcheck disable=SC2086
qm create "$VMID" \
    --name "$VMNAME" \
    --ostype l26 \
    $QM_BIOS_ARGS \
    --memory "$MEMORY" \
    --cores "$CORES" \
    --sockets 1 \
    --cpu host \
    --net0 "virtio,bridge=${BRIDGE}" \
    --serial0 socket --vga serial0 \
    --onboot 1

if [ "$BOOT_MODE" = "efi" ]; then
    # OVMF 需要一个 EFI 磁盘保存启动变量；不预置密钥避免 Secure Boot 干扰
    echo "== 添加 EFI 磁盘 =="
    qm set "$VMID" --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=0"
fi

echo "== 导入磁盘（raw -> qcow2）=="
qm importdisk "$VMID" "$IMG_FILE" "$STORAGE" --format qcow2

echo "== 挂载磁盘并设为启动盘 =="
# importdisk 后磁盘是 unused0，形如 local-lvm:vm-100-disk-1
DISK=$(qm config "$VMID" | sed -n 's/^unused[0-9]*: //p' | head -n1)
[ -n "$DISK" ] || { echo "未能识别导入的磁盘，请手动 qm config $VMID 查看"; exit 1; }
qm set "$VMID" --scsi0 "${DISK},discard=on,ssd=1"
qm set "$VMID" --boot c --bootdisk scsi0

echo "== 扩容系统盘到 $DISK_SIZE（给 overlay/日志/缓存留空间）=="
qm resize "$VMID" scsi0 "$DISK_SIZE"

echo "== 完成，当前配置 =="
qm config "$VMID"

cat <<EOF

==================== 下一步 ====================
1) 启动：      qm start $VMID
2) 看启动日志：qm terminal $VMID   （串口控制台，确认内核起来）
   看到 "openwrt" 登录提示即启动成功；按 Ctrl+O 退出串口。
3) 旁路由 IP 由固件的 99-bypass-router 设为 $LAN_IP（=192.168.5.VMID），网关 $GATEWAY。
   重编固件后首次启动自动生效。若网段不同：改固件 99-bypass-router 后重编，
   或 qm terminal 登录后 uci set network.lan.ipaddr/gateway/dns 再 commit。
4) 确认旁路由 DHCP 已关闭（固件默认已关），主路由 DHCP 保持开启。
5) 浏览器打开 http://$LAN_IP 进入 LuCI。

⚠️ 排错：
   - legacy 模式若启动不了：确认 qm config $VMID | grep bios 是 seabios。
   - efi 模式若卡住：确认 bios 是 ovmf 且已加 efidisk0。
   - 换镜像重来：qm destroy $VMID --purge 后改 BOOT_MODE 重跑本脚本。
================================================
EOF
