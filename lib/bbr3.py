#!/usr/bin/env python3
"""BBRv3 via XanMod LTS kernel.

只做一件事：把当前内核换成 XanMod LTS（默认 6.18），并让 BBR + fq 在新内核上持久生效。

设计约束（fail-closed）：
- 只接受 Debian / Ubuntu 明确支持的发行版与 codename，其余拒绝。
- 源固定为 deb.xanmod.org，Signed-By 固定为 XanMod 官方 keyring，且校验指纹。
- 只装元包 `linux-xanmod-lts-<level>`，不装 `linux-image-*` 具体版本，跟随 LTS 线升级。
- 不卸载旧内核；回退入口单独提供，旧内核必须手动确认后删除。
- 不自动重启；重启只问一次，默认"稍后"。
"""
import os
from pathlib import Path
import platform
import re
import subprocess
import sys

KEYRING = Path("/usr/share/keyrings/xanmod-archive-keyring.gpg")
KEY_FPR = "D38D7D1DA1349567ADED882D86F7D09EE734E623"
SOURCE = Path("/etc/apt/sources.list.d/xanmod-release.list")
SYSCTL_DIR = Path("/etc/sysctl.d")
SYSCTL_FILE = SYSCTL_DIR / "99-vpskit-bbr.conf"
SUPPORTED = {
    ("debian", "12"): "bookworm",
    ("debian", "13"): "trixie",
    ("ubuntu", "24.04"): "noble",
}
LEVELS = ("x64v1", "x64v2", "x64v3", "x64v4")
ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C",
       "DEBIAN_FRONTEND": "noninteractive"}


class Refused(Exception):
    pass


def need(test, message):
    if not test:
        raise Refused(message)


def run(*args, capture=True):
    return subprocess.run(list(args), stdin=subprocess.DEVNULL, env=ENV, text=True,
                          stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.PIPE if capture else None, check=True)


def out(*args):
    return run(*args).stdout.strip()


def release():
    info = platform.freedesktop_os_release()
    distro, version = info.get("ID", ""), info.get("VERSION_ID", "")
    need((distro, version) in SUPPORTED,
         f"不支持 {distro} {version}；仅支持 Debian 12/13 与 Ubuntu 24.04")
    return distro, SUPPORTED[(distro, version)]


def cpu_level():
    """按 CPU 特性选择 x86-64 微架构级别；不确定就取最低，绝不猜高。"""
    flags = Path("/proc/cpuinfo").read_text()
    flags = flags[flags.find("flags"):][:4000].split("\n")[0].split()
    have = set(flags)
    arch = platform.machine()
    if arch != "x86_64":
        raise Refused(f"架构 {arch} 不支持 XanMod x86-64 内核；未做任何修改")
    # v3 需要 AVX2 + BMI1/BMI2 + FMA + MOVBE；v4 再要 AVX-512 F/BW/CD/DQ/VL
    v3 = {"avx2", "bmi1", "bmi2", "fma", "movbe"}
    v4 = {"avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl"}
    if v4 <= have:
        return "x64v4"
    if v3 <= have:
        return "x64v3"
    need("cx16" in have, "CPU 连 x86-64-v2 都不满足；未做任何修改")
    return "x64v2"


def running_xanmod():
    """当前是否已在运行 XanMod 内核。"""
    return "xanmod" in platform.release()


def installed_meta(level):
    name = f"linux-xanmod-lts-{level}"
    res = subprocess.run(["dpkg-query", "-W", "-f=${Status}", name],
                         env=ENV, text=True, capture_output=True)
    return "install ok installed" in res.stdout


def verify_key():
    need(KEYRING.is_file(), f"缺少 XanMod keyring：{KEYRING}；未做任何修改")
    res = subprocess.run(["gpg", "--no-default-keyring", "--keyring", str(KEYRING),
                          "--with-colons", "--fingerprint"],
                         env=ENV, text=True, capture_output=True)
    need(res.returncode == 0, "无法读取 XanMod keyring；未做任何修改")
    # 必须恰好一把 key，且该 key 的主指纹等于期望值。
    # 用「集合包含」会让 keyring 里多出来的任何一把 key 都静默通过。
    keys = 0
    primary = None
    for line in res.stdout.splitlines():
        if line.startswith("pub:"):
            keys += 1
        elif line.startswith("fpr:") and keys == 1 and primary is None:
            primary = line.split(":")[9].upper()
    need(keys == 1, f"XanMod keyring 含 {keys} 把 key（期望恰好 1 把）；未做任何修改")
    need(primary == KEY_FPR.upper(),
         f"XanMod keyring 指纹不匹配（期望 {KEY_FPR}，实际 {primary or '(空)'}）；未做任何修改")


def write_source(codename):
    want = (f"deb [signed-by={KEYRING}] http://deb.xanmod.org {codename} main\n").encode()
    # 先看符号链接再看存在性：悬空符号链接 exists() 为假，会被误认为“不存在”而写入目标位置。
    need(not SOURCE.is_symlink(), f"{SOURCE} 是符号链接，拒绝修改")
    if SOURCE.exists():
        current = SOURCE.read_bytes()
        # 只在“已经是完全相同的一行”时才认领。旧写法只要求文件里任意位置出现
        # signed-by= 和 deb.xanmod.org，于是带额外 components、[arch=…]、deb-src
        # 或注释的已有条目会被整行替换掉——那是别人的配置，不能被静默丢弃。
        need(current == want,
             f"{SOURCE} 已存在且内容与目标不同；拒绝覆盖，请手动核对。\n"
             f"  当前：{current.decode(errors='replace').strip()}\n"
             f"  目标：{want.decode().strip()}")
        return False
        stage = SOURCE.with_name(SOURCE.name + ".vpskit-new")
        stage.write_bytes(want)
        os.chmod(stage, 0o644)
        os.replace(stage, SOURCE)
        return True
    SOURCE.write_bytes(want)
    os.chmod(SOURCE, 0o644)
    return True


def write_sysctl():
    content = b"net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n"
    need(not SYSCTL_FILE.is_symlink(), f"{SYSCTL_FILE} 是符号链接，拒绝修改")
    if SYSCTL_FILE.exists():
        need(SYSCTL_FILE.read_bytes() == content,
             f"{SYSCTL_FILE} 已存在且内容不同；拒绝覆盖，请手动核对")
        return False
    SYSCTL_FILE.write_bytes(content)
    os.chmod(SYSCTL_FILE, 0o644)
    return True


def foreign_bbr_configs():
    """其他工具留下的 BBR 持久配置：只报告，不删除。"""
    hits = []
    # /etc/sysctl.conf 是 systemd-sysctl 最后读取的文件，会覆盖 sysctl.d 里的设置；
    # 只扫 sysctl.d/*.conf 会把“写了但重启后不生效”判成已持久化。
    candidates = [Path("/etc/sysctl.conf"), *sorted(SYSCTL_DIR.glob("*.conf"))]
    for f in candidates:
        if f == SYSCTL_FILE:
            continue
        try:
            text = f.read_text(errors="replace")
        except OSError:
            continue
        if re.search(r"(?m)^\s*net\.ipv4\.tcp_congestion_control\s*=", text):
            hits.append(f)
    return hits


def plan_text(level):
    return (
        f"  内核：当前 {platform.release()} -> XanMod LTS 元包 linux-xanmod-lts-{level}\n"
        f"  源：deb.xanmod.org（Signed-By {KEYRING}，指纹 {KEY_FPR[:16]}…）\n"
        f"  持久化：{SYSCTL_FILE}（fq + bbr）\n"
        f"  不卸载旧内核，不自动重启"
    )


def apply(level):
    distro, codename = release()
    need(os.geteuid() == 0, "需要 root")
    verify_key()
    changed_source = write_source(codename)
    print("  源文件：" + ("已写入" if changed_source else "已是最新") + f"（{SOURCE}）")

    print("  刷新 XanMod 索引…")
    run("apt-get", "update", "-o", "APT::Update::Error-Mode=any")

    meta = f"linux-xanmod-lts-{level}"
    if installed_meta(level):
        print(f"  {meta} 已安装，跳过")
    else:
        print(f"  安装 {meta} …")
        run("apt-get", "install", "-y", "--no-install-recommends", "--no-remove", meta)

    need(installed_meta(level), f"{meta} 安装后未核验到已安装状态；请检查 apt 输出")
    changed_sysctl = write_sysctl()
    print("  持久化配置：" + ("已写入" if changed_sysctl else "已存在且一致") + f"（{SYSCTL_FILE}）")

    foreign = foreign_bbr_configs()
    if foreign:
        print("  注意：以下文件也设置了 congestion_control，本工具未修改：", file=sys.stderr)
        for f in foreign:
            print(f"    {f}", file=sys.stderr)

    print("\n完成：XanMod LTS 已就绪，重启后生效。")
    print("  当前内核仍是 " + platform.release() + "（重启前不会切换）")
    print("  旧内核保留，回退：bash net/bbr3.sh --rollback")


def rollback():
    need(os.geteuid() == 0, "需要 root")
    level = cpu_level()
    meta = f"linux-xanmod-lts-{level}"
    removed = False
    if installed_meta(level):
        print(f"卸载 {meta}（只删元包，不删具体内核包）…")
        run("apt-get", "remove", "-y", meta)
        removed = True
    else:
        print(f"未找到由本工具安装的元包 {meta}；可能已卸载，或当前 CPU 级别与其不同。")
    # 源文件也是本工具写的：不删掉它，系统会一直带着一个指向 XanMod 的 apt 源。
    if SOURCE.exists() and not SOURCE.is_symlink():
        current = SOURCE.read_bytes()
        if b"deb.xanmod.org" in current:
            SOURCE.unlink()
            print(f"已删除 {SOURCE}")
            run("apt-get", "update")   # 让 apt 索引不再引用已删除的源
            removed = True
        else:
            print(f"{SOURCE} 不是 XanMod 源，保留未动。")
    if SYSCTL_FILE.exists():
        SYSCTL_FILE.unlink()
        print(f"已删除 {SYSCTL_FILE}")
        removed = True
    need(removed, "没有找到由本工具安装的任何内容；系统未修改")
    print("注意：具体内核包仍在 /boot；确认新内核不再需要后再手动清理，避免删掉当前内核。")
    cc = Path("/proc/sys/net/ipv4/tcp_congestion_control")
    if cc.is_file() and cc.read_text(errors="replace").strip() == "bbr":
        print("当前运行内核仍在使用 bbr；如需回到发行版内核，请重启后确认 uname -r。")


def main(argv):
    mode, rest = (argv[0], argv[1:]) if argv else ("--apply", [])
    if mode in ("-h", "--help"):
        print("用法：bash net/bbr3.sh [--dry-run | --apply | --rollback]")
        print("  --dry-run   仅显示计划（默认直接执行）")
        print("  --apply     兼容旧调用（现在默认执行）")
        print("  --rollback  移除元包与持久化配置（不删具体内核包）")
        return 0
    need(not rest, f"未知参数：{rest}")
    level = cpu_level()
    if mode == "--rollback":
        rollback()
        return 0
    if mode not in ("--dry-run", "--apply"):
        raise Refused(f"未知参数：{mode}")
    if mode == "--dry-run":
        print("dry-run：BBRv3（XanMod LTS）计划")
        print(plan_text(level))
        if running_xanmod():
            print(f"  当前已在运行 XanMod（{platform.release()}）；仍会换成 LTS 线")
        return 0
    need(sys.stdin.isatty(), "需要交互终端确认；未执行")
    print("BBRv3（XanMod LTS）计划：")
    print(plan_text(level))
    if input(f"确认执行？[y/N] ").lower() != "y":
        print("已取消；未做任何修改。")
        return 3
    apply(level)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Refused as exc:
        print(f"拒绝/未完成：{exc}", file=sys.stderr)
        sys.exit(2)
    except (OSError, subprocess.SubprocessError) as exc:
        print(f"未完成：{exc}", file=sys.stderr)
        sys.exit(1)
