"""Headless system-manager boundary for the manual SSH experiment (no fixture options)."""
from contextlib import contextmanager
import os
from pathlib import Path
import re
import select
import stat
import time

import ssh_evidence as ssh
from ssh_evidence import need, Refused

PROBE_SECONDS = 12
TRIAL_SECONDS = 180
STOP_SECONDS = 90


def unit(base, probe):
    return base.removesuffix(".service")+"-probe.service" if probe else base


def launch(run, base, probe):
    helper = str(run/"ssh_auth.py")
    # Default systemd-run mode detaches after startup. No --pty/--pipe/--wait,
    # no terminal descriptors in the service or ExecStopPost.
    ssh.command("/usr/bin/systemd-run", "--system", "--unit="+unit(base, probe),
                "--service-type=exec", "--collect", "--slice=system.slice",
                "--property=User=root", "--property=Group=root",
                "--property=StandardInput=null", "--property=StandardOutput=journal",
                "--property=StandardError=journal",
                f"--property=RuntimeMaxSec={PROBE_SECONDS if probe else TRIAL_SECONDS}s",
                f"--property=TimeoutStopSec={STOP_SECONDS}s", "--property=KillMode=control-group",
                "--property=SendSIGKILL=yes", "--property=Restart=no",
                "--property=ExecStopPost=/usr/bin/python3 -IB "+helper+" --recover",
                "/usr/bin/python3", "-IB", helper, "--trial")


def invocation(value):
    need(re.fullmatch("[0-9a-f]{32}", value) and value != "0"*32, "无法核验系统单元调用 ID")
    return value


def installed(run, source):
    need(os.getresuid() == os.getresgid() == (0, 0, 0) and Path(source) == run/"ssh_auth.py",
         "内部命令仅供系统管理器从事务私有副本执行")
    ssh.safe_path(run, directory=True)
    need(stat.S_IMODE(run.lstat().st_mode) == 0o700, "事务目录必须私有")
    for name in ("request", "ssh_auth.py", "ssh_evidence.py", "ssh_guard.py"):
        ssh.safe_path(run/name)


def managed(run, base, flag):
    """Used by BOTH ExecStart and ExecStopPost. Never need the controller to recover."""
    me = ssh.PROC/str(os.getpid())
    groups = (me/"cgroup").read_text().splitlines()
    probe = groups == ["0::/system.slice/"+unit(base, True)]
    need(probe or groups == ["0::/system.slice/"+base], "不是本事务的系统 cgroup")
    need(os.getppid() == 1 and ssh.args(os.getpid()) ==
         [b"/usr/bin/python3", b"-IB", os.fsencode(run/"ssh_auth.py"), flag.encode()]
         and os.path.samefile(me/"exe", "/usr/bin/python3"), "不是管理器启动的指定解释器及参数")
    return probe, invocation(os.environ.get("INVOCATION_ID", ""))


def headless():
    fds = [os.fstat(n) for n in (0, 1, 2)]
    streams = {f"{s.st_dev}:{s.st_ino}" for s in fds[1:]}
    need(not any(os.isatty(n) for n in (0, 1, 2)) and ssh.process(os.getpid())[1] == 0
         and stat.S_ISCHR(fds[0].st_mode) and fds[0].st_rdev == os.stat("/dev/null").st_rdev
         and all(stat.S_ISSOCK(s.st_mode) for s in fds[1:]) and os.environ.get("JOURNAL_STREAM") in streams,
         "没有独立的 null 输入及 journal 输出，或仍有关联终端")


def exec_matches(value, argv):
    # Reject multi-command lists, duplicate keys and unknown renderings.
    if not value.startswith("{ ") or not value.endswith(" }"):
        return False
    fields = {}
    for part in value[2:-2].split(" ; "):
        k, sep, v = part.partition("=")
        if not sep or k in fields or k not in {
                "path", "argv[]", "ignore_errors", "start_time", "stop_time", "pid", "code", "status"
        } or "{" in v or "}" in v:
            return False
        fields[k] = v
    return (fields.get("path"), fields.get("argv[]"), fields.get("ignore_errors")) == (
        argv[0], " ".join(argv), "no")


def attest(run, base, probe, inv):
    headless()
    name = unit(base, probe)
    expected = dict(Id=name, LoadState="loaded", ActiveState="active", SubState="running",
                    MainPID=str(os.getpid()), ControlGroup="/system.slice/"+name, InvocationID=inv,
                    Transient="yes", Type="exec", NeedDaemonReload="no", User="root", Group="root",
                    StandardInput="null", StandardOutput="journal", StandardError="journal",
                    RuntimeMaxUSec=f"{PROBE_SECONDS}s" if probe else "3min", RuntimeRandomizedExtraUSec="0",
                    TimeoutStopUSec="1min 30s", KillMode="control-group", SendSIGKILL="yes",
                    Restart="no", DropInPaths="")
    # Real systemctl show omits empty exec arrays (recorded on systemd 257); requiring
    # them made every attest fail. ExecStart and ExecStopPost must exist; any of these
    # optional hooks appearing would mean the unit definition is not the one we created.
    optional = ("ExecCondition", "ExecStartPre", "ExecStartPost", "ExecStop")
    fields = ssh.properties(ssh.CTL, "show", name, (*expected, "ExecStart", "ExecStopPost", *optional),
                            optional=optional)
    cmd = ["/usr/bin/python3", "-IB", str(run/"ssh_auth.py")]
    need(all(fields[k] == v for k, v in expected.items())
         and not set(optional).intersection(fields)
         and exec_matches(fields["ExecStart"], [*cmd, "--trial"])
         and exec_matches(fields["ExecStopPost"], [*cmd, "--recover"]), "独立监护的身份、命令、I/O 或期限不符")


def send(run, name, value):
    # Single writer per mailbox in the new private transaction. Readers must
    # never see a partially written PID/receipt, including after SIGKILL.
    dest = run/name
    need(not os.path.lexists(dest), "重复事务消息: "+name)
    stage = run/("."+name+".new")
    with stage.open("x") as f:
        f.write(value)
    stage.rename(dest)


def receive(run, names, timeout, check=None):
    until = time.monotonic()+timeout
    while time.monotonic() < until:
        if check:
            check()
        if (run/"recovery-error").exists():
            raise Refused("恢复未核验："+(run/"recovery-error").read_text())
        for name in names:
            if (run/name).is_file():
                return name, (run/name).read_text()
        time.sleep(0.1)
    raise Refused("等待事务超时: "+"/".join(names))


@contextmanager
def watch(run, controller):
    # The publisher watches the original PID without PID-reuse races. The
    # recovery entry does NOT open this pidfd or consult the terminal/mailbox.
    pid, start = controller
    fd = os.pidfd_open(pid)
    try:
        need(ssh.process(pid)[2] == start, "控制进程身份已变化")
        poll = select.poll()
        poll.register(fd, select.POLLIN)

        def check():
            need(not poll.poll(0) and not (run/"cancel").exists(), "控制端已退出或取消")
        check()
        yield check
    finally:
        os.close(fd)
