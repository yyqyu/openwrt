#!/bin/bash
# diy-part2.sh —— 在 feeds install -a 之后执行
# 作用：写入 GitHub 仓库地址与固件版本号到固件（供在线更新脚本使用）。
#
# ⚠️ 重要教训（2026-12-18）：本脚本早期版本做了大量"删官方源换第三方源"的操作，
#    导致连锁依赖断裂、第三方包全部没编进固件：
#      - 删官方 lang/golang 换 OpenListTeam 版 → cloudflared/tailscale 依赖的 golang1.27/host 消失
#      - 删官方 net/adguardhome               → luci-app-adguardhome 依赖的 adguardhome 消失
#      - 删 kenzok8 luci-app-store            → luci-app-istorex 依赖的 luci-app-store 消失
#      - 删官方 openlist 换 OpenListTeam 源码  → 官方源本就自带 openlist + golang1.27，纯属多余
#    25.12 官方源已自带 golang1.27 / openlist / adguardhome / luci-app-{openlist,adguardhome,cloudflared}，
#    直接用官方的即可。本脚本现在只做"写入版本信息"，不再删任何源。
set -euo pipefail

# GitHub Actions 会把仓库 slug（owner/repo）通过环境变量 GITHUB_REPOSITORY 传入
REPO_SLUG="${GITHUB_REPOSITORY:-your-github-id/openwrt-x86-bypass}"

# --- 把 GitHub 仓库地址与固件版本号固化进固件 ---
# 在线更新脚本读取 /etc/openwrt-update.repo 与 /etc/firmware-version
mkdir -p files/etc
printf '%s\n' "$REPO_SLUG" > files/etc/openwrt-update.repo
printf '%s\n' "${FW_VERSION:-dev}" > files/etc/firmware-version

echo "[diy-part2] 已写入更新仓库：$REPO_SLUG；版本：${FW_VERSION:-dev}"
