#!/usr/bin/env bash
# journal 清理：默认只预览；--vacuum 按时间/大小回收；--truncate 只截断已归档文件。
set -euo pipefail

usage() {
    printf '%s\n' '用法: bash clean/logs.sh [--dry-run | --vacuum [--time 7d|--size 100M] | --truncate]'
    printf '%s\n' '默认 dry-run：只显示占用和文件清单，不修改。'
    printf '%s\n' '--vacuum：按 --time（默认 7d）或 --size 回收 journald 旧文件。'
    printf '%s\n' '--truncate：只把“已归档”的 journal 文件截断为 0；不碰活动日志。'
}

die() { printf '%s\n' "$*" >&2; exit 2; }

mode=dry
limit_kind=time
limit_value=7d

while (($#)); do
    case $1 in
        --dry-run) mode=dry ;;
        --vacuum) mode=vacuum ;;
        --truncate) mode=truncate ;;
        --time) limit_kind=time; limit_value=${2:?缺少时间}; shift ;;
        --size) limit_kind=size; limit_value=${2:?缺少大小}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

case $limit_kind in
    time) [[ $limit_value =~ ^[1-9][0-9]*[smhdw]$ ]] || die "无效时间：$limit_value（例 7d）" ;;
    size) [[ $limit_value =~ ^[1-9][0-9]*[KMG]$ ]] || die "无效大小：$limit_value（例 100M）" ;;
esac

# 写路径必须来自交互终端；非 TTY 一律不执行（返回 3，与其它模块一致）。
if [[ $mode != dry && ! -t 0 ]]; then
    echo '无交互终端，不执行。' >&2
    exit 3
fi

echo '仅处理本机 journal；不截断活动日志，不删除临时目录或用户文件。'
command -v journalctl >/dev/null 2>&1 || die '缺少 journalctl；取消。'
journalctl --disk-usage || die '无法读取 journal 占用；取消。'

# 逐个文件读取 State：只有 ARCHIVED 才允许截断。
# ONLINE 是活动文件（journald 正在写），截断它会损坏当前日志，必须排除。
archived=()
online=0
total=0
cur=''
while IFS= read -r line; do
    case $line in
        'File path:'*|'File Path:'*|'File Path '*|'File path '*)
            cur=$(sed 's/^ *File [Pp]ath: *//' <<<"$line")
            ;;
        'State:'*)
            state=$(sed 's/^ *State: *//' <<<"$line")
            total=$((total + 1))
            if [[ $state == ARCHIVED ]]; then
                archived+=("$cur")
            else
                online=$((online + 1))
            fi
            ;;
    esac
done < <(journalctl --header --no-pager 2>/dev/null)
if (( total == 0 )); then
    echo '无法列出 journal 文件，取消。'
    exit 1
fi
echo "发现 $total 个 journal 文件（活动/不可截断 $online 个，已归档 ${#archived[@]} 个）。"

case $mode in
    dry)
        echo "dry-run：未回收、未截断。计划：--vacuum --$limit_kind $limit_value 或 --truncate"
        echo "          （--truncate 只会截断 ${#archived[@]} 个已归档文件，不碰活动日志）。"
        exit 0
        ;;
    vacuum)
        printf '按 %s=%s 回收旧 journal？[y/N] ' "$limit_kind" "$limit_value"
        read -r answer || { echo 'EOF：取消' >&2; exit 3; }
        [[ ${answer,,} == y ]] || { echo '已取消；未截断任何文件。' >&2; exit 3; }
        journalctl --vacuum-"$limit_kind"="$limit_value"
        echo '回收后：'
        journalctl --disk-usage
        ;;
    truncate)
        if (( ${#archived[@]} == 0 )); then
            echo '没有已归档的 journal 文件可截断；未做任何修改。'
            exit 0
        fi
        echo
        echo '将把以下已归档文件截断为 0 字节（活动日志不在列表内，不会被触碰）：'
        printf '  %s\n' "${archived[@]}"
        printf '确认截断？[y/N] '
        read -r answer || exit 0
        [[ ${answer,,} == y ]] || { echo '已取消。'; exit 0; }
        killed=0
        for f in "${archived[@]}"; do
            [[ -f $f && ! -L $f ]] || { echo "跳过非普通文件：$f" >&2; continue; }
            case $f in
                *.journal) ;;
                *) echo "跳过非 .journal：$f" >&2; continue ;;
            esac
            # 扫描时是 ARCHIVED，不代表现在还是：确认窗口内一次 journalctl --rotate
            # 或 journald 复用 0 字节文件，都会让状态翻转。写之前必须重新确认，
            # 否则会重现“截断活动日志”那个历史 bug。
            state=$(LC_ALL=C journalctl --header --file "$f" 2>/dev/null |
                    sed -n 's/^[[:space:]]*State:[[:space:]]*//p' | head -1)
            if [[ $state != ARCHIVED ]]; then
                echo "跳过（状态已变为 ${state:-未知}）：$f" >&2
                continue
            fi
            : >"$f" || { echo "截断失败：$f" >&2; exit 1; }
            killed=$((killed + 1))
        done
        echo "已截断 $killed 个已归档文件。"
        journalctl --disk-usage
        ;;
esac
