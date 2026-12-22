#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../lib/packages.sh"

# 只装“后续模块会用到的、发行版仓库里有的”基础工具。不装第三方源、不装服务端组件。
# nano 与 vim 都装：nano 给不熟 vim 的用户保底，vim 是常用默认编辑器。
packages=(
    git
    curl
    wget
    nano
    vim
    ca-certificates
    gnupg
    lsb-release
    unzip
    tar
    jq
    htop
)

install_distro_packages "${packages[@]}"

# 用 dpkg 状态核验，而不是 command -v：ca-certificates/gnupg/lsb-release 没有同名命令。
missing=()
for pkg in "${packages[@]}"; do
    status=$(dpkg-query -W -f='${db:Status-Status}' -- "$pkg" 2>/dev/null) || status=missing
    [[ $status == installed ]] || missing+=("$pkg")
done
if ((${#missing[@]})); then
    printf '安装后未核验到：%s；请检查 apt 输出。\n' "${missing[*]}" >&2
    exit 1
fi
echo "已核验 ${#packages[@]} 个基础包：${packages[*]}"
