#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args hard/crowdsec.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将安装的 crowdsec 与 bouncer；不安装、不改 iptables。'
    exit 0
fi
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/packages.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/hint.sh"
verify_crowdsec() {
    systemctl start crowdsec || return 1
    systemctl is-active --quiet crowdsec || return 1
    cscli lapi status || return 1
    systemctl start crowdsec-firewall-bouncer || return 1
    systemctl is-active --quiet crowdsec-firewall-bouncer || return 1
    echo '引擎、本地 API 和 bouncer 服务已验证；未模拟实际封禁。'
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    [[ -t 0 ]] || exit 3
    [[ $(tty) =~ ^/dev/(console|tty[0-9]+|ttyS[0-9]+|ttyAMA[0-9]+|hvc[0-9]+)$ ]] || { echo '需要直接救援控制台' >&2; exit 2; }
    command -v iptables >/dev/null || { echo '仅支持 iptables bouncer' >&2; exit 2; }
    read -r -p '确认有带外恢复通道，选择引擎 + iptables bouncer？输入 CONSOLE：' answer
    [[ $answer == CONSOLE ]] || exit 3
    keep_terminal_notice 'CrowdSec 会安装并启用 iptables bouncer'
    install_distro_packages crowdsec crowdsec-firewall-bouncer-iptables
    verify_crowdsec
    # 未确认“另开终端能登录”就返回非零：把“已经装完但未验证”当成成功，
    # 会让推荐流程直接进入改端口/禁密码这些更危险的一步。
    keep_terminal_confirm 'CrowdSec 配置' || {
        printf '%s\n' '未确认新会话可登录：本次不视为完成，请人工确认后再继续。' >&2
        exit 1
    }
fi
