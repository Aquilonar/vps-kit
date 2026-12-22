#!/usr/bin/env bash
set -euo pipefail
# User-local environment; never execute Python in a user-writable cwd as root.
if (( EUID == 0 )); then echo '请以普通用户直接运行 bash run/py.sh；不创建 root venv。' >&2; exit 2; fi
echo '计划：在当前目录新建 .vpskit-venv（不安装 pip 或联网）。'
[[ -t 0 ]] && read -r -p '创建？[y/N] ' answer && [[ ${answer,,} == y ]] || exit 0
umask 077
mkdir -- .vpskit-venv
python3 -I -m venv --without-pip .vpskit-venv || { echo '创建失败，保留新目录供检查。' >&2; exit 1; }
.vpskit-venv/bin/python -I -c 'import sys; assert sys.prefix != sys.base_prefix; print(sys.prefix)'
