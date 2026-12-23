# OpenWrt 25.12 x86_64 旁路由固件（ImageBuilder 拼装 + 每日包仓库）

基于 OpenWrt **官方 25.12 stable 正式版**（内核 6.12 LTS），用**官方 ImageBuilder 拼装**（CI 零编译，每周约 10–20 分钟），内置 Passwall2、nikki(mihomo)、OpenList、frpc、Cloudflare Tunnel、AdGuard Home、liquid 主题、pushbot 消息推送（钉钉/企微/飞书/Bark 等多通道）、**中文语言包**、LuCI 软件包管理，并支持在 LuCI 里一键在线更新（从本仓库 Releases 拉固件）。

> **2026-12-23 架构重构 v2（全部改用上游预编译）**：两条流水线——
> ① **Packages**（每天 06:00）：**不再编译**。聚合 passwall2 官方 Release 完整 x86_64 预编译仓库（内核闭包 + UI）与 pushbot 官方 Release 预编译 apk，mkndx 建签名索引，发布到滚动 Release `packages`。全程 **3–5 分钟**；
> ② **Build**（每周一 10:00）：下载官方 **ImageBuilder**（37MB），第三方包来自 packages Release + **nikki 官方预编译 feed**（nikkinikki.pages.dev）+ 官方仓库（adguardhome/openlist/frpc/cloudflared），`make image` 拼出固件。
> liquid 主题以静态文件形式 vendor 进 `files/` 覆盖层（无包）。
> SDK 自编译路线已整体废弃（历史踩坑记录保留在第 7 节存档）。
> 同时：apk 仓库与在线更新的**镜像加速/代理均需在 LuCI 显式勾选**，默认全部直连。
> ⚠️ passwall2/pushbot 上游 apk 无包级签名：设备侧升级用固件内置的 `apk-thirdparty upgrade`。

> **2026-12-22 更新**：① 修复在线更新 `Permission denied` + 版本显示统一读 `/etc/firmware-version`；② Release 直接产出 **LXC rootfs 模板**；③ Cloudflare Tunnel 改 Token 模式；④ liquid 主题去掉 bootstrap 系列；⑤ IPTV **直接编译进固件**（`files/opt/iptv/`，来自你 `yyqyu/web`），逐频道检测 + 黑名单复检 + 无代理直连（绕过本机 Passwall）；⑥ IPTV 的 LuCI 管理界面（服务 → IPTV）。详见第 10–14 节。

---

## 1. 目录结构

```
.
├── .github/workflows/
│   ├── build.yml                   # ★ 每周一 10:00：ImageBuilder 拼装固件（零编译）
│   └── packages.yml                # ★ 每天 06:00：同步上游预编译 apk → 滚动 Release（不编译）
├── scripts/
│   ├── apk-keys/                   # apk 签名密钥（本仓库私钥+公钥、nikki 官方公钥）
│   └── lxc-network-config.py       # 把旁路由网络配置直写进 LXC 模板的 /etc/config/*
└── files/                          # 原样固化进固件的文件（make image FILES= 覆盖层）
    ├── etc/
    │   ├── config/openwrt-update   # 在线更新配置（use_mirror/proxy_url，均默认直连）
    │   ├── uci-defaults/
    │   │   ├── 95-apk-mirror       # 官方 apk 仓库加速（downloads.openwrt.org→TUNA）
    │   │   ├── 96-cloudflared      # Cloudflare Tunnel 初始化（Token 模式）
    │   │   ├── 97-iptv             # IPTV 目录 + 定时任务初始化
    │   │   ├── 98-default-theme    # 默认主题 liquid + 中文 + 时区
    │   │   └── 99-bypass-router    # 旁路由网络初始化（仅 VM 用；LXC 模板会移除它）
    │   ├── init.d/iptv-update      # IPTV 开机延迟首跑一次
    │   （firmware-version / openwrt-update.repo / apk 仓库文件由 build.yml 构建时生成）
    ├── opt/iptv/                   # ★ IPTV 程序 + 默认配置（全部来自 yyqyu/web）
    │   ├── htpc/iptv/live/main.py  #   检测主程序（逐频道测速 + 黑名单复检 + 无代理直连）
    │   ├── htpc/iptv/live/config/  #   7 个默认配置文件
    │   ├── noproxy.py              #   在 PassWall 代理链里放行检测 UID（绕过透明代理）
    │   ├── run-detect.py           #   以 UID 61000 降权启动检测
    │   └── run-iptv.sh             #   更新入口（cron / LuCI 都调它）
    └── usr/
        ├── bin/openwrt-update      # 在线更新脚本（代理/镜像 opt-in；构建时 chmod 755）
        └── lib/lua/luci/...        # LuCI 页面（系统→在线更新、服务→IPTV）
├── pve/
│   ├── install-openwrt-pve.sh      # VM 安装（local 存储）
│   └── install-openwrt-lxc.sh      # LXC 安装（优先用 Release 现成模板；镜像加速交互询问）
└── iptv/                           # 独立 IPTV 工程（详见 iptv/README.md）
    ├── web-iptv/                   # ★ 现用方案：基于你 yyqyu/web 的 main.py（改造版）
    ├── iptv-aggregator.sh          # （旧）shell 聚合器，已被 web-iptv 取代
    └── cloudflare-tunnel/          # 用 CF Tunnel 反代分发（仍复用）
```

---

## 2. 上传到 GitHub 并编译（双流水线）

1. 在 GitHub 新建空仓库（建议 Public），把本目录全部文件（含 `.github/`、`scripts/apk-keys/` 等隐藏目录）上传到仓库根目录。
2. **首次必须先跑包流水线**：Actions → 选 **Packages (third-party apk repo)** → Run workflow → 勾 **force** → 确认。
   全程约 **3–5 分钟**（只下载聚合 + mkndx 索引，不编译），完成后仓库出现滚动 Release **`packages`**（apk + `packages.adb` 索引 + 签名公钥 + 指纹）。此后每天 06:00 自动检查 passwall2/pushbot 官方 Release 是否更新，有更新才重新同步。
3. 再跑固件流水线：Actions → 选 **Build OpenWrt x86_64 旁路由 (ImageBuilder)** → Run workflow → 确认。
   约 10–20 分钟（IB 下载 + 拼装，零编译）。完成后 Releases 里看到固件 + LXC 模板 + `sha256sums`。
   此后每周一 10:00（北京时间）自动检查：官方版本 / 包仓库指纹 / 本仓库配置任一变化才重新拼装。

### 两条流水线的关系

```
Packages（每天 06:00，3–5 分钟）              Build（每周一 10:00，10–20 分钟）
──────────────────────────────                ────────────────────────
指纹检查 passwall2/pushbot Release            指纹检查：官方版本号
  无更新 → 跳过                                 + 包仓库指纹 + 本仓库 commit
  有更新 ↓                                       无更新 → 跳过；有更新 ↓
下载 passwall2 官方 Release zip               下载官方 IB（37MB）
  + pushbot 官方 Release apk                 从 packages Release 拉 apk + 公钥
apk mkndx 建签名索引（秒级）                  nikki 官方 feed 加进 IB repositories
发滚动 Release（tag=packages）                apk 塞进 IB packages/、公钥进 keys/
                                              cp files/ 覆盖层（含 vendor 的 liquid 主题）
                                              make image（ROOTFS_PARTSIZE=768）
                                            出 combined / combined-efi / LXC 模板 → Release
```

- kmod（tun/tproxy 等）**永远由 IB 从官方 kmods 仓库解析**，版本与内核严格一致。
- adguardhome / openlist / frpc / cloudflared 全家（含二进制本体）官方 25.12 仓库就有预编译 apk，直接由 IB 装，不占第三方仓库。
- 固件体积与旧全编译方案持平（IB 装好包再压 squashfs，不是"开机后安装"的双份膨胀）。
- 改了 PACKAGES 列表或 `files/` → 本仓库 commit 变化 → Build 指纹变化 → 自动重新拼装。

### 编译产物

| 文件 | 用途 |
|---|---|
| `openwrt-25.12-x86_64-generic-squashfs-combined.img.gz` | 传统 BIOS / Legacy 启动 |
| `openwrt-25.12-x86_64-generic-squashfs-combined-efi.img.gz` | UEFI 启动 |
| `openwrt-25.12-x86_64-lxc-*.tar.gz` | PVE LXC rootfs 模板 |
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
| Passwall2 | Openwrt-Passwall 官方 Release 预编译 | 需自己导入订阅/节点；Xray + Sing-box 内核；升级用 `apk-thirdparty upgrade` |
| nikki(mihomo) | nikki 官方预编译 feed | 与 Passwall2 二选一启用（同时开透明代理会断网）；面板 http://IP:9090/ui/ |
| pushbot | zzsj0928 官方 Release 预编译 | 多通道消息推送（钉钉/企微/飞书/Bark/ntfy/Gotify 等）；升级用 `apk-thirdparty upgrade` |
| OpenList | 官方源 25.12 自带 | AList 社区分支；首次进 LuCI 设置存储与密码 |
| frpc | 官方源 0.66 | 内网穿透客户端；配置在「服务 →-frp 内网穿透」 |
| Cloudflare Tunnel | 官方源 cloudflared | 免公网 IP 穿透；与 frpc **二选一启用**，别同时跑 |
| AdGuard Home | 官方源 | 全网去广告 DNS；安装后需进 `:3000` 向导初始化，上游 DNS 改成 `223.5.5.5` 等国内可达地址（默认 Cloudflare DoH 在国内连不上） |
| liquid 主题 | kenzok8 源码 vendor 进 files/ | 首次启动已设为默认 |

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

**下载方式（默认全部直连，需显式开启）**：页面下方「下载方式」区可配置两项，保存后对所有更新生效：

- ☑ **直连失败时自动尝试镜像加速**（gh-proxy.com → gh.llkk.cc → gh-proxy.net，2026-12-23 实测排序）
- **自定义代理地址**（`http://` 或 `socks5://`，如 Passwall 开个 http 入站填 `http://127.0.0.1:xxxx`）

两项都写进 `/etc/config/openwrt-update`（`use_mirror` / `proxy_url`），不勾选/留空 = 纯直连。防篡改靠 SHA256 校验，代理链路被劫持也过不了校验。

**固件更新会保留什么**：配置（`/etc/config/*`、Passwall/AdGuard/IPTV 设置）与运行数据（`/opt/iptv` 黑名单等 overlay 内容）都会保留——x86 的 `sysupgrade` 只重写 kernel+rootfs 分区，`rootfs_data`（overlay）物理存活；**前提是 `ROOTFS_PARTSIZE` 不变**（方案固定 768，不要改）。第三方包程序已内置在新固件 squashfs 里，刷完即用。

> Private 仓库注意：GitHub Releases API 对私有仓库需要 token，本脚本未内置 token。建议用 Public 仓库；若必须私有，自行在脚本的 `curl` 上加 `-H "Authorization: token XXX"`（token 不要写进公开文件）。

---

## 5.1 apk 包升级（不刷机升级 passwall 等）

固件出厂内置三套 apk 仓库：

| 仓库 | 指向 | 内容 |
|---|---|---|
| 官方 distro | downloads.openwrt.org（首启自动换 **清华 TUNA** 镜像） | 内核 kmod、luci、python3、ffmpeg、adguardhome/openlist/frpc/cloudflared 等全部官方包 |
| 第三方 `01-thirdparty.list` | `github.com/<repo>/releases/download/packages/packages.adb` | passwall2 全家 + pushbot（本仓库每日同步上游官方预编译、索引密钥签名） |
| nikki `02-nikki.list` | `nikkinikki.pages.dev/.../nikki/packages.adb` | nikki/mihomo 三件套（nikki 官方预编译源，官方签名公钥已内置） |

升级方式：

- **网页**：LuCI → 软件 → 刷新列表 → 升级（**只适用于官方源软件**）
- **SSH**：`apk-thirdparty update && apk-thirdparty upgrade`（升级 passwall2/pushbot 必须用这个——上游 apk 无包级签名，普通 apk 会报签名错误；升级后在对应插件页面重启服务）

完全离线安装单包：`scp xxx.apk root@旁路由:/tmp/ && apk add /tmp/xxx.apk`。签名公钥已内置 `/etc/apk/keys/`（`thirdparty-build.pem`），第三方包自动验签；kmod **只从官方仓库装**（第三方仓库发布时已过滤，版本绑死内核不能混用）。

注意：运行时 `apk upgrade` 装过的包会留在 overlay，之后**刷固件**时这些旧文件会遮住新固件同包（版本混用）——纯走「固件在线更新」没这个问题；混用后想清理，重刷一次并放弃保留配置即可。

---

## 6. 内核版本说明

- 采用 OpenWrt **官方 25.12 stable**，内核为 **6.12 LTS**（25.12.0 实测为 6.12.71）。这是"最新稳定内核"的正确选择。
- 若追更新的内核（如 6.18）只能用 snapshot/滚动分支，稳定性与第三方源兼容性都没保障，**不建议**用于旁路由长期运行。
- 24.10 已在 2026-09 停止安全更新，不再推荐。

---

## 7. 已知风险与排错

> **2026-12-23 起**：编译拆成 Packages（SDK 编包）+ Build（IB 拼装）两条流水线。下面 1–5 条是 Packages 流水线的历史坑与修复（seed 洗配置、依赖环、Go 工具链问题都已内置修复），Build 流水线本身零编译，失败点只可能出在 IB 下载 / 包下载 / `make image` 依赖解析 / LXC 模板解包四步。**首跑需实测确认的点**：① SDK 里编 passwall 的依赖解析是否与完整编译树一致；② GitHub Release 直链作为 apk 仓库 URL（302 跳转）apk 能否正常拉取——不通就给 `01-thirdparty.list` 换 gh-proxy 前缀 URL；③ 官方 distro 仓库文件被 TUNA sed 后 `apk update` 是否正常。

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
5. **Passwall / liquid 主题其它编译报错**：kenzok8 与 passwall 是社区源，可能随官方 25.12 短暂不同步，等上游同步后重跑通常自愈；急用可临时从 build.yml 的 PACKAGES 列表去掉对应包，先拼出基础固件。
   - 已移除 iStoreX：它依赖的 `luci-app-store` 在 25.12 上不可用，`defconfig` 一直把它写成 `not set`，旁路由也用不到应用商店，故已从 PACKAGES 列表中剔除（IB 方案下选包在 build.yml 的 PACKAGES 列表）。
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

`pve/install-openwrt-lxc.sh` 不需要重新编译。先在 PVE 确认 `local` 已勾选「Container root directory」，传脚本到 `/root` 后执行 `bash install-openwrt-lxc.sh`。**执行时会交互询问容器 ID**（回车用默认 210，VM 201 不冲突）；已占用的 ID 会提示重输，不会自动换号。非交互场景可用 `CTID=212 bash install-openwrt-lxc.sh` 指定。LAN IP 始终是 `192.168.5.<CTID>`。

**⭐ 2026-12-22 起，Release 直接产出 LXC rootfs 模板**（`*-lxc-*.tar.gz`，云端已解好 squashfs）。脚本自动从 Release 的 assets 里探测该模板 → 下载 → SHA256 校验 → 按 CTID 替换 IP/网关占位符 → `pct create`。**PVE 端不再需要装 `squashfs-tools`、不再下载大 img、不再本地 unsquashfs**（那是最易失败的环节）。只有 Release 里没有 LXC 模板时（如旧 tag）才回退到老路径：下载 `combined.img.gz` → 本地解 squashfs（此时需 `apt install -y squashfs-tools`）。脚本会映射 `/dev/net/tun` 供 Passwall TUN 模式使用。要强制用新版，用 `TAG=<新tag> bash install-openwrt-lxc.sh`；要指定模板名用 `LXC_TPL_NAME=openwrt-25.12-x86_64-lxc-xxx.tar.gz bash install-openwrt-lxc.sh`。

> 🌏 **国内 GitHub Release 下载失败**（`Read error (The TLS connection was non-properly terminated.)` / 解析到 `20.x.x.x` 等异常 IP）：这是链路阻断或 DNS 污染，不是固件问题。脚本已内置自动回退：直连 → `gh-proxy.com` → `ghproxy.net` → `ghfast.top`（单源 15s 超时）， bump 过的 `sha256sums` 也会走 `gh-proxy.com`。实测 `gh-proxy.com` 可用。若全部失败，最稳的办法是在本机浏览器下载好 `openwrt-x86-64-generic-squashfs-combined.img.gz` 传到 `/root`，脚本会自动复用；也可在 PVE 的 `/etc/hosts` 里把 `github.com` 指向近期可用 IP（如 `140.82.114.3`，IP 会变，参考 `maxiaof/github-hosts` 每日更新），但 hosts 方案对 TLS 阻断常常无效。下载后务必确认 `sha256sums` 校验通过。

注意：LXC 共享宿主内核，**不能 sysupgrade**，容器内软件更新用 `apk update && apk upgrade`（25.12 已用 apk 取代 opkg）；VM 保留原来的在线更新能力。

> **⭐ 2026-12-22 旁路由配置改为直接写进 LXC 模板**：原来靠 `/etc/uci-defaults/99-lxc-eth0` 在容器**首次启动**时改网络配置，有三个问题——首次启动才生效（IP 要等一轮 boot）、会和固件自带的 `99-bypass-router`（VM 用的 `192.168.5.201`）抢顺序、快照恢复后 uci-defaults 可能已被清掉导致改不动。现在改为在云端生成 LXC 模板时就用 `scripts/lxc-network-config.py` 把最终配置写进 `/etc/config/network`（LAN 静态 `192.168.5.__CTID__`、网关 `__GATEWAY__`、DNS 同网关、`device eth0`）和 `/etc/config/dhcp`（`option ignore '1'` 关 DHCP），并**移除** `99-bypass-router` / `99-lxc-eth0` 两个 uci-defaults。PVE 端脚本只需按实际 CTID 替换占位符。**容器一启动就是正确配置，不再依赖首次启动脚本。**
> 回退路径（Release 里没有 LXC 模板时下载 `combined.img.gz` 本地解包）同样直写配置，脚本自包含、不依赖外部 python 文件。

> **⚠️ 排错：`create_inode: could not create character device /tmp/lxc-root/dev/console, because you're not superuser!`**
> 这是 **GitHub Actions runner 权限问题，不是固件问题**：runner 是普通用户，`unsquashfs` 恢复 rootfs 里的 `/dev/console` 等设备节点需要 `mknod` 权限，建不出来就以 exit 2 结束，在 `set -euo pipefail` 下直接让"收集固件"步骤失败。已修复：workflow 改用 `sudo unsquashfs`（runner 自带免密 sudo）解包，解完 `chown` 回当前用户以便后续 python 改配置；并顺手剥掉模板里的设备节点（LXC 运行时挂 devtmpfs，这些节点无用），打包时用 `tar --owner=0 --group=0 --numeric-owner` 规范属主。PVE 端解包也加了兜底：解完删一次设备节点，旧模板也不会因 `mknod` 失败。
> VM 不受影响：`99-bypass-router` 仍然保留在固件里，VM 刷机后照旧拿到 `192.168.5.201`。

---

## 9. 回滚

在线更新保留了配置，但跨大版本升级仍建议先备份：LuCI → 系统 → 备份/升级 → 生成备份。需要回退时刷回上一版固件，再还原配置。

---

## 10. 在线更新 `Permission denied` 修复（2026-12-22）

**现象**：LuCI「系统 → 在线更新 → 检查新版本」提示 `sh: /usr/bin/openwrt-update: Permission denied`。

**根因**：网页上传到 GitHub 的文件不保留可执行位，`files/usr/bin/openwrt-update` 是 `644`，而 LuCI 控制器直接 `exec` 它。

**修复**（已落地）：
- 编译流程「注入配置、files、脚本」步骤对 `files/usr/bin/openwrt-update` 和两个 uci-defaults 显式 `chmod 755`。
- LuCI 控制器改为 `/bin/sh /usr/bin/openwrt-update ...` 调用，双保险（即使可执行位再次丢失也能跑）。
- 需**重新编译**才生效；旧固件可在 SSH 里临时 `chmod 755 /usr/bin/openwrt-update` 救急。

---

## 11. Cloudflare Tunnel 空配置报错修复（2026-12-22）

**现象**：启用 tunnel 后报 `Configuration file /etc/cloudflared/config.yml was empty` + `Cannot determine default origin certificate path ... cert.pem`。

**根因**：官方 init 脚本在 `token` 为空时走"本地管理隧道"分支，去找默认不存在的 `config.yml` / `cert.pem`。

**修复**（已落地）：
- 新增 `files/etc/uci-defaults/96-cloudflared`：预置 `enabled=0`、清空 config/origincert 字段，并写 `/etc/cloudflared/README.txt`。
- 正确用法：**只填 Token，Config file path / Certificate 留空** → init 走 `cloudflared tunnel run --token <TOKEN>`，完全不需要 config.yml/cert.pem。Token 在 <https://one.dash.cloudflare.com> 创建 tunnel 时获取。

---

## 12. 主题 / 中文包 / 推送替代 / 去广告

- **主题精简**：`98-default-theme` 删除 `luci.themes.Bootstrap` / `BootstrapDark` / `BootstrapLight`，「系统 → 主题」下拉只保留 liquid。
- **中文包**：build.yml 的 PACKAGES 列表含 `luci-i18n-base-zh-cn` 及各插件 zh-cn 包；`98-default-theme` 设 `luci.main.lang='zh_cn'`。
- **推送：pushbot 已内置**（zzsj0928 维护，serverchan 的重写分支，v6.x 纯 ucode），支持**钉钉/企业微信/飞书/Bark/PushPlus/PushDeer/ntfy/Gotify/WxPusher/邮件/Telegram**，官方 Release 预编译 apk 随固件内置。进插件填推送 key 即可。
  - 说明：Server酱免费版有消息条数/频率限制；自建 ntfy/Gotify 或企业微信机器人无此限制。
  - ⚠️ passwall2/pushbot 的 apk 无包级签名（上游 CI 不签）：设备侧升级请用 SSH 执行 `apk-thirdparty upgrade`；LuCI「软件包」页升级只适用于官方源软件。
- **去 YouTube 广告（重要事实）**：**AdGuard Home 是 DNS 层，挡不住 YouTube 的前贴片/中插广告**——广告和视频都从 `googlevideo.com` 下发，同源，DNS 无法区分，挡广告=挡视频。有效手段只有：
  1. 浏览器扩展 **uBlock Origin**（或 AdGuard 浏览器扩展）—— 唯一对桌面端真正有效的方案；
  2. 电视端用 **SmartTube**（你电视上已装）；
  3. YouTube Premium。
  - AdGuard Home 里加 `||youtube.com^$third-party` 之类规则**基本无效且可能误伤**，不建议。AGH 的正确价值是全网络挡独立广告/追踪域名（配合 anti-AD 等中文规则），与浏览器扩展互补。

---

## 13. IPTV 工具（`iptv/` 独立工程）

**现用方案：`iptv/web-iptv/`，直接复用你线上 `yyqyu/web` 的 `main.py`。** 详见 `iptv/web-iptv/README.md`。

- 之前误以 `yyqyu/iptv`（Guovin fork）为参照写了 shell 聚合器（`iptv-aggregator.sh`），功能低配重复，已保留但**不再推荐**。真正在用的是你 `yyqyu/web` 仓库 `htpc/iptv/live/main.py`（1008 行自研 Python），配置/格式全部以你的仓库为准。
- **只改 `main.py` 两处**（原版备份 `main.py.orig`）：① `process_sources_optimized()` 从"按域名分组每组只测一个频道"改为"全局去重后每个频道地址单独测速"（线程池并发，缓存键改 URL）；② `clear_blacklist_if_needed()` 从"运行满 10 次整体清空黑名单"改为"每次跑前逐条复检，恢复的移出、仍不通的保留"。返回结构不变，输出完全兼容。
- 你的 `main.py` 原生就有：URL 哈希去重、100KB 测速（阈值 50KB/s）、RTMP ffmpeg 检测、EPG tvg-id 映射注入、IPv4/IPv6 分离输出、fofa 组播抓取、GitHub 代理自动探测。
- **★ 现用：IPTV 已编译进固件（2026-12-22 起）**。程序与默认配置全部落在 `files/`，随固件一起产出，**上 GitHub 重编译只需推 `openwrt` 仓库，IPTV 不用单独上传、也不用再跑任何部署脚本**：
  - 程序：`files/opt/iptv/htpc/iptv/{live/main.py,tools/,fofa.py}` + `files/opt/iptv/e.xml`。
  - 默认配置：`files/opt/iptv/htpc/iptv/live/config/` 下 7 个文件（`subscribe.txt`/`demo.txt`/`templates.txt`/`blacklist.txt`/`resolution_blacklist.txt`/`local.txt`/`run_counter.txt`），**与 `yyqyu/web` 仓库 `htpc/iptv/live/config/` 逐文件比对一致**。注意：你的别名在 `demo.txt` 里用 `CCTV1|CCTV-1|CCTV综合|...` 竖线分隔表达；**没有** Guovin 那套独立的 `alias.txt`（那是旧 shell 方案的遗留，未混入）。
  - 编译依赖已在 build.yml 的 PACKAGES 列表：`python3` + `python3-requests` + `python3-urllib3` + `ffmpeg` + `iptables` + `iptables-mod-extra`。
  - 开机：`files/etc/uci-defaults/97-iptv` 建目录 + 写 cron（每天 6/12/18 点）；`files/etc/init.d/iptv-update` 延迟 180s 首跑一次（避免开机抢网络）。运行脚本 `/opt/iptv/run-iptv.sh`，日志 `/opt/iptv/iptv-run.log`，结果同步 `/www/iptv/`。
  - 手动更新：`/bin/sh /opt/iptv/run-iptv.sh`；改默认源直接编辑 `/opt/iptv/htpc/iptv/live/config/*.txt`（LXC 里是可写层）。
- **⚠️ 无代理检测（旁路由有 Passwall 必须处理）**：源测速/黑名单探活若走本机代理，拿到的是**代理出口**的测速和可用性，结果全错。已在三层同时拦截：① `run-iptv.sh` 清空 `http_proxy/https_proxy/all_proxy` 并设 `NO_PROXY='*'`；② 检测进程以独立 UID **61000** 运行（`run-detect.py` 用 Python 的 `os.setuid` 降权，**不用 su**——OpenWrt 的 BusyBox 默认不编译 su/adduser），`main.py` 两处检测 Session 设 `trust_env=False`；③ `noproxy.py` 在 PassWall 的**透明代理链顶部**插 `meta skuid 61000 accept`，绕过 TPROXY/REDIRECT（环境变量挡不住）。第 ③ 点细节：25.12 的 PassWall 走 **nftables**（`inet passwall` 表），所以 nft 是主路（脚本动态扫描出链内含 `redirect to`/`tproxy to`/`meta mark` 的链再插规则，不硬编码链名），老式 iptables 只作兜底。GitHub URL 里内嵌的 gh-proxy 是写死在 URL 上的，不受影响，仍可用。
- 分发：本地 HTTP（`http://<旁路由IP>/iptv/iptv.m3u`）或 **Cloudflare Tunnel 反代**（无公网 IP 也能外网看，见 `iptv/cloudflare-tunnel/`）。
- 已验证：同域名多地址逐个测速、去重、黑名单复检（恢复移出/坏地址保留）、真实域名探活、Python 语法全部通过。
- 旧部署脚本 `web-iptv/deploy/install-iptv-openwrt.sh` 保留作**手动/临时部署备用**（无编译环境时用）；固件已内置后无需再跑。

**旧 shell 版**（`iptv-aggregator.sh` + `iptv.conf` + `iptv/config/`）保留作备份，配置来自 `yyqyu/iptv`，不再维护。湖北移动组播 `config/hubei-mobile.txt`（117 条）也在旧目录，如需并入新方案可手动把地址加进 `web-iptv/live/config/local.txt`。

---

## 14. IPTV 的 LuCI 管理界面（2026-12-22）

固件内置的 IPTV 工具带一套 LuCI 页面，在 **服务 → IPTV** 下（与 PassWall、AdGuard Home、OpenList 等同级）：

| 页面 | 路径 | 能做什么 |
|---|---|---|
| 状态总览 | 服务 → IPTV | 运行状态、上次运行时间、定时任务是否启用、无代理直连是否生效、订阅地址、结果文件与频道数、**立即更新**按钮 |
| 配置编辑 | 服务 → IPTV → 配置编辑 | 在线编辑 6 个配置文件（`subscribe.txt` / `demo.txt` / `templates.txt` / `local.txt` / `blacklist.txt` / `resolution_blacklist.txt`），保存自动留 `.bak` |
| 运行日志 | 服务 → IPTV → 运行日志 | 看最近 200 行 `iptv-run.log` |

实现要点：

- **控制器**：`files/usr/lib/lua/luci/controller/admin/iptv.lua`；**视图**：`files/usr/lib/lua/luci/view/iptv/{status,config,log}.htm`。
- **保存接口做了白名单 + CSRF 双重校验**：`file` 参数只认白名单里的 6 个 key（防目录穿越），`token` 必须等于 `luci.dispatcher.context.authtoken`，内容长度上限 128KB（uhttpd 对 POST body 有限制）。保存后自动 `chown 61000:61000`，保证检测进程还能写 `blacklist.txt`。
- **`run_counter.txt` 不提供编辑**：那是程序自动维护的运行计数，手改没意义。
- 「立即更新」是**后台跑**的（`nohup`），因为逐频道测速可能几十分钟，不能阻塞 HTTP 请求；重复点击会被 `pgrep` 拦下并提示"已有更新任务在运行"。
- 菜单路径归属按 **OpenWrt 官方分类**：Cloudflare Tunnel 官方就注册在 `admin/vpn/cloudflared`（所以它出现在 LuCI 的「VPN」分类下），**保持原样不动**；本工程自带的 IPTV 页面挂在 `admin/services/iptv`。
