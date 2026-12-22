"""Only rewrite the primary distribution URI in a simple vendor .sources file."""
from pathlib import Path
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from datetime import datetime, timezone, timedelta
from email.parser import Parser
from email.utils import parsedate_to_datetime
from urllib.parse import urlsplit

# 发行版支持矩阵：key 是 Ubuntu 风格的最低版本（"12"/"13"/"24.04"）。
# 与 conn/ts.sh、lib/bbr3.py、base/preflight.sh 保持一致；任何一处新增版本都要同时改这里，
# 否则会出现“preflight 说支持、真正安装却拒绝”的矛盾。
TARGETS = {
    "debian": {
        "12": ("debian.sources", "bookworm", "debian", "deb.debian.org", "ftp.debian.org"),
        "13": ("debian.sources", "trixie", "debian", "deb.debian.org", "ftp.debian.org"),
    },
    "ubuntu": {
        "24.04": ("ubuntu.sources", "noble", "ubuntu", "archive.ubuntu.com", "us.archive.ubuntu.com"),
    },
}


def target(distro, version=None):
    """按发行版（和版本）取目标；版本省略时取唯一项，多项则要求显式版本。"""
    table = TARGETS.get(distro)
    if not table:
        raise ValueError("不支持的发行版")
    if version is None:
        if len(table) != 1:
            raise ValueError("该发行版有多个受支持版本，需要显式指定")
        return next(iter(table.values()))
    if version not in table:
        raise ValueError("不支持的发行版版本")
    return table[version]


def render(text, distro, version=None, expected=None, switch=True):
    _, suite, path, host, mirror = target(distro, version)
    key = f"/usr/share/keyrings/{distro}-archive-keyring.gpg"
    chunks = re.split(r"(\n[ \t]*\n)", text)
    count = 0
    for i in range(0, len(chunks), 2):
        chunk = chunks[i]
        if not chunk.strip():
            continue
        fields = {}
        for line in chunk.splitlines():
            if line.startswith("#") or not line.strip():
                continue
            k, sep, v = line.partition(":")
            if not sep or k in fields or k not in ("Types","URIs","Suites","Components","Signed-By","Architectures"):
                raise ValueError("不支持多行、覆盖信任或未知字段")
            fields[k] = v.strip()
        if not fields: continue
        suites = fields.get("Suites","").split()
        if not suites or fields.get("Signed-By") != key:
            raise ValueError("需显式发行版归档 keyring 及 Suites")
        uri = fields.get("URIs","").rstrip("/")
        if fields.get("Types") != "deb" or not re.fullmatch(r"[a-z0-9-]+(?: [a-z0-9-]+)*", fields.get("Components","")):
            raise ValueError("仅支持二进制归档及简单组件列表")
        if suites == [suite+"-security"]:
            locations = ("deb.debian.org/debian-security","security.debian.org/debian-security") if distro=="debian" else ("security.ubuntu.com/ubuntu",)
            if uri not in {f"{scheme}://{loc}" for scheme in ("http","https") for loc in locations}:
                raise ValueError("非官方安全仓库")
            uri = "https://" + uri.split("://")[1]
            chunks[i] = re.sub(r"(?m)^URIs:.*$","URIs: "+uri,chunk)
            if expected is not None: expected.extend((uri,s) for s in suites)
            continue
        if not set(suites) <= {suite,suite+"-updates",suite+"-backports"}:
            raise ValueError("不支持混合发行版")
        if fields.get("URIs","").rstrip("/") not in {f"{scheme}://{h}/{path}" for h in (host,mirror) for scheme in ("http","https")}:
            raise ValueError("不是支持的原发行版镜像")
        uri = f"https://{mirror}/{path}" if switch else uri.replace("http://","https://",1)
        chunks[i] = re.sub(r"(?m)^URIs:.*$","URIs: "+uri,chunk)
        if expected is not None: expected.extend((uri,s) for s in suites)
        count += 1
    if not count: raise ValueError("未找到可切换的主仓库")
    return "".join(chunks)


def owned(path, mode):
    os.chown(path, os.geteuid(), os.getegid())
    path.chmod(mode)


def control(path, content):
    fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w") as stream:
        stream.write(content)
    owned(path, 0o644)


def prepare_download_dirs(work, names):
    # The transaction owner retains exclusive write access to index/cache parents.
    # Only partial/ is writable by the download worker.
    import pwd
    worker = pwd.getpwnam("_apt")
    if worker.pw_uid == 0:
        raise ValueError("拒绝以 root 作为 APT 下载账户")
    owned(work, 0o700)
    empty = work/"empty"
    empty.mkdir(mode=0o700)
    owned(empty, 0o755)
    for name in names:
        parent = work/name
        parent.mkdir(mode=0o700)
        owned(parent, 0o711)
        partial = parent/"partial"
        partial.mkdir(mode=0o700)
        partial.chmod(0o700)
        os.chown(partial, worker.pw_uid, worker.pw_gid)
    work.chmod(0o711)
    for name in names:
        partial = work/name/"partial"
        subprocess.run(["/usr/sbin/runuser", "-u", "_apt", "--", "/usr/bin/test", "-x", str(partial)], check=True)
        subprocess.run(["/usr/sbin/runuser", "-u", "_apt", "--", "/usr/bin/test", "-w", str(partial)], check=True)


def verify_indexes(lists, expected, distro, key):
    now = datetime.now(timezone.utc)
    # Probe the verifier once per run rather than once per signed index.
    verifier = (["/usr/bin/gpgv"] if Path("/usr/bin/gpgv").is_file() else ["/usr/bin/sqv","--cleartext"])
    for uri, suite in expected:
        location = urlsplit(uri)
        prefix = (location.netloc + location.path).replace("/", "_")
        index = lists / f"{prefix}_dists_{suite}_InRelease"
        with tempfile.TemporaryDirectory() as work:
            output = Path(work)/"release"
            subprocess.run([*verifier, "--keyring", str(key), "--output", str(output), str(index)],
                           check=True, env={"PATH":"/usr/bin:/bin","LC_ALL":"C"})
            signed = output.read_text()
        meta = Parser().parsestr(signed)
        # Ubuntu pockets share the base codename. Debian Release Suite is a moving alias.
        valid_suite = (meta["Suite"] == suite and meta["Codename"] == "noble" if distro == "ubuntu"
                       else meta["Codename"] == suite and meta["Suite"] in
                       {alias + suite.removeprefix("bookworm") for alias in ("stable","oldstable","oldoldstable","bookworm")})
        if not valid_suite or meta["Origin"] != {"debian":"Debian","ubuntu":"Ubuntu"}[distro]:
            raise ValueError(f"签名归档元数据不匹配: {suite}")
        if parsedate_to_datetime(meta["Date"]) > now + timedelta(minutes=5):
            raise ValueError("未来的归档日期")
        if meta["Valid-Until"] and parsedate_to_datetime(meta["Valid-Until"]) <= now:
            raise ValueError("归档已过期")


def apply(source, distro, version, validate):
    if not source.is_file() or source.resolve() != source or source.stat().st_nlink != 1:
        raise ValueError("拒绝非普通源文件")
    before = source.read_bytes()
    proposed = render(before.decode(), distro, version)
    with tempfile.TemporaryDirectory(dir=source.parent) as temp:
        stage = Path(temp)/source.name
        control(stage, proposed)
        validate(stage,Path(temp))
        Path(temp).chmod(0o700)
        shutil.copystat(source,stage)
        if source.resolve()!=source or source.read_bytes()!=before:
            raise ValueError("验证期间配置变化")
        if proposed.encode() != before:
            os.replace(stage,source)


def prepare(temp):
    conf = temp/"apt.conf"
    control(conf, f'Dir::Etc::parts "{temp}/empty"; Dir::Etc::main "{temp}/none";\n')
    prepare_download_dirs(temp, ("lists",))
    return conf


def main():
    if not sys.stdin.isatty():
        # Exit 3 is distinct from success and from validation failures: a piped run
        # must never look like "mirror already switched".
        print("非交互：未执行换源，未修改任何文件；请在交互控制台运行。", file=sys.stderr)
        raise SystemExit(3)
    import platform
    release = platform.freedesktop_os_release()
    distro = release["ID"]
    version = release.get("VERSION_ID", "")
    name,_,path,_,mirror = target(distro, version)
    source = Path("/etc/apt/sources.list.d")/name
    print(f"仅更新 {source} 主仓库为 https://{mirror}/{path}，保留安全仓库。")
    if input("在线验证签名索引并保存？[y/N] ").lower() != "y":
        print("已取消：未修改任何文件。", file=sys.stderr)
        raise SystemExit(3)
    if os.geteuid()!=0 or source.stat().st_uid!=0 or stat.S_IMODE(source.stat().st_mode)&0o022:
        raise ValueError("需要 root 和安全的配置文件权限")
    def validate(stage, temp):
        lists=temp/"lists"
        # Isolated lists: no stale index can mask failure. Disable site update hooks.
        conf = prepare(temp)
        subprocess.run(["apt-get","-o",f"Dir::Etc::sourcelist={stage}",
                        "-o","Dir::Etc::sourceparts=-","-o",f"Dir::State::lists={lists}",
                        "-o","APT::Update::Error-Mode=any","-o","Acquire::AllowInsecureRepositories=false",
                        "update"],check=True,env={"PATH":"/usr/sbin:/usr/bin:/sbin:/bin","LC_ALL":"C","APT_CONFIG":str(conf)})
        expected = []
        render(stage.read_text(), distro, expected, switch=False)
        verify_indexes(lists, expected, distro, Path(f"/usr/share/keyrings/{distro}-archive-keyring.gpg"))
    apply(source,distro,version,validate)
    print("镜像验证通过并已保存；尚未刷新全局 APT 索引。")

if __name__=="__main__":
    os.umask(0o077)
    try: main()
    except EOFError: pass
    except (ValueError,OSError,KeyError,subprocess.SubprocessError) as e: sys.exit(str(e))
