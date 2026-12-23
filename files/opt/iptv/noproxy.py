#!/usr/bin/env python3
"""
为 IPTV 检测进程建立"无代理直连"通道。

背景：旁路由同一台机器上跑着透明代理（PassWall 或 nikki/mihomo）。本机出站
流量会被透明代理接管（nftables 的 REDIRECT / TPROXY，或老式 iptables 的
nat/mangle OUTPUT）。如果检测也走代理，测到的是"代理出口"的速度和可达性，
源是否可用会被完全误判。

做法：
  给检测进程一个专用 UID（默认 61000），在真正执行透明代理的那条 nft 链
  （以及 iptables 兼容链）顶部插入 "该 UID 直接放行" 的规则，
  让检测流量绕过透明代理，重新走物理出口。

为什么不能只靠环境变量：
  NO_PROXY / no_proxy 只能屏蔽 requests 遵循的显式代理；
  透明代理发生在 netfilter 的 output hook 层面，必须用 owner/skuid 匹配才能绕开。

为什么动态扫描而不是硬编码链名：
  PassWall 用 "inet passwall" 表，nikki 用自己的表（nat_output/mangle_output
  及 router_* 子链），不同版本表名/链名都会变，也可能被集成进 fw4 的链。
  这里扫描出"链内含 redirect / tproxy / meta mark 规则"的链（那才是真正
  做透明代理的链），把放行规则插到链首——对两种代理引擎通用。
  另：nikki 的 hijack.ut 模板已在固件编译时结构性注入 skuid 61000 放行
  （packages.yml"修复 6"），本脚本动态注入是第二层保险，二者并存无害。

UID 用纯数字即可：nft 的 meta skuid 支持"无 passwd 条目的数字 UID"，
所以不依赖 busybox 的 adduser。

输出：JSON 摘要，便于 LuCI 展示与排错。
"""

import json
import os
import re
import subprocess
import sys

UID = int(os.environ.get("IPTV_UID", "61000"))
GID = int(os.environ.get("IPTV_GID", str(UID)))
SKUID = "skuid %d" % UID

# 判定"这条链在做透明代理"的关键词
PROXY_HINTS = ("redirect to", "tproxy to", "meta mark set", "meta mark")


def run(cmd):
    try:
        p = subprocess.run(cmd, shell=True, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=20)
        return p.returncode, p.stdout.decode("utf-8", "replace")
    except Exception as e:
        return 1, str(e)


def has_cmd(name):
    for d in ("/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"):
        if os.path.exists(d + name):
            return True
    return False


# --------------------------------------------------------------- 扫描代理链

def scan_proxy_chains():
    """返回 [(family, table, chain)]，即链内含透明代理规则的链。"""
    rc, out = run("nft list ruleset")
    if rc != 0 or not out.strip():
        return [], "nft 不可用或读取规则集失败"

    family = table = chain = None
    hits = []
    for raw in out.splitlines():
        line = raw.strip()

        m = re.match(r"^table\s+(\S+)\s+(\S+)\s*\{", line)
        if m:
            family, table = m.group(1), m.group(2)
            continue

        m = re.match(r"^chain\s+(\S+)\s*\{", line)
        if m:
            chain = m.group(1)
            continue

        if line == "}":
            chain = None
            continue

        if chain and any(h in line for h in PROXY_HINTS):
            key = (family, table, chain)
            if key not in hits:
                hits.append(key)
    return hits, None


def clean_chain(family, table, chain):
    """删掉本脚本之前插入的同 UID 规则，避免重复堆积。"""
    rc, out = run("nft -a list chain %s %s %s" % (family, table, chain))
    if rc != 0:
        return
    for line in out.splitlines():
        m = re.search(r"#\s*handle\s+(\d+)", line)
        if m and SKUID in line:
            run("nft delete rule %s %s %s handle %s" % (family, table, chain, m.group(1)))


def setup_nft():
    targets, err = scan_proxy_chains()
    if err:
        return {"ok": False, "reason": err, "chains": []}
    done = []
    for family, table, chain in targets:
        clean_chain(family, table, chain)
        # insert = 插到链首，先于 redirect/tproxy/mark 规则生效
        # counter 用于在 LuCI 上确认规则确实命中了包
        rc, out = run("nft insert rule %s %s %s meta %s accept counter"
                      % (family, table, chain, SKUID))
        if rc == 0:
            done.append("%s %s %s" % (family, table, chain))
        else:
            done.append("FAIL %s %s %s: %s" % (family, table, chain, out.strip()[:120]))
    ok = bool(done) and not any(d.startswith("FAIL") for d in done)
    return {"ok": ok, "chains": done,
            "reason": None if ok else ("未找到含透明代理规则的 nft 链" if not done else "部分链插入失败")}


# --------------------------------------------------------------- iptables 兜底

def setup_iptables():
    """老式 iptables 透明代理（PassWall 早期版本）兜底。
    REDIRECT 在 nat OUTPUT，TPROXY 在 mangle OUTPUT，两个都要插。
    """
    if not has_cmd("iptables"):
        return {"ok": False, "reason": "iptables 不可用", "chains": []}
    done = []
    for table in ("mangle", "nat"):
        run("iptables -t %s -D OUTPUT -m owner --uid-owner %d -j ACCEPT" % (table, UID))
        rc, out = run("iptables -t %s -I OUTPUT 1 -m owner --uid-owner %d -j ACCEPT"
                      % (table, UID))
        if rc == 0:
            done.append(table)
        else:
            done.append("FAIL %s: %s" % (table, out.strip()[:120]))
    ok = bool(done) and not any(d.startswith("FAIL") for d in done)
    return {"ok": ok, "chains": done, "reason": None if ok else "iptables 插入失败"}


# --------------------------------------------------------------- 校验

def verify():
    """确认规则确实在规则集里，避免"以为装上了"。"""
    hits = []
    if has_cmd("nft"):
        rc, out = run("nft list ruleset")
        if rc == 0:
            hits += [l.strip() for l in out.splitlines() if SKUID in l]
    if has_cmd("iptables"):
        rc, out = run("iptables -t mangle -S OUTPUT 2>/dev/null; "
                      "iptables -t nat -S OUTPUT 2>/dev/null")
        if rc == 0:
            hits += [l.strip() for l in out.splitlines() if ("uid-owner %d" % UID) in l]
    return hits


def main():
    res = {"uid": UID, "nft": None, "iptables": None}
    res["nft"] = setup_nft()
    res["iptables"] = setup_iptables()
    res["rules"] = verify()
    res["ok"] = bool(res["rules"])
    print(json.dumps(res, ensure_ascii=False))


if __name__ == "__main__":
    main()
