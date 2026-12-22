#!/usr/bin/env bash
# 从运维审核过的固定产物安装（版本 + URL + SHA-256 全部固定）。默认只预演。
# 没有 /etc/vps-kit/conn/<name>.conf 时一律拒绝；不接受 latest、不接受无摘要资产。
set -euo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

NAME=komari-agent
PREFIX=https://github.com/komari-monitor/komari-agent/releases/download/
DEST=/usr/local/bin/komari-agent
CONF=$CONN_CONF_DIR/komari-agent.conf

usage() {
    printf '用法：bash %s [--dry-run | --apply]\n' "${BASH_SOURCE[0]}"
    printf '  --dry-run  仅显示计划（默认）\n'
    printf '  --apply    按 %s 下载、校验 SHA-256 并安装到 %s\n' "$CONF" "$DEST"
}

verify() {
    [[ -x $DEST && -f $DEST && ! -L $DEST ]] || return 1
    "$DEST" --version >/dev/null 2>&1
}

main() {
    local mode=${1:---dry-run}
    case $mode in
        -h|--help) usage; return 0 ;;
        '') mode=--dry-run ;;
    esac
    [[ $mode == --dry-run || $mode == --apply ]] || { usage >&2; return 2; }

    if [[ $mode == --dry-run ]]; then
        echo "dry-run：$NAME 安装计划"
        echo "  配置：$CONF（VERSION / URL / SHA256）"
        echo "  来源前缀：$PREFIX"
        echo "  目标：$DEST"
        if [[ -f $CONF ]]; then
            echo "  当前配置：VERSION=$(conn_conf_get "$CONF" VERSION || echo '?')"
        else
            echo '  当前状态：未配置（需要运维填入固定版本与摘要后才会安装）'
        fi
        return 0
    fi

    (( EUID == 0 )) || conn_die '--apply 需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '无交互终端，不执行'
    echo "$NAME 安装计划："
    echo "  配置：$CONF"
    echo "  目标：$DEST"
    printf '确认执行？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消；未做任何修改。'; exit 3; }

    conn_pinned_install "$NAME" "$PREFIX" "$DEST" verify
    echo "完成：$DEST（$(conn_conf_get "$CONF" VERSION || echo '?')）"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
