#!/usr/bin/env bash
set -euo pipefail
dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ ! -f "$dir/main.sh" || -L "$dir/main.sh" ]]; then
    echo '请在完整 checkout 中运行；默认 dry-run，不会下载或执行模块。' >&2
    exit 1
fi
exec bash "$dir/main.sh" "$@"
