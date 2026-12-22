#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args clean/cache.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将清理的缓存范围；不删除任何文件。'
    exit 0
fi
command -v apt-get >/dev/null || { echo '目前仅支持 APT 缓存。' >&2; exit 2; }
echo 'APT 将清理归档缓存；不卸载软件，不删除 lists。'
apt-get --simulate clean
[[ -t 0 ]] || { echo '无交互终端，不执行。' >&2; exit 3; }
read -r -p '执行 apt-get clean？[y/N] ' answer || { echo 'EOF：取消' >&2; exit 3; }
[[ ${answer,,} == y ]] || { echo '已取消；未清理。' >&2; exit 3; }
exec apt-get clean
