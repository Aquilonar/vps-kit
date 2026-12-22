#!/usr/bin/env bash
# Komari 探针客户端。
#
# 用法：bash conn/komari.sh
#   1. 从 Komari 官方 GitHub Release 下载对应架构的 agent（用 GitHub 公布的大小校验）
#   2. 提示你粘贴面板给出的启动参数，例如：
#        --endpoint https://panel.example.com --token abcdef
#      也接受面板复制的整条安装命令（形如管道安装脚本再接 --endpoint ... --token ...），
#      本脚本只从中提取 --endpoint / --token，自己生成 systemd 单元，不执行你粘贴的命令
#   3. 启动并校验服务 active
#
# 不 eval、不执行远程脚本。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

UNIT=komari-agent.service
BIN=/usr/local/bin/komari-agent
WORKDIR=/opt/komari
API=https://api.github.com/repos/komari-monitor/komari-agent/releases/latest
DL_PREFIX=https://github.com/komari-monitor/komari-agent/releases/download/

usage() {
    cat <<'TXT'
用法：bash conn/komari.sh [--dry-run | --status | --uninstall]
  无参数       安装 komari-agent 并粘贴面板参数完成配置（默认直接执行）
  --dry-run    只显示将要做的事
  --status     显示服务状态与参数
  --uninstall  停止并卸载
TXT
}

arch_tag() {
    case $(uname -m) in
        x86_64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        armv7l) echo arm ;;
        i386|i686) echo 386 ;;
        loongarch64) echo loong64 ;;
        *) return 1 ;;
    esac
}

# 从任意粘贴内容里提取 --endpoint 与 --token（也接受 -e / -t 与 = 形式）。
parse_args() {
    local text=${1-} ep='' tok=''
    # 把可能的换行压平，便于逐词扫描
    text=${text//$'\n'/ }
    local -a w=()
    read -r -a w <<<"$text"
    local i
    for ((i = 0; i < ${#w[@]}; i++)); do
        case ${w[i]} in
            --endpoint|-e) ep=${w[i+1]-} ;;
            --endpoint=*) ep=${w[i]#--endpoint=} ;;
            --token|-t) tok=${w[i+1]-} ;;
            --token=*) tok=${w[i]#--token=} ;;
        esac
    done
    ep=${ep#\"}; ep=${ep%\"}
    tok=${tok#\"}; tok=${tok%\"}
    [[ $ep =~ ^https?://[A-Za-z0-9._~:/?#@!$\&\047()*+,%=-]+$ ]] || return 1
    [[ $tok =~ ^[A-Za-z0-9._~+/=-]{8,}$ ]] || return 1
    printf '%s\n%s\n' "$ep" "$tok"
}

fetch_release() {
    # 只读 GitHub API 拿 tag 与 asset 大小，用于事后校验下载完整性。
    command -v curl >/dev/null 2>&1 || conn_die '缺少 curl；先运行 base/pkgs.sh'
    command -v python3 >/dev/null 2>&1 || conn_die '缺少 python3；先运行 base/pkgs.sh'
    RELEASE_JSON=$(curl --fail --silent --show-error --location \
        --proto '=https' --tlsv1.2 --max-redirs 3 "$API") ||
        conn_die '无法读取 Komari release 信息；未做任何修改'
    RELEASE_TAG=$(printf '%s' "$RELEASE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["tag_name"])') ||
        conn_die '无法解析 release tag'
    [[ $RELEASE_TAG =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || conn_die "异常 tag：$RELEASE_TAG"
}

asset_size() {
    local name=$1
    printf '%s' "$RELEASE_JSON" | python3 -c '
import json,sys
name=sys.argv[1]
for a in json.load(sys.stdin)["assets"]:
    if a["name"]==name:
        print(a["size"]); break
' "$name"
}

install_agent() {
    local tag arch name url size tmp actual
    arch=$(arch_tag) || conn_die "不支持的架构 $(uname -m)"
    fetch_release
    tag=$RELEASE_TAG
    name="komari-agent-linux-$arch"
    url="$DL_PREFIX$tag/$name"
    size=$(asset_size "$name")
    [[ $size =~ ^[1-9][0-9]+$ ]] || conn_die "release $tag 中没有 $name；未做任何修改"

    tmp=$(mktemp) || conn_die '无法创建临时文件'
    # shellcheck disable=SC2064
    trap "rm -f -- '$tmp'" EXIT

    echo "下载 $name $tag（$size 字节）…"
    curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
        --output "$tmp" "$url" || conn_die "下载失败：$url"

    actual=$(stat -c %s "$tmp")
    [[ $actual == "$size" ]] || conn_die "大小不匹配（期望 $size，实际 $actual）；未安装"
    head -c 4 "$tmp" | od -An -tx1 | tr -d ' \n' | grep -q '^7f454c46' ||
        conn_die '下载内容不是 ELF 可执行文件；未安装'

    install -d -m 0755 "$WORKDIR"
    install -m 0755 -- "$tmp" "$BIN" || conn_die "安装到 $BIN 失败"
    "$BIN" --version >/dev/null 2>&1 || conn_die "安装后无法执行 $BIN"
    echo "已安装：$BIN（$tag）"
}

write_unit() {
    local ep=$1 tok=$2
    cat >"/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=Komari Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$WORKDIR
ExecStart=$BIN --endpoint $ep --token $tok
Restart=always
RestartSec=5s
Environment="GODEBUG=disablethp=1"

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "/etc/systemd/system/$UNIT"
    systemctl daemon-reload
}

status() {
    if [[ ! -x $BIN ]]; then echo 'komari-agent 未安装。'; return 1; fi
    echo "二进制：$BIN"
    if [[ -f /etc/systemd/system/$UNIT ]]; then
        local ep
        ep=$(sed -n 's/^ExecStart=.*--endpoint \([^ ]*\).*/\1/p' "/etc/systemd/system/$UNIT")
        echo "面板地址：${ep:-?}"
        echo "服务：$(systemctl is-active "$UNIT" 2>/dev/null || echo unknown)"
    else
        echo '服务单元不存在。'
    fi
}

do_uninstall() {
    (( EUID == 0 )) || conn_die '--uninstall 需要 root'
    printf '停止并卸载 komari-agent？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消。'; exit 0; }
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$BIN"
    echo '已卸载。'
}

main() {
    local mode=apply
    case ${1-} in
        '') mode=apply ;;
        --dry-run) mode=dry ;;
        --status) mode=status ;;
        --uninstall) mode=uninstall ;;
        --apply) mode=apply ;;
        -h|--help) usage; return 0 ;;
        *) usage >&2; return 2 ;;
    esac

    case $mode in
        status) status; return $? ;;
        uninstall) do_uninstall; return $? ;;
    esac

    local arch=''
    arch=$(arch_tag 2>/dev/null || true)

    if [[ $mode == dry ]]; then
        echo 'dry-run：Komari Agent 计划'
        echo "  1. 读取 $API 取最新 tag"
        echo "  2. 下载 komari-agent-linux-${arch:-?} 并按 GitHub 公布的大小校验"
        echo "  3. 提示你粘贴面板命令（--endpoint ... --token ...）"
        echo "  4. 生成 $UNIT 并启动，校验 active"
        return 0
    fi

    (( EUID == 0 )) || conn_die '安装需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '需要交互终端以粘贴参数；未执行'

    echo '第 1 步：安装 komari-agent'
    install_agent || return 1

    echo
    echo '第 2 步：粘贴面板给出的参数'
    echo '  在 Komari 面板的「服务器 → 添加 → 命令行安装」里复制那一整行，'
    echo '  或者只粘贴参数部分，例如：'
    echo '    --endpoint https://panel.example.com --token abcdef123456'
    echo
    printf '粘贴后回车（直接回车取消）：'
    local line=''
    IFS= read -r line || true
    if [[ -z ${line//[[:space:]]/} ]]; then
        echo '已取消：没有粘贴内容。agent 已安装但未配置。'
        return 3
    fi

    local parsed ep tok
    if ! parsed=$(parse_args "$line"); then
        echo '无法从粘贴内容识别 --endpoint 与 --token。' >&2
        echo '只接受这两个参数；未执行你粘贴的原始命令。' >&2
        return 2
    fi
    ep=$(sed -n 1p <<<"$parsed")
    tok=$(sed -n 2p <<<"$parsed")
    echo "已提取：endpoint=$ep，token 长度 ${#tok}"

    echo '第 3 步：生成服务并启动'
    write_unit "$ep" "$tok"
    if ! systemctl enable --now "$UNIT"; then
        conn_die "启动 $UNIT 失败"
    fi
    sleep 1
    if ! systemctl is-active --quiet "$UNIT"; then
        echo '服务未处于 active，最近日志：' >&2
        journalctl -u "$UNIT" -n 10 --no-pager 2>/dev/null >&2 || true
        return 1
    fi
    echo
    echo '完成：komari-agent 已运行。'
    echo "  服务：$UNIT（active）"
    echo '  查看：bash conn/komari.sh --status'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
