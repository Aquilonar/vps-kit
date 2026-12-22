#!/usr/bin/env bash
# Cloudflare Tunnel（cloudflared）。
#
# 用法：bash conn/warp.sh
#   1) 从 Cloudflare 官方 apt 源安装 cloudflared（源 + keyring 指纹固定）
#   2) 粘贴 Zero Trust 面板给出的那条命令，例如：
#        cloudflared service install eyJhIjoi...
#      只从中取 token，由本脚本自己执行，不 eval 你粘贴的整条命令
#   3) 校验服务真的起来了
#
# 不 eval、不下载脚本、不接受任意参数。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

KEYRING=/usr/share/keyrings/cloudflare-public-v2.gpg
FPR=CC94B39C77AE7342A68B89628A682D308D4E5E73
URI=https://pkg.cloudflare.com/cloudflared
COMPONENT=main
UNIT=cloudflared.service

usage() {
    cat <<'TXT'
用法：bash conn/warp.sh [--dry-run | --status | --uninstall]
  无参数       安装 cloudflared 并粘贴 token 建立隧道（默认直接执行）
  --dry-run    只显示将要做的事
  --status     显示 cloudflared 服务状态
  --uninstall  停止并卸载 cloudflared
TXT
}

# 从粘贴内容里取出 token：只接受 "cloudflared service install <token>" 这一种形式。
parse_token() {
    local text=${1-} tok
    # 去掉常见前缀与首尾空白
    text=${text#"${text%%[![:space:]]*}"}
    text=${text%"${text##*[![:space:]]}"}
    case $text in
        'cloudflared service install '*)
            tok=${text#cloudflared service install }
            ;;
        'sudo cloudflared service install '*)
            tok=${text#sudo cloudflared service install }
            ;;
        *)
            printf '' ; return 1
            ;;
    esac
    tok=${tok%"${tok##*[![:space:]]}"}
    # token 是 base64url 风格的 JSON：只允许这些字符
    [[ $tok =~ ^[A-Za-z0-9_=+/-]{40,}$ ]] || return 1
    printf '%s\n' "$tok"
}

install_pkg() {
    conn_repo_install cloudflare "$KEYRING" "$FPR" "$URI" any "$COMPONENT" cloudflared
}

status() {
    if ! command -v cloudflared >/dev/null 2>&1; then
        echo 'cloudflared 未安装。'
        return 1
    fi
    local ver
    ver=$(cloudflared --version 2>/dev/null | head -1) || ver='?'
    echo "二进制：$ver"
    if command -v systemctl >/dev/null 2>&1; then
        local state
        state=$(systemctl is-active "$UNIT" 2>/dev/null || true)
        echo "服务：${state:-unknown}"
        if [[ $state == active ]]; then
            echo '最近日志：'
            journalctl -u "$UNIT" -n 5 --no-pager 2>/dev/null | sed 's/^/  /'
        fi
        return 0
    fi
    echo '无 systemd，无法查看服务状态。'
    return 0
}

do_uninstall() {
    (( EUID == 0 )) || conn_die '--uninstall 需要 root'
    if ! command -v cloudflared >/dev/null 2>&1 && [[ ! -f /etc/apt/sources.list.d/vpskit-cloudflare.list ]]; then
        echo 'cloudflared 未安装；无操作。'
        return 1
    fi
    printf '停止并卸载 cloudflared？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消。'; exit 3; }
    local rc=0
    if command -v cloudflared >/dev/null 2>&1; then
        cloudflared service uninstall 2>/dev/null || rc=$?
    fi
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload 2>/dev/null || true
    if [[ -f /etc/apt/sources.list.d/vpskit-cloudflare.list ]]; then
        apt-get remove -y cloudflared || rc=$?
        rm -f /etc/apt/sources.list.d/vpskit-cloudflare.list
    fi
    # 用可观察的结果判定，而不是用某条命令的返回码。
    if command -v cloudflared >/dev/null 2>&1; then
        echo '卸载未完成：cloudflared 仍在 PATH 中。' >&2
        return 1
    fi
    (( rc == 0 )) || echo "注意：service uninstall 返回 $rc，但二进制已移除。" >&2
    echo '已卸载。'
}

main() {
    local mode=apply
    case ${1-} in
        '') mode=apply ;;
        --dry-run) mode=dry ;;
        --status) mode=status ;;
        --uninstall) mode=uninstall ;;
        --apply) mode=apply ;;  # 兼容旧调用
        -h|--help) usage; return 0 ;;
        *) usage >&2; return 2 ;;
    esac

    case $mode in
        status) status; return $? ;;
        uninstall) do_uninstall; return $? ;;
    esac

    if [[ $mode == dry ]]; then
        echo 'dry-run：Cloudflare Tunnel 计划'
        echo "  1. 从 $URI 安装 cloudflared（Suite=any，Signed-By=$KEYRING）"
        echo "     指纹：$FPR"
        echo '  2. 提示你粘贴 Cloudflare 面板给出的命令'
        echo '  3. 只取其中的 token，由本脚本执行 cloudflared service install <token>'
        echo '  4. 校验 cloudflared.service 处于 active'
        return 0
    fi

    (( EUID == 0 )) || conn_die '安装需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '需要交互终端以粘贴 token；未执行'

    echo '第 1 步：安装 cloudflared'
    install_pkg || return 1

    echo
    echo '第 2 步：粘贴 Cloudflare Zero Trust 给出的命令'
    echo '  打开 Cloudflare Zero Trust → Networks → Tunnels → 你的隧道 →'
    echo '  安装连接器页面，复制形如下方的那一行（Debian 版本）：'
    echo '    cloudflared service install eyJhIjoi...'
    echo
    printf '粘贴后回车（直接回车取消）：'
    local line=''
    IFS= read -r line || true
    if [[ -z ${line//[[:space:]]/} ]]; then
        echo '已取消：没有粘贴内容。cloudflared 已安装但未配置隧道。' >&2
        return 3
    fi

    local token
    if ! token=$(parse_token "$line"); then
        echo '无法从粘贴内容中识别 token。' >&2
        echo '只接受 "cloudflared service install <token>" 这一种形式；未执行任何命令。' >&2
        return 2
    fi
    echo "已提取 token（长度 ${#token}），未执行你粘贴的原始命令。"

    echo '第 3 步：注册并启动服务'
    if ! cloudflared service install "$token"; then
        conn_die 'cloudflared service install 失败；请检查 token 是否过期'
    fi
    if ! systemctl is-active --quiet "$UNIT"; then
        echo '服务未处于 active，最近日志：' >&2
        journalctl -u "$UNIT" -n 10 --no-pager 2>/dev/null >&2 || true
        return 1
    fi
    echo
    echo '完成：cloudflared 隧道已建立。'
    echo "  服务：$UNIT（active）"
    echo '  查看：bash conn/warp.sh --status'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
