#!/usr/bin/env bash
# frp 客户端（frpc）。
#
# 用法：bash conn/frp.sh
#   1. 从 frp 官方 GitHub Release 下载对应架构的包，按 GitHub 公布的大小校验
#   2. 提示你粘贴 frpc.toml 配置（或服务端给的完整命令，从中识别 -c/配置文件路径）
#   3. 写入 /etc/frp/frpc.toml，生成 systemd 单元，启动并校验
#
# 不 eval、不执行远程脚本。
set -uo pipefail
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
root=$(cd -- "$here/.." && pwd -P)
source "$root/lib/conn.sh"

UNIT=frpc.service
BIN=/usr/local/bin/frpc
CONF=/etc/frp/frpc.toml
API=https://api.github.com/repos/fatedier/frp/releases/latest
DL_PREFIX=https://github.com/fatedier/frp/releases/download/

usage() {
    cat <<'TXT'
用法：bash conn/frp.sh [--dry-run | --status | --config | --uninstall]
  无参数       安装 frpc 并粘贴配置（默认直接执行）
  --dry-run    只显示将要做的事
  --status     显示服务状态
  --config     重新粘贴并替换配置（会先备份旧配置）
  --uninstall  停止并卸载
TXT
}

arch_tag() {
    case $(uname -m) in
        x86_64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        armv7l) echo arm ;;
        i386|i686) echo 386 ;;
        *) return 1 ;;
    esac
}

fetch_release() {
    command -v curl >/dev/null 2>&1 || conn_die '缺少 curl；先运行 base/pkgs.sh'
    command -v python3 >/dev/null 2>&1 || conn_die '缺少 python3；先运行 base/pkgs.sh'
    RELEASE_JSON=$(curl --fail --silent --show-error --location \
        --proto '=https' --tlsv1.2 --max-redirs 3 "$API") ||
        conn_die '无法读取 frp release 信息；未做任何修改'
    RELEASE_TAG=$(printf '%s' "$RELEASE_JSON" | python3 -c 'import json,sys;print(json.load(sys.stdin)["tag_name"])') ||
        conn_die '无法解析 release tag'
    [[ $RELEASE_TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || conn_die "异常 tag：$RELEASE_TAG"
}

asset_size() {
    printf '%s' "$RELEASE_JSON" | python3 -c '
import json,sys
name=sys.argv[1]
for a in json.load(sys.stdin)["assets"]:
    if a["name"]==name: print(a["size"]); break
' "$1"
}

install_frpc() {
    local arch name url size tmp actual dir
    arch=$(arch_tag) || conn_die "不支持的架构 $(uname -m)"
    fetch_release
    name="frp_${RELEASE_TAG#v}_linux_${arch}.tar.gz"
    url="$DL_PREFIX$RELEASE_TAG/$name"
    size=$(asset_size "$name")
    [[ $size =~ ^[1-9][0-9]+$ ]] || conn_die "release $RELEASE_TAG 中没有 $name；未做任何修改"

    tmp=$(mktemp -d) || conn_die '无法创建临时目录'
    # shellcheck disable=SC2064
    trap "rm -rf -- '$tmp'" EXIT

    echo "下载 $name（$size 字节）…"
    curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
        --output "$tmp/pkg.tgz" "$url" || conn_die "下载失败：$url"

    actual=$(stat -c %s "$tmp/pkg.tgz")
    [[ $actual == "$size" ]] || conn_die "大小不匹配（期望 $size，实际 $actual）；未安装"

    tar -xzf "$tmp/pkg.tgz" -C "$tmp" || conn_die '解压失败；未安装'
    dir=$(find "$tmp" -maxdepth 1 -type d -name 'frp_*' | head -1)
    [[ -n $dir && -f $dir/frpc ]] || conn_die '压缩包里没有 frpc 可执行文件；未安装'
    install -m 0755 -- "$dir/frpc" "$BIN" || conn_die "安装到 $BIN 失败"
    "$BIN" --version >/dev/null 2>&1 || conn_die "安装后无法执行 $BIN"
    echo "已安装：$BIN（$RELEASE_TAG）"
}

# 校验粘贴的配置看起来像 frpc.toml：必须是合法的 toml 行，且有 serverAddr，
# 且不含会执行外部命令的键（frp 本身不需要这些）。
valid_config() {
    local text=${1-}
    [[ -n ${text//[[:space:]]/} ]] || return 1
    local line key
    while IFS= read -r line; do
        [[ -z ${line//[[:space:]]/} || $line == \#* ]] && continue
        # 同时接受 [section] 与 [[array-of-tables]]（frp v0.52+ 用 [[proxies]]）
        if [[ $line =~ ^[[:space:]]*(\[\[?)[A-Za-z0-9_.-]+(\]\]?)[[:space:]]*$ ]]; then
            continue
        fi
        if [[ $line =~ ^[[:space:]]*([A-Za-z0-9_.-]+)[[:space:]]*= ]]; then
            key=${BASH_REMATCH[1]}
            case ${key,,} in
                exec|command|script|hook|prestart|poststart) return 1 ;;
            esac
            continue
        fi
        return 1
    done <<<"$text"
    grep -qE '^[[:space:]]*serverAddr[[:space:]]*=' <<<"$text" || return 1
    return 0
}

write_unit() {
    cat >"/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=frp client
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$BIN -c $CONF
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "/etc/systemd/system/$UNIT"
    systemctl daemon-reload
}

status() {
    if [[ ! -x $BIN ]]; then echo 'frpc 未安装。'; return 1; fi
    echo "二进制：$($BIN --version 2>/dev/null || echo '?')"
    if [[ -f $CONF ]]; then
        local srv
        srv=$(sed -n 's/^[[:space:]]*serverAddr[[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' "$CONF" | head -1)
        echo "服务端：${srv:-?}"
    else
        echo '配置不存在。'
    fi
    echo "服务：$(systemctl is-active "$UNIT" 2>/dev/null || echo unknown)"
}

prompt_config() {
    local current=''
    if [[ -f $CONF ]]; then
        current=$(cat "$CONF")
    fi
    echo '请粘贴 frpc.toml 内容。'
    echo '  必须有 serverAddr = "..."；可以包含 [common] 之外的区块。'
    echo '  以单独一行 . 结束；直接回车取消。'
    if [[ -n $current && -t 0 ]]; then
        echo '（当前配置已存在，粘贴新内容会先备份到 /etc/frp/frpc.toml.bak）'
    fi
    local line text=''
    while IFS= read -r line; do
        [[ $line == . ]] && break
        text+="$line"$'\n'
    done
    if [[ -z ${text//[[:space:]]/} ]]; then
        return 1
    fi
    if ! valid_config "$text"; then
        echo '粘贴内容不像 frpc.toml（缺少 serverAddr 或格式不符）；未写入。' >&2
        return 2
    fi
    install -d -m 0755 "$(dirname "$CONF")"
    if [[ -f $CONF ]]; then
        cp -- "$CONF" "$CONF.bak"
        echo "旧配置已备份：$CONF.bak"
    fi
    printf '%s' "$text" >"$CONF"
    chmod 0600 "$CONF"
    echo "已写入 $CONF"
}

do_uninstall() {
    (( EUID == 0 )) || conn_die '--uninstall 需要 root'
    printf '停止并卸载 frpc？[y/N] '
    read -r a || exit 0
    [[ ${a,,} == y ]] || { echo '已取消。' >&2; exit 3; }
    systemctl disable --now "$UNIT" 2>/dev/null || true
    rm -f "/etc/systemd/system/$UNIT"
    systemctl daemon-reload 2>/dev/null || true
    rm -f "$BIN"
    echo '已卸载（配置保留在 /etc/frp）。'
}

start_service() {
    # 先确保 unit 真的存在：以前这里直接 enable --now，而生成 unit 的函数从未被调用，
    # 导致每次都停在“启动失败”。
    write_unit || return 1
    [[ -f /etc/systemd/system/$UNIT ]] || { echo "未生成 /etc/systemd/system/$UNIT；未启动" >&2; return 1; }
    systemctl enable --now "$UNIT" || conn_die "启动 $UNIT 失败"
    sleep 1
    if ! systemctl is-active --quiet "$UNIT"; then
        echo '服务未处于 active，最近日志：' >&2
        journalctl -u "$UNIT" -n 10 --no-pager 2>/dev/null >&2 || true
        return 1
    fi
    echo "服务 $UNIT 已启动。"
}

main() {
    local mode=apply
    case ${1-} in
        '') mode=apply ;;
        --dry-run) mode=dry ;;
        --status) mode=status ;;
        --config) mode=config ;;
        --uninstall) mode=uninstall ;;
        --apply) mode=apply ;;
        -h|--help) usage; return 0 ;;
        *) usage >&2; return 2 ;;
    esac

    case $mode in
        status) status; return $? ;;
        uninstall) do_uninstall; return $? ;;
        config)
            (( EUID == 0 )) || conn_die '--config 需要 root'
            [[ -t 0 ]] || conn_die '需要交互终端'
            local rc=0
            prompt_config || rc=$?
            (( rc == 0 )) || return $rc
            start_service || return $?
            return 0 ;;
    esac

    local arch=''
    arch=$(arch_tag) || conn_die "不支持的架构 $(uname -m)；未做任何修改"
    if [[ $mode == dry ]]; then
        echo 'dry-run：frp 客户端计划'
        echo "  1. 读取 $API 取最新 tag"
        echo "  2. 下载 frp_<ver>_linux_${arch:-?}.tar.gz 并按 GitHub 公布大小校验"
        echo "  3. 提示粘贴 frpc.toml（需含 serverAddr），写入 $CONF"
        echo "  4. 生成 $UNIT 并启动，校验 active"
        return 0
    fi

    (( EUID == 0 )) || conn_die '安装需要 root；未更改系统'
    [[ -t 0 ]] || conn_die '需要交互终端以粘贴配置；未执行'

    echo '第 1 步：安装 frpc'
    install_frpc || return 1

    echo
    echo '第 2 步：配置'
    local rc=0
    prompt_config || rc=$?
    if (( rc != 0 )); then
        if (( rc == 1 )); then
            echo '已取消：frpc 已安装但未配置。稍后可用 bash conn/frp.sh --config'
        fi
        return $rc
    fi

    echo '第 3 步：启动服务'
    start_service || return 1
    echo
    echo '完成：frpc 已运行。'
    echo "  配置：$CONF"
    echo '  查看：bash conn/frp.sh --status'
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
