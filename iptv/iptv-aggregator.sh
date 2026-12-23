#!/bin/sh
# ============================================================================
# iptv-aggregator.sh —— 部署在 OpenWrt 上的轻量 IPTV 源聚合器
#
# 能力：多仓库源检测 → 拉取聚合 → 全局去重 → 逐地址可达性检测（每个地址单独测，
#       不按域名合并）→ 黑名单复检 → 不通地址进 dead-urls → 频道名归一化（alias）
#       → 按 demo.txt 分类排序 → 输出 result.m3u / result.txt → EPG → 可选上传
#
# 设计取舍（借鉴 Guovin/iptv-api 的检测思路，但不搬它的 Python 全家桶）：
#   - 纯 POSIX sh + curl + jq + awk（25.12 固件已内置 curl/jq），不装 Python/FFmpeg，
#     372MB 内存的旁路由（OpenWrt LXC）跑得动。
#   - 检测粒度：先对拉到的所有播放地址做全局去重（同一地址只测一次），然后每个地址
#     单独探活，不按 host 合并结果（Guovin 的 speed_test_filter_host=True 会按域名合并，
#     这里刻意关闭该行为，保证每个频道/地址都真实检测）。
#   - 黑名单：blacklist.txt 沿用 Guovin 的关键字格式（URL 含关键字即拦截）；
#     dead-urls.txt 记录本脚本检测不通的完整 URL，每次运行前先复检，恢复则自动移出。
#   - 只做"HTTP 可达性探活"（HEAD/Range），不做速率/分辨率测速（那是重型 IPTV-API 的活）。
#   - 频道分类/别名/主源都来自 yyqyu/iptv 仓库（config/ 目录），与本工程一并打包。
#   - 所有配置集中在 iptv.conf，改完不用改脚本。
#
# 用法：
#   iptv-aggregator.sh run          完整跑一次（检测→组合→输出→可选上传）
#   iptv-aggregator.sh check        只探活各订阅源，输出状态
#   iptv-aggregator.sh upload       只把已有结果上传到 GitHub
#   iptv-aggregator.sh install-cron 装一个每天 6:00/18:00 的 crontab
# ============================================================================

set -u
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CONF="${IPTV_CONF:-$SCRIPT_DIR/iptv.conf}"
[ -f "$CONF" ] || { echo "缺少配置文件 $CONF"; exit 1; }
# shellcheck disable=SC1090
. "$CONF"

WORK_DIR="${WORK_DIR:-/tmp/iptv-aggregator}"
OUT_DIR="${OUT_DIR:-/www/iptv}"          # 默认放 uhttpd 根目录，浏览器可直接访问
LOG="/tmp/iptv-aggregator.log"
UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"

log() { echo "[$(date '+%m-%d %H:%M:%S')] $*" | tee -a "$LOG" 2>/dev/null; }
die() { log "错误：$*"; exit 1; }
mkdir -p "$WORK_DIR" "$OUT_DIR"

# ---- 依赖检查 ----
for c in curl awk sed grep; do command -v "$c" >/dev/null 2>&1 || die "缺少命令 $c"; done

# ============================================================================
# 工具函数
# ============================================================================

# 从 m3u/txt 里抽出所有 http/https/rtp 播放地址
extract_urls() {
    grep -aoE '(http|https|rtp|rtmp)://[^[:space:]$]+' "$1" 2>/dev/null | sed 's/[[:space:]]*$//' || true
}

# 探活单个订阅源 URL：能下到内容且含播放地址即算有效
probe_source() {
    url="$1"
    tmp="$WORK_DIR/probe.$$"
    if curl -fsSL --max-time "$PROBE_TIMEOUT" -A "$UA" "$url" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        n=$(grep -aoE '(http|https|rtp|rtmp)://' "$tmp" | wc -l)
        rm -f "$tmp"
        [ "$n" -gt 0 ] && return 0
    fi
    rm -f "$tmp"
    return 1
}

# 归一化频道名：去空格/全角/常见后缀，用于 alias 匹配
normalize_name() {
    echo "$1" | sed -e 's/[[:space:]]//g' -e 's/（.*）//g' -e 's/(.*)//g' \
        -e 's/高清//g' -e 's/标清//g' -e 's/超清//g' -e 's/4K//g' -e 's/HD//g' \
        -e 's/﹝.*﹞//g' -e 's/【.*】//g' | tr 'A-Z' 'a-z'
}

# ---- 单个播放地址可达性探活 ----
# 用 Range 请求只取前 1KB，避免拉整个流；$?=0 可用，1 不可用。
# rtp:// 组播地址 curl 无法探活，直接放行（由播放器自己判断）。
probe_channel_url() {
    url="$1"
    case "$url" in
        rtp://*|rtsp://*) return 0;;   # 组播/RTSP 不在 HTTP 探活范围，放行
    esac
    code=$(curl -sS -o /dev/null --max-time "$CHANNEL_TIMEOUT" --connect-timeout "$CHANNEL_CONNECT_TIMEOUT" \
           -r 0-1024 -w '%{http_code}' -A "$UA" "$url" 2>/dev/null) || return 1
    case "$code" in
        200|206|301|302|303|307|308) return 0;;
        *) return 1;;
    esac
}

# ============================================================================
# 步骤 1：探活订阅源，生成有效源清单
# ============================================================================
probe_all_sources() {
    log "=== 探活订阅源（超时 ${PROBE_TIMEOUT}s）==="
    : > "$WORK_DIR/sources.ok"
    total=0; ok=0
    # SOURCES_LIST 支持多个文件（空格分隔）：主清单 + 补充清单
    : > "$WORK_DIR/all-sources.list"
    for sf in $SOURCES_LIST; do
        [ -f "$sf" ] || { log "  [跳过] 清单文件不存在：$sf"; continue; }
        grep -vE '^\s*(#|$)' "$sf" | sed 's/[[:space:]]*$//' >> "$WORK_DIR/all-sources.list"
    done
    while IFS= read -r src || [ -n "$src" ]; do
        case "$src" in ''|\#*) continue;; esac
        total=$((total+1))
        if probe_source "$src"; then
            echo "$src" >> "$WORK_DIR/sources.ok"
            ok=$((ok+1)); log "  [OK]   $src"
        else
            log "  [FAIL] $src"
        fi
    done < "$WORK_DIR/all-sources.list"
    log "探活完成：$ok/$total 个源有效"
    [ "$ok" -gt 0 ] || die "没有任何有效订阅源，终止"
}

# ============================================================================
# 步骤 2：拉取有效源并合并原始播放地址
# ============================================================================
fetch_all() {
    log "=== 拉取有效源内容 ==="
    : > "$WORK_DIR/raw_channels.txt"
    while IFS= read -r src; do
        [ -z "$src" ] && continue
        tmp="$WORK_DIR/fetch.$$"
        if curl -fsSL --max-time "$FETCH_TIMEOUT" -A "$UA" "$src" -o "$tmp" 2>/dev/null; then
            # m3u：#EXTINF 行取名称，下一行取地址；txt：名称,地址
            awk -v out="$WORK_DIR/raw_channels.txt" '
                function flush(){ if(name!="" && url!=""){ print name "," url >> out } name=""; url="" }
                /^#EXTINF/ {
                    flush()
                    line=$0
                    sub(/^#EXTINF:[^,]*,/, "", line)
                    name=line
                    next
                }
                /^#/ { next }
                /(http|https|rtp|rtmp):\/\// {
                    u=$0; sub(/[[:space:]].*$/, "", u)
                    if(name==""){ split(u,a,","); if(length(a)>1){ name=a[1]; u=a[2] } }
                    url=u; flush(); next
                }
                END{ flush() }
            ' "$tmp"
            rm -f "$tmp"
        else
            rm -f "$tmp"; log "  拉取失败：$src"
        fi
    done < "$WORK_DIR/sources.ok"

    # 追加本地源（local.txt：频道名,地址）
    if [ -f "$LOCAL_FILE" ]; then
        grep -vE '^\s*(#|$)' "$LOCAL_FILE" >> "$WORK_DIR/raw_channels.txt" 2>/dev/null || true
    fi
    # 追加湖北移动组播（可选）
    if [ "${ENABLE_HUBEI_MOBILE:-0}" = "1" ] && [ -f "$HUBEI_MOBILE_FILE" ]; then
        grep -vE '^\s*(#|$)' "$HUBEI_MOBILE_FILE" >> "$WORK_DIR/raw_channels.txt" 2>/dev/null || true
        log "  已并入湖北移动组播（需湖北移动内网 + udpxy）"
    fi
    total=$(wc -l < "$WORK_DIR/raw_channels.txt")
    log "拉取完成：$total 条原始频道行"
    [ "$total" -gt 0 ] || die "没有拉到任何频道"
}

# ============================================================================
# 步骤 2.5：去重 + 检测（借鉴 Guovin 检测思路，逐地址、不按域名合并）
# ============================================================================

# 每次运行前复检 dead-urls.txt：恢复可用的地址自动移出黑名单
recheck_dead_urls() {
    [ "${RECHECK_DEAD:-1}" = "1" ] || { log "黑名单复检已关闭（RECHECK_DEAD=0）"; return 0; }
    [ -f "$DEAD_URLS_FILE" ] || return 0
    grep -vE '^\s*(#|$)' "$DEAD_URLS_FILE" > "$WORK_DIR/dead.list" 2>/dev/null || true
    dead_n=$(wc -l < "$WORK_DIR/dead.list")
    [ "$dead_n" -gt 0 ] || { log "黑名单为空，无需复检"; return 0; }
    log "=== 复检黑名单（$dead_n 条，超时 ${CHANNEL_TIMEOUT}s）==="
    : > "$WORK_DIR/dead.recheck"
    # 黑名单条目通常不多，串行复检即可（恢复的移出，仍不通的保留）
    while IFS= read -r url; do
        [ -z "$url" ] && continue
        if probe_channel_url "$url"; then
            printf 'OK\t%s\n' "$url" >> "$WORK_DIR/dead.recheck"
        else
            printf 'DEAD\t%s\n' "$url" >> "$WORK_DIR/dead.recheck"
        fi
    done < "$WORK_DIR/dead.list"
    # 重建 dead-urls.txt：保留注释头 + 仍不通的（DEAD），移除已恢复的（OK）
    grep -E '^\s*#' "$DEAD_URLS_FILE" > "$WORK_DIR/dead.new" 2>/dev/null || true
    awk -F'\t' '$1=="DEAD"{print $2}' "$WORK_DIR/dead.recheck" >> "$WORK_DIR/dead.new"
    cp "$WORK_DIR/dead.new" "$DEAD_URLS_FILE"
    revived=$(awk -F'\t' '$1=="OK"{n++}END{print n+0}' "$WORK_DIR/dead.recheck")
    still=$(awk -F'\t' '$1=="DEAD"{n++}END{print n+0}' "$WORK_DIR/dead.recheck")
    log "复检完成：恢复 $revived 条（已移出黑名单），仍不通 $still 条"
}

# 去重 + 逐地址检测：结果写回 raw_channels.txt（剔除 dead 与黑名单命中）
validate_channels() {
    log "=== 去重 + 逐地址检测（并发 ${DETECT_CONCURRENCY}，超时 ${CHANNEL_TIMEOUT}s）==="
    # 1) 全局去重：同一个 URL 只保留一条（按 name,url 整行去重，再按 URL 去重）
    awk -F',' 'NF>=2 && $1!="" && $2!="" {
        url=$2
        if(!(url in seen)){ seen[url]=1; print $1 "," url }
    }' "$WORK_DIR/raw_channels.txt" > "$WORK_DIR/dedup.txt"
    before=$(wc -l < "$WORK_DIR/raw_channels.txt")
    after=$(wc -l < "$WORK_DIR/dedup.txt")
    log "  去重：$before → $after 条（剔除 $((before-after)) 条重复 URL）"

    # 2) 白名单直放 + 黑名单关键字 / dead-urls 预过滤
    #    输出：pass.txt（白名单，免检测直接保留）、tocheck.txt（待检测）
    awk -F',' -v bl="$BLACKLIST_FILE" -v dead="$DEAD_URLS_FILE" -v wl="$WHITELIST_FILE" \
        -v pass="$WORK_DIR/pass.txt" '
        BEGIN{
            while((getline line < bl) > 0){
                gsub(/\r$/,"",line)
                if(line ~ /^#/ || line ~ /^[[:space:]]*$/) continue
                blist[++nb]=line
            }
            while((getline line < dead) > 0){
                gsub(/\r$/,"",line)
                if(line ~ /^#/ || line ~ /^[[:space:]]*$/) continue
                dset[line]=1
            }
            while((getline line < wl) > 0){
                gsub(/\r$/,"",line)
                if(line ~ /^#/ || line ~ /^[[:space:]]*$/) continue
                # 只把形如 http/rtp/rtmp 开头的整行当作"URL 白名单"
                if(line ~ /^(http|https|rtp|rtmp):/) wset[line]=1
            }
        }
        {
            name=$1; url=$2
            if(url in wset){ print name "," url > pass; npass++; next }  # 白名单直放
            skip=0
            for(i=1;i<=nb;i++) if(index(url, blist[i])>0){ skip=1; break }
            if(url in dset) skip=1
            if(!skip) print
        }
        END{ printf "%d\n", npass+0 > "/dev/stderr" }
    ' "$WORK_DIR/dedup.txt" > "$WORK_DIR/tocheck.txt" 2> "$WORK_DIR/npass.txt"
    npass=$(cat "$WORK_DIR/npass.txt")
    [ -f "$WORK_DIR/pass.txt" ] || : > "$WORK_DIR/pass.txt"
    skipped=$((after - $(wc -l < "$WORK_DIR/tocheck.txt") - npass))
    log "  白名单直放 $npass 条；黑名单/已知失效预过滤 $skipped 条"

    # 3) 逐地址检测（每个地址单独测，不按 host 合并）
    : > "$WORK_DIR/detect.raw"
    total=$(wc -l < "$WORK_DIR/tocheck.txt")
    if [ "$total" -gt 0 ] && [ "${ENABLE_DETECT:-1}" = "1" ]; then
        # 用 xargs 并发调用一个内联 sh：curl 探活，输出 OK/DEAD + name + url
        # 分隔符用 |（频道名与 URL 里都不会出现），避免 \t 在 dash 里不是真 tab 的坑
        awk -F',' '{print $1 "|" $2}' "$WORK_DIR/tocheck.txt" | \
        xargs -P "$DETECT_CONCURRENCY" -I{} sh -c '
            line="$1"
            name=${line%%|*}; url=${line#*|}
            case "$url" in
              rtp://*|rtsp://*) printf "OK\t%s\t%s\n" "$name" "$url"; exit 0;;
            esac
            code=$(curl -sS -o /dev/null --max-time "$2" --connect-timeout "$3" -r 0-1024 -w "%{http_code}" -A "$4" "$url" 2>/dev/null)
            case "$code" in
              200|206|301|302|303|307|308) printf "OK\t%s\t%s\n" "$name" "$url";;
              *) printf "DEAD\t%s\t%s\n" "$name" "$url";;
            esac
        ' _ {} "$CHANNEL_TIMEOUT" "$CHANNEL_CONNECT_TIMEOUT" "$UA" >> "$WORK_DIR/detect.raw" 2>/dev/null
        ok=$(awk '$1=="OK"{n++}END{print n+0}' "$WORK_DIR/detect.raw")
        dead=$((total-ok))
        log "  检测完成：$ok 可用 / $dead 不通"
        # 4) 把新检测不通的地址追加进 dead-urls.txt（先去重，避免重复写）
        awk -F'\t' '$1=="DEAD"{print $3}' "$WORK_DIR/detect.raw" | sort -u > "$WORK_DIR/new-dead.txt"
        if [ -s "$WORK_DIR/new-dead.txt" ]; then
            # 合并进 dead-urls.txt：保留注释头 + 旧条目 + 新条目，再去重
            { grep -vE '^\s*(#|$)' "$DEAD_URLS_FILE" 2>/dev/null; cat "$WORK_DIR/new-dead.txt"; } \
              | sort -u > "$WORK_DIR/dead.merged"
            { grep -E '^\s*#' "$DEAD_URLS_FILE" 2>/dev/null; cat "$WORK_DIR/dead.merged"; } > "$DEAD_URLS_FILE"
            log "  已写入 dead-urls.txt：$(wc -l < "$WORK_DIR/new-dead.txt") 条新失效地址"
        fi
        # 5) 可用地址 + 白名单直放，重建 raw_channels.txt（供后续归一化/输出）
        { awk -F'\t' '$1=="OK"{print $2 "," $3}' "$WORK_DIR/detect.raw"; cat "$WORK_DIR/pass.txt"; } \
          > "$WORK_DIR/raw_channels.txt"
    else
        log "  检测已关闭（ENABLE_DETECT=0）或无可检测地址，全部保留"
        { cat "$WORK_DIR/tocheck.txt"; cat "$WORK_DIR/pass.txt"; } > "$WORK_DIR/raw_channels.txt"
    fi
    final=$(wc -l < "$WORK_DIR/raw_channels.txt")
    log "  检测后剩余 $final 条可用地址（含白名单直放 $npass 条）"
}

# ============================================================================
# 步骤 3：别名归一化 + 按 demo.txt 分类排序
# ============================================================================
build_result() {
    log "=== 归一化频道名并按分类排序 ==="
    # 构建 alias 映射：主名 -> 别名列表（这里用简单精确匹配，正则别名 re: 略过）
    # 输出：归一化名<TAB>地址
    awk -F, -v alias="$ALIAS_FILE" -v maxp="$MAX_PER_CHANNEL" '
        BEGIN{
            while((getline line < alias) > 0){
                if(line ~ /^#/ || line ~ /^\s*$/) continue
                n=split(line, arr, ",")
                main=arr[1]
                for(i=2;i<=n;i++){
                    if(arr[i] ~ /^re:/) continue
                    gsub(/^ +| +$/, "", arr[i])
                    key=tolower(arr[i])
                    if(key!="") amap[key]=main
                }
            }
        }
        {
            name=$1; url=$2
            gsub(/^ +| +$/, "", name)
            key=tolower(name)
            if(key in amap) name=amap[key]
            count[name]++
            if(count[name] <= maxp) print name "\t" url
        }
    ' "$WORK_DIR/raw_channels.txt" > "$WORK_DIR/channels.norm"

    # 按 demo.txt 的分类顺序生成 m3u / txt
    NOW=$(date '+%Y-%m-%d %H:%M:%S')
    awk -F'\t' -v demo="$DEMO_FILE" -v now="$NOW" \
        -v m3u="$OUT_DIR/result.m3u" -v txt="$OUT_DIR/result.txt" '
        BEGIN{
            # demo.txt 格式：分类头独占一行 "📺央视频道,#genre#"，其后每行一个频道名
            curcat=""
            while((getline line < demo) > 0){
                gsub(/\r$/, "", line)
                if(line ~ /,#genre#/){
                    split(line, parts, ",#genre#")
                    curcat=parts[1]
                    continue
                }
                gsub(/^ +| +$/, "", line)
                if(line=="") continue
                rank[line]=1
                order[++ord]=line
                catof[line]=curcat
            }
            print "#EXTM3U" > m3u
            printf "; 生成时间：%s\n", now > m3u
            printf "; 源：%s\n", "yyqyu/iptv + 多仓库聚合" > m3u
        }
        {
            name=$1; url=$2
            if(count[name]++==0) groups[++gn]=name
            urls[name, ++uc[name]]=url
        }
        END{
            # 按 demo 顺序输出有结果的频道
            for(i=1;i<=ord;i++){
                name=order[i]
                if(uc[name]<1) continue
                emit(name, catof[name])
            }
            # 输出未在 demo 中但抓到的频道，归到「其他」
            for(j=1;j<=gn;j++){
                name=groups[j]
                if(name in rank) continue
                emit(name, "🎬其他,#genre#")
            }
            close(m3u); close(txt)
        }
        function emit(name, cat){
            # txt（DIYP 格式）：分类头保留 #genre# 后缀；m3u：group-title 用纯分类名
            print cat >> txt
            for(k=1;k<=uc[name];k++) print name "," urls[name,k] >> txt
            gtitle=cat
            sub(/,#genre#$/, "", gtitle)
            gsub(/"/, "", gtitle)
            print "#EXTINF:-1 group-title=\"" gtitle "\",tvg-name=\"" name "\"," name >> m3u
            print urls[name,1] >> m3u
        }
    ' "$WORK_DIR/channels.norm"

    # 生成 EPG 分发文件（如果 EPG 源可达）
    collect_epg
    log "结果已生成：$OUT_DIR/result.m3u  $OUT_DIR/result.txt"
}

# ============================================================================
# 步骤 4：EPG 采集与分发
# ============================================================================
collect_epg() {
    [ "${ENABLE_EPG:-1}" = "1" ] || return 0
    log "=== 采集 EPG ==="
    : > "$WORK_DIR/epg.xml"
    head -n1 "$WORK_DIR/epg.xml" > /dev/null 2>&1
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<tv>\n' > "$WORK_DIR/epg.head"
    while IFS= read -r url || [ -n "$url" ]; do
        case "$url" in ''|\#*) continue;; esac
        tmp="$WORK_DIR/epg.$$"
        if curl -fsSL --max-time "$FETCH_TIMEOUT" -A "$UA" "$url" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
            # 去掉 xml 声明与 <tv> 外壳，只取中间 programme 段
            sed -e '1s/<?xml[^>]*>//' -e 's#<tv[^>]*>##g' -e 's#</tv>##g' "$tmp" >> "$WORK_DIR/epg.body"
            log "  [OK] EPG $url"
        fi
        rm -f "$tmp"
    done < "$EPG_FILE"
    { cat "$WORK_DIR/epg.head"; cat "$WORK_DIR/epg.body" 2>/dev/null; echo '</tv>'; } > "$OUT_DIR/epg.xml"
    log "EPG 已生成：$OUT_DIR/epg.xml ($(wc -c < "$OUT_DIR/epg.xml") bytes)"
}

# ============================================================================
# 步骤 5：上传结果到 GitHub（可选）
# ============================================================================
upload_github() {
    [ "${ENABLE_GITHUB_UPLOAD:-0}" = "1" ] || { log "GitHub 上传未启用（ENABLE_GITHUB_UPLOAD=0）"; return 0; }
    [ -n "${GITHUB_TOKEN:-}" ] || die "ENABLE_GITHUB_UPLOAD=1 但未提供 GITHUB_TOKEN"
    [ -n "${UPLOAD_REPO:-}" ] || die "未提供 UPLOAD_REPO（owner/repo）"
    log "=== 上传结果到 GitHub：$UPLOAD_REPO ==="
    API="https://api.github.com/repos/${UPLOAD_REPO}/contents"
    for f in result.m3u result.txt epg.xml; do
        path="$OUT_DIR/$f"
        [ -f "$path" ] || continue
        # stdin 方式更兼容 busybox base64
        b64=$(base64 < "$path" 2>/dev/null | tr -d '\n')
        [ -n "$b64" ] || die "base64 编码失败：$path（确认固件含 base64 或 openssl）"
        # 尝试获取已有文件的 sha（更新时需要）
        sha=$(curl -fsSL --max-time 15 -H "Authorization: token $GITHUB_TOKEN" \
              "$API/$f?ref=$UPLOAD_BRANCH" 2>/dev/null | jq -r '.sha // empty')
        payload=$(jq -nc --arg m "chore: auto update $f $(date +%F' '%H:%M)" \
                         --arg c "$b64" --arg b "$UPLOAD_BRANCH" \
                         '{message:$m, content:$c, branch:$b}')
        [ -n "$sha" ] && payload=$(echo "$payload" | jq -c --arg s "$sha" '. + {sha:$s}')
        if curl -fsSL --max-time 30 -X PUT -H "Authorization: token $GITHUB_TOKEN" \
              -H "Content-Type: application/json" -d "$payload" "$API/$f" >/dev/null 2>&1; then
            log "  [OK] 上传 $f"
        else
            log "  [FAIL] 上传 $f"
        fi
    done
}

# ============================================================================
# 入口
# ============================================================================
case "${1:-run}" in
    check)
        check_only=1
        log "=== 仅探活模式 ==="
        probe_all_sources
        ;;
    upload)
        upload_github
        ;;
    install-cron)
        mkdir -p /etc/crontabs
        grep -q 'iptv-aggregator' /etc/crontabs/root 2>/dev/null || \
            echo "0 6,18 * * * /bin/sh $SCRIPT_DIR/iptv-aggregator.sh run >/dev/null 2>&1" >> /etc/crontabs/root
        /etc/init.d/cron restart 2>/dev/null || true
        log "已安装定时任务（每天 6:00 / 18:00）"
        ;;
    run|*)
        check_only=0
        log "================ 开始聚合 ================"
        recheck_dead_urls      # 先复检黑名单，恢复的地址重新纳入
        probe_all_sources
        fetch_all
        validate_channels      # 去重 + 逐地址检测 + 不通进黑名单
        build_result
        upload_github
        log "================ 聚合完成 ================"
        ;;
esac
