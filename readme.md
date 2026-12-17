# OpenWrt 25.12 x86_64 旁路由固件（GitHub Actions 云编译）

基于 OpenWrt **官方 25.12 stable 分支**（内核 6.12 LTS），精简为旁路由 + 基础网络工具，内置 Passwall、iStoreX、OpenList、frpc、Cloudflare Tunnel、AdGuard Home、liquid 主题、微信推送，并支持在 LuCI 里一键在线更新（从本仓库 Releases 拉固件）。

---

## 1. 目录结构

```
.
├── .config                         # 精简编译配置（seed，make defconfig 展开）
├── .github/workflows/build.yml     # 云编译 + 发布 Release
├── scripts/
│   ├── diy-part1.sh                # 注入第三方源（feeds update 之前）
│   └── diy-part2.sh                # 清理冲突、接入 OpenList、写入版本（feeds install 之后）
└── files/                          # 原样固化进固件的文件
    ├── etc/
    │   ├── uci-defaults/
    │   │   ├── 98-default-theme    # 默认主题 liquid + 中文 + 时区
    │   │   └── 99-bypass-router    # 旁路由网络初始化（IP/网关/DHCP）
    │   （openwrt-update.repo 与 firmware-version 由编译时自动生成）
    └── usr/
        ├── bin/openwrt-update      # 在线更新脚本（命令行）
        └── lib/lua/luci/...        # LuCI「系统 → 在线更新」页面
```

---

## 2. 上传到 GitHub 并编译

1. 在 GitHub **新建一个空仓库**（建议 Public；Private 也可以，但在线更新脚本访问 Releases API 需要 token，Public 最省事）。
2. 把本目录里的**全部文件（含 `.config` 和 `.github/` 隐藏目录）**上传到该仓库根目录。
   - 用命令行最省事：在仓库目录执行 `git add -A && git commit -m init && git push`。
   - ⚠️ 隐藏目录 `.github` 和 `.config` 在网页拖拽上传时容易漏掉，务必确认它们已进入仓库。
3. 进入仓库 → **Actions** 标签 → 左侧选 **Build OpenWrt x86_64 旁路由** → 点 **Run workflow** → 确认。
4. 首次编译约 40–90 分钟（取决于第三方源下载速度）。编译完成后，在仓库 **Releases** 里看到固件和 `sha256sums`。
   - 触发方式还有：每周日自动编译一次；或推送 `v*` 开头的 tag。

### 编译产物

| 文件 | 用途 |
|---|---|
| `openwrt-x86-64-generic-squashfs-combined.img.gz` | 传统 BIOS / Legacy 启动 |
| `openwrt-x86-64-generic-squashfs-combined-efi.img.gz` | UEFI 启动（新设备基本都是这个） |
| `sha256sums` | 校验清单 |

---

## 3. 刷机与旁路由配置（⚠️ 最关键）

### 3.1 刷机

以 UEFI 设备为例（把 `sda` 换成你的目标盘）：

```sh
gunzip -c openwrt-x86-64-generic-squashfs-combined-efi.img.gz | sudo dd of=/dev/sda bs=4M status=progress conv=fsync
```

Windows 用 balenaEtcher / Rufus 写盘（选 DD 模式）。刷完接网口，浏览器打开 `http://192.168.2.2`。

> **IP 假设（重要）**：默认旁路由 IP `192.168.2.2`、主路由 `192.168.1.1`。这与你的实际网段**很可能不同**。若主路由是 `192.168.1.1`，需要把旁路由改成同网段且未被占用的地址，例如 `192.168.1.2`。
> 两种改法：① 首次开机进 LuCI → 网络 → 接口 → LAN 改；② 改 `files/etc/uci-defaults/99-bypass-router` 顶部的三个变量后重新编译。

### 3.2 旁路由网络拓扑

```
光猫/主路由 192.168.1.1  ──LAN口──  旁路由 192.168.1.2（本固件）
        │                                  │
        └── DHCP 仍由主路由发 ────── 旁路由 DHCP 已关闭
```

关键设置（**三者缺一不可**）：

| 项 | 设置 | 位置 |
|---|---|---|
| 旁路由 LAN IP | 与主路由同网段、静态、不冲突（如 `192.168.1.2`） | 网络 → 接口 → LAN |
| 旁路由 LAN 网关 / DNS | 指向主路由 `192.168.1.1` | 同上 |
| 旁路由 DHCP | **必须关闭** | 网络 → DHCP/DNS → 忽略 LAN 接口 |
| 客户端网关 / DNS | 指向旁路由 IP（单设备手改，或主路由 DHCP 下发） | 主路由 DHCP 选项 / 客户端 |

建议**先只改一台设备**测试：确认主路由管理页、旁路由 LuCI、内网 NAS/投屏都能打开，普通网页正常，再全网推广。

### 3.3 代理插件（Passwall）

- 网络拓扑：单臂旁路由，只接一根网线到主路由 LAN 口，**不接 WAN**。
- 开启 Passwall 前，先确认上面的基础网络已通；防火墙用默认的 firewall4（nftables），内核模块已随固件编译。
- 国内 DNS 填 `223.5.5.5` / `119.29.29.29` 等本地 DNS，**不要**把 `8.8.8.8` 填进国内直连区。
- 同一时间只开一个代理插件（Passwall / OpenClash / HomeProxy 等），不要叠加。
- 2026-06 起 Xray 弃用 `allowInsecure`，自签证书请改用 `pinnedPeerCertSha256`，或切 Sing-box 核心（已内置 geoview 分流）。

---

## 4. 内置软件说明

| 软件 | 版本/来源 | 说明 |
|---|---|---|
| Passwall | Openwrt-Passwall 官方源 | 需自己导入订阅/节点；Xray + Sing-box 双核心 |
| iStoreX | kenzok8 `luci-app-istorex` | 应用商店；**未装** iStore 本体，二者抢同一入口，不要同时装 |
| OpenList | OpenListTeam 源码 + Go 1.27 | AList 社区分支；首次进 LuCI 设置存储与密码 |
| frpc | 官方源 0.66 | 内网穿透客户端；配置在「服务 →-frp 内网穿透」 |
| Cloudflare Tunnel | 官方源 cloudflared | 免公网 IP 穿透；与 frpc **二选一启用**，别同时跑 |
| AdGuard Home | 官方源 | 全网去广告 DNS；安装后需进 `:3000` 向导初始化，上游 DNS 改成 `223.5.5.5` 等国内可达地址（默认 Cloudflare DoH 在国内连不上） |
| liquid 主题 | kenzok8 | 首次启动已设为默认 |
| 微信推送 | kenzok8 | 需自己在插件里填推送 key |

> frpc / cloudflared 是两条独立的穿透通道，固件都编进去了，按需启用其一即可，同时开只会浪费资源。

---

## 5. 在线更新

两种方式，**都会保留配置**（`sysupgrade -k`）：

- **网页**：LuCI → 系统 → 在线更新 → 「检查新版本」/「立即更新（保留配置）」。
- **SSH**：
  ```sh
  openwrt-update --check   # 只检查，不安装
  openwrt-update           # 检查到新版则更新
  openwrt-update --force   # 强制重装当前最新版
  ```

流程：查本仓库最新 Release → 下载 `*-squashfs-combined*.img.gz` 和 `sha256sums` → **SHA256 强校验** → `sysupgrade -k` 保留配置升级。校验失败会中止，不会刷坏。

> Private 仓库注意：GitHub Releases API 对私有仓库需要 token，本脚本未内置 token。建议用 Public 仓库；若必须私有，自行在脚本的 `curl` 上加 `-H "Authorization: token XXX"`（token 不要写进公开文件）。

---

## 6. 内核版本说明

- 采用 OpenWrt **官方 25.12 stable**，内核为 **6.12 LTS**（25.12.0 实测为 6.12.71）。这是"最新稳定内核"的正确选择。
- 若追更新的内核（如 6.18）只能用 snapshot/滚动分支，稳定性与第三方源兼容性都没保障，**不建议**用于旁路由长期运行。
- 24.10 已在 2026-09 停止安全更新，不再推荐。

---

## 7. 已知风险与排错

首次编译请重点看 workflow 日志里的 `==== 关键包确认 ====`，出现 `[缺失]` 就按下面处理：

1. **`[缺失] cloudflared` / `luci-app-cloudflared`**：说明官方源当前未收录。二选一：从 `.config` 删掉对应两行；或加第三方源（在 `diy-part1.sh` 追加 `src-git ...`）。frpc 不受影响。
2. **Passwall / iStoreX / liquid 主题编译报错**：kenzok8 与 passwall 是社区源，可能随官方 25.12 的 apk 化出现短暂不同步。现象多为 Makefile/luci.mk 兼容问题，等上游同步后重跑 workflow 通常自愈；急用可临时在 `.config` 注释掉对应包先编出基础固件。
3. **OpenList 编译报错**：硬性要求 Go 1.27.x（`diy-part2.sh` 已替换 golang feed）和宿主 `libfuse-dev`（已在 workflow 安装）。若 Go 版本升级导致 xray/sing-box 编译异常，把 `diy-part2.sh` 里的 golang 分支从 `27.x` 改为官方源默认版本，OpenList 用其 install.sh 在路由器上单独装。
4. **刷机后进不去 LuCI**：99% 是旁路由 IP 与主路由不同网段。用 ARP 扫或主路由已租约列表找它的实际 IP；或按住复位键恢复默认。
5. **开启 Passwall 后全网断网**：先关插件确认基础网络恢复，再逐项排查网关、DNS、分流规则，不要叠着改。
6. **在线更新校验失败**：脚本会中止且不刷机，重新跑一次即可（多为下载中断）。确认 `Release` 里的 `sha256sums` 与固件同名同批。

---

## 8. 回滚

在线更新保留了配置，但跨大版本升级仍建议先备份：LuCI → 系统 → 备份/升级 → 生成备份。需要回退时刷回上一版固件，再还原配置。
