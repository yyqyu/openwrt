#!/bin/bash
# diy-part2.sh —— 在 feeds install -a 之后执行
# 作用：清理官方源与第三方源的同名冲突包，接入 OpenList（Go 1.27），
#       写入 GitHub 仓库地址到固件（供在线更新脚本使用）。
set -euo pipefail

# GitHub Actions 会把仓库 slug（owner/repo）通过环境变量 GITHUB_REPOSITORY 传入
REPO_SLUG="${GITHUB_REPOSITORY:-your-github-id/openwrt-x86-bypass}"

# --- 1. 删除官方 feeds 里的同名旧包，避免与第三方源冲突 ---
# passwall：官方源有老版本 luci-app-passwall 及其依赖核心
rm -rf feeds/luci/applications/luci-app-passwall
rm -rf feeds/packages/net/{xray-core,v2ray-geodata,sing-box,chinadns-ng,dns2socks,hysteria,ipt2socks,microsocks,naiveproxy,shadowsocks-rust,shadowsocksr-libev,simple-obfs,tcping,v2ray-plugin,xray-plugin,geoview,shadow-tls,smartdns}

# 只保留 iStoreX，删除 iStore 本体及 kenzok8 里会与官方 AdGuard 冲突的副本
rm -rf feeds/packages/net/adguardhome
rm -rf feeds/kenzo/luci-app-store
rm -rf feeds/kenzo/luci-app-adguardhome

# OpenList：删除官方源里的老包，改用 OpenListTeam 提供的版本
rm -rf feeds/packages/net/openlist
rm -rf feeds/luci/applications/luci-app-openlist

# --- 2. 接入 OpenList（官方要求 Go 1.27.x + 独立源码）---
rm -rf feeds/packages/lang/golang
git clone --depth 1 -b 27.x https://github.com/OpenListTeam/packages_lang_golang.git feeds/packages/lang/golang
rm -rf package/openlist
git clone --depth 1 https://github.com/OpenListTeam/OpenList-OpenWRT.git package/openlist

# 重新 install 让被删除的包软链失效、新源生效
./scripts/feeds install -a >/dev/null 2>&1 || true

# --- 3. 把 GitHub 仓库地址与固件版本号固化进固件 ---
# 在线更新脚本读取 /etc/openwrt-update.repo 与 /etc/firmware-version
mkdir -p files/etc
printf '%s\n' "$REPO_SLUG" > files/etc/openwrt-update.repo
printf '%s\n' "${FW_VERSION:-dev}" > files/etc/firmware-version

echo "[diy-part2] 已清理冲突包并接入 OpenList；更新仓库：$REPO_SLUG；版本：${FW_VERSION:-dev}"
