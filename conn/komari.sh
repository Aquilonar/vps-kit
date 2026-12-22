#!/usr/bin/env bash
# Komari Agent（按面板给出的命令安装）。
#
# 用法：bash conn/komari.sh
#   把 Komari 面板「添加服务器」里那条命令整段粘贴进来，例如：
#     curl -fsSL https://raw.githubusercontent.com/komari-monitor/komari-agent/refs/heads/main/install.sh \
#       | bash -s -- -e https://panel.example.com -t <token> --interval 3
#   脚本会：
#     1. 校验这段内容确实是 komari-agent 官方安装脚本（域名、路径、参数白名单）
#     2. 自己下载该脚本（不经过 shell 管道），核对内容像安装器
#     3. 用它 + 你粘贴的全部参数执行，因此间隔、禁用 web-ssh、版本、安装目录都会生效
#     4. 校验 komari-agent 服务处于 active
#   也接受只粘贴参数（以 - 开头），此时用官方 main 分支的安装脚本。
#
# 不 eval 你的粘贴内容，也不执行除官方安装脚本之外的任何东西。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

UNIT=komari-agent.service
DEFAULT_INSTALLER=https://raw.githubusercontent.com/komari-monitor/komari-agent/refs/heads/main/install.sh
# 只允许官方仓库下的安装脚本。ref 段单独限制：不许 "."、".." 或任何含 ".." 的段，
# 否则 curl 会按 RFC 3986 归一化，把 refs/heads/../../.. 折成其它仓库的路径。
INSTALLER_RE='^https://raw\.githubusercontent\.com/komari-monitor/komari-agent/(refs/(heads|tags)/([A-Za-z0-9._-]+)|main|master)/install\.sh$'
# 参数里的每个词：允许 URL/路径/数字等，禁止 shell 元字符
TOKEN_RE='^[A-Za-z0-9._~:/?#@!%,=+*-]+$'

usage() {
    cat <<'TXT'
用法：bash conn/komari.sh [--dry-run | --status | --uninstall]
  无参数       粘贴面板命令，按你给的参数安装并配置（默认直接执行）
  --dry-run    只显示将要做的事
  --status     显示服务状态与面板地址
  --uninstall  停止并卸载
TXT
}

# 从粘贴内容里解析出「安装脚本 URL」与「参数列表」。
# 输出两行：第一行是 URL，第二行是以空格分隔的参数。
parse_panel() {
    local text=${1-}
    text=${text//$'\r'/}
    text=${text//$'\n'/ }
    text=${text#"${text%%[![:space:]]*}"}
    text=${text%"${text##*[![:space:]]}"}
    [[ -n $text ]] || return 1

    local url='' args=''
    if [[ $text == *'|'* ]]; then
        # 管道形式：<下载命令> | bash -s -- <参数>
        local left=${text%%|*} right=${text#*|}
        # 左半部分里的 URL
        if [[ $left =~ https://[^[:space:]|]+ ]]; then
            url=${BASH_REMATCH[0]}
        else
            return 1
        fi
        # 右半部分必须是以 bash/sh 开头的一条简单命令
        right=${right#"${right%%[![:space:]]*}"}
        [[ $right =~ ^(sudo[[:space:]]+)?(bash|sh)([[:space:]]+-s[[:space:]]+--)?([[:space:]]+(.*))?$ ]] || return 1
        args=${BASH_REMATCH[5]-}
        # 右半部分不允许再出现管道或分号
        [[ $right != *'|'* && $right != *';'* && $right != *'&'* ]] || return 1
    else
        # 只有参数
        [[ $text == -* ]] || return 1
        url=$DEFAULT_INSTALLER
        args=$text
    fi

    [[ $url =~ $INSTALLER_RE ]] || return 1
    # 二次校验 ref 段本身：即便正则通过，也不允许点段（curl 会把它们归一化掉）。
    local ref=${BASH_REMATCH[3]-}
    if [[ -n $ref ]]; then
        [[ $ref != *..* && $ref != . && $ref != .. ]] || return 1
    fi
    # 再堵住空的或多余斜杠造成的空段。
    [[ $url != *'//'* ]] || [[ $url == https://* ]] || return 1
    local tail_path=${url#https://raw.githubusercontent.com/komari-monitor/komari-agent/}
    [[ $tail_path != *'//'* && $tail_path != /* ]] || return 1

    local -a words=() ok=()
    read -r -a words <<<"$args"
    local w
    for w in "${words[@]}"; do
        [[ $w =~ $TOKEN_RE ]] || return 1
        ok+=("$w")
    done
    # 必须含 endpoint 与 token（或 auto-discovery）。允许 = 与分离两种写法。
    local joined=" ${ok[*]-} "
    local has_ep=false has_tok=false has_disc=false
    [[ $joined == *' --endpoint '* || $joined == *' -e '* || $joined == *' --endpoint='* ]] && has_ep=true
    [[ $joined == *' --token '* || $joined == *' -t '* || $joined == *' --token='* ]] && has_tok=true
    [[ $joined == *' --auto-discovery '* || $joined == *' --auto-discovery='* ]] && has_disc=true
    $has_disc || { $has_ep && $has_tok; } || return 1

    printf '%s\n%s\n' "$url" "${ok[*]-}"
}

# 下载官方安装脚本到临时文件，并做最低限度的形状检查。
# 除了校验声明的 URL，还要校验 curl 实际请求到的最终 URL——重定向或路径归一化不能把我们带出官方仓库。
fetch_installer() {
    local url=$1 tmp=$2 effective
    command -v curl >/dev/null 2>&1 || conn_die '缺少 curl；先运行 base/pkgs.sh'
    effective=$(curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
        --write-out '%{url_effective}' --output "$tmp" "$url") ||
        conn_die "下载安装脚本失败：$url"
    [[ $effective == "$url" ]] ||
        conn_die "最终 URL 与声明不符（声明 $url，实际 ${effective:-?}）；未执行"
    [[ -s $tmp ]] || conn_die '安装脚本为空；未执行'
    [[ $(head -c 2 "$tmp") == '#!' ]] || conn_die '下载内容不是脚本；未执行'
    grep -q 'komari-agent' "$tmp" || conn_die '下载内容不像是 komari-agent 安装脚本；未执行'
}

status() {
    if ! [[ -f /etc/systemd/system/$UNIT ]]; then
        echo 'komari-agent 服务未安装。'
        command -v komari-agent >/dev/null 2>&1 && echo "二进制：$(command -v komari-agent)"
        return 1
    fi
    local ep
    ep=$(sed -n 's/^ExecStart=.*--endpoint[= ]\([^ ]*\).*/\1/p' "/etc/systemd/system/$UNIT" | head -1)
    echo "面板地址：${ep:-?}"
    echo "服务：$(systemctl is-active "$UNIT" 2>/dev/null || echo unknown)"
    if systemctl is-active --quiet "$UNIT"; then
        journalctl -u "$UNIT" -n 5 --no-pager 2>/dev/null | sed 's/^/  /'
    fi
}

do_uninstall() {
    (( EUID == 0 )) || conn_die '--uninstall 需要 root'
    printf '停止并卸载 komari-agent？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消。' >&2; exit 3; }
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload 2>/dev/null || true
    rm -f /usr/local/bin/komari-agent /opt/komari/agent 2>/dev/null || true
    echo '已卸载（保留 /opt/komari 下的数据）。'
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
        echo 'dry-run：Komari Agent 安装计划'
        echo "  安装脚本只接受：$INSTALLER_RE"
        echo '  解析你粘贴的命令，取出脚本地址与全部参数（间隔、版本、安装目录都会保留）'
        echo '  自己下载脚本 → 形状检查 → 用你的参数执行 → 校验 komari-agent 服务 active'
        echo '  不会执行你粘贴内容里的原始 shell 片段'
        return 0
    fi

    (( EUID == 0 )) || conn_die '安装需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '需要交互终端以粘贴命令；未执行'

    echo '第 1 步：粘贴 Komari 面板给出的安装命令'
    echo '  Komari 面板 → 服务器 → 添加 → 复制那一整行，例如：'
    echo '    curl -fsSL https://raw.githubusercontent.com/komari-monitor/komari-agent/refs/heads/main/install.sh \\'
    echo '      | bash -s -- -e https://panel.example.com -t <token> --interval 3'
    echo '  以单独一行 . 结束（可直接回车取消）。'
    echo
    local line text=''
    while IFS= read -r line; do
        [[ $line == . ]] && break
        [[ -z $line && -z $text ]] && break      # 直接回车 = 取消
        text+="$line"$'\n'
    done
    [[ -n ${text//[[:space:]]/} ]] || { echo '已取消：没有粘贴内容。'; return 3; }

    local parsed url args
    if ! parsed=$(parse_panel "$text"); then
        echo '无法识别这段内容。' >&2
        echo '只接受官方安装脚本（raw.githubusercontent.com/komari-monitor/komari-agent/.../install.sh）' >&2
        echo '加一条 bash -s -- 形式的命令，或只粘贴以 - 开头的参数；未执行任何东西。' >&2
        return 2
    fi
    url=$(sed -n 1p <<<"$parsed")
    args=$(sed -n 2p <<<"$parsed")

    echo '第 2 步：核对将要执行的内容'
    echo "  安装脚本：$url"
    echo "  参数：${args:-(无)}"
    printf '确认执行？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消；未做任何修改。'; return 3; }

    local tmp
    tmp=$(mktemp) || conn_die '无法创建临时文件'
    # shellcheck disable=SC2068
    trap "rm -f -- '$tmp'" EXIT
    fetch_installer "$url" "$tmp"

    echo '第 3 步：执行官方安装脚本（带你的全部参数）'
    # 参数已经过白名单校验，逐词传参，不经过 shell 解释。
    local -a argv=()
    read -r -a argv <<<"$args"
    if ! bash "$tmp" "${argv[@]}"; then
        conn_die '安装脚本执行失败；请检查上面的输出'
    fi

    echo '第 4 步：校验服务'
    if ! systemctl is-active --quiet "$UNIT"; then
        echo "服务 $UNIT 未处于 active，最近日志：" >&2
        journalctl -u "$UNIT" -n 15 --no-pager 2>/dev/null >&2 || true
        return 1
    fi
    echo
    echo '完成：komari-agent 已按你粘贴的配置运行。'
    echo "  服务：$UNIT（active）"
    echo '  查看：bash conn/komari.sh --status'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
