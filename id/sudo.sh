#!/usr/bin/env bash
# A deliberately narrow diagnostic grant; never accept arbitrary sudoers syntax.
set -euo pipefail
[[ -t 0 ]] || exit 3
((EUID==0)) || exit 2
read -r -p '授权对象（普通本地用户；回车取消）：' name && [[ -n $name ]] || exit 3
[[ $name =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || exit 2
uid=$(id -u -- "$name"); ((uid>=1000 && uid<65534)) || exit 2
dir=/etc/sudoers.d
[[ -d $dir && ! -L $dir && $(stat -c %u "$dir") == 0 ]] || exit 2
visudo -c
file=$dir/80-vpskit-id-$name
[[ ! -e $file && ! -L $file ]] || { echo '已有规则，拒绝覆盖'; exit 2; }
read -r -p "仅允许 $name 免密运行 /usr/bin/id -u（不授权 shell 或其他参数）？[y/N] " a && [[ ${a,,} == y ]] || exit 3
tmp=$(mktemp "$dir/.vpskit.XXXXXXXX")
trap 'rc=$?; if ((rc!=0)) && [[ "$file" -ef "$tmp" ]]; then rm -- "$file"; fi; rm -f -- "$tmp"' EXIT
printf '%s ALL=(root) NOPASSWD: /usr/bin/id -u\n' "$name" >"$tmp"
chmod 0440 "$tmp"
visudo -cf "$tmp"
ln -T -- "$tmp" "$file"
visudo -c
[[ $(runuser -u "$name" -- sudo -n -- /usr/bin/id -u) == 0 ]]
echo '已验证受限诊断授权'
