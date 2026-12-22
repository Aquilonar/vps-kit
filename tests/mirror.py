import runpy
import tempfile
from pathlib import Path
import unittest

mirror=runpy.run_path(str(Path(__file__).resolve().parents[1]/'lib/mirror.py'))
class TestMirror(unittest.TestCase):
    def test_download_permissions(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        import stat, subprocess
        for inaccessible in (False, True):
            with tempfile.TemporaryDirectory() as d:
                work=Path(d)
                worker=SimpleNamespace(pw_uid=42,pw_gid=43)
                with patch("pwd.getpwnam",return_value=worker), patch("os.chown") as ownership, patch("subprocess.run") as check:
                    if inaccessible:
                        check.side_effect=subprocess.CalledProcessError(1,"test")
                        with self.assertRaises(subprocess.CalledProcessError):
                            mirror["prepare_download_dirs"](work,("lists",))
                    else:
                        mirror["prepare_download_dirs"](work,("lists","archives"))
                        for directory in ("lists","archives"):
                            parent=work/directory
                            self.assertEqual(stat.S_IMODE(parent.stat().st_mode),0o711)
                            self.assertEqual(stat.S_IMODE((parent/"partial").stat().st_mode),0o700)
                            ownership.assert_any_call(parent/"partial",42,43)
                            for flag in ("-x","-w"):
                                check.assert_any_call(["/usr/sbin/runuser","-u","_apt","--","/usr/bin/test",flag,str(parent/"partial")],check=True)
                        self.assertEqual(stat.S_IMODE(work.stat().st_mode),0o711)

    def test_non_tty_is_not_silent(self):
        import contextlib, io, sys
        from unittest.mock import patch
        for args in (["--apply"], []):
            with self.subTest(args=args), patch.object(sys,"argv",["mirror.py",*args]), \
                 patch.object(sys.stdin,"isatty",return_value=False), \
                 contextlib.redirect_stderr(io.StringIO()) as err:
                # Exit 3 is distinct from success: a piped run must never look like
                # the mirror was already switched.
                with self.assertRaises(SystemExit) as raised:
                    mirror["main"]()
                self.assertEqual(raised.exception.code, 3)
                self.assertIn("非交互", err.getvalue())
                self.assertIn("未执行", err.getvalue())

    def test_production_prepare(self):
        import os, stat
        from types import SimpleNamespace
        from unittest.mock import patch
        packages = runpy.run_path(str(Path(__file__).resolve().parents[1]/"lib/packages.py"))
        chmod, chown = Path.chmod, os.chown
        for mask in (0, 0o022):
            for entry in ("mirror", "packages"):
                with self.subTest(mask=mask, entry=entry), tempfile.TemporaryDirectory() as d:
                    base=Path(d)
                    work=None
                    parents=["lists"] if entry=="mirror" else ["lists","archives"]
                    stage="debian.sources" if entry=="mirror" else "vendor.sources"
                    partials=set()
                    observed=[]
                    def owner(path, uid, gid):
                        if (uid,gid)==(42,43):
                            partials.add(Path(path))
                        else:
                            chown(path,uid,gid)
                    def inspect(mode):
                        expected={".":mode,stage:0o644,"apt.conf":0o644,"empty":0o755}
                        for parent in parents:
                            expected.update({parent:0o711,parent+"/partial":0o700})
                        self.assertEqual({p.relative_to(work).as_posix() for p in work.rglob("*")}, set(expected)-{"."})
                        for name, perm in expected.items():
                            p=work/name
                            st=p.stat()
                            self.assertEqual(stat.S_IMODE(st.st_mode),perm)
                            self.assertEqual((st.st_uid,st.st_gid),(os.geteuid(),os.getegid()))
                        self.assertEqual(partials,{work/p/"partial" for p in parents})
                    def publish(path, mode):
                        if path==work and mode==0o711:
                            inspect(0o700)
                            chmod(path,mode)
                            inspect(0o711)
                            observed.append(True)
                        else:
                            chmod(path,mode)
                    prev=os.umask(mask)
                    try:
                        with patch.object(Path,"chmod",publish), patch("os.chown",owner), patch("subprocess.run"), patch("pwd.getpwnam",return_value=SimpleNamespace(pw_uid=42,pw_gid=43)):
                            if entry=="mirror":
                                src=base/stage
                                src.write_text("Types: deb\nURIs: https://deb.debian.org/debian\nSuites: bookworm\nComponents: main\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n")
                                src.chmod(0o644)
                                def validate(stage, temp):
                                    nonlocal work
                                    work=temp
                                    mirror["prepare"](work)
                                mirror["apply"](src,"debian","12",validate)
                            else:
                                work=base
                                packages["prepare"](work,"fixture")
                        self.assertEqual(observed,[True])
                    finally:
                        os.umask(prev)

    def test_validate_before_publish(self):
        # 支持矩阵按 (发行版, 版本) 展开；每个受支持版本都要走同一条校验链。
        for distro, table in mirror['TARGETS'].items():
          for version,(name,suite,path,host,dest) in table.items():
            with tempfile.TemporaryDirectory() as t:
                f=Path(t)/name
                src=f"Types: deb\nURIs: https://{host}/{path}\nSuites: {suite}\nComponents: main\nSigned-By: /usr/share/keyrings/{distro}-archive-keyring.gpg\n"
                f.write_text(src)
                def reject(*args): raise ValueError('bad signature')
                with self.assertRaises(ValueError): mirror['apply'](f,distro,version,reject)
                self.assertEqual(f.read_text(),src)
                mirror['apply'](f,distro,version,lambda *args:None)
                self.assertIn(f"https://{dest}/{path}",f.read_text())
                identity=f.stat().st_ino
                mirror['apply'](f,distro,version,lambda *args:None)
                self.assertEqual(identity,f.stat().st_ino)
                security=src.replace(f"Suites: {suite}",f"Suites: {suite}-security").replace(host,"example.invalid")
                for bad in (src+'Trusted: yes\n', src+'\n'+security, src.replace('Types: deb','Types: deb-src')):
                    with self.assertRaises(ValueError): mirror['render'](bad,distro,version)
if __name__=='__main__': unittest.main()
