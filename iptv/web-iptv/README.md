# 旁路由 IPTV 工具（基于 yyqyu/web，改造版）

直接复用你线上在用的 `yyqyu/web` 仓库里的 `htpc/iptv/live/main.py`（1008 行自研 Python），
配置和格式全部以你的仓库为准。**不是**另写一套 shell 聚合器，也**不是** Guovin/iptv-api 全家桶。

## 为什么换成这个

之前的 `iptv-aggregator.sh` 是低配重复版：去重只 `sort -u`、测速只探活不算速、EPG 无 tvg-id 映射、
黑名单无自动回写。你的 `main.py` 这些能力全都有，且依赖极轻（requests + urllib3 + ffmpeg），
OpenWrt 25.12 官方源带 Python 3.13，旁路由 LXC 直接跑得动。

## 本工程做了什么改动

只改 `live/main.py` 两处，其余逐字保留你的原版（原文件备份为 `main.py.orig`）：

### 改动 1：逐频道检测（替代"按域名每组测一个"）
- 原 `process_sources_optimized()`：按 `域名:端口` 分组，每组只挑一个 CCTV/卫视频道测速，
  同组其它频道**复用该结果**——个别坏地址会被同域好源掩盖，或反之连累。
- 改为：全局去重后，**每个频道地址单独测速**（缓存键从域名改为 URL），线程池并发（默认 10）。
- 返回结构 `(name, url, speed, ip_type)` 不变，`organize_channels()` 及输出完全兼容。
- 你原话："针对同一域名的还是只检测一次吗？最好做成每个频道检测一次"——就是这个。

### 改动 2：黑名单每次跑前逐条复检（替代"运行 10 次整体清空"）
- 原 `clear_blacklist_if_needed()`：运行计数满 10 次就 `os.remove(blacklist.txt)` 全删——
  已恢复的源要等 10 次才放回，仍坏的源也被一起放回来重新测。
- 改为：每次运行前对黑名单里的 `host:port` 逐条并发探活（http 优先、https 兜底），
  **恢复的移出、仍不通的保留**。运行计数保留仅作统计。
- 你原话："黑名单可在每次跑的时候先做一次检测是否可以"——就是这个。

## 目录结构

```
web-iptv/
├── live/
│   ├── main.py              # 改造版：逐频道检测 + 黑名单复检
│   ├── main.py.orig         # 你的原版备份（可对照 diff）
│   ├── config/              # 从 yyqyu/web 拉取的频道配置
│   │   ├── subscribe.txt    #   订阅源（主源）
│   │   ├── demo.txt         #   频道分类 + 别名（| 分隔）
│   │   ├── templates.txt    #   正则匹配模板
│   │   ├── blacklist.txt    #   域名黑名单（自动维护）
│   │   ├── resolution_blacklist.txt
│   │   ├── local.txt        #   本地源
│   │   └── run_counter.txt  #   运行计数
│   ├── ipv4/ ipv6/          # 输出目录（result.m3u / result.txt）
├── fofa.py                  # 组播 FOFA 抓取（原版）
├── tools/                   # m3u/txt 互转脚本（原版）
├── e.xml / iptv.m3u / all.m3u / tv_proxy.json  # 仓库现成输出（参考）
└── deploy/
    ├── install-iptv-openwrt.sh      # 旁路由一键部署
    └── firmware-config-snippet.txt  # 需要编进固件的 Python 依赖
```

## 部署到旁路由

### ★ 现用：IPTV 已直接编译进固件（2026-12-22 起）
本目录（`iptv/web-iptv/`）现在是**源码底稿**，内容已整体拷进工程根的 `files/opt/iptv/`，随固件一起产出。
上 GitHub 重编译**只需推 `openwrt` 仓库的 `files/` 与 `.config`**，IPTV 代码不用单独上传、不用 scp、
也不用再跑任何部署脚本。开机后 `/opt/iptv/` 里就有程序和 7 个来自 `yyqyu/web` 的默认配置。

- 依赖已写进 `.config`：`python3` + `python3-requests` + `python3-urllib3` + `ffmpeg` + `iptables` + `iptables-mod-extra`。
- 开机：`97-iptv` 写 cron（每天 6/12/18 点）+ `iptv-update` 延迟 180s 首跑；手动 `/bin/sh /opt/iptv/run-iptv.sh`。
- 结果同步 `/www/iptv/`：`iptv.m3u`、`iptv.txt`、`iptv-ipv6.m3u`、`e.xml`、`stats.txt`。
- **无代理检测**：旁路由有 Passwall，检测必须直连。运行脚本清空 env 代理 + `NO_PROXY='*'`，
  检测进程用独立 UID `iptv`，`main.py` 检测 Session 设 `trust_env=False`，
  并在 iptables OUTPUT 链插 owner RETURN 绕过透明代理。GitHub URL 内嵌 gh-proxy 不受影响。

### 备用：临时部署（没有编译环境时）
若旁路由还没刷入内置 IPTV 的固件，可临时装：
- **B. 现装包**（LXC 能联网时）：`opkg update && opkg install python3 python3-requests python3-urllib3 ffmpeg iptables iptables-mod-extra`。
  OpenWrt 25.12 官方源 Python 是 3.13.18，`python-requests`/`python-urllib3`/`ffmpeg` 均已确认在 feed 中。
- 把 `web-iptv/` scp 到旁路由，`sh deploy/install-iptv-openwrt.sh` 拷程序/拉配置/写运行脚本/加定时/首跑。
  注意：备用脚本没有做无代理处理，若 Passwall 开着测速会走代理出口；临时用请自行先停 Passwall。

### 订阅
- 局域网：`http://<旁路由IP>/iptv/iptv.m3u`
- 外网：配合 `iptv/cloudflare-tunnel/` 用 Cloudflare Tunnel 反代，无需公网 IP。

## 验证过的行为

在本地用打桩 + 真实域名测试：
- 同一域名 3 个不同地址被**逐个测速**（原版只测 1 个），重复地址被去重（4→3）；
- 黑名单 3 条中，恢复的 1 条移出、仍不通的 2 条保留；
- 真实探活：`www.baidu.com:80` 判恢复、无效域名判不通；
- `python3 -m py_compile` 语法校验通过。

## 注意

- **测速耗时**：逐频道检测比原版慢（原版按域名只测一次）。地址数约 4000、并发 10、
  单地址超时 5s 时，最坏约 4000/10×5s ≈ 33 分钟，实际更快。定时任务间隔建议 ≥6 小时。
  嫌慢可调 `main.py` 顶部的 `MAX_WORKERS`（加大并发）或 `SPEED_TEST_DURATION`。
- **配置以你仓库为准**：`deploy` 脚本每次只拉代码不覆盖你对 `blacklist.txt` 的本地改动
  （黑名单是自动维护的，首次拉取后会本地累积）。
- 改的是源码：若已编进固件，改完 `main.py` 后需同步到 `files/opt/iptv/htpc/iptv/live/main.py` 再重编译；
  临时部署则 scp 到旁路由 `/opt/iptv/htpc/iptv/live/`。
