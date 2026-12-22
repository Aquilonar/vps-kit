"""Offline only. Run as an ordinary user in a temporary checkout. Never start a listener."""
from contextlib import ExitStack, redirect_stderr, redirect_stdout
import errno
import io
import ipaddress
import json
import os
import re
import select
from pathlib import Path
import pty
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import traceback
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT/"lib"))
import ssh_auth as a
from ssh_auth import guard, ssh

LIVE = "1" * 32
PROBE = "2" * 32
HEADLESS = guard.headless
IDENTITY = [200, 1, "a"*32]
BOOT = "b"*32
KEY = "A"*43
OPTIONAL_EXEC = ("ExecCondition", "ExecStartPre", "ExecStartPost", "ExecStop")
CTX = "user=alice,host=192.0.2.9,addr=192.0.2.9,laddr=192.0.2.10,lport=22"
DROP = "Include {dir}/*.conf\nUsePAM yes\nPasswordAuthentication yes\nKbdInteractiveAuthentication yes\n"
BASE = ("usepam yes\nusedns no\npermitemptypasswords no\nhostbasedauthentication no\n"
        "gssapiauthentication no\nauthenticationmethods any\npubkeyauthentication yes\n")


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)


def proc(root, pid, parent, image, started, argv, tty=0):
    p = root/str(pid)
    p.mkdir()
    fields = ["S", str(parent), str(pid), str(pid), str(tty), str(pid)] + ["0"]*13 + [str(started)]
    put(p/"stat", f"{pid} (test comm) " + " ".join(fields))
    put(p/"status", "Uid:\t0\t0\t0\t0\nCapEff:\t0000000000200022\n")
    put(p/"loginuid", "1000\n")
    (p/"cmdline").write_bytes(argv + b"\0")
    (p/"exe").symlink_to(image)
    (p/"fd").mkdir()


class Fixture(unittest.TestCase):
    def mock(self, module, attr, **args):
        p = patch.object(module, attr, **args)
        self.addCleanup(p.stop)
        return p.start()

    def bind(self, module, attr, value):
        p = patch.object(module, attr, value)
        self.addCleanup(p.stop)
        p.start()

    def setUp(self):
        self.assertNotEqual(os.geteuid(), 0, "仅允许非特权 fixture")
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        self.addCleanup(os.umask, os.umask(0o077))
        self.etc, self.run, self.proc = self.root/"etc/ssh", self.root/"run/auth", self.root/"proc"
        self.dir = self.etc/"sshd_config.d"
        self.dir.mkdir(parents=True)
        self.run.parent.mkdir()
        self.main = self.etc/"sshd_config"
        self.raw = DROP.format(dir=self.dir)
        put(self.main, self.raw)
        for key, value in dict(RUN=self.run, MAIN=self.main, DIR=self.dir, INCLUDE=str(self.dir/"*.conf")).items():
            self.bind(a, key, value)
        self.bind(ssh, "PROC", self.proc)
        put(self.proc/"sys/kernel/random/boot_id", BOOT)
        self.logs = {}
        self.now = 103_000_000
        self.mock(ssh, "fence", side_effect=self.fence)
        self.copy_proc_stat(os.getpid())
        self.add_connection(301, 302, 1031, 100, 44001)
        self.add_connection(401, 402, 1041, 115, 44002)
        self.mock(ssh, "daemon", return_value=IDENTITY.copy())
        self.master = self.mock(ssh, "only_one_master")
        self.mock(ssh, "can_signal")
        self.console = self.mock(ssh, "console")
        self.mock(ssh, "safe_path")  # fixture tree belongs to *this user*, no root chown
        self.mock(ssh, "same_host", return_value=True)
        self.bind(ssh, "PASSWD", self.root/"passwd")
        put(ssh.PASSWD, "root:x:0:0::/root:/bin/bash\nalice:x:1000:1000::/home/alice:/bin/bash\n")
        self.bind(a, "PAM", self.root/"pam.d")
        common = ("common-auth", "common-account", "common-session", "common-password")
        put(a.PAM/"sshd","".join("@include "+f+"\n" for f in common))
        put(a.PAM/common[0],"auth [success=1 default=ignore] pam_unix.so nullok\n"
            "auth requisite pam_deny.so\nauth required pam_permit.so\n")
        for f in common[1:]:
            put(a.PAM/f,f.split("-")[1]+" required pam_unix.so\n")
        self.listener = self.mock(ssh, "listeners", return_value={"123"})
        self.release = self.mock(a.platform, "freedesktop_os_release", return_value={"ID":"debian", "VERSION_ID":"12"})
        self.overrides = {}
        self.headless = self.mock(guard, "headless")  # real fd checks in detached actor
        self.cmd = self.mock(ssh, "command", side_effect=self.command)
        self.managers = []
        self.failure = None
        self.real_reload_listener = ssh.reload_listener
        self.reload = self.mock(ssh, "reload_listener", side_effect=self.signal)
        self.shells = self.mock(a, "shell_pid", side_effect=self.shell)
        self.primary = ssh.proof(302, "alice", IDENTITY, (90_000_000,)*2)
        self.s = dict(tag="c"*24, user="alice", daemon=IDENTITY.copy(), source=a.digest(self.raw),
                      pre_fence=[90_000_000]*2, pam=a.pam_signature(), first=self.primary,
                      before=a.digest(a.effective(self.main, CTX)),
                      controller=[os.getpid(), ssh.process(os.getpid())[2]])

    @property
    def reloads(self):
        path = self.root/"reloads"
        return path.read_text().splitlines() if path.exists() else []

    def fence(self):
        now = 117_000_000 if self.now == 110_000_000 and (self.run/"answer").exists() else self.now
        return now, now

    def copy_proc_stat(self, pid):
        put(self.proc/str(pid)/"stat", Path(f"/proc/{pid}/stat").read_text())

    def add_connection(self, monitor, shell, ino, born, port):
        hz = os.sysconf("SC_CLK_TCK")
        proc(self.proc, monitor, IDENTITY[0], ssh.SSHD, born*hz, b"sshd: alice [priv]")
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        proc(self.proc, shell, monitor, "/usr/bin/bash", (born+1)*hz, b"-bash", os.fstat(slave).st_rdev)
        for n in (0,1,2):
            (self.proc/str(shell)/"fd"/str(n)).symlink_to(os.ttyname(slave))
        (self.proc/str(monitor)/"fd/7").symlink_to(f"socket:[{ino}]")
        path = self.proc/"net/tcp"
        if not path.exists():
            put(path, "header\n")
        def ip(value):
            return f"{struct.unpack('=I', ipaddress.ip_address(value).packed)[0]:08X}"
        with path.open("a") as out:
            out.write(f"1: {ip('192.0.2.10')}:0016 {ip('192.0.2.9')}:{port:04X} 01 0 0 0 0 0 {ino}\n")
        self.logs[monitor] = dict(_UID="0", _PID=str(monitor), _EXE=ssh.SSHD, _TRANSPORT="syslog",
                                  _SYSTEMD_UNIT="ssh.service", _BOOT_ID=BOOT, _SYSTEMD_INVOCATION_ID=IDENTITY[2],
                                  __MONOTONIC_TIMESTAMP=str((born+1)*1_000_000),
                                  MESSAGE=f"Accepted publickey for alice from 192.0.2.9 port {port} ssh2: ED25519 SHA256:{KEY}")

    def command(self, *args, **kwargs):
        if args[0] == "/usr/bin/systemd-run":
            self.assert_launch(args)
            self.managers.append(self.fork(lambda: self.simulate_manager("-probe.service" in args[2])))
            return ""
        if args[0] == "/usr/bin/systemctl":
            name = args[2]
            fields = self.unit_fields(name)
            self.assertEqual(args[:2], ("/usr/bin/systemctl","show"))
            self.assertEqual(args[3:5], ("--no-pager","--all"))
            requested = {"--property="+k for k in fields} | {"--property="+k for k in OPTIONAL_EXEC}
            self.assertEqual(set(args[5:]), requested)
            self.assertEqual(len(args[5:]), len(requested))
            return "".join(f"{key}={value}\n" for key,value in fields.items())
        if args[0] == "/usr/bin/journalctl":
            pid = int(next(v[5:] for v in args if v.startswith("_PID=")))
            self.assertIn("_EXE=/usr/sbin/sshd", args)
            self.assertIn("_SYSTEMD_INVOCATION_ID="+IDENTITY[2], args)
            row = self.logs[pid].copy()
            if pid == 401 and self.failure == "wrong-account":
                row["MESSAGE"] = row["MESSAGE"].replace("alice", "mallory")
            if pid == 401 and self.failure == "other-key":
                row["MESSAGE"] = row["MESSAGE"].replace(KEY, "B"*43)
            return json.dumps(row)
        if args[0] == "/usr/bin/systemd-detect-virt":
            self.assertEqual(kwargs["codes"],(1,))
            return "none\n"
        if args[0] == "/usr/bin/findmnt":
            return "/run tmpfs"
        self.assertEqual(args[0], ssh.SSHD)  # all sshd invocations must be config tests only
        file = Path(args[3])
        self.assertTrue(file.is_relative_to(self.root))
        if args[1] == "-t":
            self.assertEqual(args, (ssh.SSHD,"-t","-f",str(file)))
            if self.failure == "syntax" and file.name == "candidate":
                raise a.Refused("mock sshd -t 非零")
            return ""
        self.assertEqual(args, (ssh.SSHD, "-T", "-f", str(file), "-C", CTX))
        def flatten(path):
            for line in path.read_text().splitlines():
                if line.startswith("Include "):
                    item = Path(line.split()[1])
                    self.assertTrue(item.is_relative_to(self.root))
                    for f in sorted(item.parent.glob(item.name)):
                        yield from flatten(f)
                else:
                    yield line.lower()
        values = {}
        for line in flatten(file):
            if line and not line.startswith("#"):
                k, v = line.split(maxsplit=1)
                values.setdefault(k,v)
        output = BASE + "".join(k+" "+values.get(k, "yes")+"\n" for k in ("passwordauthentication","kbdinteractiveauthentication"))
        if self.failure == "context" and file.name == "candidate" and "passwordauthentication no" in output:
            return output.replace("authenticationmethods any","authenticationmethods publickey,password")
        if file == self.main and ((self.failure == "live-validate" and (self.dir/a.TRIAL).exists()) or
                                   (self.failure == "late-validate" and (self.dir/a.FINAL).exists())):
            return output.replace("passwordauthentication no", "passwordauthentication yes")
        return output

    def unit_fields(self, name):
        probe = name.endswith("-probe.service")
        values = dict(Id=name, LoadState="loaded", ActiveState="active", SubState="running", MainPID=str(os.getpid()),
                      ControlGroup="/system.slice/"+name, InvocationID=PROBE if probe else LIVE,
                      Transient="yes", Type="exec", NeedDaemonReload="no", User="root", Group="root",
                      StandardInput="null", StandardOutput="journal", StandardError="journal", DropInPaths="",
                      RuntimeMaxUSec="12s" if probe else "3min", RuntimeRandomizedExtraUSec="0",
                      TimeoutStopUSec="1min 30s", KillMode="control-group", SendSIGKILL="yes",
                      Restart="no")
        # systemd 257 omits empty ExecCondition/ExecStartPre/ExecStartPost/ExecStop from
        # `systemctl show`; the mock does the same so a key-set assertion cannot hide it.
        for key, flag in (("ExecStart","--trial"),("ExecStopPost","--recover")):
            values[key] = ("{ path=/usr/bin/python3 ; argv[]=/usr/bin/python3 -IB "
                           f"{self.run}/ssh_auth.py {flag} ; ignore_errors=no ; start_time=[n/a]"
                           " ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }")
        return {**values, **self.overrides}

    def assert_launch(self, args):
        s = json.loads((self.run/"request").read_text())
        prefix = "vpskit-ssh-auth-"+s["tag"]
        probe = args[2] == "--unit="+prefix+"-probe.service"
        helper = str(self.run/"ssh_auth.py")
        self.assertEqual(args, (
            "/usr/bin/systemd-run", "--system", "--unit="+prefix+("-probe.service" if probe else ".service"),
            "--service-type=exec", "--collect", "--slice=system.slice",
            "--property=User=root", "--property=Group=root", "--property=StandardInput=null",
            "--property=StandardOutput=journal", "--property=StandardError=journal",
            "--property=RuntimeMaxSec="+("12s" if probe else "180s"), "--property=TimeoutStopSec=90s",
            "--property=KillMode=control-group", "--property=SendSIGKILL=yes", "--property=Restart=no",
            "--property=ExecStopPost=/usr/bin/python3 -IB "+helper+" --recover",
            "/usr/bin/python3", "-IB", helper, "--trial"))

    def signal(self, identity, ctx):
        self.assertEqual(identity, IDENTITY)
        self.assertEqual(ctx, CTX)
        trial = (self.dir/a.TRIAL).is_file()
        with (self.root/"reloads").open("a") as out:
            out.write("trial\n" if trial else "original\n")
        if trial and self.failure == "reload" or not trial and self.failure == "rollback":
            raise a.Refused("重载未确认")
        self.now = 110_000_000 if trial else 120_000_000

    def shell(self, prompt, timeout=180):
        if "重载已核验" not in prompt:
            self.now = 103_000_000
            return 302
        return 402

    def request(self):
        for name in ("ssh_auth.py","ssh_evidence.py","ssh_guard.py"):
            put(self.run/name, "# test uses the loaded module\n")
        put(self.run/"request", json.dumps(self.s))

    def entry(self, flag, probe=False, status=("success","exited","0")):
        # Keep the actual restricted entry point, including cgroup, argv, interpreter,
        # invocation and state validation. Only supply manager identity in a fake proc tree.
        req = json.loads((self.run/"request").read_text())
        unit = "vpskit-ssh-auth-"+req["tag"]+("-probe.service" if probe else ".service")
        p = self.proc/str(os.getpid())
        self.copy_proc_stat(os.getpid())
        put(p/"cgroup", f"0::/system.slice/{unit}\n")
        helper = self.run/"ssh_auth.py"
        (p/"cmdline").write_bytes(b"\0".join((b"/usr/bin/python3", b"-IB", os.fsencode(helper), flag.encode()))+b"\0")
        (p/"exe").unlink(missing_ok=True)
        (p/"exe").symlink_to("/usr/bin/python3")
        env = dict(zip(("SERVICE_RESULT", "EXIT_CODE", "EXIT_STATUS"), status))
        env["INVOCATION_ID"] = PROBE if probe else LIVE
        with patch.object(a,"__file__",str(helper)), patch.dict(os.environ,env), \
             patch.object(os,"getppid",return_value=1), \
             patch.object(os,"getresuid",return_value=(0,0,0)), patch.object(os,"getresgid",return_value=(0,0,0)):
            a.main([flag])

    def unit(self):
        # Logic fixtures only: exercise the trial with an injected console answer.
        # Always route recovery through the real restricted entry. Process lifetime
        # and detached I/O tests below do not stub the mailbox or headless check.
        self.request()
        put(self.run/"armed", LIVE)
        def answer(run, names, timeout, check):
            self.assertEqual(names, ("answer",))
            if self.failure in ("timeout","rollback","collision"):
                if self.failure == "collision":
                    put(self.dir/a.FINAL, "# user file\n")
                raise a.Cancelled("取消或超时")
            value = LIVE+" "+("302" if self.failure == "stale" else "402")
            guard.send(run,"answer",value)
            return "answer",value
        try:
            with patch.object(guard,"receive",side_effect=answer):
                a.trial(self.s, LIVE, lambda: None)
        except BaseException:
            self.entry("--recover", status=("exit-code","exited","1"))
            raise
        else:
            self.entry("--recover")

    def fork(self, target):
        pid = os.fork()
        if pid:
            return pid
        try:
            target()
        except BaseException:
            with (self.root/"actor-errors").open("a") as out:
                traceback.print_exc(file=out)
            os._exit(1)
        os._exit(0)

    def wait_pid(self, pid, timeout=6):
        until = time.monotonic()+timeout
        while time.monotonic() < until:
            child, status = os.waitpid(pid, os.WNOHANG)
            if child:
                return os.waitstatus_to_exitcode(status)
            time.sleep(0.01)
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid,0)
        self.fail(f"fixture actor {pid} timed out")

    def actor(self, flag, probe=False, status=("success","exited","0"), close_fd=None):
        def run():
            if close_fd is not None:
                os.close(close_fd)
            os.setsid()
            # No listener: this local socketpair stands in for the journal stream.
            out, peer = socket.socketpair()
            with out, peer, open(os.devnull,"rb") as null:
                os.dup2(null.fileno(),0)
                for n in (1,2):
                    os.dup2(out.fileno(),n)
                st = os.fstat(1)
                os.environ["JOURNAL_STREAM"] = f"{st.st_dev}:{st.st_ino}"
                with patch.object(guard,"headless",HEADLESS):
                    self.entry(flag, probe, status)
        return self.fork(run)

    def simulate_manager(self, probe):
        # systemd-run has already returned in the controller. This stand-in
        # sets its own deadline and starts a distinct process for ExecStopPost.
        self.now = 103_000_000
        pid = self.actor("--trial", probe)
        if probe:
            try:
                guard.receive(self.run,("probe-armed",),3)
            finally:
                os.kill(pid,signal.SIGTERM)
                code = self.wait_pid(pid)
            self.assertEqual(code, -signal.SIGTERM)
            status = ("timeout","killed","TERM")
        else:
            code = self.wait_pid(pid)
            status = ("success" if code == 0 else "exit-code", "exited",str(code))
        self.assertEqual(self.wait_pid(self.actor("--recover", probe, status)),0)

    def test_debian_full_entry(self):
        self.full_entry()

    def test_ubuntu_service_full_entry(self):
        self.release.return_value = {"ID":"ubuntu", "VERSION_ID":"24.04"}
        self.full_entry()

    def full_entry(self):
        self.now = 90_000_000
        self.mock(a, "ask", side_effect=["alice", "DISABLE alice"])
        launched = []
        def monitor(*args, **kwargs):
            if args[0] == "/usr/bin/systemd-run":
                launched.append(args[2])
                self.s = json.loads((self.run/"request").read_text())
            return self.command(*args,**kwargs)
        self.cmd.side_effect = monitor
        try:
            with redirect_stdout(io.StringIO()) as out:
                a.apply()
        finally:
            for pid in self.managers:
                self.assertEqual(self.wait_pid(pid),0)
        self.assertEqual(launched, ["--unit=vpskit-ssh-auth-"+self.s["tag"]+"-probe.service",
                                    "--unit=vpskit-ssh-auth-"+self.s["tag"]+".service"])
        self.assertIn("已持久保存", out.getvalue())
        self.assertEqual(self.reloads, ["trial"])
        self.assertEqual(self.dir.joinpath(a.FINAL).read_text(), a.contents(self.s,a.FINAL))
        self.assertEqual(list(self.dir.iterdir()), [self.dir/a.FINAL])
        self.assertEqual(self.raw, self.main.read_text())
        self.assertFalse(self.run.exists())

    def failure_case(self, mode, expected, reloads):
        self.run.mkdir()
        self.failure = mode
        with self.assertRaises((a.Cancelled, a.Refused)):
            self.unit()
        self.assertEqual(self.reloads, reloads)
        self.assertEqual((self.run/"result").read_text(), LIVE+" "+expected)
        self.assertEqual(list(self.dir.iterdir()), [])
        self.assertEqual(self.main.read_text(), self.raw)

    def test_present_exec_hook_is_rejected(self):
        # The unit we create has no ExecStop; if the property appears, identity is not ours.
        self.run.mkdir()
        self.request()
        self.overrides = {"ExecStop": "{ path=/bin/sh ; argv[]=/bin/sh -c true ; ignore_errors=no ; pid=0 }"}
        with self.assertRaisesRegex(a.Refused,"独立监护"):
            self.entry("--trial")
        self.assertFalse(any(self.dir.iterdir()))

    def test_discard_unpublished_requires_no_publication_trace(self):
        self.run.mkdir()
        put(self.run/"request", json.dumps({**self.s,"controller":[999999,1]}))
        for name in ("ssh_auth.py","ssh_evidence.py","ssh_guard.py"):
            put(self.run/name,"# test\n")
        put(self.run/"recovery-error","prior failure\n")
        self.assertTrue(a.discard_unpublished())
        self.assertFalse(self.run.exists())
        # A live controller is an active transaction and must never be removed.
        self.run.mkdir()
        put(self.run/"request", json.dumps(self.s))
        put(self.run/"ssh_auth.py","# test\n")
        with self.assertRaisesRegex(a.Refused,"活动事务"):
            a.discard_unpublished()
        self.assertTrue(self.run.exists())
        # Any receipt or baseline means publication may have happened.
        put(self.run/"request", json.dumps({**self.s,"controller":[999999,1]}))
        put(self.run/"baseline", a.digest("x"))
        with self.assertRaisesRegex(a.Refused,"发布痕迹"):
            a.discard_unpublished()
        self.assertTrue((self.run/"baseline").is_file())

    def test_discard_unpublished_cli_never_reports_false_success(self):
        # --discard-unpublished is the step RECOVERY tells the operator to run, so a
        # success receipt may only follow a verified removal.
        self.mock(os, "getuid", return_value=0)
        self.mock(os, "geteuid", return_value=0)
        with self.assertRaisesRegex(a.Refused, "没有前次事务目录"), \
             redirect_stdout(io.StringIO()) as out:
            a.main(["--discard-unpublished"])
        self.assertNotIn("已确认无发布痕迹并清理", out.getvalue())
        # An unreadable request cannot be verified: refuse and keep every file.
        self.run.mkdir()
        put(self.run/"request", "{not json")
        put(self.run/"ssh_auth.py", "# copy\n")
        with self.assertRaisesRegex(a.Refused, "无法确认未发布或清理失败"), \
             redirect_stdout(io.StringIO()) as out:
            a.main(["--discard-unpublished"])
        self.assertNotIn("已确认无发布痕迹并清理", out.getvalue())
        self.assertEqual(sorted(p.name for p in self.run.iterdir()), ["request", "ssh_auth.py"])
        # Only a verified pre-publication attempt is removed, and only with a receipt.
        put(self.run/"request", json.dumps({**self.s, "controller": [999999, 1]}))
        with redirect_stdout(io.StringIO()) as out:
            a.main(["--discard-unpublished"])
        self.assertIn("已确认无发布痕迹并清理", out.getvalue())
        self.assertFalse(self.run.exists())

    def test_discard_unpublished_cli_refuses_live_controller(self):
        # The controller PID/starttime in self.s belongs to this fixture process, so the
        # transaction is still active: the CLI must refuse and keep every file.
        self.run.mkdir()
        put(self.run/"request", json.dumps(self.s))
        put(self.run/"ssh_auth.py", "# copy\n")
        self.mock(os, "getuid", return_value=0)
        self.mock(os, "geteuid", return_value=0)
        with self.assertRaisesRegex(a.Refused, "活动事务"), \
             redirect_stdout(io.StringIO()) as out:
            a.main(["--discard-unpublished"])
        self.assertNotIn("已确认无发布痕迹并清理", out.getvalue())
        self.assertEqual(sorted(p.name for p in self.run.iterdir()), ["request", "ssh_auth.py"])

    def test_denied_first_link_is_unchanged(self):
        self.run.mkdir()
        link = self.mock(os, "link", side_effect=PermissionError(errno.EACCES, "fixture"))
        with self.assertRaises(PermissionError):
            self.unit()
        anchor, runtime, _ = a.paths(self.s)
        link.assert_called_once_with(anchor/a.TRIAL, self.dir/a.TRIAL)
        self.assertTrue((self.run/"baseline").is_file())
        self.assertEqual((self.run/"result").read_text(), LIVE+" unchanged")
        self.assertFalse(runtime.parent.exists())
        self.assertFalse(any(self.dir.iterdir()))
        self.assertEqual(self.main.read_text(), self.raw)
        self.assertEqual(self.reloads, [])

    def test_ambiguous_link_error_with_no_visible_dropin_still_recovers(self):
        self.run.mkdir()
        link = os.link

        def publish_then_fail(src, dst):
            self.assertEqual(dst, self.dir/a.TRIAL)
            link(src, dst)
            dst.unlink()
            raise OSError(errno.EIO, "fixture: publication cannot be ruled out")

        self.mock(os, "link", side_effect=publish_then_fail)
        with self.assertRaises(OSError):
            self.unit()
        self.assertEqual((self.run/"result").read_text(), LIVE+" restored")
        self.assertEqual(self.reloads, ["original"])
        self.assertFalse(any(self.dir.iterdir()))

    def test_denial_with_listener_drift_still_recovers(self):
        self.run.mkdir()

        def denied(src, dst):
            self.listener.return_value = {"456"}
            raise PermissionError(errno.EACCES, "fixture")

        self.mock(os, "link", side_effect=denied)
        with self.assertRaises(PermissionError):
            self.unit()
        self.assertEqual((self.run/"result").read_text(), LIVE+" restored")
        self.assertEqual(self.reloads, ["original"])
        self.assertFalse(any(self.dir.iterdir()))

    def test_denial_with_config_drift_keeps_diagnostics(self):
        self.run.mkdir()
        changed = self.raw+"# external edit\n"

        def denied(src, dst):
            put(self.main, changed)
            raise PermissionError(errno.EACCES, "fixture")

        self.mock(os, "link", side_effect=denied)
        with self.assertRaisesRegex(a.Refused, "实际目标配置与暂存验证不符"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual(self.main.read_text(), changed)
        self.assertEqual(self.reloads, [])
        self.assertTrue((self.run/"recovery-error").is_file())
        self.assertFalse((self.run/"result").exists())

    def test_missing_denial_evidence_still_recovers(self):
        self.run.mkdir()
        self.mock(os, "link", side_effect=PermissionError(errno.EACCES, "fixture"))
        send = guard.send

        def interrupted(run, name, value):
            if name == a.LINK_DENIED:
                raise OSError(errno.ENOSPC, "fixture: denial receipt not recorded")
            send(run, name, value)

        self.mock(guard, "send", side_effect=interrupted)
        with self.assertRaisesRegex(OSError, "denial receipt not recorded"):
            self.unit()
        self.assertEqual((self.run/"result").read_text(), LIVE+" restored")
        self.assertEqual(self.reloads, ["original"])
        self.assertFalse(any(self.dir.iterdir()))

    def test_missing_baseline_with_published_trial_is_not_unchanged(self):
        self.run.mkdir()

        def lost_baseline(identity, ctx):
            self.signal(identity, ctx)
            (self.run/"baseline").unlink()
            raise a.Refused("fixture: baseline lost after publication")

        self.reload.side_effect = lost_baseline
        with self.assertRaisesRegex(a.Refused, "缺少恢复基线"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual(self.reloads, ["trial"])
        self.assertTrue((self.run/"recovery-error").is_file())
        self.assertFalse((self.run/"result").exists())

    def fail_policy_unlink(self):
        _, runtime, _ = a.paths(self.s)
        unlink = Path.unlink

        def incomplete(path, missing_ok=False):
            if path == runtime:
                raise OSError(errno.EIO, "fixture: policy unlink failed", str(path))
            unlink(path, missing_ok=missing_ok)

        self.mock(Path, "unlink", side_effect=incomplete, autospec=True)
        return runtime

    def assert_policy_cleanup_failed(self, runtime):
        self.assertEqual(runtime.read_text(), a.contents(self.s, a.FINAL))
        self.assertFalse((self.run/"result").exists())
        diagnostic = (self.run/"recovery-error").read_text()
        self.assertIn("policy unlink failed", diagnostic)
        return diagnostic

    def test_policy_unlink_failure_does_not_skip_restoring_listener(self):
        self.run.mkdir()
        self.failure = "timeout"
        runtime = self.fail_policy_unlink()
        with self.assertRaises(OSError) as err, redirect_stderr(io.StringIO()) as log:
            self.unit()
        self.assertEqual(err.exception.errno, errno.EIO)
        self.assertIn("policy unlink failed", log.getvalue())
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertFalse((self.dir/a.FINAL).exists())
        self.assertEqual(self.reloads, ["trial", "original"])
        self.assert_policy_cleanup_failed(runtime)

    def test_policy_unlink_failure_with_config_drift_does_not_reload(self):
        self.run.mkdir()
        runtime = self.fail_policy_unlink()
        changed = self.raw+"# external edit\n"

        def drift(identity, ctx):
            self.signal(identity, ctx)
            put(self.main, changed)

        self.reload.side_effect = drift
        with self.assertRaisesRegex(a.Refused, "实际目标配置与暂存验证不符"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual(self.main.read_text(), changed)
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertEqual(self.reloads, ["trial"])
        self.assertIn("实际目标配置与暂存验证不符", self.assert_policy_cleanup_failed(runtime))

    def test_policy_unlink_failure_with_daemon_drift_does_not_signal(self):
        self.run.mkdir()
        self.failure = "timeout"
        runtime = self.fail_policy_unlink()

        def guarded_reload(identity, ctx):
            if (self.dir/a.TRIAL).exists():
                self.signal(identity, ctx)
                ssh.daemon.return_value = [201, *IDENTITY[1:]]
            else:
                self.real_reload_listener(identity, ctx)

        self.reload.side_effect = guarded_reload
        self.mock(os, "pidfd_open", side_effect=lambda pid: os.open(os.devnull, os.O_RDONLY))
        hup = self.mock(signal, "pidfd_send_signal", side_effect=AssertionError("unexpected signal"))
        with self.assertRaisesRegex(a.Refused, "主进程已变化"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertEqual(self.reloads, ["trial"])
        hup.assert_not_called()
        self.assertIn("主进程已变化", self.assert_policy_cleanup_failed(runtime))

    def test_policy_unlink_failure_preserves_foreign_dropin(self):
        self.run.mkdir()
        self.failure = "collision"
        runtime = self.fail_policy_unlink()
        with self.assertRaisesRegex(a.Refused, "非本事务文件"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual((self.dir/a.FINAL).read_text(), "# user file\n")
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertEqual(self.reloads, ["trial"])
        self.assertIn("非本事务文件", self.assert_policy_cleanup_failed(runtime))

    def test_policy_unlink_failure_after_denied_link_does_not_reload(self):
        self.run.mkdir()
        runtime = self.fail_policy_unlink()
        self.mock(os, "link", side_effect=PermissionError(errno.EACCES, "fixture"))
        with self.assertRaisesRegex(OSError, "policy unlink failed"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertTrue((self.run/a.LINK_DENIED).is_file())
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertFalse((self.dir/a.FINAL).exists())
        self.assertEqual(self.reloads, [])
        self.assert_policy_cleanup_failed(runtime)

    def test_policy_unlink_failure_after_commit_keeps_final(self):
        self.run.mkdir()
        runtime = self.fail_policy_unlink()
        with self.assertRaisesRegex(OSError, "policy unlink failed"), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual((self.run/"commit").read_text(), LIVE)
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertEqual((self.dir/a.FINAL).read_text(), a.contents(self.s, a.FINAL))
        self.assertEqual(self.reloads, ["trial"])
        self.assert_policy_cleanup_failed(runtime)

    def test_scratch_cleanup_failure_does_not_skip_restoring_listener(self):
        self.run.mkdir()
        self.failure = "timeout"
        _, runtime, _ = a.paths(self.s)
        rmdir = Path.rmdir

        def incomplete(path):
            if path == runtime.parent:
                raise OSError(errno.ENOTEMPTY, "fixture: scratch directory not cleaned")
            rmdir(path)

        self.mock(Path, "rmdir", side_effect=incomplete, autospec=True)
        with self.assertRaises(OSError) as err, redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual(err.exception.errno, errno.ENOTEMPTY)
        self.assertFalse(runtime.exists())
        self.assertTrue(runtime.parent.is_dir())
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertEqual(self.reloads, ["trial", "original"])
        self.assertIn("scratch directory not cleaned", (self.run/"recovery-error").read_text())
        self.assertFalse((self.run/"result").exists())

    def test_bad_syntax(self): self.failure_case("syntax", "unchanged", [])
    def test_effective_mismatch(self): self.failure_case("context", "unchanged", [])
    def test_live_validation_failure(self): self.failure_case("live-validate", "restored", ["original"])
    def test_final_validation_failure(self): self.failure_case("late-validate", "restored", ["trial","original"])
    def test_reload_failure(self): self.failure_case("reload", "restored", ["trial","original"])
    def test_old_connection(self): self.failure_case("stale", "restored", ["trial","original"])
    def test_wrong_account(self): self.failure_case("wrong-account", "restored", ["trial","original"])
    def test_different_key(self): self.failure_case("other-key", "restored", ["trial","original"])
    def test_timeout(self): self.failure_case("timeout", "restored", ["trial","original"])

    def test_rollback_failed(self):
        self.run.mkdir()
        self.failure = "rollback"
        with self.assertRaisesRegex(a.Refused, "重载未确认"), redirect_stderr(io.StringIO()) as err:
            self.unit()
        self.assertIn("回滚/收尾未核验",err.getvalue())
        self.assertIn("保留控制台",(self.run/"recovery-error").read_text())
        self.assertEqual(self.reloads, ["trial", "original"])
        self.assertFalse((self.run/"result").exists())
        self.assertTrue((self.run/"baseline").exists())  # preserve diagnostics, do not claim restoration
        self.assertFalse((self.dir/a.TRIAL).exists())

    def test_foreign_file_preserved(self):
        self.run.mkdir()
        self.failure = "collision"
        with self.assertRaises(a.Refused), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual((self.dir/a.FINAL).read_text(), "# user file\n")
        self.assertFalse((self.dir/a.TRIAL).exists())
        self.assertFalse((self.run/"result").exists())

    def test_publish_never_clobbers(self):
        self.run.mkdir()
        link=os.link
        def conflict(src,dst):
            if dst == self.dir/a.FINAL:
                put(dst, "existing user file")
            link(src,dst)
        self.mock(os,"link",side_effect=conflict)
        with self.assertRaises(a.Refused), redirect_stderr(io.StringIO()):
            self.unit()
        self.assertEqual((self.dir/a.FINAL).read_text(), "existing user file")
        self.assertFalse((self.run/"commit").exists())

    def test_unarmed(self):
        self.run.mkdir()
        self.request()
        before = set(self.run.iterdir())
        for name,value in (("ExecStart",""),("ExecStopPost",""),("RuntimeMaxUSec","infinity"),("MainPID","1"),
                           ("StandardInput","tty"),("StandardOutput","inherit"),("StandardError","inherit"),
                           ("TimeoutStopUSec","infinity"),("RuntimeRandomizedExtraUSec","20s"),
                           ("InvocationID",PROBE),("KillMode","process")):
            self.overrides = {name:value}
            with self.subTest(name=name), self.assertRaisesRegex(a.Refused,"独立监护"):
                self.entry("--trial")
            self.assertEqual(set(self.run.iterdir()), before)
            self.assertFalse(any(self.dir.iterdir()))
        self.assertEqual(self.reloads, [])

    def test_probe_required(self):
        self.run.mkdir()
        self.request()
        put(self.run/"probe-armed",PROBE)
        for receipt in ("",LIVE):
            put(self.run/"probe-ok",receipt)
            with self.assertRaisesRegex(a.Refused,"超时恢复演练"):
                self.entry("--trial")
            self.assertFalse((self.run/"armed").exists())
            self.assertFalse(any(self.dir.iterdir()))
        # A normal probe exit is not evidence that the manager enforced a timeout.
        with self.assertRaisesRegex(a.Refused,"限时终止"):
            self.entry("--recover",probe=True)
        self.assertTrue((self.run/"recovery-error").is_file())

    def test_wrong_recovery_invocation(self):
        self.run.mkdir()
        self.request()
        put(self.run/"armed",PROBE)
        with self.assertRaisesRegex(a.Refused,"不是已核验"):
            self.entry("--recover")
        self.assertFalse((self.run/"result").exists())
        self.assertFalse(self.reloads)

    def test_killed_publisher(self):
        self.detached_failure("sigkill")

    def test_kill_immediately_after_trial_link(self):
        self.detached_failure("after-trial")

    def test_control_pty_closed(self):
        self.detached_failure("pty-close")

    def test_manager_deadline(self):
        self.detached_failure("deadline")

    def test_kill_after_final_link_before_receipt(self):
        self.detached_failure("after-final")

    def detached_failure(self, event):
        self.run.mkdir()
        with ExitStack() as stack:
            master = None
            if event == "pty-close":
                controller, master = pty.fork()
                if controller == 0:
                    signal.signal(signal.SIGHUP, signal.SIG_DFL)
                    os.read(0,1)
                    os._exit(12)
                stack.callback(self.reap,controller)
                terminal = stack.enter_context(os.fdopen(master,"rb",buffering=0))
                self.copy_proc_stat(controller)
                self.s["controller"] = [controller, ssh.process(controller)[2]]
            elif event in ("after-trial", "after-final"):
                link = os.link
                published = self.dir/(a.TRIAL if event == "after-trial" else a.FINAL)
                def interrupt(src, dst):
                    link(src, dst)
                    if dst == published:
                        os.kill(os.getpid(),signal.SIGKILL)
                stack.enter_context(patch.object(os,"link",side_effect=interrupt))

            self.request()
            for item in ("probe-armed","probe-ok"):
                put(self.run/item,PROBE)  # probe protocol itself exercised in the full-entry test
            publisher = self.actor("--trial",close_fd=master)
            stack.callback(self.reap,publisher)
            self.assertEqual(guard.receive(self.run,("armed",),3),("armed",LIVE))
            guard.send(self.run,"go",LIVE)
            if event == "after-trial":
                self.assertEqual(self.wait_pid(publisher),-signal.SIGKILL)
                self.assertFalse((self.run/"prompt").exists())
            else:
                self.assertEqual(guard.receive(self.run,("prompt",),3),("prompt",LIVE))
            self.assertTrue((self.dir/a.TRIAL).is_file())
            self.assertFalse((self.dir/a.FINAL).exists(), "no persistent policy before new proof")

            if event == "pty-close":
                terminal.close()
                self.assertEqual(self.wait_pid(controller),-signal.SIGHUP)
                # The worker exits via pidfd detection. No cancel mailbox or terminal read.
                self.assertEqual(self.wait_pid(publisher),1)
                self.assertIn("控制端已退出",(self.root/"actor-errors").read_text())
                self.assertFalse((self.run/"cancel").exists())
                result = ("exit-code","exited","1")
            elif event == "deadline":
                # Advance a short fixture manager's deadline with the controller still alive.
                time.sleep(0.12)
                os.kill(publisher,signal.SIGTERM)
                self.assertEqual(self.wait_pid(publisher),-signal.SIGTERM)
                self.assertFalse((self.run/"answer").exists())
                result = ("timeout","killed","TERM")
            elif event == "after-trial":
                result = ("signal","killed","KILL")
            else:
                if event == "after-final":
                    guard.send(self.run,"answer",LIVE+" 402")
                else:
                    os.kill(publisher,signal.SIGKILL)
                self.assertEqual(self.wait_pid(publisher),-signal.SIGKILL)
                if event == "after-final":
                    self.assertTrue((self.dir/a.FINAL).is_file())
                result = ("signal","killed","KILL")
            self.assertFalse((self.run/"commit").exists())
            self.assertFalse((self.run/"result").exists())
            self.assertEqual(self.wait_pid(self.actor("--recover", status=result)),0)
            self.assertEqual((self.run/"result").read_text(), LIVE+" restored")
            self.assertEqual(self.reloads, ["original"] if event == "after-trial" else ["trial","original"])
            self.assertFalse(any(self.dir.iterdir()))

    @staticmethod
    def reap(pid):
        try:
            child, _ = os.waitpid(pid,os.WNOHANG)
            if not child:
                os.kill(pid,signal.SIGKILL)
                os.waitpid(pid,0)
        except (ChildProcessError, ProcessLookupError):
            pass

    def test_incomplete_receipt(self):
        self.now=90_000_000
        self.mock(a,"ask",side_effect=["alice","DISABLE alice"])
        self.mock(guard,"launch")
        def receive(run, names, timeout):
            if names == ("probe-ok",):
                put(run/"probe-armed",PROBE)
                put(run/"probe-ok",PROBE)
                return "probe-ok",PROBE
            if names == ("armed",):
                return "armed",LIVE
            return "result","commit"
        self.mock(guard,"receive",side_effect=receive)
        with self.assertRaisesRegex(a.Refused,"回执不完整"), redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            a.apply()
        self.assertTrue((self.run/"request").is_file())
        self.assertFalse(any(self.dir.iterdir()))

    def test_console_and_cancel(self):
        self.console.side_effect = a.Refused("无救援控制台")
        with self.assertRaises(a.Refused):
            a.apply()
        self.console.side_effect = None
        self.now = 90_000_000
        self.mock(a, "ask", side_effect=["alice", "y"])
        with self.assertRaises(a.Cancelled), redirect_stdout(io.StringIO()):
            a.apply()
        self.assertFalse(self.run.exists())
        self.assertFalse(list(self.dir.iterdir()))
        self.assertFalse(self.reloads)

    def test_unknown_config(self):
        for line in ("Match User alice", "Include /other/*", "AuthenticationMethods publickey,password",
                     "AuthenticationMethods publickey,keyboard-interactive", "ForceCommand /bin/false",
                     "PubkeyAuthentication no", "Include /etc/ssh/sshd_config.d/*.conf"):
            put(self.main,self.raw+line+"\n")
            with self.assertRaises(a.Refused):
                a.layout()
        put(self.main,self.raw)
        (self.dir/"cloud.conf").symlink_to(self.root/"missing")
        with self.assertRaises(a.Refused):
            a.layout()
        self.assertFalse(self.reloads)

    def test_pam_policy(self):
        for name, line in (("sshd","auth required pam_google_authenticator.so"),
                           ("common-session","auth required pam_other.so"),
                           ("common-account","@include nested"),("common-auth","auth required pam_u2f.so")):
            path=a.PAM/name
            original=path.read_text()
            put(path,original+line+"\n")
            with self.assertRaises(a.Refused):
                a.pam_signature()
            put(path,original)

    def test_evidence_identity_and_times(self):
        self.assertEqual(self.primary["context"], CTX)
        row = self.logs[301].copy()
        for key,value in (("_UID","1000"), ("_EXE","/usr/bin/logger"), ("_BOOT_ID","d"*32),
                          ("_PID","888"), ("_SYSTEMD_UNIT","user@1000.service"),
                          ("_SYSTEMD_INVOCATION_ID","e"*32), ("__MONOTONIC_TIMESTAMP","89000000"),
                          ("__MONOTONIC_TIMESTAMP","104000000"),
                          ("MESSAGE",row["MESSAGE"].replace("publickey","password")),
                          ("MESSAGE",row["MESSAGE"].replace("44001","44999"))):
            self.logs[301] = {**row,key:value}
            with self.assertRaises(a.Refused):
                ssh.proof(302,"alice",IDENTITY,(90_000_000,)*2)
        self.logs[301] = row
        put(self.proc/"302/loginuid","1001")
        with self.assertRaises(a.Refused):
            ssh.proof(302,"alice",IDENTITY,(90_000_000,)*2)
        put(self.proc/"302/loginuid","1000")
        put(self.proc/"302/status", "Uid: 1000 1000 1000 1000\n")
        with self.assertRaises(a.Refused):
            ssh.proof(302,"alice",IDENTITY,(90_000_000,)*2)


class EvidenceGates(unittest.TestCase):
    def test_properties_argv_and_unambiguous_values(self):
        for tool, verb, item, keys, args, data in (
            ("/usr/bin/loginctl", "show-session", "self", ("Remote","User"),
             ("--property=Remote","--property=User"), "Remote=no\nUser=0\n"),
            ("/usr/bin/systemctl", "show", "ssh.service", ("ActiveState","ExecStart"),
             ("--property=ActiveState","--property=ExecStart"), "ActiveState=active\nExecStart=extra=value\n"),
        ):
            with self.subTest(tool=tool), patch.object(subprocess,"run") as proc:
                proc.return_value = subprocess.CompletedProcess(args,0,stdout=data,stderr="")
                self.assertEqual(ssh.properties(tool,verb,item,keys),
                                 dict(line.split("=",1) for line in data.splitlines()))
                proc.assert_called_once_with((tool,verb,item,"--no-pager","--all",*args),
                                             stdin=subprocess.DEVNULL,capture_output=True,text=True,
                                             env=ssh.ENV,timeout=6)
                for invalid in (data.splitlines()[0]+"\n", data+data.splitlines()[0]+"\n",
                                data+"Unexpected=1\n", data+"ambiguous\n", data+"\n"):
                    proc.return_value.stdout = invalid
                    with self.assertRaises(ssh.Refused):
                        ssh.properties(tool,verb,item,keys)

    def test_recorded_systemd_omits_empty_exec_arrays(self):
        # Recorded verbatim from systemd 257 on this machine:
        #   systemctl show dbus.service --no-pager --all --property=Id \
        #     --property=ExecCondition --property=ExecStartPre \
        #     --property=ExecStartPost --property=ExecStop --property=DropInPaths
        # prints only "Id=dbus.service" and "DropInPaths="; every empty exec array
        # is omitted entirely. Each case below gets its own patch and its own stdout
        # so a mutated fixture cannot leak between assertions.
        recorded = "Id=dbus.service\nDropInPaths=\n"
        def read(output, keys=("Id", *OPTIONAL_EXEC, "DropInPaths"), optional=OPTIONAL_EXEC):
            with patch.object(subprocess,"run") as proc:
                proc.return_value = subprocess.CompletedProcess([],0,stdout=output,stderr="")
                return ssh.properties("/usr/bin/systemctl","show","dbus.service",keys,optional=optional)
        # Absent optional exec arrays are tolerated.
        self.assertEqual(read(recorded), {"Id":"dbus.service","DropInPaths":""})
        # optional never excuses a missing required key, here ExecStart.
        with self.assertRaisesRegex(ssh.Refused,"属性不完整"):
            read(recorded, ("Id","ExecStart",*OPTIONAL_EXEC,"DropInPaths"))
        # A non-empty ExecStop means this is not the unit we created.
        with self.assertRaisesRegex(ssh.Refused,"属性不明确"):
            read(recorded+"ExecStop={ path=/bin/sh }\n", ("Id","DropInPaths"), optional=())

    def test_logind_console(self):
        expected=dict(Remote="no",User="0",Class="user",Type="tty",Service="login",TTY="ttyS0",State="active")
        with ExitStack() as stack:
            mock=lambda obj,k,**kw: stack.enter_context(patch.object(obj,k,**kw))
            for fn in ("getuid","geteuid"): mock(os,fn,return_value=0)
            mock(os,"isatty",return_value=True)
            tty=mock(os,"ttyname",return_value="/dev/pts/2")
            output=lambda fields: "".join(f"{key}={value}\n" for key,value in fields.items())
            cmd=mock(ssh,"command",return_value=output(expected))
            with self.assertRaises(ssh.Refused): ssh.console()
            cmd.assert_not_called()
            dev=os.makedev(4,64)
            info=os.stat_result((0o020600,0,0,0,0,0,0,0,0,0), {"st_rdev":dev})
            sys_tty=Path(stack.enter_context(tempfile.TemporaryDirectory()))
            put(sys_tty/"ttyS0/dev","4:64")
            stack.enter_context(patch.object(ssh,"SYS_TTY",sys_tty))
            mock(os,"lstat",return_value=info)
            mock(os,"fstat",return_value=info)
            mock(ssh,"process",return_value=(1,dev,123))
            mock(os,"tcgetpgrp",return_value=os.getpgrp())
            tty.return_value="/dev/ttyS0"
            ssh.console()
            cmd.assert_called_once_with("/usr/bin/loginctl","show-session","self","--no-pager","--all",
                                        "--property=Remote","--property=User","--property=Class","--property=Type",
                                        "--property=Service","--property=TTY","--property=State",codes=(0,))
            for field,value in (("Remote","yes"),("Class","greeter"),("TTY","tty1"),("Service","sshd"),("User","1000")):
                cmd.return_value=output({**expected,field:value})
                with self.assertRaises(ssh.Refused): ssh.console()

    def test_listener_unit(self):
        unit=dict(Id="ssh.service", ActiveState="active", SubState="running", MainPID="200",
                  FragmentPath="/usr/lib/systemd/system/ssh.service", DropInPaths="", TriggeredBy="",
                  InvocationID=IDENTITY[2], Type="notify", KillMode="process", NeedDaemonReload="no",
                  ExecStart="{ path=/usr/sbin/sshd ; argv[]=/usr/sbin/sshd -D $SSHD_OPTS ; ignore_errors=no ; pid=200 }")
        socket=dict(ActiveState="inactive",LoadState="loaded",UnitFileState="disabled")
        with tempfile.TemporaryDirectory() as d, ExitStack() as stack:
            procroot=Path(d)
            proc(procroot,200,1,ssh.SSHD,1,b"sshd: /usr/sbin/sshd -D [listener] 0 of 10-100 startups")
            put(procroot/"200/environ","")
            mock=lambda obj,k,**kw: stack.enter_context(patch.object(obj,k,**kw))
            stack.enter_context(patch.object(ssh,"PROC",procroot))
            # The packaged binary and fragment are identities in this fake service, not host paths.
            mock(Path,"resolve",return_value=procroot/"unit")
            mock(ssh,"safe_path"); mock(ssh,"same_host",return_value=True)
            mock(os.path,"samefile",return_value=True)
            props=mock(ssh,"properties",side_effect=[unit,socket])
            self.assertEqual(ssh.daemon(),IDENTITY)
            for u,s in (({**unit,"DropInPaths":"/tmp/custom.conf"},socket),({**unit,"Type":"forking"},socket),
                        ({**unit,"ExecStart":"custom"},socket),(unit,{**socket,"ActiveState":"active"}),
                        (unit,{**socket,"UnitFileState":"enabled"})):
                props.side_effect=[u,s]
                with self.assertRaises(ssh.Refused): ssh.daemon()
            props.side_effect=[unit,socket]
            put(procroot/"200/cmdline","sshd: /usr/sbin/sshd -D -f /other [listener]")
            with self.assertRaises(ssh.Refused): ssh.daemon()

    def test_reload_needs_fresh_ack_and_new_listener(self):
        # No real pidfd or signal is sent. A zero return from kill alone must never suffice.
        for mode in ("good","old-ack","same-socket","new-daemon"):
            with self.subTest(mode=mode), ExitStack() as stack:
                mock=lambda obj,k,**kw: stack.enter_context(patch.object(obj,k,**kw))
                fd=os.open(os.devnull, os.O_RDONLY)
                mock(os,"pidfd_open",return_value=fd)
                sig=mock(signal,"pidfd_send_signal")
                mock(ssh,"daemon",return_value=[201,2,"b"*32] if mode=="new-daemon" else IDENTITY)
                mock(ssh,"fence",return_value=(100,100))
                mock(ssh,"listeners",side_effect=[{"100"},{"100" if mode=="same-socket" else "200"}])
                stamp=80 if mode=="old-ack" else 101
                mock(ssh,"journal",return_value=[(stamp,"Received SIGHUP; restarting."),
                                                 (stamp+1,"Server listening on 0.0.0.0 port 22.")])
                mock(ssh.time,"monotonic",side_effect=[0,1,12])
                mock(ssh.time,"sleep")
                if mode=="good":
                    ssh.reload_listener(IDENTITY,CTX)
                else:
                    with self.assertRaises(ssh.Refused): ssh.reload_listener(IDENTITY,CTX)
                if mode=="new-daemon": sig.assert_not_called()
                else: sig.assert_called_once_with(fd,signal.SIGHUP)


class EntryTests(unittest.TestCase):
    def test_cancel_eof_and_partial_timeout(self):
        for data, eof in ((b"q\n",False),(b"\n",False),(b"1234",True),(b"1",False)):
            rd,wr=os.pipe()
            with os.fdopen(rd,"r") as stream, patch.object(sys,"stdin",stream), redirect_stdout(io.StringIO()):
                try:
                    os.write(wr,data)
                    if eof:
                        os.close(wr)
                    with self.assertRaises(a.Cancelled):
                        a.ask("输入",timeout=0.05)
                finally:
                    if not eof:
                        os.close(wr)

    def test_no_write_defaults(self):
        with tempfile.TemporaryDirectory() as d:
            base=Path(d)
            for name in ("main.sh","flow/recommended.sh","hard/auth.sh","lib/ssh_auth.py",
                         "lib/ssh_evidence.py","lib/ssh_guard.py"):
                dest=base/name
                dest.parent.mkdir(exist_ok=True)
                shutil.copyfile(ROOT/name,dest)
            before={p.relative_to(base):p.stat().st_mtime_ns for p in base.rglob("*")}
            for cmd in (["bash","hard/auth.sh"], [sys.executable,"-I","lib/ssh_auth.py"],
                        ["bash","main.sh","--dry-run"],["bash","flow/recommended.sh","--dry-run"]):
                r=subprocess.run(cmd,cwd=base,capture_output=True,text=True,check=True)
                self.assertIn("dry-run",r.stdout)
                if cmd[1] in ("main.sh","flow/recommended.sh"):
                    auth=next(l for l in r.stdout.splitlines() if "hard/auth.sh" in l)
                    self.assertIn("仅手动/未执行",auth)
                    self.assertNotIn("[y/N/q]",auth)
                    self.assertIn("阻塞", (r.stdout+r.stderr).split("hard/port.sh")[0])
            self.assertEqual(before,{p.relative_to(base):p.stat().st_mtime_ns for p in base.rglob("*")})
            # Copied shell and Python entries reject regular --apply and noninteractivity.
            for cmd in (["bash","hard/auth.sh"],[sys.executable,"-IB","lib/ssh_auth.py"]):
                for flag, code in (("--apply",2),("--experimental-apply",3),("--recover",2 if cmd[0]=="bash" else 1)):
                    result=subprocess.run([*cmd,flag],cwd=base,stdin=subprocess.DEVNULL,capture_output=True)
                    self.assertEqual(result.returncode,code, result.stderr)

    def answer_prompts(self,p,master):
        """按输出逐个回答 [y/N/q] 提示：只有 Fail2ban 那一问答 y，其余答 n。

        比预置一串答复更稳：被 blocked() 拦下或不读输入的步骤不会让位置错开。
        """
        out=b""
        answered=0
        last_end=0
        token=b"[y/N/q]"
        while True:
            ready,_,_=select.select([p.stdout],[],[],15)
            if not ready:
                break
            chunk=os.read(p.stdout.fileno(),4096)
            if not chunk:
                break
            out+=chunk
            prompts=out.count(token)
            while answered<prompts:
                idx=-1
                for _ in range(answered+1):
                    idx=out.index(token,idx+1)
                # 提示以空格结尾、不带换行，所以“上一行”会把前一个问题也裹进来。
                # 只取上一个提示结束到本提示之间的文本，才是这一问的题目。
                question=out[last_end:idx].decode("utf-8","replace")
                os.write(master,b"y\n" if "Fail2ban" in question else b"n\n")
                last_end=idx+len(token)
                answered+=1
            if b"\xe6\xad\xa5\xe9\xaa\xa4\xe5\x88\x97\xe8\xa1\xa8\xe7\xbb\x93\xe6\x9d\x9f" in out:  # 步骤列表结束
                break
        return out

    def test_menus_do_not_dispatch_auth(self):
        with tempfile.TemporaryDirectory() as d:
            base=Path(d)
            for name in ("main.sh","flow/recommended.sh","init.sh","install.sh"):
                dest=base/name
                dest.parent.mkdir(exist_ok=True)
                shutil.copyfile(ROOT/name,dest)
            # 推荐流程里的每个步骤都换成一个只记账的桩：本用例验证的是
            # “流程会不会调度 auth”，不是“真实模块在这台机器上能不能跑”。
            # 用真模块会让 Unix 权限、依赖等环境因素决定断言结果。
            # 桩按流程定义生成，因此加/删步骤都不会让位置错开。
            steps = re.findall(r'run_one\s+"[^"]*"\s+"([^"]+)"', (ROOT/"flow/recommended.sh").read_text())
            for rel in steps:
                dest=base/rel
                dest.parent.mkdir(parents=True,exist_ok=True)
                put(dest,f'echo "step:{rel}" >> "$CALLS"\n')
            # 模块会 source lib/ 下的公共库（args.sh / packages.sh / hint.sh …）。
            # 整个 lib/ 一起复制，避免逐个补文件导致夹具与真实布局漂移。
            (base/"lib").mkdir(exist_ok=True)
            for helper in (ROOT/"lib").glob("*.sh"):
                shutil.copyfile(helper,base/"lib"/helper.name)
            for helper in (ROOT/"lib").glob("*.py"):
                shutil.copyfile(helper,base/"lib"/helper.name)
            put(base/"hard/auth.sh",'echo "auth:$*" >> "$CALLS"\nexit 22\n')
            put(base/"hard/f2b.sh",'echo "f2b:$*" >> "$CALLS"\n')
            virt=base/"bin/systemd-detect-virt"
            put(virt,"#!/bin/sh\necho kvm\n")
            virt.chmod(0o755)
            calls=base/"calls"
            env=dict(PATH=str(virt.parent)+":/usr/bin:/bin",CALLS=str(calls))
            # 不能在测试里写死“第 N 步是 f2b”：推荐流程一加步骤就会错位。
            # 也不能只按步骤数推算——被 blocked() 拦下的步骤（port/ufw）和只显示说明的
            # 步骤（auth）根本不读输入，位置会整体偏移。
            # 因此这里改为按提示逐个应答：只有 f2b 那一问回答 y，其余一律 n。
            steps = re.findall(r'run_one\s+"[^"]*"\s+"([^"]+)"', (base/"flow/recommended.sh").read_text())
            self.assertIn("hard/f2b.sh", steps, "推荐流程里没有 hard/f2b.sh，本用例失去意义")
            scenarios = (
                ("main.sh",["--apply"],"5\n2\nq\nq\n",[],False),
                ("main.sh",["--recommended","--apply"],None,["f2b:"],True),
                ("flow/recommended.sh",["--apply"],None,["f2b:"],True),
            )
            for entry,args,replies,record,interactive in scenarios:
                with self.subTest(entry=entry,args=args):
                    calls.unlink(missing_ok=True)
                    master,slave=os.openpty()
                    try:
                        with subprocess.Popen(["bash",entry,*args], cwd=base, env=env, stdin=slave,
                                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as p:
                            if interactive:
                                out=self.answer_prompts(p,master)
                            else:
                                os.write(master,replies.encode())
                                try:
                                    out,_=p.communicate(timeout=15)
                                except subprocess.TimeoutExpired:
                                    p.kill()
                                    p.communicate()
                                    raise
                    finally:
                        os.close(slave)
                        os.close(master)
                    output=out.decode()
                    self.assertEqual(p.returncode,0,output)
                    self.assertIn("仅手动/未执行",output)
                    self.assertNotIn("[y/N/q]",next(line for line in output.splitlines() if "仅手动/未执行" in line))
                    recorded=calls.read_text().splitlines() if calls.exists() else []
                    self.assertFalse([c for c in recorded if c.startswith("auth:")],
                                     f"auth 被调度了：{recorded}")
                    if record:
                        for want in record:
                            self.assertIn(want,recorded)
                    else:
                        self.assertEqual(recorded,[])

    def test_real_parser_required(self):
        # 本机必须具备真实 sshd 配置解析器与 ssh-keygen，否则这条用例无法验证“真实解析”
        # 这一核心行为。拒绝 skipTest：静默跳过会让套件在缺少前提时依然全绿。
        missing=[]
        if not Path(ssh.SSHD).is_file(): missing.append(f"sshd 解析器（{ssh.SSHD}）")
        if not shutil.which("ssh-keygen"): missing.append("ssh-keygen")
        self.assertFalse(missing, f"缺少 {'、'.join(missing)}，无法验证真实解析器；拒绝跳过")
        with tempfile.TemporaryDirectory() as d:
            base=Path(d)
            key=base/"hostkey"
            subprocess.run(["ssh-keygen","-q","-t","ed25519","-N","","-f",str(key)],check=True,stdin=subprocess.DEVNULL)
            # Absolute temp-only includes and disposable host key. No daemon or socket.
            put(base/"main",f"Include {base}/parts/*.conf\nHostKey {key}\nUsePAM yes\nPasswordAuthentication yes\nKbdInteractiveAuthentication yes\n")
            prior=a.effective(base/"main",CTX)
            put(base/"parts/trial.conf",f"Include {base}/missing-until-trial/*.conf\n")
            self.assertEqual(prior,a.effective(base/"main",CTX))
            put(base/"missing-until-trial/policy.conf",a.POLICY)
            active=a.effective(base/"main",CTX)
            a.validate_delta(prior,active)
            # Immediately after FINAL is linked, both drop-ins can exist while /run
            # contains no receipt. Losing the volatile policy no longer restores baseline.
            put(base/"parts/final.conf",a.POLICY)
            (base/"missing-until-trial/policy.conf").unlink()
            self.assertEqual(active,a.effective(base/"main",CTX))
            (base/"parts/trial.conf").unlink()
            self.assertEqual(active,a.effective(base/"main",CTX))


if __name__=="__main__":
    _args=[a for a in sys.argv[1:] if a!="--as-65534"]
    if os.geteuid()==0:
        if "--as-65534" in sys.argv[1:]:
            sys.exit("refusing to run as root: --as-65534 is only a marker, not a bypass")
        # 降权逻辑与五个 shell 套件共用一处定义（tests/_drop.sh）：缺 setpriv 时由它报错退出 2，
        # 而不是由本文件各自实现一份。
        os.execv("/bin/bash",["bash",str(Path(__file__).resolve().parent/"_drop.sh"),"--exec",
                              sys.executable,"-IB",str(Path(__file__).resolve()),*_args,"--as-65534"])
    if (os.geteuid(),os.getuid())!=(65534,65534):
        # 断言真的降权了，而不是看起来降了：id -u 可能被夹具或别名伪造。
        print(f"降权未生效：EUID={os.geteuid()} UID={os.getuid()}（期望 65534），拒绝继续",file=sys.stderr)
        sys.exit(2)
    sys.argv=[sys.argv[0],*_args]
    unittest.main()
