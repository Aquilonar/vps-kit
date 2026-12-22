#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../lib/packages.sh"
install_distro_packages nodejs
unset NODE_OPTIONS NODE_PATH
exec /usr/bin/node -e 'console.log(process.version, process.arch)'
