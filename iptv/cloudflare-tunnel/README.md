# 用 Cloudflare Tunnel 反代分发 IPTV 结果（替代上传 GitHub）

## 为什么可以

Cloudflare Tunnel 是**出站反向代理**：旁路由主动连到 Cloudflare 边缘，公网用户访问你配好的 HTTPS 域名时，流量经 Cloudflare 回传到旁路由本地的静态服务器。特点：

- **不需要公网 IP**，不开放任何入站端口（旁路由在 NAT 后也能用）
- **不用把结果上传 GitHub**，文件始终留在路由器本地，聚合脚本一跑完就是最新的（无 commit 延迟）
- **免费**（Cloudflare Zero Trust 免费额度足够家庭用）
- 你的固件已经内置 `cloudflared` + `luci-app-cloudflared`，无需额外安装

## 架构

```
播放器 ──HTTPS──> Cloudflare 边缘 ──隧道──> 旁路由 127.0.0.1:8080
                                              (busybox httpd 只服务 /www/iptv)
  https://iptv你的域名.example/result.m3u   →   /www/iptv/result.m3u
  https://iptv你的域名.example/epg.xml      →   /www/iptv/epg.xml
```

关键点：**用独立的 8080 端口 + busybox httpd 只服务 `/www/iptv` 目录**，而不是复用 80（LuCI）。这样即使配置失误，也不会把路由器管理界面暴露到公网。

## 部署步骤

### 1. 旁路由上启动独立静态服务器

把本目录的 `iptv-httpd` 脚本传到旁路由：

```sh
scp cloudflare-tunnel/iptv-httpd root@<旁路由IP>:/etc/init.d/iptv-httpd
ssh root@<旁路由IP>
chmod +x /etc/init.d/iptv-httpd
/etc/init.d/iptv-httpd enable
/etc/init.d/iptv-httpd start
# 验证：本地应能拉到
wget -qO- http://127.0.0.1:8080/result.m3u | head -3
```

### 2. Cloudflare 侧创建隧道（Token 模式）

1. 打开 <https://one.dash.cloudflare.com> → **Networks → Tunnels → Create a tunnel** → 选 **Cloudflared** → 命名（如 `home-iptv`）
2. 复制页面给出的 **Token**（一长串字符串）
3. 配 **Public Hostname**：
   - Subdomain：`iptv`（或你喜欢的）
   - Domain：选你托管在 Cloudflare 的域名
   - **Service**：`HTTP` + `127.0.0.1:8080`
   - Path 留空（因为 8080 只服务 iptv 目录）
4. 保存

### 3. 旁路由上填 Token（复用固件的 cloudflared）

LuCI → **VPN → Cloudflare Zero Trust Tunnel**：
- **Enable**：勾选
- **Token**：粘贴第 2 步的 Token
- **Config file path / Certificate of Origin**：**留空**（Token 模式不需要这俩；填了反而会触发 `config.yml was empty` 报错）

保存应用。验证隧道起来：

```sh
logread -f | grep cloudflared
# 看到 "Connection ... registered" 即成功
```

### 4. 播放器订阅

```
https://iptv<你的域名>/result.m3u
https://iptv<你的域名>/result.txt
https://iptv<你的域名>/epg.xml
```

把这三个地址填进 TVBox / PotPlayer / TiviMate 即可。聚合脚本每次跑完，结果立即更新（无需上传/发布）。

## 安全建议

- 8080 只绑 `127.0.0.1`（脚本已用 `-l 127.0.0.1`），LAN 内其它设备也访问不到，只有隧道能回连
- Cloudflare 侧可加 **Access 策略**（Zero Trust → Access → Applications）给这个域名加邮箱/ PIN 验证，避免被人扫到白嫖
- 不要在 config.yml 里用 `puts` 之类的路径乱指，Token 模式下完全不用 config.yml

## 与 GitHub 上传的对比

| 维度 | Cloudflare Tunnel 反代 | 上传 GitHub |
|---|---|---|
| 公网 IP | 不需要 | 不需要 |
| 入站端口 | 不开放 | 不开放 |
| 更新即时性 | 立即（本地文件） | 需 commit + CDN 刷新 |
| 凭据 | tunnel token（不进仓库） | GitHub token（不进仓库） |
| 固定地址 | 自己域名，稳定 | raw/Pages 地址，稳定 |
| 前置条件 | 需一个托管在 CF 的域名 | 需 GitHub 仓库 |
| 访问量 | 家庭免费额度够 | 注意 GitHub 流量限制 |

两者不冲突：可以 Tunnel 为主、GitHub 为辅（脚本里两个开关都打开即可）。

## 排错

- **`config.yml was empty` / `cert.pem` 报错**：Token 没填或填空了 Enable。见本目录上面第 3 步，清空 Config/Certificate 字段。
- **隧道起来但订阅 404**：确认 `iptv-httpd` 在跑、`/www/iptv/result.m3u` 存在；`wget -qO- http://127.0.0.1:8080/result.m3u` 本地先验证。
- **播放器能拉 m3u 但频道放不了**：m3u 里的播放地址是公网 m3u8 才能远程播；湖北移动组播那种 `192.168.x.x` 内网地址只能在同一内网播，别放进公网订阅。
