#!/usr/bin/env bash
# Offline, private-copy policy tests; they never run a download or installer.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$repo/tests/_drop.sh"
# Root callers re-run under UID 65534 and must prove it; --as-65534 is only a marker,
# so a root shell cannot use it to skip the drop. Missing setpriv exits 2.
ensure_dropped "$repo/tests/conn.sh" "$@"
# 断言强度自检：必须早于本文件第一条 expect_rc 调用。
expect_rc_self_test
umask 077
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
mkdir -p "$t/conn" "$t/bin"
cp "$repo"/conn/{ts,frp,komari,warp}.sh "$t/conn/"
# 只读源码树（0444 文件 / 0555 目录）下，私有副本仍必须可改写；改写只发生在 $t。
chmod u+w "$t"/conn/*.sh
# 断言本套件不会回写源码树：跑完后 $repo/conn/*.sh 的哈希必须与开始时一致。
source_hash_before=$(sha256sum "$repo"/conn/{ts,frp,komari,warp}.sh | sha256sum)

# Every real module remains blocked by default and on explicit apply.
for name in ts frp komari warp; do
    rc=0
    bash "$t/conn/$name.sh" >"$t/$name.out" 2>&1 || rc=$?
    expect_rc "$name 默认 dry-run 阻断" "$rc" 2
    grep -q 'dry-run' "$t/$name.out"
    grep -q '阻塞：' "$t/$name.out"
    rc=0
    bash "$t/conn/$name.sh" --apply >"$t/$name.apply.out" 2>&1 || rc=$?
    expect_rc "$name --apply 阻断" "$rc" 2
    grep -q '没有获准的安装/apply 路径' "$t/$name.apply.out"
done

# Test-only release lock values. These are fabricated fixtures, not release claims.
python3 - "$t/conn" <<'PY'
from hashlib import sha256
from pathlib import Path
import sys
root = Path(sys.argv[1])
fixtures = {
    "ts": ("https://pkgs.tailscale.com/stable/test/amd64/tailscale_1.2.3_amd64.deb", b"fixture tailscale package\n"),
    "frp": ("https://github.com/fatedier/frp/releases/download/v1.2.3/frp_1.2.3_linux_amd64.tar.gz", b"fixture frp archive\n"),
}
for name, (url, payload) in fixtures.items():
    path = root / f"{name}.sh"
    text = path.read_text()
    replacements = {
        "CONN_PINNED_VERSION=''": "CONN_PINNED_VERSION='1.2.3'",
        "CONN_PINNED_URL=''": f"CONN_PINNED_URL='{url}'",
        "CONN_PINNED_SHA256=''": f"CONN_PINNED_SHA256='{sha256(payload).hexdigest()}'",
    }
    for old, new in replacements.items():
        assert text.count(old) == 1, (name, old)
        text = text.replace(old, new)
    path.write_text(text)
    (root / f"{name}.payload").write_bytes(payload)
PY

# An admitted fixture lock is source/version/hash-bound; verification needs no argv.
for name in ts frp; do
    bash -s "$t/conn/$name.sh" "$t/conn/$name.payload" <<'SH'
set -euo pipefail
source "$1"
payload=$2
conn_validate_release_lock
conn_verify_download "$payload"
# 下载路径未实现：模块不得再保留 argv 构造器或 curl 字面量。
! declare -F conn_prepare_download_argv >/dev/null
declare -p DOWNLOAD_ARGV >/dev/null 2>&1 && exit 1 || :
# Fixed-source and exact-version checks reject substitutions.
saved_url=$CONN_PINNED_URL
CONN_PINNED_URL=${saved_url/https:\/\//https:\/\/untrusted.invalid\/}
! conn_validate_release_lock
CONN_PINNED_URL=$saved_url
CONN_PINNED_VERSION=9.9.9
! conn_validate_release_lock
CONN_PINNED_VERSION=1.2.3
# A well-shaped but wrong digest is rejected against actual bytes.
CONN_PINNED_SHA256=$(printf '%064d' 0)
! conn_verify_download "$payload"
SH
    # The accepted plan is explicit and dry-run only; apply is still unavailable.
    rc=0
    bash "$t/conn/$name.sh" --dry-run >"$t/$name.locked.out" 2>&1 || rc=$?
    expect_rc "$name 锁定候选 dry-run" "$rc" 0
    grep -q '已锁定候选' "$t/$name.locked.out"
    rc=0
    bash "$t/conn/$name.sh" --apply >"$t/$name.locked-apply.out" 2>&1 || rc=$?
    expect_rc "$name 锁定候选 --apply 仍阻断" "$rc" 2
done

# Products without a verified source remain blocked even with fabricated pins.
for name in komari warp; do
    bash -s "$t/conn/$name.sh" <<'SH'
set -euo pipefail
source "$1"
CONN_PINNED_VERSION=1.2.3
CONN_PINNED_URL=https://example.invalid/1.2.3/artifact
CONN_PINNED_SHA256=$(printf '%064d' 0)
! conn_validate_release_lock
SH
done

# Empty/malformed locks, missing files, symlinks and unknown CLI options fail closed.
for name in ts frp; do
    bash -s "$repo/conn/$name.sh" <<'SH'
set -euo pipefail
source "$1"
! conn_validate_release_lock
CONN_PINNED_VERSION=1.2.3
CONN_PINNED_URL="$CONN_TRUSTED_PREFIX/1.2.3/artifact"
CONN_PINNED_SHA256=not-a-digest
! conn_validate_release_lock
! conn_verify_download missing-file
SH
    rc=0
    bash "$t/conn/$name.sh" --unexpected >"$t/unknown.out" 2>&1 || rc=$?
    expect_rc "$name 未知参数拒绝" "$rc" 2
done

# Static guardrails: no pipeline-to-shell, eval, wget, or dead download argv.
for file in "$t"/conn/*.sh; do
    ! grep -Eq '(^|[;&[:space:]])eval([[:space:]]|$)|wget|curl[^[:cntrl:]]*\|[^[:cntrl:]]*(ba)?sh' "$file"
    # N4: the argv builder held /usr/bin/curl with no execution point; it is gone.
    ! grep -q 'DOWNLOAD_ARGV' "$file"
    ! grep -q '/usr/bin/curl' "$file"
    ! grep -q 'conn_prepare_download_argv' "$file"
done
# Apply must not call even an accidental external installer/network/service tool.
for cmd in curl wget apt apt-get dpkg dpkg-deb systemctl ufw nft iptables snap; do
    printf '#!/bin/sh\nprintf "%%s\\n" "%s" >> "$CONN_FORBIDDEN"\nexit 91\n' "$cmd" > "$t/bin/$cmd"
    chmod 755 "$t/bin/$cmd"
done
for name in ts frp komari warp; do
    rc=0
    PATH="$t/bin:/usr/bin:/bin" CONN_FORBIDDEN="$t/forbidden" bash "$t/conn/$name.sh" --apply >/dev/null 2>&1 || rc=$?
    expect_rc "$name 注入诱饵后 --apply 仍阻断" "$rc" 2
done
[[ ! -e $t/forbidden ]]
# B4-3：私有副本的改写不得回写源码树（只读源码树也必须是可测环境）。
[[ $(sha256sum "$repo"/conn/{ts,frp,komari,warp}.sh | sha256sum) == "$source_hash_before" ]] \
    || { echo '源码树 conn/*.sh 在测试过程中被改写' >&2; exit 1; }
require_rc_probe
echo 'connectivity policy fixtures (UID non-root): PASS'
