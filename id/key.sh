#!/usr/bin/env bash
set -euo pipefail
# Run as the target user; avoid privileged writes into someone else's home.
(( EUID != 0 )) || { echo '请作为目标普通用户直接运行，拒绝 root 代写。' >&2; exit 2; }
# 无终端 = 未执行，必须返回 3。老写法 `[[ -t 0 ]] && read … || exit 0` 会在没有终端时
# 返回 0，等于跳过下面整个登录验证关卡还报告成功——调用方会以为 Key 已验证。
[[ -t 0 ]] || { echo '无交互终端，不执行。' >&2; exit 3; }
read -r -p '输入单行 OpenSSH 公钥（回车取消）：' key || { echo 'EOF：取消' >&2; exit 3; }
[[ -n $key ]] || { echo '已取消；未写入任何文件。' >&2; exit 3; }
[[ $key =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521))[[:space:]] ]] || {
    echo '错误：这不像一行 OpenSSH 公钥（应以 ssh-ed25519/ssh-rsa/ecdsa-… 开头）。' >&2; exit 2; }
ssh-keygen -lf /dev/stdin <<<"$key" || { echo '错误：公钥无法解析。' >&2; exit 2; }
home=$(getent passwd "$(id -un)" | cut -d: -f6)
[[ -d $home && $home == "$(realpath -e -- "$home")" && -O $home ]] || {
    echo "错误：$home 不是本人拥有的普通目录。" >&2; exit 2; }
read -r -p '追加到本人 ~/.ssh/authorized_keys？[y/N] ' a || { echo 'EOF：取消' >&2; exit 3; }
[[ ${a,,} == y ]] || { echo '已取消；未写入任何文件。' >&2; exit 3; }
umask 077
dir=$home/.ssh
[[ -d $dir ]] || mkdir -- "$dir"
[[ ! -L $dir && -O $dir && $(stat -c %a "$dir") == 700 ]] || {
    echo "错误：$dir 必须是本人拥有、权限 700、且不是符号链接的目录。" >&2
    echo "       修复：chmod 700 -- $dir" >&2; exit 2; }
f=$dir/authorized_keys
[[ ! -L $f && ( ! -e $f || ( -f $f && -O $f && $(stat -c %h "$f") == 1 && $(stat -c %a "$f") == 600 ) ) ]] || {
    echo "错误：$f 必须是本人拥有的普通文件、权限 600、且没有硬链接。" >&2
    echo "       修复：chmod 600 -- $f（先确认内容无误）" >&2; exit 2; }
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
