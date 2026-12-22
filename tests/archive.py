"""Verify local clearsigned Release files; ephemeral test key is never trusted by the host."""
import subprocess, tempfile, runpy
from datetime import datetime, timezone, timedelta
from email.utils import format_datetime
from pathlib import Path

verify = runpy.run_path("lib/mirror.py")["verify_indexes"]
with tempfile.TemporaryDirectory() as d:
    root=Path(d)
    home=root/"gnupg"
    home.mkdir(mode=0o700)
    gpg=["gpg","--no-options","--homedir",str(home),"--batch","--yes","--pinentry-mode","loopback","--passphrase",""]
    subprocess.run(gpg+["--quick-generate-key","Fixture <test@invalid>","ed25519","sign","1d"],check=True)
    key=root/"keyring.gpg"
    key.write_bytes(subprocess.check_output(gpg+["--export"]))
    uri="https://ftp.debian.org/debian"
    expected=[(uri,"bookworm"),(uri,"bookworm-updates")]
    now=datetime.now(timezone.utc)
    def sign(suite, codename, days):
        dest=root/f"ftp.debian.org_debian_dists_{suite}_InRelease"
        content=f"Origin: Debian\nSuite: {suite}\nCodename: {codename}\nDate: {format_datetime(now)}\nValid-Until: {format_datetime(now+timedelta(days=days))}\n"
        subprocess.run(gpg+["--output",str(dest),"--clearsign"],input=content,text=True,check=True)
        return dest
    def reject():
        try: verify(root,expected,"debian",key)
        except (ValueError,subprocess.CalledProcessError): return
        raise AssertionError("invalid archive accepted")
    sign("bookworm-updates","bookworm-updates",1)
    reject() # missing primary pocket
    sign("bookworm","bullseye",1); reject()
    sign("bookworm","bookworm",-1); reject()
    f=sign("bookworm","bookworm",1)
    verify(root,expected,"debian",key)
    f.write_bytes(f.read_bytes().replace(b"Origin: Debian",b"Origin: Forged"))
    reject()
    # Exercise APT's own Release -> Packages hash chain without a network method.
    import hashlib, os
    suite=root/"repo/dists/bookworm"
    binary=suite/"main/binary-amd64"
    binary.mkdir(parents=True)
    package=b"Package: fixture\nVersion: 1\nArchitecture: amd64\nDescription: fixture only\n\n"
    (binary/"Packages").write_bytes(package)
    release=(f"Origin: Debian\nLabel: Debian\nSuite: bookworm\nCodename: bookworm\n"
             f"Date: {format_datetime(now)}\nValid-Until: {format_datetime(now+timedelta(days=1))}\n"
             f"Architectures: amd64\nComponents: main\nSHA256:\n {hashlib.sha256(package).hexdigest()} {len(package)} main/binary-amd64/Packages\n")
    subprocess.run(gpg+["--clearsign","--output",str(suite/"InRelease")],input=release,text=True,check=True)
    sources=root/"fixture.sources"
    sources.write_text(f"Types: deb\nURIs: file:{root}/repo\nSuites: bookworm\nComponents: main\nSigned-By: {key}\n")
    (root/"status").touch()
    (root/"lists/partial").mkdir(parents=True)
    conf=root/"apt.conf"
    (root/"empty").mkdir()
    conf.write_text(f'''Dir::Etc::parts "{root}/empty";
Dir::Etc::main "{root}/none";
Dir::Etc::sourcelist "{sources}";
Dir::Etc::sourceparts "-";
Dir::State::status "{root}/status";
Dir::State::lists "{root}/lists";
Dir::Cache "{root}";
Dir::Log "{root}";
APT::Architecture "amd64";
APT::Update::Error-Mode "any";
''')
    env={"APT_CONFIG":str(conf),"PATH":"/usr/bin:/bin","LC_ALL":"C","HOME":d}
    subprocess.run(["apt-get","update"],check=True,env=env)
    policy=subprocess.check_output(["apt-cache","policy","fixture"],env=env,text=True)
    assert 'Candidate: 1' in policy, policy
    # The production selector only accepts HTTPS rows. Use actual APT formatting.
    select=runpy.run_path("lib/packages.py")["candidate"]
    assert select("fixture",policy.replace("file:", "https://fixture.invalid")) == "fixture=1"
print("local signed archive fixtures: PASS")
