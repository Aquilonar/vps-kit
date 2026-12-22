#!/usr/bin/env bash
# 等价入口：实现只在 init.sh 一处，这里只做路径解析后转发。
set -euo pipefail
self=$(readlink -f -- "${BASH_SOURCE[0]}") || exit 1
exec bash "$(cd -- "$(dirname -- "$self")" && pwd -P)/init.sh" "$@"
