#!/usr/bin/env bash
# Local-only snapshot. Never query external services or run login profiles.
set -uo pipefail
section() {
    local title=$1; shift
    printf '\n--- %s ---\n' "$title"
    "$@" || printf '未知：%s 不可用或读取失败\n' "$title"
}
section 'Hostname' hostname
section 'Kernel' uname -srmo
section 'OS' grep '^PRETTY_NAME=' /etc/os-release
section 'Time' date -Is
section 'Memory' free -h
section 'Swap' awk 'NR==1 {if ($1 != "Filename" || $5 != "Priority") {bad = 1; exit}
                     next}
              {print; active++}
              END {if (bad || !NR) exit 1
                   if (!active) print "无活动 swap"}' /proc/swaps
section 'Disks' lsblk -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT
section 'Local filesystems' df -lh
section 'Addresses' ip -br addr
section 'Routes' ip route
section 'Listeners' ss -lntu
ssh_summary() { sshd -T | grep -E '^(port|passwordauthentication|permitrootlogin|kbdinteractiveauthentication) '; }
section 'SSH effective defaults (not per-user Match rules)' ssh_summary
echo '快照结束。未探测公网 IP 或远程服务。'

# --- 登录信息 ---
# 只使用本机已有信息：sshd 实际监听端口 + 本机地址 + 有公钥的普通用户。
# 不探测公网 IP，也不猜测云厂商的 NAT 地址。
login_info() {
    local port user addr
    port=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2; exit}')
    [[ -n $port ]] || port=22
    user=''
    for name in $(awk -F: '$3>=1000 && $3<65534 {print $1}' /etc/passwd 2>/dev/null); do
        home=$(getent passwd "$name" | cut -d: -f6)
        if [[ -f $home/.ssh/authorized_keys && -s $home/.ssh/authorized_keys ]]; then
            user=$name
            break
        fi
    done
    [[ -n $user ]] || user='<你的用户名>'
    # 取第一个非回环 IPv4；否则取第一个 IPv6
    addr=''
    if command -v ip >/dev/null 2>&1; then
        addr=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
        [[ -n $addr ]] || addr=$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
    fi
    [[ -n $addr ]] || addr='<本机地址>'
    if [[ $addr == *:* ]]; then
        printf 'ssh -p %s -i <私钥路径> %s@[%s]\n' "$port" "$user" "$addr"
    else
        printf 'ssh -p %s -i <私钥路径> %s@%s\n' "$port" "$user" "$addr"
    fi
}

printf '\n--- 登录命令 ---\n'
login=$(login_info)
printf '%s\n' "$login"
if command -v qrencode >/dev/null 2>&1; then
    printf '\n--- 登录二维码 ---\n'
    qrencode -t ANSIUTF8 -- "$login" 2>/dev/null || echo '二维码生成失败'
else
    printf '\n提示：安装 qrencode 后可显示二维码（apt install qrencode）。\n'
fi
