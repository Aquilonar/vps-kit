#!/usr/bin/env bash
set -euo pipefail
case "$#:${1-}" in
    0:|1:--dry-run|1:--help)
        echo 'dry-run：禁用 SSH 密码和键盘交互仅限手动实验，未执行。生产未放行；实验选项 --experimental-apply 需要独立救援控制台、无终端恢复演练及两次新公钥登录。'
        ;;
    1:--apply) echo '未执行：常规 --apply 不支持 SSH 认证变更。仅有手动实验选项 --experimental-apply。' >&2; exit 2 ;;
    1:--experimental-apply)
        [[ -t 0 && -t 1 && -t 2 ]] || { echo '需要交互救援控制台；未执行。' >&2; exit 3; }
        dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd -P)
        exec /usr/bin/python3 -IB "$dir/ssh_auth.py" --experimental-apply
        ;;
    1:--discard-unpublished)
        dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd -P)
        exec /usr/bin/python3 -IB "$dir/ssh_auth.py" --discard-unpublished
        ;;
    *) echo '用法：bash hard/auth.sh [--dry-run | --experimental-apply | --discard-unpublished]' >&2; exit 2 ;;
esac
