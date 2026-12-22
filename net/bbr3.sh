#!/usr/bin/env bash
# BBRv3：通过 XanMod LTS 内核获得 BBRv3。默认只预演，--apply 才写系统。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)

# 只有写路径需要 root + 交互终端；dry-run / --help 任何人可跑。
mutating=false
for arg in "$@"; do
    [[ $arg == --apply || $arg == --rollback ]] && mutating=true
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
