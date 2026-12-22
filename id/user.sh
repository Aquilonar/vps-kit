#!/usr/bin/env bash
set -euo pipefail
echo '仅创建新普通用户；可在创建后单独授权 sudo 组；不修改现有账号、密码或 SSH。'
[[ -t 0 ]] || { echo '无交互终端，不执行。' >&2; exit 3; }
read -r -p '新账号（回车取消）：' name || { echo 'EOF：取消' >&2; exit 3; }
[[ -n $name ]] || { echo '已取消；未创建账号。' >&2; exit 3; }
[[ $name =~ ^[a-z][a-z0-9_-]{0,30}$ ]] || exit 2
if getent passwd "$name" >/dev/null; then echo '已有账号，拒绝接管' >&2; exit 2; fi
read -r -p "创建 $name？[y/N] " a || { echo 'EOF：取消' >&2; exit 3; }
[[ ${a,,} == y ]] || { echo '已取消；未创建账号。' >&2; exit 3; }
useradd --create-home --shell /bin/bash -- "$name"
id -- "$name"
if read -r -p "另行授予 $name Ubuntu/Debian sudo 组权限？[y/N] " a && [[ ${a,,} == y ]]; then
    getent group sudo >/dev/null || { echo '账号已创建；缺少 sudo 组，未授权。' >&2; exit 1; }
    usermod -aG sudo -- "$name" && id -nG -- "$name" | tr ' ' '\n' | grep -Fx sudo || { echo '账号已创建；组授权未验证。' >&2; exit 1; }
fi
