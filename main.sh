#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
DRY_RUN=false
recommended=false
snapshot=false
usage() { echo 'bash main.sh [--dry-run] [--recommended | --snapshot]（仅本地 checkout；默认直接执行）'; }
while (($#)); do
    case $1 in
        --dry-run) DRY_RUN=true ;;
        --apply) : ;;  # 兼容旧调用：现在默认就执行
        --recommended) recommended=true ;;
        --snapshot) snapshot=true ;;
        --base-url) echo '已移除远程脚本来源。' >&2; exit 2 ;;
        --cache-dir)
            # 旧参数已废弃。只消费明确存在的值，绝不能把下一个选项（例如 --dry-run）
            # 当成它的值吃掉——那会绕过预演，直接进执行路径。
            (($# >= 2)) || { usage >&2; exit 2; }
            [[ $2 != -* ]] || { echo '--cache-dir 需要一个值；已废弃，请直接省略该参数。' >&2; exit 2; }
            shift 2
            continue ;;
        --no-cache) : ;;
        -h|--help) usage; exit ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

MENU_DATA="
MAIN|系统基准 (Baseline)|BASE_SUB|submenu|ALL
MAIN|存储与交换 (Storage)|STOR_SUB|submenu|ALL
MAIN|网络加速 (Network)|NET_SUB|submenu|ALL
MAIN|身份与权限 (Identity)|ID_SUB|submenu|ALL
MAIN|安全加固 (Hardening)|HARD_SUB|submenu|ALL
MAIN|运行环境 (Runtime)|RUN_SUB|submenu|ALL
MAIN|组网与穿透 (Connectivity)|CONN_SUB|submenu|ALL
MAIN|收尾清理 (Cleanup)|CLEAN_SUB|submenu|ALL
MAIN|信息快照 (Summary)|summary.sh|script|ALL

BASE_SUB|环境预检（只读，报告哪些功能可用）|base/preflight.sh|script|ALL
BASE_SUB|更新软件源 (Mirror)|base/mirror.sh|script|ALL
BASE_SUB|修改主机名|base/system.sh|script|ALL
BASE_SUB|设置时区|base/timezone.sh|script|ALL
BASE_SUB|设置 NTP 开关|base/ntp.sh|script|ALL
BASE_SUB|常用软件包安装 (git/vim/curl)|base/pkgs.sh|script|ALL
BASE_SUB|安装系统语言包|base/lang.sh|script|ALL

STOR_SUB|ZRAM/SWAP 配置|stor/swap.sh|script|ALL
STOR_SUB|按 UUID 只读挂载数据卷|stor/mount.sh|script|ALL
STOR_SUB|调整运行时 Swappiness|stor/tuning.sh|script|ALL

NET_SUB|启用内核自带 BBR（仅本次运行）|net/bbr.sh|script|ALL
NET_SUB|BBRv3：切换到 XanMod LTS 内核|net/bbr3.sh|script|ALL
NET_SUB|配置链路 DoT（运行时）|net/dns.sh|script|ALL
NET_SUB|调整 MTU 或客户端 TFO|net/tcp.sh|script|ALL

ID_SUB|创建普通用户|id/user.sh|script|ALL
ID_SUB|SSH Key 注入|id/key.sh|script|ALL
ID_SUB|受限 sudo 诊断授权（id -u）|id/sudo.sh|script|ALL

HARD_SUB|SSH 端口修改|hard/port.sh|script|ALL
HARD_SUB|禁用 SSH 密码与键盘交互（仅手动实验，菜单不执行）|hard/auth.sh|manual|ALL
HARD_SUB|UFW 防火墙配置|hard/ufw.sh|script|ALL
HARD_SUB|Fail2ban 防暴力破解|hard/f2b.sh|script|ALL
HARD_SUB|CrowdSec 社区化防固|hard/crowdsec.sh|script|ALL

RUN_SUB|安装及检查 Docker 和 Compose v2|run/docker.sh|script|ALL
RUN_SUB|安装发行版 Node.js（非 NVM）|run/node.sh|script|ALL
RUN_SUB|创建独立 Python3 venv（不下载包）|run/py.sh|script|ALL

CONN_SUB|Tailscale 组网（官方源）|conn/ts.sh|script|ALL
CONN_SUB|Cloudflare Tunnel（cloudflared，官方源）|conn/warp.sh|script|ALL
CONN_SUB|Frp 穿透客户端|conn/frp.sh|script|ALL
CONN_SUB|Komari 探针客户端|conn/komari.sh|script|ALL

CLEAN_SUB|查看/卸载已安装 Snap|clean/snap.sh|script|ALL
CLEAN_SUB|清理系统包缓存|clean/cache.sh|script|ALL
CLEAN_SUB|归档 journal 清理|clean/logs.sh|script|ALL
"

warn() { printf '%s\n' "$*" >&2; }
# Resolve only regular files in this checkout; reject symlinked modules/directories.
blocked() {
    case $1 in hard/port.sh|hard/ufw.sh) return 0 ;; *) return 1 ;; esac
}
local_file() {
    local f="$ROOT/$1"
    [[ -f $f && $(realpath -e -- "$f") == "$f" ]] || { warn "缺少本地模块或不安全路径: $1"; return 1; }
    printf '%s\n' "$f"
}
# 组合语义要先定下来，不要静默地让一种模式压过另一种。
if $snapshot && $DRY_RUN; then
    echo '--snapshot 会读取并执行 summary.sh，与 --dry-run（不执行任何东西）冲突。' >&2
    exit 2
fi
if $snapshot && $recommended; then
    echo '--snapshot 与 --recommended 互斥，请只选一个。' >&2
    exit 2
fi
flow=$(local_file flow/recommended.sh)
if $snapshot; then exec bash "$(local_file summary.sh)"; fi
IS_LXC=false
VIRT=unknown
# 预检：容器环境直接置灰内核/BBR 类模块（这些在 LXC/Docker 里不可能成立）。
detect_virt() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        VIRT=$(systemd-detect-virt 2>/dev/null) || VIRT=unknown
        [[ -z $VIRT ]] && VIRT=unknown
    fi
    if [[ -e /.dockerenv || -e /run/.containerenv ]] && [[ $VIRT == unknown || $VIRT == none ]]; then
        VIRT=container
    fi
    case $VIRT in kvm|qemu|none|unknown) IS_LXC=false ;; *) IS_LXC=true ;; esac
}
# 容器内不可用的模块（与 base/preflight.sh 的结论保持一致）。
container_blocked() {
    $IS_LXC || return 1
    case $1 in net/bbr3.sh) return 0 ;; *) return 1 ;; esac
}
run_module() {
    local file
    if [[ $1 == hard/auth.sh ]]; then ssh_auth_notice; return 0; fi
    if container_blocked "$1"; then
        warn "跳过：$1 在容器内（$VIRT）不可用；未更改系统。"
        return 2
    fi
    file=$(local_file "$1") || return 1
    case "$1" in
        run/py.sh|id/key.sh)
            if ((EUID==0)); then
                local user home uid
                read -r -p '目标普通用户名（回车取消）：' user || return 3
                [[ $user =~ ^[a-z][a-z0-9_-]*$ ]] || return 3
                uid=$(id -u -- "$user") && ((uid>=1000 && uid<65534)) || return 2
                home=$(getent passwd "$user" | cut -d: -f6) || return 2
                [[ $home == /* && -d $home && $(stat -c %u -- "$home") == "$uid" ]] || return 2
                runuser -u "$user" -- env -i HOME="$home" PATH=/usr/bin:/bin /bin/bash -c 'cd -- "$HOME" && exec /bin/bash "$1"' bash "$file"
                return $?
            fi ;;
        base/system.sh|base/pkgs.sh|base/lang.sh|stor/swap.sh|stor/tuning.sh|id/user.sh|clean/cache.sh|clean/logs.sh)
            if ((EUID!=0)); then warn "$1 需要 root"; return 2; fi ;;
    esac
    bash "$file"
}
source "$flow"
if $DRY_RUN; then
    echo 'dry-run：不下载、不写入、不执行模块'
    if $recommended; then recommended_main
    else
        # 预演也要核对模块真的在这个 checkout 里：否则“预演通过、执行才报缺少模块”。
        missing=0
        while IFS='|' read -r _ name rel type _; do
            if [[ $type == manual ]]; then ssh_auth_notice; continue; fi
            [[ $type == script ]] || continue
            if blocked "$rel"; then printf '[阻塞] '; fi
            if ! local_file "$rel" >/dev/null; then
                printf '%s: %s [缺失或不安全路径]\n' "$name" "$rel"
                missing=1
                continue
            fi
            printf '%s: %s\n' "$name" "$rel"
        done <<< "$MENU_DATA"
        if (( missing )); then
            echo 'dry-run：存在缺失或不安全的模块路径，真实执行会拒绝这些条目。' >&2
        fi
    fi
    exit 0
fi
[[ -t 0 ]] || { warn '无 TTY，不执行。'; exit 3; }
detect_virt
# Individual modules enforce the privilege level they need.

menu() {
    local tag=$1 row name target type limit opt
    local -a rows
    mapfile -t rows < <(awk -F'|' -v tag="$tag" '$1==tag' <<<"$MENU_DATA")
    while :; do
        printf '\n[%s]\n' "$tag"
        for row in "${!rows[@]}"; do
            IFS='|' read -r _ name target _ <<<"${rows[row]}"
            blocked "$target" && name+=" [阻塞：可查看原因]"
            container_blocked "$target" && name+=" [容器内不可用]"
            printf '%d. %s\n' "$((row+1))" "$name"
        done
        echo 'r 推荐流程 / q 返回'
        IFS= read -r opt || return 0
        case $opt in q|'') return 0 ;; r) recommended_main || warn '推荐流程未完成'; continue ;; esac
        [[ $opt =~ ^[1-9][0-9]?$ ]] && ((opt<=${#rows[@]})) || continue
        IFS='|' read -r _ name target type limit <<<"${rows[opt-1]}"
        if [[ $type == manual ]]; then ssh_auth_notice
        elif [[ $type == submenu ]]; then menu "$target"
        elif [[ $limit == KVM_ONLY && $IS_LXC == true ]]; then warn '仅支持已确认的 KVM/QEMU'
        else run_module "$target" || warn "未完成：$name（返回菜单）"; fi
    done
}
# 退出时检查本次运行是否改过 BBR/拥塞控制；改过就提示一次重启（与 BBRv3 的提示一致）。
# 只比较“本次会话开始时”和“退出时”的值，不去推断历史状态。
CC_KEY=net.ipv4.tcp_congestion_control
cc_at_start=$(sysctl -n "$CC_KEY" 2>/dev/null || true)
reboot_prompted=false

check_bbr_changed() {
    local now
    [[ -n $cc_at_start ]] || return 0
    now=$(sysctl -n "$CC_KEY" 2>/dev/null || true)
    [[ -n $now && $now != "$cc_at_start" ]] || return 0
    $reboot_prompted && return 0
    printf '\n注意：本次会话把拥塞控制从 %s 改成了 %s。\n' "$cc_at_start" "$now" >&2
    printf '如果这是运行时切换，重启后会恢复内核默认值；如需持久生效请使用 BBRv3。\n' >&2
    source "$ROOT/lib/reboot.sh"
    offer_reboot
    reboot_prompted=true
}

if $recommended; then recommended_main; flow_rc=$?; else menu MAIN; flow_rc=$?; fi
check_bbr_changed
exit "$flow_rc"
