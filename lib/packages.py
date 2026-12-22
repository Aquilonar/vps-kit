"""Install from a fresh isolated APT universe, never from host package lists."""
import os
from pathlib import Path
import platform
import re
import runpy
import subprocess
import sys
import tempfile

mirror = runpy.run_path(str(Path(__file__).with_name("mirror.py")))


def candidate(name, policy):
    values = re.findall(r"^  Candidate: (\S+)$", policy, re.M)
    if len(values) != 1 or not re.fullmatch(r"[0-9][A-Za-z0-9.+:~\-]*", values[0]):
        raise ValueError(f"无候选版本: {name}")
    # An installed-only version in dpkg status is not a repository candidate.
    version = values[0]
    stanza = re.search(r"^(?: \*\*\*|    ) " + re.escape(version)
                       + r" +[0-9]+\n((?: {8,}[^\n]+\n?)+)", policy, re.M)
    if not stanza or not re.search(r"^ +\d+ https://", stanza[1], re.M):
        raise ValueError(f"版本不在已验证索引内: {name}")
    return name+"="+version


def prepare(root, content):
    stage = root/"vendor.sources"
    mirror["control"](stage, content)
    conf = root/"apt.conf"
    mirror["control"](conf, f'''Dir::Etc::parts "{root}/empty";
Dir::Etc::main "{root}/none";
Dir::Etc::sourcelist "{stage}";
Dir::Etc::sourceparts "-";
Dir::Etc::preferences "-";
Dir::Etc::preferencesparts "-";
Dir::State::lists "{root}/lists";
Dir::Cache "{root}";
Dir::Cache::archives "{root}/archives";
Acquire::AllowInsecureRepositories "false";
Acquire::AllowDowngradeToInsecureRepositories "false";
APT::Get::AllowUnauthenticated "false";
APT::Update::Error-Mode "any";
''')
    mirror["prepare_download_dirs"](root, ("lists","archives"))
    return conf


def install(names):
    # 无交互终端 = 未执行（返回 3，与全仓约定一致），不是“失败”也不是“成功”。
    if not sys.stdin.isatty():
        raise SystemExit(3)
    if os.geteuid() != 0:
        raise ValueError("需要 root")
    release = platform.freedesktop_os_release()
    distro = release.get("ID", "")
    version = release.get("VERSION_ID", "")
    mirror["target"](distro, version)   # 与 mirror.py 共用同一张支持矩阵
    if not names or not all(re.fullmatch(r"[a-z0-9][a-z0-9+.-]*", n) for n in names):
        raise ValueError("无效包名")
    source = Path("/etc/apt/sources.list.d") / mirror["target"](distro, version)[0]
    expected = []
    content = mirror["render"](source.read_text(), distro, expected, switch=False)
    if input("只使用列入白名单的发行版归档，联网刷新独立索引？[y/N] ").lower() != "y":
        return 3
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        conf = prepare(root, content)
        env = dict(PATH="/usr/sbin:/usr/bin:/sbin:/bin", LC_ALL="C", APT_CONFIG=str(conf))
        def execute(*args, capture=False):
            return subprocess.run(args, env=env, check=True, text=True,
                                  stdout=subprocess.PIPE if capture else None).stdout
        execute("apt-get","update")
        mirror["verify_indexes"](root/"lists", expected, distro, Path(f"/usr/share/keyrings/{distro}-archive-keyring.gpg"))
        pins = [candidate(n,execute("apt-cache","policy",n,capture=True)) for n in names]
        # 用户已在上面确认过；这里必须带 -y，否则 apt 会二次询问，
        # 在 stdin 不可读时整笔事务失败而不是按已确认执行。
        args = ["--no-remove","--no-install-recommends","-y","install",*pins]
        execute("apt-get","--simulate",*args)
        if input("安装以上事务？[y/N] ").lower() != "y": return 3
        execute("apt-get",*args)
        for pin in pins:
            name, _, version = pin.partition("=")
            status = execute("dpkg-query","-W","-f=${db:Status-Status}=${Version}",name,capture=True)
            if status != "installed="+version: raise ValueError("安装读回失败: "+pin)
    return 0


if __name__=="__main__":
    os.umask(0o077)
    try: sys.exit(install(sys.argv[1:]))
    except (ValueError,KeyError,OSError,EOFError,subprocess.SubprocessError) as exc: sys.exit(f"拒绝/未完成: {exc}")
