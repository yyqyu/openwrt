# OpenWrt 25.12 x86_64 旁路由固件（GitHub Actions 云编译）

基于 OpenWrt **官方 25.12 stable 分支**（内核 6.12 LTS），精简为旁路由 + 基础网络工具，内置 Passwall、OpenList、frpc、Cloudflare Tunnel、AdGuard Home、liquid 主题、微信推送，并支持在 LuCI 里一键在线更新（从本仓库 Releases 拉固件）。（iStoreX 应用商店已于 2026-12-18 移除：25.12 上依赖不满足，旁路由也用不到。）

---

## 1. 目录结构

```
.
├── .config                         # 精简编译配置（seed，make defconfig 展开）
├── .github/workflows/build.yml     # 云编译 + 发布 Release
├── scripts/
│   ├── diy-part1.sh                # 注入第三方源（feeds update 之前）
│   └── diy-part2.sh                # 写入仓库地址与版本号到固件（feeds install 之后；不删任何源）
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
   - 可勾选 **force**：强制重新编译并发布，即使检测不到任何更新（改了配置想立刻出包时用）。
4. 首次编译约 40–90 分钟（取决于第三方源下载速度）。编译完成后，在仓库 **Releases** 里看到固件和 `sha256sums`。

### 触发方式与"有更新才编译"

| 方式 | 行为 |
|---|---|
| 每周一 11:00（北京时间）自动检查 | 比对上游是否有更新，**有更新才编译发布，无更新直接跳过**（不产生 Release） |
| 手动 Run workflow | 默认同样先检查；勾选 `force` 则无条件编译发布 |
| 推送 `v*` 开头的 tag | 无条件编译发布 |

检查逻辑：计算 5 个上游源（OpenWrt、Passwall 两个源、kenzok8、本仓库配置）的 HEAD commit + 配置文件指纹，与最近一次 Release 里记录的指纹比对。任一变化就判定为"有更新"。Actions 首页会显示 `check` 和 `build` 两个阶段，跳过时 `build` 显示灰色。

---

## 2.1 编译缓存与日志

- **ccache**：编译加速，缓存目录按滚动 key 保存，每次运行自动复用最近一次结果（只保留最近 3 份，避免占满 GitHub 10GB 配额）。改配置重编时只重编变化部分，明显更快。
- **工具链 / 下载包**：绑定 OpenWrt 源码 commit 缓存。源码版本不变就整包复用，源码升级才重编工具链。
- **日志策略**：平时安静编译（不带 `V=s`），日志清爽不截断；一旦失败，同一 job 会自动用 `V=s -j1` 单线程重跑，把真正的报错行暴露出来。完整日志同时作为 Artifact（`build-logs-<编号>`）上传，失败也能在 Actions 页面右上角下载。

> 注意：首次运行没有缓存，耗时最长；第二次起命中缓存后速度提升明显。`ccache -s` 命中统计在编译步骤的日志末尾。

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
| OpenList | 官方源 25.12 自带 | AList 社区分支；首次进 LuCI 设置存储与密码 |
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

编译失败的完整日志在 Actions 该次运行的 Artifact `build-logs-<编号>` 里（`build.log`）；"关键包确认"在编译步骤日志里。**现在有关键包缺失会直接让编译失败并中止发版**，不会再编出"空壳固件"（曾踩过：rootfs 只有 5.3MB 却成功发 Release）。出现 `[缺失]` 就按下面处理：

1. **大量包同时 `[缺失]`（含 luci，只有源码树内建包 uhttpd / uhttpd-mod-* / ccache 幸存）**：这是本次实锤的根因——**seed 被 `feeds update` 偷偷洗掉了**。
   - 原理：OpenWrt 的 `scripts/feeds update -a` 末尾无条件调用 `refresh_config()`，其内部执行 `make defconfig Config.in`；若此刻根目录已有 `.config`，而 `feeds install -a` 还没建立 `package/feeds/*` 符号链接，则所有 feeds 包在 Kconfig 里根本不存在 → 被写成 `is not set`。之后即便再 `feeds install` + `make defconfig`，seed 里的 `=y` 已被冲掉，无法恢复。
   - 判据：对比 workflow 的「诊断0」（seed.config，有 `CONFIG_PACKAGE_luci=y`）与「诊断0b」（进入最终 defconfig 步骤时的 `.config`，luci 已消失、target 从 `_Generic` 变成 `_DEVICE_generic`、凭空多出 `CONFIG_CCACHE_DIR=""`）——这三个变化是 `feeds update` 那次隐式 defconfig 的铁证。
   - 已修复：workflow「注入配置」步骤**只在 `openwrt/seed.config` 留种子，不再提前放 `.config`**（没有 `.config` 时 `refresh_config` 直接 return）；直到 `feeds update` + `feeds install` 全部完成后的「生成最终 .config」步骤，才 `cp seed.config .config` 再跑 defconfig。双保险：seed 顶部加了 `CONFIG_HAVE_DOT_CONFIG=y`。
   - 历史误判備忘：`recursive dependency detected`（dnsdist/snort3/knot-resolver 等自依赖环）曾一度被当成根因，但剔除环包后报错消失、缺包依旧，证明它**不是**本次原因；保留「剔除环包」步骤只为防御，环本身在原版 OpenWrt 也存在、通常不致命。
   - 已确认的历史坑（同样会造成缺包）：`diy-part2.sh` 曾删官方源换第三方源导致依赖链断裂（删 `lang/golang`→cloudflared 的 `golang1.27/host` 消失、删 `net/adguardhome`→luci-app-adguardhome 断裂、删 `luci-app-store`→istorex 断裂）。**现行 diy-part2.sh 已改成零删源，官方 25.12 自带 golang1.27 / openlist / adguardhome，不要删、不要换源。**
2. **个别包 `[缺失]`**：核对 `.config` 符号名是否与上游 Makefile 的 `PKG_NAME` 完全一致（区分大小写），写错会被 `make defconfig` 静默丢弃。已修正的两个：`luci-app-wechatpush` 目录的真实包名是 `luci-app-serverchan`；passwall 子选项是 `INCLUDE_Geoview`（大写 G）、`INCLUDE_Xray`、`INCLUDE_SingBox`、`INCLUDE_V2ray_Geodata`。另 `CONFIG_CCACHE=y` 必须配 `CONFIG_DEVEL=y` 才生效（25.12 里 ccache 是开发者选项）。
3. **`recursive dependency detected`**：25.12 官方 feed 固有现象，默认不致命。workflow 已在 defconfig 前剔除已知环包，并在仍有环时中止编译；若出现这个报错但关键包全 `[OK]`，可忽略。
4. **编译进行约 3 小时后 `xray-core failed to build` / `[Makefile:64: .../.built] Error 1`（耗时仅 0.38s）**：这是 Go 版本不匹配，不是网络也不是源码问题。25.12 默认 `golang/host` = **1.26.12**，OpenWrt 构建变量 `GOTOOLCHAIN=local` 禁止自动下载新工具链；凡源码 `go.mod` 要求高于 1.26.12 的包都会秒失败。已修复：workflow 新增「修正 Passwall Go 包工具链」步骤（`feeds install` 后、`defconfig` 前），把使用 `golang/host` 的 passwall 包统一改为 `golang1.27/host`（官方 feed 自带 `golang1.27` = 1.27.5，**不需要换源**），与官方 `cloudflared` 用法一致。

   **全部 Go 包版本核对表（2026-12-18 逐个查 GitHub 源码 go.mod + Makefile 确认）**：

   | 包 | 源码要求 | Makefile 依赖 | 结论 |
   |---|---|---|---|
   | xray-core 26.11.9 | go 1.27 | golang/host → 已改 1.27 | ❌ 必挂，已修 |
   | v2ray-plugin 5.57.0 | go 1.26.11 | golang/host → 已改 1.27 | ⚠️ 险过（1.26.12 仅高 1 补丁），已一并升 |
   | sing-box 1.14.9 | go 1.26.0 | golang/host → 已改 1.27 | 够用，一并升消除隐患 |
   | geoview 0.2.9 | go 1.25.0 | golang/host → 已改 1.27 | 够用，一并升消除隐患 |
   | frp 0.66.0 | go 1.24.0 | golang/host（官方包，未动） | ✅ 1.26.12 够 |
   | openlist 4.2.7 | go 1.26.0 | golang/host fuse（官方包，未动） | ✅ 1.26.12 够 |
   | cloudflared 2026.12.1 | go 1.27.4 | golang1.27/host（官方已用 1.27.5） | ✅ |
   | adguardhome 1.0.1 | go 1.27.4 | golang1.27/host（官方已用 1.27.5） | ✅ |

   以后上游升级导致类似报错：查报错包源码 `go.mod` 的首行 `go X.Y` 和新 Makefile 的 `PKG_BUILD_DEPENDS`，若要求 > 工具链版本就把它也加进 workflow 的修正列表（或改回官方包默认的 golang1.27）。
5. **Passwall / liquid 主题其它编译报错**：kenzok8 与 passwall 是社区源，可能随官方 25.12 短暂不同步，等上游同步后重跑通常自愈；急用可临时在 `.config` 注释掉对应包先编出基础固件。
   - 已移除 iStoreX：它依赖的 `luci-app-store` 在 25.12 上不可用，`defconfig` 一直把它写成 `not set`，旁路由也用不到应用商店，故从 `.config` 和关键包检查中剔除。
6. **刷机后进不去 LuCI**：99% 是旁路由 IP 与主路由不同网段。用 ARP 扫或主路由已租约列表找它的实际 IP；或按住复位键恢复默认。
7. **开启 Passwall 后全网断网**：先关插件确认基础网络恢复，再逐项排查网关、DNS、分流规则，不要叠着改。
8. **在线更新校验失败**：脚本会中止且不刷机，重新跑一次即可（多为下载中断）。确认 `Release` 里的 `sha256sums` 与固件同名同批。

---

## 8. PVE（Proxmox VE）安装

Release 里有两个镜像，**都能用**，只要引导模式配对：

| 镜像 | 引导 | PVE 配置 |
|---|---|---|
| `...squashfs-combined.img.gz` | MBR / 传统 BIOS | SeaBIOS（PVE 默认，推荐，最省事） |
| `...squashfs-combined-efi.img.gz` | GPT / UEFI | OVMF + EFI 磁盘 |

功能完全相同，旁路由用途无任何区别。用一键脚本：

```sh
# 传到 PVE 的 /root，root 下执行
bash install-openwrt-pve.sh        # 脚本在 pve/ 目录，默认 legacy(SeaBIOS)
```

脚本做的事：改顶部变量（`BOOT_MODE`、`VMID`、`STORAGE`、`BRIDGE`、`TAG`）→ 下载固件并核对 SHA256 → 解压 → 创建 VM（自动配 SeaBIOS 或 OVMF）→ `qm importdisk` 导入并转 qcow2 → 挂为启动盘 → 扩容到 2G → 打印后续步骤。

关键变量：`STORAGE` 用 `pvesm status` 查（**已按你的环境设为 `local`**）；`BRIDGE` 是接主路由 LAN 的网桥（常见 `vmbr0`）。网卡用 virtio，启动后对应 `eth0`。

> ⚠️ PVE 的 `local` 是 dir 存储，默认内容类型只有 `backup,iso,vztmpl,snippets`，**不含磁盘映像**。脚本已内置预检，若未开启会打印提示并退出：到「数据中心 → 存储 → local → 编辑 → 内容」勾选「Disk image」（VM）或「Container root directory」（LXC），保存后重跑即可。

启动确认：`qm start <VMID>` 后 `qm terminal <VMID>` 看串口，出现 openwrt 登录提示即成功（Ctrl+O 退出）。重编后的固件默认 LAN IP 是 `192.168.5.<VMID>`（VMID=201 即 `192.168.5.201`）、网关 `192.168.5.1`；与你的主路由网段不同就按第 3 节改。⚠️ 当前已编译的旧固件仍是 `192.168.2.2`，新 IP 要重编后才生效。

> 换引导模式重来：`qm destroy <VMID> --purge`，把 `BOOT_MODE` 改成 `efi` 或 `legacy` 再跑一次。启动失败先查 `qm config <VMID> | grep bios` 是否与镜像匹配。

### LXC 容器（可选轻量方案）

`pve/install-openwrt-lxc.sh` 不需要重新编译：从 `combined.img` 里提取 squashfs rootfs 做成容器模板。先在 PVE 装 `apt install -y squashfs-tools`，确认 `local` 已勾选「Container root directory」，传脚本到 `/root` 后执行 `bash install-openwrt-lxc.sh`（默认 `CTID=210`）。

**固件获取是自动的，不用预先手动下载解压**：本地有 `openwrt-fw.img` / `combined.img` 就直接复用；只有 `.gz` 就解压；什么都没有则从 Release 下载 `.img.gz` → 核对 SHA256 → 解压。要强制用新版，删掉本地 img/gz 再跑，或改脚本顶部的 `TAG`。脚本会映射 `/dev/net/tun` 供 Passwall TUN 模式使用。

注意：LXC 共享宿主内核，**不能 sysupgrade**，容器内软件更新用 `apk update && apk upgrade`（25.12 已用 apk 取代 opkg）；VM 保留原来的在线更新能力。containers 的 `network` 配置在首次启动才生成，脚本已注入 `99-lxc-eth0` 把 LAN 自动挂到 eth0。

---

## 9. 回滚

在线更新保留了配置，但跨大版本升级仍建议先备份：LuCI → 系统 → 备份/升级 → 生成备份。需要回退时刷回上一版固件，再还原配置。
