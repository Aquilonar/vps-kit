#!/usr/bin/env bash
# 高风险操作前后的统一提示：提醒保留当前会话，避免失联。
# 只打印，不改变任何状态。

# 操作前：说明会动什么、怎么回退。
keep_terminal_notice() {
    local what=${1:-本次操作}
    printf '\n' >&2
    printf '注意：%s会改动网络/登录相关配置。\n' "$what" >&2
    printf '  · 请保持当前终端或控制台会话不要关闭，直到确认新的登录方式可用。\n' >&2
    printf '  · 建议同时保留一个已登录的独立会话（或云厂商的 VNC/串口控制台）。\n' >&2
    printf '  · 如果操作后无法登录，先用另一条会话恢复，不要直接重启。\n' >&2
    printf '\n' >&2
}

# 操作后：确认可以登录，再关闭旧会话。
keep_terminal_confirm() {
    local what=${1:-本次操作}
    local answer
    printf '\n%s已完成。\n' "$what" >&2
    printf '请先不要关闭当前会话，从另一终端确认能正常登录。\n' >&2
    printf '确认可以登录了吗？[y/N] ' >&2
    IFS= read -r answer || answer=''
    if [[ ${answer,,} == y ]]; then
        printf '已确认；可以关闭旧会话。\n' >&2
        return 0
    fi
    printf '未确认：保留当前会话，排查后再决定是否关闭。\n' >&2
    return 1
}
