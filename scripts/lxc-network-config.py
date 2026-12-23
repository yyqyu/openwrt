#!/usr/bin/env python3
"""
把旁路由网络配置直接写进 LXC rootfs 的 /etc/config/network 与 /etc/config/dhcp。

为什么不再靠 uci-defaults：
  原来用 /etc/uci-defaults/99-lxc-eth0 在容器"首次启动"时改配置。问题是：
    - 首次启动才生效，IP 要等一轮 boot 才正确；
    - uci-defaults 与固件自带的 99-bypass-router（VM 用的 192.168.5.201）会打架，
      谁后跑谁赢，顺序稍有变化就串；
    - 容器快照/恢复后 uci-defaults 可能已被清掉，改不动了。
  改成在模板阶段就把最终配置写进 /etc/config/*，容器一启动就是对的。

为什么要删 99-bypass-router：
  它会把 LAN 硬设成 192.168.5.201（VM 用）。LXC 的 IP 是 192.168.5.<CTID>，
  留着会在首次启动时覆盖掉模板里写好的正确值。

用法：
  lxc-network-config.py <rootfs目录> <LAN_IP或占位符> <网关或占位符>

占位符由 PVE 端脚本按实际 CTID 替换（__CTID__ / __GATEWAY__）。
"""

import os
import re
import sys

NETWORK_TEMPLATE = """config interface 'loopback'
\toption device 'lo'
\toption proto 'static'
\toption ipaddr '127.0.0.1/8'

config globals 'globals'

config interface 'lan'
\toption device 'eth0'
\toption proto 'static'
\toption ipaddr '{ip}'
\toption netmask '255.255.255.0'
\toption gateway '{gw}'
\toption dns '{gw}'
"""


def write_network(rootfs, ip, gw):
    path = os.path.join(rootfs, "etc", "config", "network")
    with open(path, "w") as f:
        f.write(NETWORK_TEMPLATE.format(ip=ip, gw=gw))
    return path


def patch_dhcp(rootfs):
    """给 lan 段加 option ignore '1'（关 DHCP），并清掉 IPv6 相关项。

    不用整体重写 dhcp 配置：dnsmasq 段、odhcpd 段等默认值要保留，
    只改 lan 段需要的几行。
    """
    path = os.path.join(rootfs, "etc", "config", "dhcp")
    if not os.path.exists(path):
        return None

    with open(path) as f:
        lines = f.read().splitlines()

    out = []
    in_lan = False
    for line in lines:
        m = re.match(r"^\s*config\s+dhcp\s+'?lan'?\s*$", line)
        if m:
            in_lan = True
            out.append(line)
            out.append("\toption ignore '1'")
            continue

        # lan 段内：丢掉旧的 ignore 与 IPv6 相关选项（IPv6 在本工程已关闭）
        if in_lan and re.match(r"^\s*(option\s+(ignore|ra|dhcpv6|ndp)\b|option\s+ra_management\b)", line):
            continue

        # 段结束（下一个 config 开头或文件尾）
        if in_lan and re.match(r"^\s*config\s+", line):
            in_lan = False

        out.append(line)

    with open(path, "w") as f:
        f.write("\n".join(out) + "\n")
    return path


def drop_uci_defaults(rootfs):
    """删掉会覆盖 LXC 网络配置的 uci-defaults 脚本。"""
    removed = []
    d = os.path.join(rootfs, "etc", "uci-defaults")
    for name in ("99-bypass-router", "99-lxc-eth0"):
        p = os.path.join(d, name)
        if os.path.exists(p):
            os.remove(p)
            removed.append(name)
    return removed


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    rootfs, ip, gw = sys.argv[1], sys.argv[2], sys.argv[3]

    if not os.path.isdir(os.path.join(rootfs, "etc", "config")):
        sys.exit("rootfs 结构异常：%s 下没有 etc/config" % rootfs)

    n = write_network(rootfs, ip, gw)
    d = patch_dhcp(rootfs)
    r = drop_uci_defaults(rootfs)

    print("  网络配置已直写：%s（LAN=%s 网关=%s）" % (n, ip, gw))
    print("  DHCP 配置已改：%s" % d)
    if r:
        print("  已移除会冲突的 uci-defaults：%s" % ", ".join(r))


if __name__ == "__main__":
    main()
