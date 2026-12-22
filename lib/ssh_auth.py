"""Manual experiment only. Console input never goes through the managed service."""
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import secrets
import select
import stat
import subprocess
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import ssh_evidence as ssh
import ssh_guard as guard
from ssh_evidence import Refused, need

RUN = Path("/run/vpskit-ssh-auth")
PAM = Path("/etc/pam.d")
MAIN = Path("/etc/ssh/sshd_config")
DIR = Path("/etc/ssh/sshd_config.d")
INCLUDE = "/etc/ssh/sshd_config.d/*.conf"
TRIAL = "60-vpskit-auth-trial.conf"
FINAL = "61-vpskit-auth.conf"
LINK_DENIED = "trial-link-denied"
POLICY = "PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
PLAN = ("dry-run：仅计划禁用 SSH 密码和键盘交互认证（全局）；不写文件、不重载。"
        "仅手动实验 --experimental-apply，生产未放行。需要独立救援控制台、无终端恢复演练和两次新公钥登录。")
RECOVERY = ("保留控制台和原 SSH 会话。核对 systemctl status ssh.service、事务单元 journal、"
            "/run/vpskit-ssh-auth 和 /etc/ssh/sshd_config.d；即使没有回执，也要核对是否已发布 61-vpskit-auth.conf。"
            "只撤销本事务的文件。"
            "若目录中只有 request、ssh_auth.py、ssh_evidence.py、ssh_guard.py、recovery-error，"
            "且没有 baseline/armed/prompt/commit/result，可执行 bash hard/auth.sh --discard-unpublished 核对后清理；"
            "有任何发布痕迹或不确定时不要清理，先人工核对。"
            "人工核对 sshd -t、sshd -T -C <实际连接上下文>，验证后仅 reload 并复测登录，不要重启。")

# Files that can exist only before any unit was launched or any drop-in linked.
PRE_PUBLICATION = {"request", "ssh_auth.py", "ssh_evidence.py", "ssh_guard.py", "recovery-error"}


class Cancelled(Exception):
    pass


def ask(prompt, timeout=180):
    print(prompt, end=" ", flush=True)
    fd = sys.stdin.fileno()
    data = bytearray()
    end = time.monotonic() + timeout
    while True:
        left = end - time.monotonic()
        if left <= 0 or not select.select([fd], [], [], left)[0]:
            raise Cancelled("等待超时")
        c = os.read(fd, 1)
        if not c:
            raise Cancelled("EOF")
        if c == b"\n":
            break
        need(len(data) < 128, "输入过长")
        data.extend(c)
    value = data.decode("ascii").strip()
    if not value or value == "q":
        raise Cancelled("取消或 EOF")
    return value


def shell_pid(prompt, timeout=180):
    value = ask(prompt, timeout)
    need(re.fullmatch(r"[1-9][0-9]{0,9}", value), "需要十进制 shell PID")
    return int(value)


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def create(path, text):
    # All callers own the private parent. Never truncate an existing path.
    with path.open("x", encoding="utf-8") as f:
        f.write(text)


def read_json(path):
    return json.loads(path.read_text())


def paths(s):
    tag = s["tag"]
    need(re.fullmatch(r"[a-f0-9]{24}", tag), "无效事务号")
    return DIR/(".vpskit-auth-" + tag), RUN/tag/"policy.conf", "vpskit-ssh-auth-" + tag + ".service"


def simple_text(text):
    need(all(c in "\n\t" or ord(c) >= 32 and ord(c) != 127 for c in text.replace("\r\n", "\n"))
         and all(c not in text for c in ("\x85", "\u2028", "\u2029", "\\\n", "\\\r\n")),
         "不支持配置续行或非标准换行/控制字符")


def pam_signature():
    # An @include file can contain rules of any type, regardless of its filename.
    common = ("common-auth", "common-account", "common-session", "common-password")
    unix = ["auth [success=1 default=ignore] pam_unix.so", "auth requisite pam_deny.so",
            "auth required pam_permit.so"]
    allowed = {"unix", "deny", "permit", "nologin", "selinux", "loginuid", "keyinit", "motd", "mail",
               "limits", "env", "systemd", "umask", "lastlog"}
    seen, auth, hashes = [], [], []
    for name in ("sshd", *common):
        path = PAM/name
        ssh.safe_path(path)
        raw = path.read_bytes().decode()
        simple_text(raw)
        hashes.append(digest(raw))
        for line in raw.splitlines():
            need(line.lstrip(' \t').startswith('#') or line.isascii(), "不支持非 ASCII PAM 指令")
            line = " ".join(line.split())
            if not line or line.startswith("#"):
                continue
            need("\\" not in line and "\0" not in line, "不支持 PAM 续行或控制字符")
            if name == "sshd" and line in {"@include "+v for v in common}:
                seen.append(line.split()[1])
            elif name == "common-auth" and line.startswith("auth "):
                auth.append(line)
            else:
                m = re.fullmatch(r"-?(?:session|account|password) (?:required|requisite|sufficient|optional|\[[a-z0-9=_ ]+\]) pam_([a-z0-9_]+)\.so(?: .+)?", line)
                need(m and m[1] in allowed, f"拒绝自定义 PAM 栈或可能的多因素策略: {path}")
    need(sorted(seen) == sorted(common) and len(auth) in (3, 4)
         and auth[0] in (unix[0], unix[0]+" nullok") and auth[1:3] == unix[1:]
         and auth[3:] in ([], ["auth optional pam_cap.so"]), "不支持非标准/PAM 多因素认证链")
    return digest(" ".join(hashes))


def layout(permitted=()):
    ssh.safe_path(MAIN)
    ssh.safe_path(DIR, directory=True)
    need(MAIN.stat().st_nlink == 1, "不支持硬链接主配置")
    found = {p.name for p in DIR.iterdir() if p.name.endswith(".conf")}
    need(found == set(permitted), "已有 drop-in 或配置目录发生变化，拒绝接管")
    raw = MAIN.read_bytes().decode()
    simple_text(raw)
    include = None
    boolean = {"passwordauthentication", "kbdinteractiveauthentication", "challengeresponseauthentication",
               "x11forwarding", "printmotd"}
    for i, line in enumerate(raw.splitlines(keepends=True)):
        line = line.strip(" \t\r\n")
        if not line or line.startswith("#"):
            continue
        need(line.isascii(), "不支持非 ASCII SSH 指令")
        words = line.split()
        key, vals = words[0].lower(), words[1:]
        if include is None:
            need(key == "include" and vals == [INCLUDE], "第一条指令必须是标准全局 Include")
            include = i
            continue
        # A whitelist, not an attempt to parse OpenSSH's Include/Match language.
        ok = (key in boolean and vals in (["yes"], ["no"]) or
              key == "permitrootlogin" and vals in (["yes"], ["no"], ["prohibit-password"], ["without-password"]) or
              key in ("usepam", "pubkeyauthentication") and vals == ["yes"] or
              key == "usedns" and vals == ["no"] or
              key == "port" and vals == ["22"] or
              key == "acceptenv" and vals == ["LANG", "LC_*"] or
              key == "subsystem" and vals == ["sftp", "/usr/lib/openssh/sftp-server"])
        need(ok, f"第 {i+1} 行不在支持范围（拒绝 Match、其他 Include、显式认证链及未知指令）")
    need(include is not None, "缺少标准 Include")
    return raw, include


def effective(file, ctx):
    ssh.command(ssh.SSHD, "-t", "-f", str(file))
    return ssh.command(ssh.SSHD, "-T", "-f", str(file), "-C", ctx)


def validate_delta(before, after):
    keys = ("passwordauthentication", "kbdinteractiveauthentication")
    lines = before.splitlines()
    for line in ("authenticationmethods any", "pubkeyauthentication yes", "usepam yes", "usedns no",
                 "hostbasedauthentication no", "gssapiauthentication no", "permitemptypasswords no"):
        need(lines.count(line) == 1, "无法证明单公钥登录基线: " + line)
    changed = False
    for key in keys:
        choices = [i for i, line in enumerate(lines) if line.startswith(key + " ")]
        need(len(choices) == 1 and lines[choices[0]] in (key+" yes", key+" no"), "无法解析认证开关")
        changed |= lines[choices[0]] == key + " yes"
        lines[choices[0]] = key + " no"
    need(lines == after.splitlines(), "候选配置未生效或改变了其他 SSH 设置")
    need(changed, "已经禁用两种认证，没有待执行的变更")


def contents(s, name):
    marker = "# VPSKit SSH auth " + s["tag"] + "\n"
    runtime = paths(s)[1]
    return marker + (f"Include {runtime.parent}/*.conf\n" if name == TRIAL else POLICY)


def dir_id(path):
    item = path.lstat()
    need(stat.S_ISDIR(item.st_mode) and item.st_uid == os.geteuid() and not item.st_mode & 0o077,
         "暂存目录已变化")
    return f"{item.st_dev}:{item.st_ino}"


def owned_anchor(s, name):
    anchor = paths(s)[0]
    need(dir_id(anchor) == (RUN/"owned-dir").read_text(), "暂存目录身份变化")
    p = anchor/name
    st = p.lstat()
    need(stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid() and not st.st_mode & 0o022
         and p.read_text() == contents(s, name), "受管文件内容或所有者变化")
    return p


def verified_live(s, files, expected):
    raw, _ = layout(files)
    need(pam_signature() == s["pam"], "PAM 策略发生变化")
    for name in files:
        need(ours(DIR/name, owned_anchor(s, name)), f"已发布文件身份变化: {name}")
    need(digest(raw) == s["source"] and digest(effective(MAIN, s["first"]["context"])) == expected,
         "实际目标配置与暂存验证不符")


def ours(live, anchor):
    return (not live.is_symlink() and anchor.is_file() and not anchor.is_symlink()
            and live.is_file() and live.samefile(anchor))


def link_fingerprint(s):
    # This is a drift check, not evidence by itself that no link ever existed.
    staged = [owned_anchor(s, name).lstat() for name in (TRIAL, FINAL)]
    need(all(st.st_nlink == 1 for st in staged), "暂存文件存在其他链接")
    entries = [(st.st_dev, st.st_ino, st.st_nlink, st.st_ctime_ns, st.st_mtime_ns)
               for st in (MAIN.lstat(), DIR.lstat(), *staged)]
    listeners = sorted(ssh.listeners(s["daemon"], s["first"]["context"]))
    return digest(json.dumps([entries, listeners]))


def confirmed_link_denial(s, inv):
    evidence = RUN/LINK_DENIED
    try:
        return (evidence.is_file() and not evidence.is_symlink()
                and not any(os.path.lexists(RUN/name) for name in ("prompt", "commit"))
                and evidence.read_text() == inv+" "+link_fingerprint(s))
    except (OSError, ValueError, Refused):
        return False   # Incomplete evidence must not bypass recovery.


def trial(s, inv, check):
    """The headless publisher is the only process allowed to install a drop-in."""
    first, identity, ctx = s["first"], s["daemon"], s["first"]["context"]
    anchor, runtime, _ = paths(s)
    need(ssh.daemon() == identity, "sshd 已变化")
    ssh.can_signal(identity)
    ssh.only_one_master(identity)
    need(ssh.proof(first["shell"], s["user"], identity, s["pre_fence"]) == first, "原管理会话已变化")
    raw, index = layout()
    need(digest(raw) == s["source"] and pam_signature() == s["pam"], "预检后 SSH/PAM 配置变化")
    before = effective(MAIN, ctx)
    need(digest(before) == s["before"], "恢复演练后有效基线已变化")
    # Validate the actual two-level Include even with the unique runtime directory absent,
    # as it would be after a reboot that interrupts the trial.
    create(RUN/"pointer", contents(s, TRIAL))
    lines = raw.splitlines(keepends=True)
    lines[index] = f"Include {RUN}/pointer\n"
    stage = RUN/"candidate"
    create(stage, "".join(lines))
    need(effective(stage, ctx) == before, "空试用 Include 的配置与原配置不同")
    runtime.parent.mkdir(mode=0o700)
    create(runtime, contents(s, FINAL))
    candidate = effective(stage, ctx)
    validate_delta(before, candidate)
    anchor.mkdir(mode=0o700)
    create(RUN/"owned-dir", dir_id(anchor))
    create(anchor/TRIAL, contents(s, TRIAL))
    create(anchor/FINAL, contents(s, FINAL))
    # ExecStopPost has the original effective configuration hash before publication.
    verified_live(s, (), digest(before))
    guard.attest(RUN, paths(s)[2], False, inv)
    check()
    guard.send(RUN, "baseline", digest(before))
    fingerprint = link_fingerprint(s)
    check()
    try:
        os.link(anchor/TRIAL, DIR/TRIAL)  # atomic no-replace
    except PermissionError:
        # Only the rejected first link can attest to non-publication. Keep the
        # baseline armed if the process dies or cannot save this evidence.
        guard.send(RUN, LINK_DENIED, inv+" "+fingerprint)
        raise
    verified_live(s, (TRIAL,), digest(candidate))
    ssh.reload_listener(identity, ctx)
    verified_live(s, (TRIAL,), digest(candidate))
    after = ssh.fence()                  # only after the listener acknowledged re-exec and rebound
    guard.send(RUN, "prompt", inv)
    _, value = guard.receive(RUN, ("answer",), 90, check)
    match = re.fullmatch(re.escape(inv) + r" ([1-9][0-9]{0,9})", value)
    need(match, "不是本次提示的 PID 回应")
    pid = int(match[1])
    second = ssh.proof(pid, s["user"], identity, after)
    need(second["monitor"] != first["monitor"] and second["context"] == ctx and second["key"] == first["key"],
         "第二会话不是同一目标和密钥的新管理连接")
    need(ssh.proof(first["shell"], s["user"], identity, s["pre_fence"]) == first, "原管理会话已丢失")
    verified_live(s, (TRIAL,), digest(candidate))
    guard.attest(RUN, paths(s)[2], False, inv)
    check()
    # Cross-reboot boundary: FINAL can survive the loss of all /run state
    # from THIS link onwards, even if the following checks never finish.
    os.link(anchor/FINAL, DIR/FINAL)
    need(ours(DIR/TRIAL, owned_anchor(s, TRIAL)), "试用文件发生变化")
    (DIR/TRIAL).unlink()
    verified_live(s, (FINAL,), digest(candidate))
    need(ssh.proof(pid, s["user"], identity, after) == second, "提交前新管理会话变化")
    check()
    guard.send(RUN, "commit", inv)       # Same-boot receipt, NOT the persistence boundary.


def rollback_uncommitted(s, inv):
    baseline = RUN/"baseline"
    if not os.path.lexists(baseline):
        need(not any(os.path.lexists(p) for p in
                     (DIR/TRIAL, DIR/FINAL, RUN/"prompt", RUN/"commit", RUN/LINK_DENIED)),
             "缺少恢复基线，无法确认未发布")
        return

    ssh.safe_path(DIR, directory=True)
    removed = False
    for name in (TRIAL, FINAL):
        live = DIR/name
        if os.path.lexists(live):
            need(ours(live, owned_anchor(s, name)), f"发现非本事务文件，拒绝删除 {live}")
            live.unlink()
            removed = True
    need(baseline.is_file() and not baseline.is_symlink(), "恢复基线不可读")
    old = baseline.read_text()
    need(old == s["before"], "恢复基线不符")
    verified_live(s, (), old)        # no Include can still reach a leftover policy
    identity, ctx = s["daemon"], s["first"]["context"]
    reload_required = removed or not confirmed_link_denial(s, inv)
    if reload_required:
        ssh.reload_listener(identity, ctx)   # checks current daemon and socket ownership before HUP
        verified_live(s, (), old)
    need(ssh.daemon() == identity, "恢复核验时主进程变化")
    if reload_required:
        ssh.listeners(identity, ctx)
        create(RUN/"restored", "")


def recover(s, inv):
    """Same-boot ExecStopPost. No terminal, controller PID, pipe or response is needed."""
    anchor, runtime, _ = paths(s)
    committed = ((RUN/"commit").is_file() and (RUN/"commit").read_text() == inv
                 and os.environ.get("SERVICE_RESULT") == "success"
                 and os.environ.get("EXIT_CODE") == "exited" and os.environ.get("EXIT_STATUS") == "0")
    # Try to disable the volatile policy even if a conflicting drop-in later
    # prevents rollback. If unlink fails, detaching our own drop-ins can still
    # restore the original Include layout.
    unlink_error = None
    try:
        runtime.unlink(missing_ok=True)
    except OSError as err:
        unlink_error = err
    if not committed:
        try:
            rollback_uncommitted(s, inv)
        except Exception as err:
            if unlink_error is not None:
                raise Refused(f"无法删除临时策略：{unlink_error}；回滚未核验：{err}") from err
            raise
    if unlink_error is not None:
        raise unlink_error
    # Scratch cleanup must not prevent restoring the listener. Leftovers
    # still prevent a successful receipt.
    if runtime.parent.exists():
        runtime.parent.rmdir()
    # Never delete an unrelated file/dir.
    if committed:
        need(ours(DIR/FINAL, owned_anchor(s, FINAL)), "提交后的受管文件已变化")
    if (RUN/"owned-dir").is_file():
        need(dir_id(anchor) == (RUN/"owned-dir").read_text(), "暂存目录身份变化")
        for name in (FINAL, TRIAL):
            if os.path.lexists(anchor/name):
                owned_anchor(s, name).unlink()
        anchor.rmdir()
    status = "committed" if committed else "restored" if (RUN/"restored").exists() else "unchanged"
    guard.send(RUN, "result", inv+" "+status)  # Atomic, last write by this invocation.


def probe_receipt(live_inv=None):
    need(all((RUN/name).is_file() for name in ("probe-armed", "probe-ok")), "缺少独立超时恢复演练的回执")
    probe_inv = guard.invocation((RUN/"probe-armed").read_text())
    need((RUN/"probe-ok").read_text() == probe_inv and probe_inv != live_inv,
         "没有本事务独立超时恢复演练的回执")


def service_entry(flag):
    guard.installed(RUN, __file__)
    s = read_json(RUN/"request")
    base = paths(s)[2]
    probe, inv = guard.managed(RUN, base, flag)
    armed = "probe-armed" if probe else "armed"
    if flag == "--recover":
        try:
            need((RUN/armed).read_text() == inv, "不是已核验的那次单元调用")
            if probe:
                guard.headless()
                need(os.environ.get("SERVICE_RESULT") == "timeout" and os.environ.get("EXIT_CODE") == "killed"
                     and os.environ.get("EXIT_STATUS") in ("TERM", "KILL"), "未见系统管理器限时终止演练")
                # Exercise the recovery entry, SSH view and permissions without changing SSH.
                verified_live(s, (), s["before"])
                need(ssh.daemon() == s["daemon"], "演练中 sshd 身份已变化")
                ssh.listeners(s["daemon"], s["first"]["context"])
                ssh.can_signal(s["daemon"])  # signal 0 only; NOT proof of a real HUP
                guard.send(RUN, "probe-ok", inv)
            else:
                recover(s, inv)
        except Exception as err:
            print(f"回滚/收尾未核验！{err}\n{RECOVERY}", file=sys.stderr)
            guard.send(RUN, "recovery-error", str(err) + "\n" + RECOVERY)
            raise
        return

    guard.attest(RUN, base, probe, inv)
    if probe:
        guard.send(RUN, armed, inv)
        # No SSH writes. ONLY a manager runtime timeout followed by ExecStopPost can pass.
        time.sleep(guard.PROBE_SECONDS + guard.STOP_SECONDS)
        raise Refused("演练未受到系统管理器限时终止")
    probe_receipt(inv)
    with guard.watch(RUN, s["controller"]) as check:
        guard.send(RUN, armed, inv)
        _, go = guard.receive(RUN, ("go",), 20, check)
        need(go == inv, "未收到原控制端对该调用的授权")
        trial(s, inv, check)


def controller_alive(s):
    try:
        pid, start = s["controller"]
        return isinstance(pid, int) and pid > 1 and ssh.process(pid)[2] == start
    except (OSError, ValueError, KeyError, TypeError, Refused):
        return False


def discard_unpublished():
    """Remove a provably pre-publication attempt; any launch or receipt blocks removal."""
    try:
        items = list(RUN.iterdir())
        s = json.loads((RUN/"request").read_text())
    except (OSError, ValueError, KeyError):
        return False
    need(items and all(p.name in PRE_PUBLICATION and p.is_file() and not p.is_symlink() for p in items),
         "存在发布痕迹或未知文件，拒绝清理")
    need(not controller_alive(s), "控制进程仍在运行，拒绝清理活动事务")
    for p in items:
        p.unlink()
    RUN.rmdir()
    return True


def drive(s):
    """Only this process talks to the original rescue console. No SSH writes here."""
    base = paths(s)[2]
    guard.launch(RUN, base, True)
    guard.receive(RUN, ("probe-ok",), guard.PROBE_SECONDS + guard.STOP_SECONDS + 15)
    probe_receipt()
    ssh.console()
    guard.launch(RUN, base, False)
    _, armed = guard.receive(RUN, ("armed",), 20)
    inv = guard.invocation(armed)
    probe_receipt(inv)
    interrupted = None
    try:
        ssh.console()
        guard.send(RUN, "go", inv)
        name, value = guard.receive(RUN, ("result", "prompt"), guard.TRIAL_SECONDS)
        if name == "prompt":
            need(value == inv, "重载提示来自错误的单元调用")
            ssh.console()
            pid = shell_pid(f"重载已核验。保持原连接；从同一来源以 {s['user']} 和同一 Ed25519 密钥"
                            "另开不复用、不转发的 SSH 终端。进入 root shell，输入新 echo $$（90 秒，q 回滚）：", 90)
            ssh.console()
            guard.send(RUN, "answer", f"{inv} {pid}")
    except (Exception, KeyboardInterrupt) as err:
        interrupted = err
        guard.send(RUN, "cancel", inv)
    # On a lost controller there may be nobody to consume this receipt; the
    # service still rolls back on client death, response timeout or RuntimeMaxSec.
    _, receipt = guard.receive(RUN, ("result",), guard.TRIAL_SECONDS + guard.STOP_SECONDS + 10)
    status = receipt.removeprefix(inv+" ")
    need(receipt == inv+" "+status and status in ("committed", "restored", "unchanged"), "独立回执不完整")
    return status, interrupted


def apply():
    ssh.console()
    info = platform.freedesktop_os_release()
    need((info["ID"], info["VERSION_ID"]) in (("debian", "12"), ("ubuntu", "24.04")), "不支持的发行版")
    need(ssh.command("/usr/bin/systemd-detect-virt", "--container", codes=(1,)).strip() == "none", "不支持容器或未知环境")
    ssh.safe_path(RUN.parent, directory=True)
    need(ssh.command("/usr/bin/findmnt", "-n", "-o", "TARGET,FSTYPE", "--target", str(RUN.parent)).split()
         == ["/run", "tmpfs"], "需要独立的 /run tmpfs")
    if os.path.lexists(RUN):
        need(discard_unpublished(), f"存在前次事务，拒绝接管 {RUN}；确认未发布后可运行 bash hard/auth.sh --discard-unpublished")
        print(f"已确认上次实验未发布并清理残留：{RUN}（诊断见对应单元 journal）。", file=sys.stderr)
    raw, _ = layout()
    pam = pam_signature()
    identity = ssh.daemon()
    ssh.only_one_master(identity)
    controller = [os.getpid(), ssh.process(os.getpid())[2]]
    user = ask("目标本地管理账号（回车/q 取消）：")
    ssh.account(user)
    mark = ssh.fence()
    pid = shell_pid(f"现在从管理端以 {user} 新建 SSH 公钥连接（普通 Ed25519，不复用连接、无转发）。"
                    "在该连接内进入 root 交互 shell（如 sudo -i），保持打开，输入其 echo $$：")
    first = ssh.proof(pid, user, identity, mark)
    ssh.listeners(identity, first["context"])
    before = digest(effective(MAIN, first["context"]))
    print(f"已核验：{first['context']}；密钥指纹 {first['key']}。")
    if ask(f"将全局禁用密码和键盘交互；其他依赖密码的账号可能无法登录。输入 DISABLE {user} 授权，其他输入取消：") != "DISABLE "+user:
        raise Cancelled("未授权")
    ssh.console()                        # authorization is bound to the independent foreground console
    s = dict(tag=secrets.token_hex(12), user=user, daemon=identity, source=digest(raw), pam=pam,
             pre_fence=mark, first=first, before=before, controller=controller)
    unit = paths(s)[2]
    os.umask(0o077)
    RUN.mkdir(mode=0o700)                # also serializes all attempts; stale state blocks, never reused
    try:
        for name in ("ssh_auth.py", "ssh_evidence.py", "ssh_guard.py"):
            create(RUN/name, Path(__file__).with_name(name).read_text())
        create(RUN/"request", json.dumps(s))
        print(f"先用无终端单元演练超时收尾（不改 SSH），再进入独立事务 {unit}。不要并发修改配置。", flush=True)
        result, interrupted = drive(s)
        known = {"request", "ssh_auth.py", "ssh_evidence.py", "ssh_guard.py", "candidate", "pointer", "owned-dir",
                 "baseline", "restored", "commit", "result", "probe-armed", "probe-ok", "armed", "go", "prompt",
                 "answer", "cancel", LINK_DENIED}
        items = list(RUN.iterdir())
        need(all(p.name in known and p.is_file() and not p.is_symlink() for p in items), "未知事务残留；保留诊断")
        for p in items:
            p.unlink()
        RUN.rmdir()
    except BaseException:
        print(f"未确认事务收尾：{unit}。{RECOVERY}", file=sys.stderr)
        raise
    if result != "committed":
        reason = "未提交：" + ("已核验原配置并确认监听恢复" if result == "restored" else "没有发布配置")
        if isinstance(interrupted, (Cancelled, KeyboardInterrupt)):
            raise Cancelled(reason)
        raise Refused(reason)
    need(interrupted is None, "独立回执显示已提交，但控制端异常；请从控制台核对，不要重复执行")
    print("已验证目标账号新的公钥管理会话；已持久保存禁用密码和键盘交互的受管配置。")


def main(argv):
    if not argv or argv in (["--dry-run"], ["--help"]):
        print(PLAN)
        return
    if argv == ["--experimental-apply"]:
        if not all(os.isatty(i) for i in (0, 1, 2)):
            raise Cancelled("需要交互救援控制台；未执行")
        apply()
    elif argv == ["--discard-unpublished"]:
        need(os.getuid() == os.geteuid() == 0, "需要 root")
        # Never report success unless the directory was actually verified and removed:
        # a false receipt would make the "存在前次事务，拒绝接管" refusal loop forever.
        need(os.path.lexists(RUN), f"没有前次事务目录，无需清理：{RUN}")
        need(discard_unpublished(), f"无法确认未发布或清理失败，已保留诊断：{RUN}")
        print(f"已确认无发布痕迹并清理：{RUN}")
    elif argv in (["--trial"], ["--recover"]):
        os.umask(0o077)
        service_entry(argv[0])
    else:
        print("未执行：仅支持 --dry-run 或手动 --experimental-apply。", file=sys.stderr)
        raise SystemExit(2)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (Cancelled, KeyboardInterrupt, EOFError) as err:
        print(f"已取消或中断：{err}", file=sys.stderr)
        sys.exit(3)
    except (Refused, OSError, subprocess.SubprocessError, KeyError, ValueError) as err:
        sys.exit(f"拒绝/未完成：{err}")
