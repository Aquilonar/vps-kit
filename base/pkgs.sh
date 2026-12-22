#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../lib/packages.sh"
install_distro_packages git vim curl
for cmd in git vim curl; do command -v "$cmd"; done
