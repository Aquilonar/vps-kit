"""Linux/systemd/OpenSSH evidence used by the SSH auth transaction. Fail closed."""
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import stat
import struct
import subprocess
import time

PROC = Path("/proc")
PASSWD = Path("/etc/passwd")
SYS_TTY = Path("/sys/class/tty")
SSHD = "/usr/sbin/sshd"
CTL = "/usr/bin/systemctl"
ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C", "TERM": "dumb"}


class Refused(Exception):
    pass


def need(test, message):
    if not test:
        raise Refused(message)


def command(*args, codes=(0,)):
    result = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, text=True,
                            env=ENV, timeout=6)
    need(result.returncode in codes, f"{args[0]} {args[1]} 未成功: {result.stderr.strip()[:400]}")
    return result.stdout


def properties(tool, verb, item, keys, codes=(0,), optional=()):
    keys = tuple(keys)
    optional = tuple(optional)
    need(keys and len(set(keys)) == len(keys) and all(re.fullmatch(r"[A-Za-z][A-Za-z0-9]*", k) for k in keys),
         "无效或重复的属性名")
    need(set(optional) <= set(keys), "可选属性必须在请求属性中")
    raw = command(tool, verb, item, "--no-pager", "--all", *("--property="+k for k in keys), codes=codes)
    values = {}
    for line in raw.removesuffix("\n").split("\n"):
        k, sep, v = line.partition("=")
        need(sep and k in keys and k not in values and not any(ord(c) < 32 for c in v),
             f"{item} 属性不明确")
        values[k] = v
    # systemctl show omits absent array properties entirely (verified on systemd 257
    # for empty ExecCondition/ExecStartPre/ExecStartPost/ExecStop). Only optional keys
    # may be missing; a missing required key still refuses.
    need((set(keys) - set(values)) <= set(optional), f"{item} 属性不完整")
    return values


def fence():
    # Journal timestamps are CLOCK_MONOTONIC; Linux /proc start ticks are CLOCK_BOOTTIME.
    return (time.monotonic_ns() // 1000, time.clock_gettime_ns(time.CLOCK_BOOTTIME) // 1000)


def proc_stat(pid):
    fields = (PROC/str(pid)/"stat").read_text().rsplit(")", 1)[1].split()
    need(len(fields) >= 20 and fields[0] not in ("Z", "X", "T", "t"), "进程已退出、暂停或状态未知")
    return fields


def process(pid):
    fields = proc_stat(pid)
    return int(fields[1]), int(fields[4]), int(fields[19])   # ppid, tty_nr, starttime


def console():
    need(os.getuid() == os.geteuid() == 0 and all(os.isatty(i) for i in (0, 1, 2)), "需要独立 root 救援控制台")
    tty = os.ttyname(0)
    need(re.fullmatch(r"/dev/(?:tty[1-9][0-9]?|ttyS[0-9]+|hvc[0-9]+|ttyAMA[0-9]+)", tty),
         "需要 Linux VT 或串口；不接受 SSH、pts 或 tmux")
    device = os.lstat(tty)
    dev = device.st_rdev
    name = tty.removeprefix("/dev/")
    need(stat.S_ISCHR(device.st_mode) and os.major(dev) not in range(136, 144)
         and (SYS_TTY/name/"dev").read_text().strip() == f"{os.major(dev)}:{os.minor(dev)}",
         "不是内核注册的本地控制台设备")
    need(all(os.fstat(i).st_rdev == dev for i in (0, 1, 2)) and
         process(os.getpid())[1] == dev and os.tcgetpgrp(0) == os.getpgrp(), "不是当前前台控制终端")
    expected = dict(Remote="no", User="0", Class="user", Type="tty", Service="login",
                    TTY=tty.removeprefix("/dev/"), State="active")
    need(properties("/usr/bin/loginctl", "show-session", "self", expected) == expected,
         "logind 不能证明独立本地 root 登录")


def safe_path(path, directory=False):
    for p in (path, *path.parents):
        s = p.lstat()
        kind = stat.S_ISDIR if (p != path or directory) else stat.S_ISREG
        need(kind(s.st_mode) and s.st_uid == 0 and not s.st_mode & 0o022, f"不可信路径: {p}")


def account(name):
    need(re.fullmatch(r"[a-z][a-z0-9_-]{0,30}", name), "需要普通本地管理账号名或 root")
    safe_path(PASSWD)
    entries = [s.split(":") for s in PASSWD.read_text().splitlines()]
    need(all(len(e) == 7 and e[2].isdecimal() for e in entries), "不支持该 passwd 布局")
    rows = [e for e in entries if e[0] == name]
    need(len(rows) == 1, "本地账号不唯一或不存在")
    uid = int(rows[0][2])
    need((uid == 0 and name == "root" or 1000 <= uid < 65534)
         and sum(int(e[2]) == uid for e in entries) == 1, "不支持该 UID 或重复 UID")
    return uid


def image(pid):
    return os.readlink(PROC/str(pid)/"exe")


def args(pid):
    return (PROC/str(pid)/"cmdline").read_bytes().rstrip(b"\0").split(b"\0")


def same_host(pid):
    root = PROC/str(pid)
    return os.path.samefile(root/"root", "/") and all(
        os.path.samefile(root/"ns"/ns, PROC/"self/ns"/ns) for ns in ("mnt", "net", "user"))


def daemon():
    keys = "Id ActiveState SubState MainPID FragmentPath DropInPaths TriggeredBy InvocationID Type KillMode NeedDaemonReload ExecStart".split()
    d = properties(CTL, "show", "ssh.service", keys)
    need((d["Id"], d["ActiveState"], d["SubState"], d["Type"], d["KillMode"], d["NeedDaemonReload"])
         == ("ssh.service", "active", "running", "notify", "process", "no")
         and not d["DropInPaths"] and d["TriggeredBy"] in ("", "ssh.socket"), "不支持此 ssh.service 运行方式")
    need(re.fullmatch(r"\{ path=/usr/sbin/sshd ; argv\[\]=/usr/sbin/sshd -D(?: \$SSHD_OPTS)?"
                      r" ; ignore_errors=no ; [^{}\n]*\}", d["ExecStart"]), "拒绝非标准 ExecStart")
    fragment = Path(d["FragmentPath"])
    need(str(fragment) in ("/lib/systemd/system/ssh.service", "/usr/lib/systemd/system/ssh.service"),
         "不是发行版 ssh.service")
    safe_path(fragment.resolve(strict=True))
    sock = properties(CTL, "show", "ssh.socket", ("ActiveState", "LoadState", "UnitFileState"))
    need(sock["ActiveState"] == "inactive" and sock["LoadState"] in ("loaded", "not-found", "masked")
         and sock["UnitFileState"] in ("disabled", "masked", ""), "不支持 socket 激活")
    pid = int(d["MainPID"])
    parent, _, start = process(pid)
    need(pid > 1 and parent == 1 and image(pid) == SSHD and re.fullmatch("[0-9a-f]{32}", d["InvocationID"])
         and re.search(r"^Uid:\s+0\s+0\s+0\s+0$", (PROC/str(pid)/"status").read_text(), re.M),
         "不能识别 sshd 主进程")
    argv = args(pid)
    need(argv == [SSHD.encode(), b"-D"] or len(argv) == 1 and
         re.fullmatch(rb"sshd: /usr/sbin/sshd -D \[listener\](?: [0-9]+ of [0-9]+-[0-9]+ startups)? *", argv[0]),
         "sshd 非标准启动参数或备用配置")
    need(same_host(pid) and os.path.samefile(PROC/str(pid)/"exe", SSHD), "sshd 根目录、二进制或命名空间不同")
    for item in (PROC/str(pid)/"environ").read_bytes().split(b"\0"):
        key, _, val = item.partition(b"=")
        need(not val or not (key.startswith((b"LD_", b"LISTEN_", b"OPENSSL_")) or
                             key in (b"SSHD_OPTS", b"GLIBC_TUNABLES")), "非标准 sshd 环境/套接字")
    return [pid, start, d["InvocationID"]]


def only_one_master(identity):
    # Reject another independently started sshd; child sessions of this master are fine.
    for path in PROC.glob("[0-9]*"):
        try:
            pid = int(path.name)
            if image(pid) != SSHD:
                continue
            while pid > 1 and pid != identity[0]:
                pid = process(pid)[0]
            need(pid == identity[0], "检测到其他 sshd 进程树")
        except (FileNotFoundError, ProcessLookupError):
            continue


def sockets(pid):
    result = set()
    for fd in (PROC/str(pid)/"fd").iterdir():
        try:
            match = re.fullmatch(r"socket:\[([0-9]+)\]", os.readlink(fd))
        except FileNotFoundError:
            continue
        if match:
            result.add(match[1])
    return result


def endpoint(value):
    h, port = value.split(":")
    packed = b"".join(struct.pack("=I", int(h[i:i+8], 16)) for i in range(0, len(h), 8))
    ip = ipaddress.ip_address(packed)
    return str(getattr(ip, "ipv4_mapped", None) or ip), int(port, 16)


def tcp():
    for name in ("tcp", "tcp6"):
        path = PROC/"net"/name
        if name == "tcp6" and not path.exists():
            continue
        for line in path.read_text().splitlines()[1:]:
            f = line.split()
            yield f[9], f[3], *endpoint(f[1]), *endpoint(f[2])


def journal(identity, pid):
    boot = (PROC/"sys/kernel/random/boot_id").read_text().strip().replace("-", "")
    need(re.fullmatch("[a-f0-9]{32}", boot), "无法确定 boot ID")
    tags = dict(_BOOT_ID=boot, _SYSTEMD_UNIT="ssh.service", _EXE=SSHD, _UID="0", _PID=str(pid),
                _SYSTEMD_INVOCATION_ID=identity[2], _TRANSPORT="syslog")
    raw = command("/usr/bin/journalctl", "--quiet", "--no-pager", "-o", "json", "-n", "64",
                  *(f"{k}={v}" for k, v in tags.items()))
    for line in raw.splitlines():
        row = json.loads(line)
        if all(row.get(k) == v for k, v in tags.items()) and isinstance(row.get("MESSAGE"), str):
            yield int(row["__MONOTONIC_TIMESTAMP"]), row["MESSAGE"]


def proof(pid, user, identity, after):
    """Tie an interactive root shell to the post-fence sshd child, socket and trusted auth log."""
    need(1 < pid <= 2**31 - 1, "无效 shell PID")
    p = PROC/str(pid)
    first = process(pid)
    status = (p/"status").read_text()
    cap = re.search(r"^CapEff:\s+([0-9a-fA-F]+)$", status, re.M)
    admin = (1 << 1) | (1 << 5) | (1 << 21)  # DAC_OVERRIDE, KILL, SYS_ADMIN
    need(same_host(pid) and (p/"loginuid").read_text().strip() == str(account(user))
         and cap and int(cap[1], 16) & admin == admin, "无法核验原始登录账号及本机管理权限")
    fields = proc_stat(pid)
    need(int(fields[2]) > 0 and fields[2] == fields[5], "管理 shell 不是该终端的前台进程组")
    dev = first[1] & 0xffffffff
    streams = [(p/"fd"/str(n)).stat() for n in (0, 1, 2)]
    argv = args(pid)
    need(os.major(dev) in range(136, 144) and all(stat.S_ISCHR(st.st_mode) and st.st_rdev == dev for st in streams) and
         re.search(r"^Uid:\s+0\s+0\s+0\s+0$", status, re.M)
         and image(pid) in ("/usr/bin/bash", "/usr/bin/dash", "/bin/bash", "/bin/dash")
         and re.fullmatch(rb"-?(?:/bin/|/usr/bin/)?(?:ba|da)?sh", argv[0])
         and argv[1:] in ([], [b"-i"]), "PID 不是在 pts 上运行的交互 root shell")
    child = pid
    fds = set()
    for _ in range(48):
        parent, _, ticks = process(child)
        if image(child) == SSHD:
            fds |= sockets(child)
        if parent == identity[0]:
            break
        need(parent > 1, "shell 不属于受控 sshd")
        child = parent
    else:
        raise Refused("无法确认 SSH 进程树")
    now, boot_now = fence()
    born = ticks * 1_000_000 // os.sysconf("SC_CLK_TCK")
    need(image(child) == SSHD and born > after[1] and 0 < now - after[0] <= 300_000_000
         and abs((boot_now-now) - (after[1]-after[0])) < 10_000, "SSH 会话陈旧、复用或时钟不确定")
    links = [(local, port, remote, sport) for ino, state, local, port, remote, sport in tcp()
             if state == "01" and ino in fds]
    need(len(links) == 1, "需要无转发、可唯一识别 TCP 连接的 SSH 会话")
    local, port, remote, sport = links[0]
    need(not ipaddress.ip_address(remote).is_loopback and remote != local, "拒绝回环自测")
    pattern = rf"Accepted publickey for {re.escape(user)} from {re.escape(remote)} port {sport} ssh2: ED25519 (SHA256:[A-Za-z0-9+/]{{43}})"
    matches = [m[1] for stamp, msg in journal(identity, child)
               if after[0] < stamp <= now and stamp + boot_now - now >= born
               and (m := re.fullmatch(pattern, msg))]
    need(len(matches) == 1 and process(pid) == first and process(child)[2] == ticks
         and daemon() == identity, "没有本次连接、指定账号的可信新鲜公钥认证证据")
    return {"shell": pid, "monitor": child, "born": ticks, "key": matches[0],
            "context": f"user={user},host={remote},addr={remote},laddr={local},lport={port}"}


def listeners(identity, context):
    values = dict(part.split("=", 1) for part in context.split(","))
    local, port = values["laddr"], int(values["lport"])
    bound = {ino for ino, state, addr, p, _, _ in tcp() if state == "0A" and p == port and
             (addr == local or ipaddress.ip_address(addr).is_unspecified)}
    need(bound and bound <= sockets(identity[0]) and not bound.intersection(sockets(1)),
         "无法确定监听套接字由目标 sshd 独占")
    return bound


def can_signal(identity):
    need(hasattr(os, "pidfd_open") and hasattr(signal, "pidfd_send_signal"), "缺少 pidfd 支持")
    fd = os.pidfd_open(identity[0])
    try:
        signal.pidfd_send_signal(fd, 0)  # permission/existence test, no signal delivered
    finally:
        os.close(fd)


def reload_listener(identity, context):
    # Do not execute an unknown ExecReload, signal a process group, or restart the service.
    fd = os.pidfd_open(identity[0])
    try:
        need(daemon() == identity, "主进程已变化，拒绝发送信号")
        old = listeners(identity, context)
        mark = fence()[0]
        signal.pidfd_send_signal(fd, signal.SIGHUP)
    finally:
        os.close(fd)
    limit = time.monotonic() + 10
    port = context.rsplit("=", 1)[1]
    while time.monotonic() < limit:
        hup = None
        for stamp, msg in journal(identity, identity[0]):
            if stamp > mark and msg == "Received SIGHUP; restarting.":
                hup = stamp
            if hup is not None and stamp > hup and re.fullmatch(r"Server listening on \S+ port " + port + r"\.", msg):
                if daemon() == identity and old.isdisjoint(listeners(identity, context)):
                    return
        time.sleep(0.25)
    raise Refused("没有同一主进程重载并重新监听的证据")
