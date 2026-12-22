#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args base/timezone.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将调整的时区；不调用 timedatectl。'
    exit 0
fi
exec /usr/bin/python3 -I "$(dirname -- "$0")/../lib/configure.py" timezone
