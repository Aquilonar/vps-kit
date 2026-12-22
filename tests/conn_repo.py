"""组网模块离线测试：不联网、不安装、不写宿主。

覆盖：
- conn_pinned_install 的配置校验（缺项/越界 URL/latest/非法摘要一律拒绝）
- 摘要不匹配必须拒绝且不留目标文件
- 摘要匹配才安装，并且安装后必须能通过 verify
- 官方源安装器必须校验 keyring 指纹
"""
from pathlib import Path
import subprocess
import tempfile
import unittest

CONN_SH = str(Path(__file__).resolve().parents[1] / 'lib/conn.sh')


def load(shell):
    """在子 shell 里 source lib/conn.sh 并执行给定片段。"""
    script = 'set -uo pipefail\nCONN_CONF_DIR="$1"\nsource "$2"\nshift 2\n' + shell
    return subprocess.run(['bash', '-c', script, 'x'], capture_output=True, text=True)


class ConnPinnedTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.base = Path(self.dir.name)
        self.conf = self.base / 'conn'
        self.conf.mkdir()
        self.dest = self.base / 'bin' / 'tool'
        self.dest.parent.mkdir()

    def tearDown(self):
        self.dir.cleanup()

    def run_snippet(self, snippet):
        script = ('set -uo pipefail\n'
                  f'CONN_CONF_DIR="{self.conf}"\n'
                  f'source "{CONN_SH}"\n' + snippet)
        return subprocess.run(['bash', '-c', script], capture_output=True, text=True)

    def write_conf(self, **kw):
        lines = []
        for k in ('VERSION', 'URL', 'SHA256'):
            if k in kw:
                lines.append(f'{k}={kw[k]}')
        (self.conf / 'tool.conf').write_text('\n'.join(lines) + '\n')

    def test_missing_conf_refuses(self):
        r = self.run_snippet(f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
        self.assertEqual(r.returncode, 2)
        self.assertIn('缺少', r.stderr)
        self.assertFalse(self.dest.exists())

    def test_rejects_latest_and_escaping_url(self):
        for url in ('https://example.invalid/v/latest/tool-1.2.3.tgz',
                    'https://example.invalid/v/../../etc/tool-1.2.3',
                    'https://evil.invalid/v/tool-1.2.3.tgz'):
            self.write_conf(VERSION='1.2.3', URL=url, SHA256='a' * 64)
            r = self.run_snippet(
                f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
            self.assertEqual(r.returncode, 2, url)
            self.assertFalse(self.dest.exists(), url)

    def test_rejects_url_without_version(self):
        self.write_conf(VERSION='1.2.3', URL='https://example.invalid/v/tool-9.9.9.tgz',
                        SHA256='a' * 64)
        r = self.run_snippet(f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
        self.assertEqual(r.returncode, 2)
        self.assertIn('版本', r.stderr)

    def test_rejects_bad_digest_format(self):
        for sha in ('abc', 'z' * 64, ''):
            self.write_conf(VERSION='1.2.3',
                            URL='https://example.invalid/v/tool-1.2.3.tgz', SHA256=sha)
            r = self.run_snippet(
                f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
            self.assertEqual(r.returncode, 2, sha)

    def test_digest_mismatch_refuses_and_leaves_nothing(self):
        payload = self.base / 'payload'
        payload.write_bytes(b'fixture payload\n')
        self.write_conf(VERSION='1.2.3',
                        URL='https://example.invalid/v/tool-1.2.3.bin', SHA256='0' * 64)
        # 用 file:// 模拟下载并替换 curl 为 cp
        r = self.run_snippet(
            f'curl() {{ local out; while (($#)); do if [[ $1 == --output ]]; then out=$2; fi; shift; done; cp "{payload}" "$out"; }}\n'
            f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
        self.assertEqual(r.returncode, 2, r.stderr)
        self.assertIn('摘要不匹配', r.stderr)
        self.assertFalse(self.dest.exists())

    def test_digest_match_installs_and_verifies(self):
        import hashlib
        payload = self.base / 'payload'
        payload.write_bytes(b'#!/bin/sh\nexit 0\n')
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        self.write_conf(VERSION='1.2.3',
                        URL='https://example.invalid/v/tool-1.2.3.bin', SHA256=digest)
        r = self.run_snippet(
            f'curl() {{ local out; while (($#)); do if [[ $1 == --output ]]; then out=$2; fi; shift; done; cp "{payload}" "$out"; }}\n'
            f'conn_pinned_install tool https://example.invalid/v/ {self.dest} true')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue(self.dest.is_file())
        self.assertTrue(self.dest.stat().st_mode & 0o100)

    def test_install_still_fails_when_verify_fails(self):
        import hashlib
        payload = self.base / 'payload'
        payload.write_bytes(b'#!/bin/sh\nexit 1\n')
        digest = hashlib.sha256(payload.read_bytes()).hexdigest()
        self.write_conf(VERSION='1.2.3',
                        URL='https://example.invalid/v/tool-1.2.3.bin', SHA256=digest)
        r = self.run_snippet(
            f'curl() {{ local out; while (($#)); do if [[ $1 == --output ]]; then out=$2; fi; shift; done; cp "{payload}" "$out"; }}\n'
            f'conn_pinned_install tool https://example.invalid/v/ {self.dest} false')
        self.assertEqual(r.returncode, 2)
        self.assertIn('核验失败', r.stderr)

    def test_repo_installer_checks_keyring_fingerprint(self):
        keyring = self.base / 'k.gpg'
        keyring.write_bytes(b'not a keyring')
        r = self.run_snippet(
            f'conn_repo_install tool "{keyring}" DEADBEEF https://example.invalid/debian trixie main tool')
        self.assertEqual(r.returncode, 2)
        self.assertIn('指纹', r.stderr)


if __name__ == '__main__':
    unittest.main()
