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
