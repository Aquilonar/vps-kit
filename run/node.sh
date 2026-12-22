#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args run/node.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将安装的发行版 nodejs；不安装。'
    exit 0
fi
source "$(dirname -- "$0")/../lib/packages.sh"
install_distro_packages nodejs
unset NODE_OPTIONS NODE_PATH
exec /usr/bin/node -e 'console.log(process.version, process.arch)'
