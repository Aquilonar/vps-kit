#!/usr/bin/env bash
# Tailscale：从官方 apt 源安装（源、keyring、指纹全部固定）。默认只预演。
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

KEYRING=/usr/share/keyrings/tailscale-archive-keyring.gpg
FPR=2596A99EAAB33821893C0A79458CA832957F5868
COMPONENT=main
PKGS=(tailscale)
# 官方源按发行版分目录：Debian 在 /stable/debian，Ubuntu 在 /stable/ubuntu。
# 用错目录时 apt-get update 会 404，且只在联网后才暴露。
URI=''

suite=''
detect_suite() {
    [[ -r /etc/os-release ]] || conn_die '无法读取 os-release；未做任何修改'
    # shellcheck disable=SC1091
    . /etc/os-release
    case ${ID:-}:${VERSION_ID:-} in
        debian:12)   suite=bookworm; URI=https://pkgs.tailscale.com/stable/debian ;;
        debian:13)   suite=trixie;   URI=https://pkgs.tailscale.com/stable/debian ;;
        ubuntu:24.04) suite=noble;   URI=https://pkgs.tailscale.com/stable/ubuntu ;;
        *) conn_die "不支持的发行版 ${ID:-?} ${VERSION_ID:-?}；仅支持 Debian 12/13 与 Ubuntu 24.04" ;;
    esac
}

usage() {
    cat <<'TXT'
用法：bash conn/ts.sh [--dry-run | --status | --up | --down]
  无参数     从 Tailscale 官方源安装 tailscale（默认直接执行）
  --dry-run  仅显示计划
  --status   只读显示 tailscale 状态
  --up       登录并接入网络（会打印授权链接）
  --down     断开并登出本机
TXT
}

do_status() {
    command -v tailscale >/dev/null 2>&1 || { echo 'tailscale 未安装。'; return 1; }
    tailscale status || true
}

do_up() {
    command -v tailscale >/dev/null 2>&1 || conn_die 'tailscale 未安装；先运行 --apply'
    (( EUID == 0 )) || conn_die '--up 需要 root'
    echo '将执行 tailscale up；需要你打开它打印的链接完成授权。'
    tailscale up
}

do_down() {
    command -v tailscale >/dev/null 2>&1 || conn_die 'tailscale 未安装'
    (( EUID == 0 )) || conn_die '--down 需要 root'
    printf '断开并登出本机 Tailscale？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消。' >&2; exit 3; }
    tailscale down
    tailscale logout
    echo '已断开并登出。'
}

main() {
    local mode=apply
    case ${1-} in
        '') mode=apply ;;
        --dry-run) mode=dry ;;
        --apply) mode=apply ;;  # 兼容旧调用
        --status) mode=status ;;
        --up) mode=up ;;
        --down) mode=down ;;
        -h|--help) usage; return 0 ;;
        *) usage >&2; return 2 ;;
    esac

    case $mode in
        status) do_status; return $? ;;
        up) do_up; return $? ;;
        down) do_down; return $? ;;
    esac

    detect_suite
    if [[ $mode == dry ]]; then
        echo 'dry-run：Tailscale 安装计划'
        echo "  源：$URI（Suite=$suite，Component=$COMPONENT，Signed-By=$KEYRING）"
        echo "  指纹：$FPR"
        echo "  安装：${PKGS[*]}"
        echo '  不改 sshd、不改防火墙；登录需要你手动完成授权。'
        return 0
    fi

    (( EUID == 0 )) || conn_die '--apply 需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '无交互终端，不执行'
    echo 'Tailscale 安装计划：'
    echo "  源：$URI（Suite=$suite，Component=$COMPONENT）"
    echo "  指纹：$FPR"
    echo "  安装：${PKGS[*]}"
    printf '确认执行？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消；未做任何修改。'; exit 3; }

    conn_repo_install tailscale "$KEYRING" "$FPR" "$URI" "$suite" "$COMPONENT" "${PKGS[@]}"
    echo
    echo '完成。下一步：bash conn/ts.sh --up（会打印授权链接）。'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
