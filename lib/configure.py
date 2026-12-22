"""Conservative, runtime-only Linux configuration. Commands use literal argv."""
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess
import sys


class Refused(ValueError):
    pass


class Cancelled(Exception):
    """用户取消（空输入、回答非 y、Ctrl-D）。不是成功，也不改动系统。"""


def cancel():
    raise Cancelled()


def require(condition, reason):
    if not condition:
        raise Refused(reason)


def run(*args):
    return subprocess.check_output(args, text=True, env={**os.environ, "LC_ALL": "C"}).strip()


def ask(message):
    return input(message + " ").strip()


def consent(plan):
    if ask(plan + " 执行？[y/N] ").lower() != "y":
        cancel()
    return True


def change(steps):
    """Include even the failing setter: it might have partially applied."""
    undo = []
    try:
        for apply, verify, rollback in steps:
            undo.append(rollback)
            apply()
            require(verify(), "设置后读回不一致")
    except (Exception, KeyboardInterrupt):
        for rollback in reversed(undo):
            try:
                require(rollback(), "回滚读回不一致")
            except Exception as exc:
                print("回滚未验证，请人工检查:", exc, file=sys.stderr)
        raise


def setting(read, write, value):
    old = read()

    def restore():
        if read() != old:
            write(old)
        return read() == old
    return lambda: write(value), lambda: read() == value, restore


def clock(mode):
    prop, verb = ("Timezone", "set-timezone") if mode == "timezone" else ("NTP", "set-ntp")
    read = lambda: run("timedatectl", "show", "-p", prop, "--value")
    old = read()
    value = ask(f"{prop}={old}。新值 (回车取消):")
    if not value:
        cancel()
    if mode == "timezone":
        zones = run("timedatectl", "list-timezones").splitlines()
        require(old in zones and value in zones, "无法验证时区或回滚值")
    else:
        require(run("timedatectl", "show", "-p", "CanNTP", "--value") == "yes", "系统不支持 NTP")
        require(old in ("yes", "no") and value in ("yes", "no"), "NTP 仅支持 yes/no")
    if value != old and consent(f"{prop}: {old} -> {value}"):
        change([setting(read, lambda v: run("timedatectl", verb, v), value)])
        print("已验证", prop, "=", value, "（服务开关不等于已完成校时）")
    else:
        print(f"{prop} 已是 {old}；未做变更。")


def interface():
    name = ask("接口名（回车取消）:")
    if not name:
        cancel()
    require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", name) and name != "lo", "接口名无效")
    run("ip", "link", "show", "dev", name)
    return name


def dot():
    dev = interface()
    get = lambda cmd: run("resolvectl", cmd, dev).split(": ", 1)
    def read(cmd):
        fields = get(cmd)
        require(len(fields) == 2 and fields[0].endswith(f"({dev})"), "无法解析 resolved 链路状态")
        return fields[1]
    addr = ask("DoT 服务器（IP#证书中的 DNS 名）：")
    ip, sep, domain = addr.partition("#")
    ipaddress.ip_address(ip)
    require(sep and len(domain) <= 253 and all(re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", l) for l in domain.split(".")), "无效 TLS 名称")
    old_dns = read("dns")
    for server in old_dns.split():
        require(not server.startswith("-"), "无法安全还原 DNS")
    require(old_dns and read("dnsovertls") in ("yes", "no", "opportunistic"), "无法验证回滚值")
    if consent(f"仅当前链路 {dev}：严格 DoT 到 {addr}；先启用 TLS，再更新 DNS"):
        change([setting(lambda: read("dnsovertls"), lambda v: run("resolvectl", "dnsovertls", dev, v), "yes"),
                setting(lambda: read("dns"), lambda v: run("resolvectl", "dns", dev, *v.split()), addr)])
        print("已验证链路 DNS 和严格 TLS 配置。未验证网络连通性；网络管理器可覆盖运行值。")


def bbr():
    """仅使用当前内核自带的 bbr：不加载模块、不更换内核、不持久化。"""
    key = "net.ipv4.tcp_congestion_control"
    qdisc = "net.core.default_qdisc"
    available = run("sysctl", "-n", "net.ipv4.tcp_available_congestion_control").split()
    read = lambda: run("sysctl", "-n", key)
    old = read()
    if "bbr" not in available:
        raise Refused(
            "当前内核不支持原生 BBR。"
            "\n  · 内核：" + run("uname", "-r")
            + "\n  · 可用算法：" + (" ".join(available) or "(空)")
            + "\n请改用 BBRv3（XanMod LTS 内核）：bash net/bbr3.sh --apply"
        )
    require(old in available, "当前内核的拥塞控制算法不在可用列表内，拒绝切换")
    if old == "bbr":
        print("当前已使用内核自带的 bbr；未判定 BBR 版本（内核自带的 bbr 不声称 BBRv3）。")
        return
    old_qdisc = run("sysctl", "-n", qdisc)
    plan = f"仅运行时切换拥塞控制 {old} -> bbr（qdisc {old_qdisc} 保持不变；不持久化、不换内核）"
    if consent(plan):
        change([setting(read, lambda v: run("sysctl", "-w", key + "=" + v), "bbr")])
        print("已验证拥塞控制为 bbr（仅本次运行；重启后恢复内核默认）。")


def network():
    what = ask("调整运行值：mtu / tfo（回车取消）:")
    if not what:
        cancel()
    if what == "tfo":
        key = "net.ipv4.tcp_fastopen"
        read = lambda: run("sysctl", "-n", key)
        old = read()
        require(old in ("0", "1"), "已有服务器端或特殊 TFO 标志，拒绝覆盖")
        val = ask("客户端 TFO：0 或 1:")
        require(val in ("0", "1"), "仅支持客户端标志")
        write = lambda v: run("sysctl", "-w", key + "=" + v)
    else:
        require(what == "mtu", "未知操作")
        dev = interface()
        routes = []
        for af in ("-4", "-6"):
            routes.extend(json.loads(run("ip", "-j", af, "route", "show", "table", "all", "default")))
        require(routes and all(r.get("dev") and not r.get("nexthops") and r["dev"] != dev for r in routes), "默认路由未知或涉及所选接口")
        require(not any(os.environ.get(k) for k in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY")), "MTU 仅允许从管理控制台调整")
        require(re.fullmatch(r"/dev/(?:console|tty[0-9]+|ttyS[0-9]+|hvc[0-9]+)", os.ttyname(0)), "必须使用直接控制台，不支持 pts/tmux")
        require(ask("输入已独立验证的管理接口名（不得是目标接口）:") in {r["dev"] for r in routes}, "无法确认管理接口")
        def read():
            links = json.loads(run("ip", "-j", "link", "show", "dev", dev))
            require(len(links) == 1 and not any(k in links[0] for k in ("master", "link", "link_index")), "不支持复合链路")
            return str(links[0]["mtu"])
        old = read()
        val = ask("新 MTU (1280–1500):")
        require(val.isascii() and val.isdecimal() and 1280 <= int(val) <= 1500, "超出支持范围")
        write = lambda v: run("ip", "link", "set", "dev", dev, "mtu", v)
    if consent(f"{what}: {old} -> {val}（不持久化）"):
        change([setting(read, write, val)])
        print("已验证新运行值:", val)


def mount_volume():
    uid = ask("指定数据分区的文件系统 UUID（回车取消）:")
    if not uid:
        cancel()
    require(re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", uid), "无效 UUID")
    target = Path("/mnt") / ("vpskit-" + uid.lower())
    require(target.parent.resolve() == target.parent and not target.exists() and not target.is_symlink(), "挂载点必须由本次创建")
    columns = "PATH,TYPE,UUID,FSTYPE,MOUNTPOINTS,MAJ:MIN"
    def select():
        tree = json.loads(run("lsblk", "--json", "--tree", "-o", columns))["blockdevices"]
        rootdev = run("findmnt", "-n", "-o", "MAJ:MIN", "--target", "/")
        def walk(node):
            yield node
            for child in node.get("children", []):
                yield from walk(child)
        roots = [d for d in tree if any(x["maj:min"] == rootdev for x in walk(d))]
        hits = [(d, x) for d in tree for x in walk(d) if (x["uuid"] or "").lower() == uid.lower()]
        require(len(roots) == len(hits) == 1, "无法唯一确定系统盘与目标 UUID")
        disk, part = hits[0]
        require(disk is not roots[0] and disk["type"] == "disk" and part["type"] == "part" and part in disk.get("children", []), "拒绝系统盘或复合设备")
        require(all(x["type"] in ("disk", "part") and not any(x["mountpoints"] or []) for x in walk(disk)), "整盘必须无挂载、swap 或复合用途")
        require(part["fstype"] in ("ext4", "xfs"), "仅支持已有 ext4/xfs")
        require(all(not x["fstype"] or x["fstype"] in ("ext4", "xfs") for x in walk(disk)), "磁盘存在未知签名")
        declared = run("findmnt", "--fstab", "--evaluate", "--raw", "--noheadings", "-o", "SOURCE,TARGET")
        require(not any(line.split()[0] in {x["path"] for x in walk(disk)} or str(target) in line.split() for line in declared.splitlines()), "与 fstab 冲突")
        return part["path"], part["maj:min"], part["fstype"]
    device, number, fs = select()
    opts = "ro,nodev,nosuid,noexec," + ("noload" if fs == "ext4" else "norecovery")
    if not consent(f"仅本次只读挂载 {device} ({fs}) 到 {target}，不格式化、不改 fstab"):
        return
    require(select() == (device, number, fs), "设备清单已变化")
    target.mkdir(mode=0o700)
    try:
        run("mount", "-t", fs, "-o", opts, device, str(target))
        state = run("findmnt", "-n", "-o", "MAJ:MIN,OPTIONS", "--mountpoint", str(target)).split()
        require(len(state) == 2 and state[0] == number and set(opts.split(",")[:4]) <= set(state[1].split(",")), "挂载状态未验证")
    except (Exception, KeyboardInterrupt):
        if os.path.ismount(target):
            require(run("findmnt", "-n", "-o", "MAJ:MIN", "--mountpoint", str(target)) == number, "挂载点被其他设备使用，不自动卸载")
            run("umount", str(target))
        target.rmdir()
        raise
    print("已验证只读挂载", target)


def main():
    if not sys.stdin.isatty():
        print("无交互终端：不执行。", file=sys.stderr)
        sys.exit(3)
    require(os.geteuid() == 0, "需要 root")
    actions = {"dot": dot, "network": network, "mount": mount_volume, "bbr": bbr}
    mode, = sys.argv[1:]
    if mode == "bbr":
        probe = subprocess.run(["systemd-detect-virt","--container"], capture_output=True,text=True)
        require(probe.returncode==1 and probe.stdout.strip()=="none", "拒绝容器或未知环境")
    if mode in ("timezone", "ntp"):
        clock(mode)
    else:
        require(mode in actions, "未知操作")
        actions[mode]()


if __name__ == "__main__":
    try:
        main()
    except Cancelled:
        print("已取消：未执行任何变更。", file=sys.stderr)
        sys.exit(3)
    except EOFError:
        print("EOF：取消", file=sys.stderr)
        sys.exit(3)
    except (ValueError, KeyError, OSError, subprocess.SubprocessError, KeyboardInterrupt) as exc:
        sys.exit(f"操作未完成：{exc}")
