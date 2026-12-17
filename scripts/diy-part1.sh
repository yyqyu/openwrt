#!/bin/bash
# diy-part1.sh —— 在 ./scripts/feeds update -a 之前执行
# 作用：注入第三方 feed 源。幂等，可重复运行。
set -euo pipefail

# Passwall 官方要求：两条源必须位于 feeds.conf.default 顶部，覆盖官方旧版
if ! grep -q 'passwall_packages' feeds.conf.default; then
    sed -i '1i src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main' feeds.conf.default
fi
if ! grep -q 'passwall_luci' feeds.conf.default; then
    sed -i '2i src-git passwall_luci https://github.com/Openwrt-Passwall/openwrt-passwall.git;main' feeds.conf.default
fi

# kenzok8：iStoreX / liquid 主题 / 微信推送 / AdGuard Home LuCI 增强
if ! grep -q 'src-git kenzo ' feeds.conf.default; then
    echo 'src-git kenzo https://github.com/kenzok8/openwrt-packages' >> feeds.conf.default
fi

echo "[diy-part1] feeds.conf.default 内容："
cat feeds.conf.default
