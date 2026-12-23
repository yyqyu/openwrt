#!/usr/bin/env bash
# ============================================================
# 一键入口：在线下载统一 PVE 安装工具并立即执行
#   推荐用法（交互四步完整可用）：
#     curl -fsSL https://raw.githubusercontent.com/yyqyu/openwrt/main/pve/onekey.sh -o /root/onekey.sh && bash /root/onekey.sh
#   或单管道（本脚本会把 stdin 交还终端，提问不会被吞）：
#     curl -fsSL https://raw.githubusercontent.com/yyqyu/openwrt/main/pve/onekey.sh | bash
#   国内直连 raw.githubusercontent.com 失败时（显式 opt-in 镜像入口）：
#     curl -fsSL https://cdn.jsdelivr.net/gh/yyqyu/openwrt@main/pve/onekey.sh | MIRROR=1 bash
#   或：
#     curl -fsSL https://gh-proxy.com/https://raw.githubusercontent.com/yyqyu/openwrt/main/pve/onekey.sh | MIRROR=1 bash
#   （注意：MIRROR=1 只作用于本脚本之后的下载；第一条 curl 本身若被重置，
#     必须把入口 URL 也换成上面的镜像地址）
#   非交互示例（环境变量直接传给 onekey.sh，会透传给安装脚本）：
#     curl -fsSL .../pve/onekey.sh -o /root/onekey.sh
#     MODE=vm ID=210 CORES=4 MEMORY=768 DISK=8 BYPASS=1 bash /root/onekey.sh
# ============================================================
set -euo pipefail

REPO="${REPO:-yyqyu/openwrt}"
BRANCH="${BRANCH:-main}"
MIRROR="${MIRROR:-0}"
DEST="${DEST:-/root/install-openwrt.sh}"
RAW="https://raw.githubusercontent.com/${REPO}/${BRANCH}/pve/install-openwrt.sh"

echo "== 在线获取 PVE 安装工具 =="
echo "  源：${RAW}"

download() {
  local url="$1" out="$2"
  curl -fsSL --connect-timeout 10 --retry 2 --max-time 60 "$url" -o "$out" || return 1
  # 防止代理/网关返回 HTML 错误页被当成脚本执行
  if ! grep -q 'OpenWrt PVE 统一安装工具' "$out"; then
    rm -f "$out"
    return 1
  fi
}

ok=0
if download "$RAW" "$DEST"; then
  ok=1
elif [ "$MIRROR" = "1" ]; then
  echo "  直连失败，按 MIRROR=1 尝试镜像链..."
  CDN="https://cdn.jsdelivr.net/gh/${REPO}@${BRANCH}/pve/install-openwrt.sh"
  for src in "$CDN" "https://gh-proxy.com/${RAW}" "https://gh.llkk.cc/${RAW}" "https://gh-proxy.net/${RAW}"; do
    echo "  尝试：$(printf '%s' "$src" | cut -d/ -f1-3)"
    if download "$src" "$DEST"; then
      ok=1
      break
    fi
  done
fi

[ "$ok" = "1" ] || {
  echo "::error::安装脚本下载失败。可在本机浏览器打开 ${RAW} 手动保存为 ${DEST} 后执行 bash ${DEST}" >&2
  exit 1
}

chmod 755 "$DEST"
echo "  已保存：${DEST}（$([ "$(id -u)" -eq 0 ] && echo root || echo "需 root 运行")）"

# curl | bash 时 stdin 被管道占用，交还终端以保证交互提问可用
if [ -t 1 ] && [ -e /dev/tty ]; then
  exec </dev/tty 2>/dev/null || true
fi

exec bash "$DEST" "$@"
