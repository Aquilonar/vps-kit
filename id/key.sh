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

# --- 登录验证关卡 ---
# 这里只能验证“本地能验证的部分”：文件权限、归属、以及公钥确实只有一条。
# 真正的登录必须由另一台机器用私钥完成，脚本无法代替，因此要求人工确认；
# 未确认时以非零退出，让推荐流程停在第 4 步，不要继续加固（第 5 步）。
[[ $(stat -c %U "$f") == "$(id -un)" ]] || { echo '错误：authorized_keys 归属异常。' >&2; exit 1; }
count=$(grep -Fxc -- "$key" "$f" || true)
[[ $count == 1 ]] || { echo "错误：同一公钥出现 $count 次，已中止并保留现场。" >&2; exit 1; }

echo
echo '公钥已写入并核验：'
echo "  用户: $(id -un)"
echo "  文件: $f（600，归属 $(id -un)）"
echo "  指纹: $(ssh-keygen -lf /dev/stdin <<<"$key")"
echo
echo '请从你的电脑用对应私钥新建一次 SSH 连接（不要复用已有连接）：'
echo "  ssh -i <私钥路径> $(id -un)@<本机地址>"
echo
printf '已确认能用这把私钥登录成功？[y/N] '
IFS= read -r confirm || confirm=''
if [[ ${confirm,,} == y ]]; then
    echo '已确认 Key 登录可用。'
    exit 0
fi
echo '未确认 Key 登录成功：不要继续执行安全加固（改端口/禁密码/防火墙）。' >&2
echo '请在另一终端验证能登录后重新运行本模块，或手动确认后再继续。' >&2
exit 1
