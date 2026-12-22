#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD
t=$(mktemp -d); trap 'rm -rf -- "$t"' EXIT
mkdir "$t/bin"
python3 -IB tests/configure.py
# Real stdlib, ordinary UID, no pip or network, fixture directory only.
if ((EUID != 0)); then
    (cd "$t"; printf 'y\n' | script -qec "bash '$repo/run/py.sh'" /dev/null; [[ -x .vpskit-venv/bin/python ]])
fi
# Snapshot: synthetic local commands only; reject network clients.
for c in hostname uname date free lsblk df ip ss; do printf '#!/bin/sh\nexit 0\n' >"$t/bin/$c"; done
printf '#!/bin/sh\nexit 1\n' >"$t/bin/sshd"
for c in curl wget docker systemctl; do printf '#!/bin/sh\ntouch "$MARK"\nexit 99\n' >"$t/bin/$c"; done
chmod +x "$t/bin/"*
PATH="$t/bin:$PATH" MARK="$t/contacted" bash main.sh --snapshot >"$t/out"
grep -q '未知：SSH' "$t/out"
grep -q '快照结束' "$t/out"
[[ ! -e $t/contacted ]]
echo 'module fixtures: PASS'
