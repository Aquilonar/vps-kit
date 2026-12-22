#!/usr/bin/env bash
# 模块入口的公共参数守卫。
#
# 背景：有些模块（dns/tcp/bbr/ntp/timezone/mount/mirror/lang/docker/node/py/f2b/crowdsec）
# 完全忽略命令行参数，于是 `bash net/dns.sh --dry-run` 会静默丢弃 --dry-run 并真实写盘。
# 用户以为在做预演，实际改了系统——这是最危险的“不完善”。
#
# 统一约定：
#   无参数 / --apply      执行（默认即执行）
#   --dry-run             预演：只读，不做任何写入
#   -h / --help           打印用法
#   其他未知参数           拒绝（rc=2），绝不猜测
#
# 用法（在模块顶部）：
#   source "$root/lib/args.sh"
#   module_args "net/dns.sh" "$@" || exit $?     # 设置 MODE=dry|apply
#   [[ $MODE == dry ]] && { print_plan; exit 0; }

# module_args <name> [args...]
# 成功时设置 MODE=apply|dry；--help 打印用法后以 0 返回（调用方需 exit）。
module_args() {
    local name=$1; shift
    MODE=apply
    while (($#)); do
        case $1 in
            --dry-run) MODE=dry ;;
            --apply|--experimental-apply) : ;;   # 兼容旧调用；是否放行由模块自己决定
            -h|--help)
                printf '用法：bash %s [--dry-run]\n' "$name"
                printf '  无参数     直接执行\n'
                printf '  --dry-run  只打印计划，不写入\n'
                return 2   # 特殊值：已打印帮助，调用方 exit 0
                ;;
            *)
                printf '未知参数：%s（拒绝执行；用 --help 查看用法）\n' "$1" >&2
                return 1
                ;;
        esac
        shift
    done
    return 0
}

# parse_module_args <name> [args...]：module_args 的便捷包装，直接处理退出码。
# 返回 0 -> 继续执行（MODE 已设置）；返回非 0 -> 调用方应立即 exit。
parse_module_args() {
    local rc=0
    module_args "$@" || rc=$?
    case $rc in
        0) return 0 ;;
        2) exit 0 ;;   # 已打印帮助
        *) exit 2 ;;
    esac
}
