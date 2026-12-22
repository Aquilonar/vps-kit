"""BBRv3 / XanMod LTS 离线测试：全部使用私有夹具，不联网、不安装、不改宿主。"""
import importlib.util
import io
import contextlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    'bbr3', Path(__file__).resolve().parents[1] / 'lib/bbr3.py')
b = importlib.util.module_from_spec(spec)
spec.loader.exec_module(b)


class Bbr3Tests(unittest.TestCase):
    def test_cpu_level_never_overclaims(self):
        cases = [
            ({"avx2", "bmi1", "bmi2", "fma", "movbe", "avx512f", "avx512bw",
              "avx512cd", "avx512dq", "avx512vl"}, "x64v4"),
            ({"avx2", "bmi1", "bmi2", "fma", "movbe"}, "x64v3"),
            ({"cx16"}, "x64v2"),
        ]
        for flags, expect in cases:
            text = "flags\t\t: " + " ".join(sorted(flags)) + "\n"
            with patch.object(Path, "read_text", return_value=text), \
                 patch.object(b.platform, "machine", return_value="x86_64"):
                self.assertEqual(b.cpu_level(), expect, flags)
        # 连 v2 都不满足必须拒绝，不能悄悄降级安装。
        with patch.object(Path, "read_text", return_value="flags\t\t: fpu lm\n"), \
             patch.object(b.platform, "machine", return_value="x86_64"):
            with self.assertRaises(b.Refused):
                b.cpu_level()
        # 非 x86_64 直接拒绝。
        with self.assertRaises(b.Refused):
            with patch.object(b.platform, "machine", return_value="aarch64"):
                b.cpu_level()

    def test_release_whitelist(self):
        for ident, version, ok in [("debian", "12", True), ("debian", "13", True),
                                   ("ubuntu", "24.04", True), ("debian", "11", False),
                                   ("ubuntu", "22.04", False), ("centos", "9", False)]:
            info = {"ID": ident, "VERSION_ID": version}
            with patch.object(b.platform, "freedesktop_os_release", return_value=info):
                if ok:
                    self.assertEqual(b.release()[0], ident)
                else:
                    with self.assertRaises(b.Refused):
                        b.release()

    def test_key_fingerprint_is_enforced(self):
        # 真实的 gpg --with-colons 输出：每把 key 有一条 pub: 记录，
        # 后面跟着主指纹的 fpr: 记录（子钥还会再来一组 sub:/fpr:）。
        # 只喂 fpr: 行不是真实形状，会让“恰好一把 key”的判定失去意义。
        def keyring(*fprs):
            lines = []
            for f in fprs:
                lines.append("pub:u:255:22:AAAA:0:0::::::scESC::::::23::0:")
                lines.append(f"fpr:::::::::{f}:")
                lines.append("sub:u:255:22:BBBB:0:0::::::s::::::23:")
                lines.append("fpr:::::::::1111111111111111111111111111111111111111:")
            return "\n".join(lines) + "\n"
        good = keyring(b.KEY_FPR)
        bad = keyring("0000000000000000000000000000000000000000")
        # 多塞一把 key：主指纹仍然匹配，但信任集合被扩大，必须拒绝。
        extra = keyring(b.KEY_FPR, "2222222222222222222222222222222222222222")
        with patch.object(Path, "is_file", return_value=False):
            with self.assertRaises(b.Refused):
                b.verify_key()
        with patch.object(Path, "is_file", return_value=True), \
             patch.object(b.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, good, "")
            b.verify_key()
            run.return_value = subprocess.CompletedProcess([], 0, bad, "")
            with self.assertRaises(b.Refused):
                b.verify_key()
            run.return_value = subprocess.CompletedProcess([], 0, extra, "")
            with self.assertRaises(b.Refused):
                b.verify_key()
            run.return_value = subprocess.CompletedProcess([], 1, "", "boom")
            with self.assertRaises(b.Refused):
                b.verify_key()

    def test_source_and_sysctl_refuse_foreign_content(self):
        with tempfile.TemporaryDirectory() as d:
            src = Path(d) / "xanmod-release.list"
            sysctl = Path(d) / "99-vpskit-bbr.conf"
            with patch.object(b, "SOURCE", src), patch.object(b, "SYSCTL_FILE", sysctl):
                # 新建：写入成功，幂等。
                self.assertTrue(b.write_source("trixie"))
                self.assertIn("signed-by=", src.read_text())
                self.assertFalse(b.write_source("trixie"))
                self.assertTrue(b.write_sysctl())
                self.assertFalse(b.write_sysctl())
                # 外来内容：拒绝覆盖。
                src.write_text("deb http://evil.invalid/ trixie main\n")
                with self.assertRaises(b.Refused):
                    b.write_source("trixie")
                self.assertIn("evil.invalid", src.read_text())
                sysctl.write_text("net.ipv4.tcp_congestion_control=cubic\n")
                with self.assertRaises(b.Refused):
                    b.write_sysctl()
                sysctl.write_text("net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n")
                # 符号链接：即使是悬空链接也必须拒绝（exists() 为假也不能写）。
                src.unlink()
                src.symlink_to(Path(d) / "elsewhere")
                with self.assertRaises(b.Refused):
                    b.write_source("trixie")
                self.assertFalse((Path(d) / "elsewhere").exists())
                # sysctl 同理。
                sysctl.unlink()
                sysctl.symlink_to(Path(d) / "sysctl-target")
                with self.assertRaises(b.Refused):
                    b.write_sysctl()
                self.assertFalse((Path(d) / "sysctl-target").exists())

    def test_foreign_bbr_configs_are_reported_not_deleted(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            ours = base / "99-vpskit-bbr.conf"
            other = base / "99-kejilion-bbr.conf"
            ours.write_text("net.ipv4.tcp_congestion_control=bbr\n")
            other.write_text("net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n")
            (base / "unrelated.conf").write_text("vm.swappiness=10\n")
            with patch.object(b, "SYSCTL_FILE", ours), \
                 patch.object(b, "SYSCTL_DIR", base):
                hits = b.foreign_bbr_configs()
            self.assertEqual(hits, [other])
            self.assertTrue(other.exists())

    def test_apply_is_idempotent_and_never_uninstalls(self):
        calls = []
        installed = {"value": False}

        def fake_run(*args, capture=True):
            calls.append(args)
            if args[:2] == ("apt-get", "install"):
                installed["value"] = True
            return subprocess.CompletedProcess(list(args), 0, "", "")

        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            with patch.object(b, "release", return_value=("debian", "trixie")), \
                 patch.object(b.os, "geteuid", return_value=0), \
                 patch.object(b, "verify_key"), \
                 patch.object(b, "SOURCE", base / "src.list"), \
                 patch.object(b, "SYSCTL_FILE", base / "bbr.conf"), \
                 patch.object(b, "foreign_bbr_configs", return_value=[]), \
                 patch.object(b, "installed_meta", side_effect=lambda l: installed["value"]), \
                 patch.object(b, "run", fake_run), \
                 contextlib.redirect_stdout(io.StringIO()):
                b.apply("x64v3")
        flat = " ".join(" ".join(str(a) for a in c) for c in calls)
        self.assertIn("apt-get update", flat)
        self.assertIn("install", flat)
        self.assertIn("linux-xanmod-lts-x64v3", flat)
        # 绝不出现卸载动作：只允许 install/update。注意 --no-remove 是保护开关，不是卸载。
        verbs = {str(a) for c in calls for a in c if str(a) in
                 ("install", "remove", "purge", "autoremove", "upgrade", "dist-upgrade")}
        self.assertEqual(verbs, {"install"})
        self.assertIn("--no-remove", flat)

    def test_dry_run_never_touches_the_system(self):
        with patch.object(b, "cpu_level", return_value="x64v3"), \
             patch.object(b, "run", side_effect=AssertionError("dry-run 不应调用系统命令")), \
             patch.object(b.subprocess, "run",
                          side_effect=AssertionError("dry-run 不应调用系统命令")), \
             contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(b.main(["--dry-run"]), 0)
        text = out.getvalue()
        self.assertIn("linux-xanmod-lts-x64v3", text)
        self.assertIn("不卸载旧内核", text)

    def test_apply_requires_confirmation_and_tty(self):
        with patch.object(b, "cpu_level", return_value="x64v3"), \
             patch.object(b.sys.stdin, "isatty", return_value=False):
            with self.assertRaises(b.Refused):
                b.main(["--apply"])
        with patch.object(b, "cpu_level", return_value="x64v3"), \
             patch.object(b.sys.stdin, "isatty", return_value=True), \
             patch.object(b, "apply") as apply, \
             patch("builtins.input", return_value="n"), \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(b.main(["--apply"]), 3)
        apply.assert_not_called()


if __name__ == '__main__':
    unittest.main()
