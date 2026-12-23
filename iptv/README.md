# OpenWrt 旁路由 IPTV 工程

> **⚠️ 2026-12-22 架构变更**：本目录的 shell 聚合器（`iptv-aggregator.sh` + `iptv.conf` + `config/`）已被 **新方案 `web-iptv/` 取代**，仅作备份保留。新方案直接复用你线上 `yyqyu/web` 的 `main.py`，只改两处检测逻辑（逐频道检测 + 黑名单复检），配置以你的仓库为准。**请看 [`web-iptv/README.md`](web-iptv/README.md)**。以下为旧 shell 版说明，仅供参考。

在 **OpenWrt 旁路由（LXC 容器，372MB 内存 / 2G 磁盘）** 上运行的**轻量** IPTV 源聚合器：订阅源探活 → 拉取聚合 → **全局去重 → 逐地址检测 → 黑名单复检** → 频道名归一化（alias）→ 按你仓库的 `demo.txt` 分类排序 → 输出 m3u/txt → EPG 采集 → 分发（本地 HTTP / Cloudflare Tunnel 反代）。

## 设计取舍（先看这个）

| 方案 | 是否采用 | 原因 |
|---|---|---|
| **本聚合器（纯 sh + curl + awk）** | ✅ 采用 | 固件已内置 curl/jq/awk，零额外依赖；372MB 旁路由轻松跑。检测逻辑借鉴 Guovin 思路，但用 shell 实现且只有可达性探活，不装 Python/FFmpeg |
| Guovin/iptv-api（Python 3.14 + Flask + gunicorn + nginx + FFmpeg） | ❌ 不全盘搬 | 3.1.0 是全套栈，OpenWrt/372MB 装不动；**只借鉴它的检测方式**（见下），配置文件从你的 `yyqyu/iptv` 仓库调用 |
| akiralereal/iptv（Node + Chromium + FFmpeg） | ❌ | 完整管理系统，面向 NAS，路由器跑不动 |
| wz1st/go-iptv（Go + SQLite + 前端） | ❌ | 带数据库/Web，太重；自建后可把 `/interface.m3u` 加进订阅清单 |

**全部在本地做，不用 GitHub Actions**：云端（境外）访问国内 IPTV 源会被忽略/失败，所以 `iptv/.github/workflows/iptv.yml` 已停用（仅存档）。聚合、检测、分发都在你的旁路由 LXC 里完成。

### 检测方式（借鉴 Guovin，逐频道、不按域名合并）

Guovin 3.1.0 的测速默认是 `speed_test_filter_host=False`（缓存键用完整 URL，每个地址单独测）；它还有个开关 `speed_test_filter_host=True` 会让同域名共享测速结果——**本聚合器刻意采用前者的思路**：

1. **先去重**：拉到的所有播放地址按 URL 全局去重，同一地址只测一次（实测 4690 → 4021 条）。
2. **再预过滤**：命中 `blacklist.txt` 关键字、或已在 `dead-urls.txt` 里的地址直接剔除，不浪费检测。
3. **逐地址检测**：每个地址单独发 Range 请求探活（`curl -r 0-1024`），**不按 host 合并**；rtp/rtsp 组播直接放行。
4. **不通的进黑名单**：检测失败的地址写入 `dead-urls.txt`（完整 URL，自动维护）。
5. **黑名单每次复检**：每次运行前先复检 `dead-urls.txt`，恢复可用的自动移出黑名单、重新纳入候选。

> 体积提示：只做"可达性探活"，**不做速率/分辨率测速**（那需要 FFmpeg）。全量 4000 条地址并发 6、超时 6s，实测约 20–40 分钟；每天跑两次可接受。可调 `DETECT_CONCURRENCY` / `CHANNEL_TIMEOUT`，或设 `ENABLE_DETECT=0` 跳过检测。

## 目录结构

```
iptv/
├── iptv-aggregator.sh          # 主脚本（纯 POSIX sh）
├── iptv.conf                   # 配置（主源/输出/开关/超时/GitHub token）
├── config/                     # 来自你 yyqyu/iptv 仓库的配置（频道分类/别名/源/EPG）
│   ├── demo.txt                # 频道分类模板（分类头 + 每行一个频道名）
│   ├── alias.txt               # 频道别名（主名,别名1,别名2,...；支持 re: 正则）
│   ├── subscribe.txt           # ⭐ 主源清单（你仓库的订阅源，每行一个 URL）
│   ├── extra-sources.list      # 补充源（Guovin/iptv-api、HerbertHe 等成品）
│   ├── epg.txt                 # EPG 订阅源
│   ├── local.txt               # 本地源（频道名,地址）
│   ├── hubei-mobile.txt        # 湖北移动组播（可选，117 条，需湖北移动内网+udpxy）
│   ├── config.ini              # 你仓库原版配置（备查，本脚本不读；Guovin 3.1.0 已重构格式）
│   ├── blacklist.txt           # 关键字黑名单（Guovin 格式，URL 含关键字即拦截）
│   ├── whitelist.txt           # 白名单（直接放行，不检测）
│   └── dead-urls.txt           # ⭐ 检测不通的完整 URL（本脚本自动维护，每次复检）
├── cloudflare-tunnel/          # 用 Cloudflare Tunnel 反代分发（替代上传 GitHub）
│   ├── README.md               # 完整配置步骤
│   └── iptv-httpd              # 独立静态服务器 init 脚本（127.0.0.1:8080，只服务 iptv 目录）
└── .github/workflows/iptv.yml  # 已停用（仅存档，云端不再跑）
```

## 部署到 OpenWrt

1. 把整个 `iptv/` 目录传到旁路由，例如 `/opt/iptv`：

```sh
scp -r iptv root@<旁路由IP>:/opt/iptv
```

2. 本地先跑一次验证：

```sh
ssh root@<旁路由IP>
cd /opt/iptv
sh iptv-aggregator.sh check     # 只探活订阅源
sh iptv-aggregator.sh run       # 完整聚合一次
ls -lh /www/iptv/               # 看 result.m3u / result.txt / epg.xml
```

3. 装定时任务（每天 6:00 / 18:00 自动跑）：

```sh
sh /opt/iptv/iptv-aggregator.sh install-cron
```

4. 播放器订阅（LAN 内）：

```
http://<旁路由IP>/iptv/result.m3u
http://<旁路由IP>/iptv/result.txt
http://<旁路由IP>/iptv/epg.xml
```

> 输出目录默认 `/www/iptv`，正好是 uhttpd 站点根 `/www` 的子目录，浏览器直接能访问。改 `iptv.conf` 的 `OUT_DIR` 可换位置。

## 命令

| 命令 | 作用 |
|---|---|
| `sh iptv-aggregator.sh check` | 只探活订阅源，打印每个源 OK/FAIL |
| `sh iptv-aggregator.sh run` | 完整流程：探活→拉取→归一化→排序→输出→EPG→（可选）上传 |
| `sh iptv-aggregator.sh upload` | 只把已有结果上传 GitHub |
| `sh iptv-aggregator.sh install-cron` | 安装每天 6:00/18:00 的定时任务 |

## 分发方式（三选一，可叠加）

| 方式 | 开关 | 适用场景 |
|---|---|---|
| **本地 HTTP** | 默认开 | 只在家里 LAN 看，最简单 |
| **Cloudflare Tunnel 反代** | 部署 `cloudflare-tunnel/` | ⭐ 没有公网 IP、不想上传 GitHub、又想在外面看；详见 `cloudflare-tunnel/README.md` |
| **上传 GitHub** | `ENABLE_GITHUB_UPLOAD=1` | 结果发到仓库，用 raw 地址订阅 |

### GitHub 上传（可选）

```sh
export GITHUB_TOKEN=xxxx        # 需要 contents:write 权限；不要写进 iptv.conf！
export ENABLE_GITHUB_UPLOAD=1
export UPLOAD_REPO=yyqyu/iptv
export UPLOAD_BRANCH=output     # 建议单独建一个 output 分支存结果
sh iptv-aggregator.sh run
```

订阅地址：`https://raw.githubusercontent.com/yyqyu/iptv/output/result.m3u`

> ⚠️ token 只通过环境变量注入，绝不写进提交到公开仓库的文件。

## 湖北移动组播（可选）

`config/hubei-mobile.txt` 是从公开仓库整理的 117 条湖北移动组播地址（`http://192.168.2.1:9999/rtp/228.x.x.x:端口` 格式）。启用：

```sh
export ENABLE_HUBEI_MOBILE=1
sh iptv-aggregator.sh run
```

**限制**：这类地址是运营商内网组播，只有"湖北移动宽带 + 光猫/路由器配好 udpxy 转发"才能播，`192.168.2.1:9999` 需按你的实际 udpxy 地址改。公网/异地基本不可用，**不建议放进公网订阅**。同样地，yyqyu 仓库 `config/rtp/` 里的湖北电信/联通组播（`rtp://239.x.x.x`）也是内网专用的。

## 配置说明（iptv.conf）

| 变量 | 默认 | 说明 |
|---|---|---|
| `SOURCES_LIST` | subscribe.txt + extra-sources.list | 主源 + 补充源，空格分隔多个文件 |
| `DEMO_FILE` / `ALIAS_FILE` | config/demo.txt / alias.txt | 频道分类与别名（来自你的仓库） |
| `OUT_DIR` | /www/iptv | 结果输出目录 |
| `ENABLE_EPG` | 1 | 是否采集 EPG |
| `ENABLE_HUBEI_MOBILE` | 0 | 是否并入湖北移动组播 |
| `ENABLE_GITHUB_UPLOAD` | 0 | 是否上传 GitHub（默认关，改用 Cloudflare Tunnel 反代） |
| `PROBE_TIMEOUT` / `FETCH_TIMEOUT` | 8 / 25 | 探活 / 拉取订阅源超时（秒） |
| `MAX_PER_CHANNEL` | 5 | 每个频道保留几个接口 |
| **`ENABLE_DETECT`** | 1 | 是否逐地址检测（每个地址单独测，不按域名合并） |
| **`DETECT_CONCURRENCY`** | 6 | 检测并发数（旁路由内存小，别调太高） |
| **`CHANNEL_TIMEOUT` / `CHANNEL_CONNECT_TIMEOUT`** | 6 / 3 | 单地址检测总超时 / 连接超时（秒） |
| **`RECHECK_DEAD`** | 1 | 每次跑前复检黑名单，恢复的自动移出 |
| `BLACKLIST_FILE` | config/blacklist.txt | 关键字黑名单（Guovin 格式） |
| `DEAD_URLS_FILE` | config/dead-urls.txt | 检测不通的完整 URL（自动维护 + 复检） |
| `WHITELIST_FILE` | config/whitelist.txt | 白名单（直接放行，不检测） |

## 与固件主工程的集成

本目录是**独立工程**，不参与 OpenWrt 固件编译。用法二选一：

1. **单独部署**（推荐）：按上面步骤把 `iptv/` 传到旁路由即可，和固件版本解耦。
2. **固化为固件组件**：把 `iptv/` 整个放进主工程的 `files/opt/iptv/`，`cloudflare-tunnel/iptv-httpd` 放进 `files/etc/init.d/`，重新编译即可随固件分发（注意含 GITHUB_TOKEN 的配置不要固化）。

## 已知限制

- 别名匹配只做**精确匹配**（`re:` 正则别名跳过）——正则别名需 Python 引擎。
- 检测只做"HTTP 可达性探活"（Range 取前 1KB），**不测速率/分辨率**（那需要 FFmpeg，372MB 旁路由跑不动）。302 跳转视为可用，403/503 等视为不通。
- 全量检测较慢（4000 条约 20–40 分钟，视网络与超时而定）；嫌慢可调大 `DETECT_CONCURRENCY`、调小 `CHANNEL_TIMEOUT`，或设 `ENABLE_DETECT=0`。
- rtp:// / rtsp:// 组播地址无法用 curl 探活，一律放行（由播放器自行判断）。
- EPG 直接拼接各源的 `<tv>` 内容，不做去重/频道 ID 映射，播放器按 tvg-name 自行匹配。EPG 全源拼接可能较大（实测一份 ~50MB），注意磁盘占用。
- 源清单里的失效源（如某些临时不可达的 m3u）会被自动跳过，不影响其它源。
