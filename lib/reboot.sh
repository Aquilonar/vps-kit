#!/usr/bin/env bash
# 共享的重启提示：与 Windows 一致，只给两个选项——稍后手动重启 / 现在立即重启。
# 默认是"稍后"，直接回车不重启。
offer_reboot() {
    local answer
    # 非交互场景绝不阻塞：直接按“稍后”处理并给出命令。
    if [[ ! -t 0 ]]; then
        printf '\n需要重启才能让新内核/新设置完全生效。\n' >&2
        printf '非交互：默认稍后重启。需要时执行：systemctl reboot\n' >&2
        return 0
    fi
    printf '\n需要重启才能让新内核/新设置完全生效。\n' >&2
    printf '  1) 稍后我手动重启（默认）\n' >&2
    printf '  2) 现在立即重启\n' >&2
    printf '选择 [1/2]（回车=1）：' >&2
    IFS= read -r answer || answer=''
    case ${answer:-1} in
        2)
            printf '正在重启…\n' >&2
            if command -v systemctl >/dev/null 2>&1; then
                systemctl reboot
            else
                reboot
            fi
            return 0
            ;;
        *)
            printf '已选择稍后重启。需要时执行：systemctl reboot\n' >&2
            return 0
            ;;
    esac
}
