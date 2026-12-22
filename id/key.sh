#!/usr/bin/env bash
set -euo pipefail
# Run as the target user; avoid privileged writes into someone else's home.
(( EUID != 0 )) || { echo '请作为目标普通用户直接运行，拒绝 root 代写。' >&2; exit 2; }
[[ -t 0 ]] && read -r -p '输入单行 OpenSSH 公钥（回车取消）：' key && [[ -n $key ]] || exit 0
[[ $key =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))[[:space:]] ]] || exit 2
ssh-keygen -lf /dev/stdin <<<"$key"
home=$(getent passwd "$(id -un)" | cut -d: -f6)
[[ -d $home && $home == "$(realpath -e -- "$home")" && -O $home ]] || exit 2
read -r -p '追加到本人 ~/.ssh/authorized_keys？[y/N] ' a && [[ ${a,,} == y ]] || exit 0
umask 077
dir=$home/.ssh
[[ -d $dir ]] || mkdir -- "$dir"
[[ ! -L $dir && -O $dir && $(stat -c %a "$dir") == 700 ]] || exit 2
f=$dir/authorized_keys
[[ ! -L $f && ( ! -e $f || ( -f $f && -O $f && $(stat -c %h "$f") == 1 && $(stat -c %a "$f") == 600 ) ) ]] || exit 2
if [[ ! -e $f ]] || ! grep -Fxq -- "$key" "$f"; then printf '\n%s\n' "$key" >>"$f"; fi
grep -Fxq -- "$key" "$f"
