#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args hard/f2b.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将安装的 fail2ban 与启用步骤；不安装、不改 sshd。'
    exit 0
fi
source "$(dirname -- "$0")/../lib/packages.sh"
source "$(dirname -- "$0")/../lib/hint.sh"
[[ -t 0 ]] || exit 3
[[ $(tty) =~ ^/dev/(console|tty[0-9]+|ttyS[0-9]+|ttyAMA[0-9]+|hvc[0-9]+)$ ]] || { echo "需要直接救援控制台" >&2; exit 2; }
read -r -p '仅从独立救援控制台执行；确认可恢复本机防火墙？输入 CONSOLE：' answer
[[ $answer == CONSOLE && -z ${SSH_CONNECTION:-}${SSH_TTY:-}${SSH_CLIENT:-} ]] || exit 3
keep_terminal_notice 'Fail2ban 会启用 sshd jail'
install_distro_packages fail2ban
fail2ban-client -t
systemctl start fail2ban
systemctl is-active --quiet fail2ban
fail2ban-client ping
fail2ban-client status sshd || { echo '服务可用，但 sshd jail 未验证；未覆盖已有 jail。' >&2; exit 1; }
keep_terminal_confirm 'Fail2ban 配置' || {
    printf '%s\n' '未确认新会话可登录：本次不视为完成，请人工确认后再继续。' >&2
    exit 1
}
