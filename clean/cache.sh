#!/usr/bin/env bash
set -euo pipefail
command -v apt-get >/dev/null || { echo '目前仅支持 APT 缓存。' >&2; exit 2; }
echo 'APT 将清理归档缓存；不卸载软件，不删除 lists。'
apt-get --simulate clean
[[ -t 0 ]] && read -r -p '执行 apt-get clean？[y/N] ' answer && [[ ${answer,,} == y ]] || exit 0
exec apt-get clean
