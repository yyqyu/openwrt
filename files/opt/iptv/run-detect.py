#!/usr/bin/env python3
"""
以专用低权限 UID 启动 IPTV 检测程序。

为什么不用 su：
  OpenWrt 的 BusyBox 默认不编译 su / adduser（CONFIG_BUSYBOX_CONFIG_SU default n），
  靠外部包补又会增加固件体积和出错面。Python 自带 os.setgid/os.setuid，
  直接降权即可，不依赖任何额外工具。

为什么必须降权：
  检测进程要能被 nft 的 "meta skuid" 规则识别，才能绕过 PassWall 透明代理
  （详见 noproxy.py）。nft 允许用无 passwd 条目的纯数字 UID 匹配，
  但 Python 降权后无法再写 root 属主文件，所以运行前要把工作目录 chown 给该 UID。

用法：run-detect.py <要执行的命令> [参数...]
"""

import os
import sys

UID = int(os.environ.get("IPTV_UID", "61000"))
GID = int(os.environ.get("IPTV_GID", str(UID)))

if len(sys.argv) < 2:
    sys.exit("usage: run-detect.py <cmd> [args...]")

if os.getuid() != 0:
    sys.exit("run-detect.py 必须以 root 运行（需要 setuid 降权）")

# 确保 /etc/passwd 里有该 UID 的条目：
# 某些库（如 getpwuid）会查不到而报错，追加一条最省事。
try:
    with open("/etc/passwd", "r") as f:
        if not any(line.split(":")[2] == str(UID) for line in f if ":" in line):
            with open("/etc/passwd", "a") as f:
                f.write("iptv:x:%d:%d:IPTV detect:/opt/iptv:/bin/false\n" % (UID, GID))
except Exception as e:
    sys.stderr.write("warning: 无法写入 /etc/passwd: %s\n" % e)

try:
    os.setgroups([])
except Exception:
    pass

os.setgid(GID)
os.setuid(UID)

# 降权后仍要保留工作目录（main.py 用相对路径 htpc/iptv/...）
os.chdir(os.environ.get("IPTV_HOME", "/opt/iptv"))

os.execvp(sys.argv[1], sys.argv[1:])
