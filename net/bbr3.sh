#!/usr/bin/env bash
# BBRv3：通过 XanMod LTS 内核获得 BBRv3。默认只预演，--apply 才写系统。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)

# 只有写路径需要 root + 交互终端；dry-run / --help 任何人可跑。
# 逐个参数判定：过去把「不是 --dry-run 就算写路径」，于是 --help 也被当成写路径——
# 无终端时不打印帮助就退出 3，有终端时打印完帮助还会问要不要重启。
mutating=false
for arg in "$@"; do
    case $arg in
        --dry-run) ;;
        -h|--help)
            exec /usr/bin/python3 -I "$root/lib/bbr3.py" --help ;;
        --apply|--rollback) mutating=true ;;
        *)
            echo "未知参数：$arg（用 --help 查看用法）" >&2
            exit 2 ;;
    esac
done

if $mutating; then
    (( EUID == 0 )) || { echo '--apply / --rollback 需要 root；未更改系统。' >&2; exit 2; }
    [[ -t 0 ]] || { echo '无交互终端，不执行。' >&2; exit 3; }
fi

/usr/bin/python3 -I "$root/lib/bbr3.py" "$@"
rc=$?
if (( rc == 0 )) && $mutating; then
    source "$root/lib/reboot.sh"
    offer_reboot
fi
exit "$rc"
