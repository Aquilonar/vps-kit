#!/usr/bin/env bash
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then exec bash "$(dirname -- "$0")/../main.sh" --recommended "$@"; fi
ssh_auth_notice() {
    echo '仅手动/未执行：禁用 SSH 密码和键盘交互可能锁住管理账号。菜单不执行；实验入口 bash hard/auth.sh --experimental-apply（未放行生产）。'
}
run_one() {
    local name=$1 rel=$2 limit=$3 answer
    if blocked "$rel"; then warn "跳过（阻塞）：$name [$rel]"; return 0; fi
    if $DRY_RUN; then printf '计划: %s (%s)\n' "$name" "$rel"; return; fi
    if [[ $limit == KVM_ONLY && $IS_LXC == true ]]; then warn "跳过 $rel ($VIRT)"; return; fi
    printf '%s? [y/N/q] ' "$name"
    IFS= read -r answer || { warn 'EOF：流程中止'; return 1; }
    case ${answer,,} in y) run_module "$rel" ;; q) warn '已取消'; return 1 ;; *) echo '跳过' ;; esac
}
recommended_main() {
    # --- 流程开始 ---
    # 0) Baseline
    run_one "更新软件源 (Mirror)"           "base/mirror.sh" "ALL" || return 1
    run_one "修改主机名"               "base/system.sh" "ALL" || return 1
    run_one "常用软件包安装 (git/vim/curl)" "base/pkgs.sh"   "ALL" || return 1
    run_one "安装系统语言包"                 "base/lang.sh"   "ALL" || return 1

    run_one "设置时区" "base/timezone.sh" "ALL" || return 1
    run_one "设置 NTP" "base/ntp.sh" "ALL" || return 1

    # 1) Storage
    run_one "ZRAM/SWAP 配置"                "stor/swap.sh"   "ALL" || return 1
    run_one "Swappiness 性能优化"           "stor/tuning.sh" "ALL" || return 1
    run_one "按 UUID 只读挂载数据卷"                   "stor/mount.sh"  "ALL" || return 1

    # 2) Network
    run_one "配置链路 DoT"            "net/dns.sh"     "ALL" || return 1
    run_one "调整 MTU/TFO"       "net/tcp.sh"     "ALL" || return 1
    run_one "启用内核自带 BBR（仅本次运行）"  "net/bbr.sh"     "ALL" || return 1

    # 3) Identity
    run_one "创建普通用户"           "id/user.sh"     "ALL" || return 1
    run_one "SSH Key 注入"                  "id/key.sh"      "ALL" || return 1
    run_one "Sudo 免密权限配置"             "id/sudo.sh"     "ALL" || return 1

    # 4) Hardening
    run_one "SSH 端口修改"                  "hard/port.sh"   "ALL" || return 1
    ssh_auth_notice  # Information only, even in --recommended --apply. No prompt or module dispatch.
    run_one "UFW 防火墙配置"                "hard/ufw.sh"    "ALL" || return 1
    run_one "Fail2ban 防暴力破解"           "hard/f2b.sh"    "ALL" || return 1

    # 5) Runtime
    run_one "安装及验证 Docker 和 Compose v2"         "run/docker.sh"  "ALL" || return 1
    run_one "安装发行版 Node.js"          "run/node.sh"    "ALL" || return 1
    run_one "Python3 (Venv) 环境"           "run/py.sh"      "ALL" || return 1

    # 6) Connectivity
    run_one "Tailscale 组网安装"            "conn/ts.sh"     "ALL" || return 1
    run_one "Cloudflare Warp 代理"          "conn/warp.sh"   "KVM_ONLY" || return 1
    run_one "Frp 穿透客户端"                "conn/frp.sh"    "ALL" || return 1
    run_one "Komari 探针客户端"             "conn/komari.sh"    "ALL" || return 1

    # 7) Cleanup
    run_one "清理系统包缓存"                "clean/cache.sh" "ALL" || return 1
    run_one "归档 journal 清理"            "clean/logs.sh"  "ALL" || return 1

    echo
    echo '步骤列表结束'
}
