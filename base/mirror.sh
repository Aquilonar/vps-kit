#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args base/mirror.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将使用的官方源；不改 /etc/apt、不联网验证。'
    exit 0
fi
exec /usr/bin/python3 -I "$(dirname -- "$0")/../lib/mirror.py"
