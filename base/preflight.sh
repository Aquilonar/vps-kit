#!/usr/bin/env bash
# Pre-Flight：只读环境检查。不安装、不写文件、不改配置。
# 目的：在动手前暴露“哪些功能在本机根本不可能成立”，例如容器内的内核/B柱操作。
set -uo pipefail

say()  { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
item() { printf '  %-14s %s\n' "$1" "$2"; }

problems=0
note() { problems=$((problems + 1)); }

# --- 系统 ---
say '【系统】'
os_id=''; os_version=''
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    os_id=${ID:-unknown}; os_version=${VERSION_ID:-unknown}
fi
item '发行版' "${os_id:-unknown} ${os_version:-unknown}"
item '内核' "$(uname -r)"
item '架构' "$(uname -m)"
case "$(uname -m)" in
    x86_64|aarch64) ;;
    *) item '警告' '非 x86_64/aarch64，部分模块不可用'; note ;;
esac
case "$os_id:$os_version" in
    debian:12|debian:13|ubuntu:24.04) ;;
    *) item '警告' '仅正式支持 Debian 12/13 与 Ubuntu 24.04'; note ;;
esac
item 'systemd' "$( [[ -d /run/systemd/system ]] && echo '运行中' || echo '未运行' )"
[[ -d /run/systemd/system ]] || note

# --- 虚拟化 ---
say ''
say '【虚拟化】'
virt=none
detail=''
if command -v systemd-detect-virt >/dev/null 2>&1; then
    virt=$(systemd-detect-virt 2>/dev/null) || virt=none
    [[ $virt == none ]] && virt=none
else
    detail='缺少 systemd-detect-virt，无法判断'
fi
item '类型' "${virt}${detail:+（$detail）}"
if [[ -e /.dockerenv || -e /run/.containerenv ]] && [[ $virt == none ]]; then
    virt=container
    item '类型' 'container（检测到容器标记）'
fi

in_container=false
case $virt in
    none|kvm|qemu|amazon|microsoft|google|oracle|vmware) ;;
    *) in_container=true ;;
esac
if $in_container; then
    item '结论' "容器内（$virt）：内核与 BBR 相关操作不可用"
else
    item '结论' '非容器'
fi

# --- 网络 ---
say ''
say '【网络】'
resolved=false
if getent hosts deb.debian.org >/dev/null 2>&1; then
    resolved=true
fi
item 'DNS 解析' "$( $resolved && echo '可用' || echo '失败' )"
if command -v timeout >/dev/null 2>&1; then
    if timeout 5 bash -c 'exec 3<>/dev/tcp/deb.debian.org/443' 2>/dev/null; then
        item 'HTTPS 出站' '端口 443 可达'
    else
        item 'HTTPS 出站' '端口 443 不可达（或已被网络策略阻断）'
    fi
else
    item 'HTTPS 出站' '缺少 timeout(1)，跳过'
fi
if [[ ! -d /var/lib/apt/lists ]] || [[ -z $(ls -A /var/lib/apt/lists 2>/dev/null | head -1) ]]; then
    item 'APT 索引' '为空；安装前需要 apt-get update'
else
    item 'APT 索引' '已存在'
fi

# --- 磁盘 ---
say ''
say '【磁盘】'
if root_avail=$(df -Pm / 2>/dev/null | awk 'NR==2{print $4}'); then
    item '/' "${root_avail} MiB 可用"
    if [[ $root_avail =~ ^[0-9]+$ ]] && (( root_avail < 512 )); then
        item '警告' '根分区可用空间 < 512 MiB，安装内核/软件包可能失败'
        note
    fi
else
    item '/' '无法读取'
fi
if [[ -d /boot ]]; then
    boot_avail=$(df -Pm /boot 2>/dev/null | awk 'NR==2{print $4}')
    [[ -n $boot_avail ]] && item '/boot' "${boot_avail} MiB 可用"
    if [[ $boot_avail =~ ^[0-9]+$ ]] && (( boot_avail < 300 )); then
        item '警告' '/boot 可用空间 < 300 MiB，换内核可能失败'
        note
    fi
fi

# --- 功能可用性 ---
say ''
say '【功能可用性】'
if $in_container; then
    item 'BBR（原生）' '仅能尝试运行时切换；容器通常不允许'
    item 'BBRv3' '不可用：容器不能更换内核'
    item 'ZRAM/Swap' '不可用：容器内受限'
else
    if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -qw bbr; then
        item 'BBR（原生）' '可用'
    else
        item 'BBR（原生）' '不可用（内核无 bbr）→ 可考虑 BBRv3'
    fi
    item 'BBRv3' '可用（需 x86_64 与受支持发行版）'
    item 'ZRAM/Swap' '可用（需 zram-generator）'
fi

say ''
if (( problems == 0 )); then
    echo '预检完成：未发现阻断项。'
    exit 0
fi
echo '预检完成：有以上警告项，请逐条确认后再继续。'
# 警告不等于失败：提示类检查不阻止流程，返回 0。
exit 0
