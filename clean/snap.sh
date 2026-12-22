#!/usr/bin/env bash
# Snap 清理：默认 dry-run、fail-closed。
# 仅只读列出清单、逐项确认生成“待执行计划”；绝不执行真实卸载，
# 绝不 purge 或删除 snap 用户数据，绝不修改系统配置。
set -euo pipefail

# Confirmation deadline for --apply. Only the wait length is tunable (never the
# tty requirement or the answer itself); tests shorten it, production stays 120s.
CONFIRM_SECONDS=${SNAP_CONFIRM_SECONDS:-120}
[[ $CONFIRM_SECONDS =~ ^[1-9][0-9]{0,2}$ ]] || CONFIRM_SECONDS=120
(( CONFIRM_SECONDS <= 600 )) || CONFIRM_SECONDS=120

usage() {
    printf '%s\n' '用法: bash clean/snap.sh [--dry-run | --apply | --remove]'
    printf '%s\n' '默认 dry-run：只读列出已安装 snap 及用户数据目录，不做任何修改。'
    printf '%s\n' '--apply：逐项确认生成待卸载计划（仅记录，不执行卸载）。'
    printf '%s\n' '--remove：逐项确认后执行 snap remove（不带 --purge，由 snapd 先做快照）；'
    printf '%s\n' '          需要可交互终端；不删除任何用户数据目录。'
}

die() {
    printf '%s\n' "$*" >&2
    exit 2
}

# 解析并校验 `snap list` 输出（stdin）；输出 TSV：name version rev tracking publisher notes。
# 表头、字段数、名称格式、重复项任一不确定即失败（fail-closed）。
snap_parse_list() {
    awk '
        BEGIN { FS = "[[:space:]]+"; ok = 0 }
        NR == 1 {
            if ($0 !~ /^Name[[:space:]]+Version[[:space:]]+Rev[[:space:]]+Tracking[[:space:]]+Publisher[[:space:]]+Notes[[:space:]]*$/) exit 1
            next
        }
        {
            if (NF < 5 || NF > 6) exit 1
            name = $1
            if (name !~ /^[a-z0-9][a-z0-9-]*$/) exit 1
            if (seen[name]++) exit 1
            if ($2 == "" || $3 !~ /^[0-9]+$/) exit 1
            for (i = 1; i <= NF; i++) if ($i ~ /[^[:print:]]/) exit 1
            notes = (NF == 6 ? $6 : "-")
            printf "%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4, $5, notes
            ok = 1
        }
        END { if (!ok && NR == 0) exit 1 }
    '
}

# 只读报告指定 snap 可能存在的用户/系统数据目录，绝不删除。
snap_data_paths() {
    local root=$1 name=$2 p
    [[ -d $root ]] || return 1
    for p in "$root/var/snap/$name" "$root/root/snap/$name" "$root"/home/*/snap/"$name"; do
        if [[ -e $p || -L $p ]]; then
            printf '%s\n' "$p"
        fi
    done
    return 0
}

# 入口：snap_main <root> [--dry-run | --apply]
# root 仅用于离线测试的私有夹具；真实运行固定为 /。
snap_main() {
    [[ $# -ge 1 ]] || { usage >&2; return 2; }
    local root=$1; shift
    local apply=false remove=false
    while (($#)); do
        case $1 in
            --dry-run) apply=false; remove=false ;;
            --apply) apply=true; remove=false ;;
            --remove) apply=false; remove=true ;;
            -h|--help) usage; return 0 ;;
            *) usage >&2; return 2 ;;
        esac
        shift
    done

    # --apply 的逐项确认必须来自真正的交互终端；拿不到终端就 fail-closed，
    # 绝不从可能被重定向/被清单流占用的 stdin 猜测用户意图。
    if $apply || $remove; then
        if ! (: </dev/tty) 2>/dev/null; then
            die '--apply/--remove 需要可交互终端进行逐项确认（/dev/tty 不可用）；已取消，未做任何修改。'
        fi
        exec 9</dev/tty
    fi

    # 环境识别：必须以可读的 os-release 确认 Debian/Ubuntu 系，否则 fail-closed。
    [[ -d $root && -r $root/etc/os-release ]] || die '无法读取 os-release，环境不可识别，取消。'
    local id like
    id=$(sed -n 's/^ID=//p' "$root/etc/os-release" | head -n 1)
    like=$(sed -n 's/^ID_LIKE=//p' "$root/etc/os-release" | head -n 1)
    id=${id#\"}; id=${id%\"}; like=${like#\"}; like=${like%\"}
    case "$id $like" in
        *debian*|*ubuntu*) ;;
        *) die '无法确认 Debian/Ubuntu 系环境，取消。' ;;
    esac

    if ! command -v snap >/dev/null 2>&1; then
        # 没有 snap 命令：若仍留有 snapd 痕迹，说明状态不确定，fail-closed；
        # 两者都没有才可确认“未安装 snap”，此时没有任何可清理项。
        if command -v snapd >/dev/null 2>&1 || [[ -d $root/var/lib/snapd ]]; then
            die '找到 snapd 残留但缺少 snap 命令，状态不确定，取消。'
        fi
        echo '未检测到 snap/snapd；无 snap 可清理，未做任何修改。'
        return 0
    fi
    local list parsed
    # 只读调用：仅 snap list；失败即不确定。
    if ! list=$(snap list 2>/dev/null); then
        die 'snap list 失败，无法确认已安装 snap，取消。'
    fi
    if ! parsed=$(printf '%s\n' "$list" | snap_parse_list); then
        die 'snap 清单格式无法确认，取消。'
    fi

    echo 'Snap 清单（只读；默认保留所有 snap 及其数据，不执行卸载/purge）：'
    if [[ -z $parsed ]]; then
        echo '未发现已安装的 snap；未做任何修改。'
        $remove && { echo '没有可卸载的 snap。'; return 0; }
        if $apply; then
            echo '未执行任何卸载：--apply 只生成计划。'
            return 2
        fi
        return 0
    fi

    # 先整体读入数组，再在没有任何进程替换/重定向的循环里逐项确认：
    # 保证每一项都被展示，且确认输入只来自终端（fd 9），不与清单流混用。
    local -a rows=()
    mapfile -t rows <<<"$parsed"

    local name version rev tracking publisher notes paths p answer
    local line count=0 planned=0 kept=0 rc_read=0
    local -a selected=()
    for line in "${rows[@]}"; do
        [[ -n $line ]] || continue
        IFS=$'\t' read -r name version rev tracking publisher notes <<<"$line"
        count=$((count + 1))
        printf '[%d] %s  版本=%s  rev=%s  tracking=%s  publisher=%s  备注=%s\n' \
            "$count" "$name" "$version" "$rev" "$tracking" "$publisher" "$notes"
        if ! paths=$(snap_data_paths "$root" "$name"); then
            die "无法确认 $name 的数据目录，取消。"
        fi
        if [[ -n $paths ]]; then
            while IFS= read -r p; do
                printf '    数据（默认保留，不删除）: %s\n' "$p"
            done <<<"$paths"
        else
            printf '    数据: 未发现用户数据目录（仍不删除任何目录）\n'
        fi
        answer=''
        if $remove; then
            printf '    确认卸载 %s？执行 snap remove（不带 --purge），用户数据目录不删除 [y/N] ' "$name" >&2
            rc_read=0
            IFS= read -r -t "$CONFIRM_SECONDS" answer <&9 || rc_read=$?
            answer=${answer%$'\r'}
            if (( rc_read > 128 )); then
                echo "    未在 ${CONFIRM_SECONDS} 秒内收到确认：按取消处理，不做任何修改"
                answer=''
            fi
        elif $apply; then
            printf '    确认将 %s 列入待卸载计划？仅记录不执行，用户数据保留 [y/N] ' "$name" >&2
            rc_read=0
            IFS= read -r -t "$CONFIRM_SECONDS" answer <&9 || rc_read=$?
            answer=${answer%$'\r'}
            if (( rc_read > 128 )); then
                echo "    未在 ${CONFIRM_SECONDS} 秒内收到确认：按取消处理，不做任何修改"
                answer=''
            fi
        fi
        case "${answer,,}" in
            y)
                if $remove; then
                    echo '    决定: 已确认卸载（将执行 snap remove）'
                    selected+=("$name")
                else
                    echo '    决定: 已确认列入待卸载计划（仅记录，未执行；用户数据保留）'
                fi
                planned=$((planned + 1)) ;;
            *)
                echo '    决定: 保留（未确认或拒绝），不做任何修改'
                kept=$((kept + 1)) ;;
        esac
    done

    if $remove; then
        if ((planned == 0)); then
            echo "清单共 $count 项；未确认任何卸载，未做任何修改。"
            return 0
        fi
        echo
        echo "将卸载 $planned 项：${selected[*]}"
        printf '最后确认执行 snap remove？[y/N] '
        rc_read=0
        IFS= read -r -t "$CONFIRM_SECONDS" answer <&9 || rc_read=$?
        answer=${answer%$'\r'}
        if (( rc_read > 128 )) || [[ ${answer,,} != y ]]; then
            echo '已取消；未执行任何卸载。'
            return 3
        fi
        local failed=()
        for name in "${selected[@]}"; do
            echo "  卸载 $name …"
            if ! snap remove "$name"; then
                failed+=("$name")
                continue
            fi
            # 读回确认：必须从清单里消失。
            # 但“清单读不出来”和“已消失”不能混为一谈：snap list 失败时输出为空，
            # 老写法会把卸载失败报成成功。先判定读回本身是否成功。
            if ! listing=$(snap list 2>/dev/null); then
                printf '%s\n' "  无法读回 snap 清单，卸载 $name 未确认" >&2
                failed+=("$name")
                continue
            fi
            if awk 'NR>1{print $1}' <<<"$listing" | grep -Fxq -- "$name"; then
                failed+=("$name")
            else
                echo "  已卸载 $name（用户数据目录未删除）"
            fi
        done
        if ((${#failed[@]})); then
            printf '未核验成功卸载：%s；请手动检查 snap list。\n' "${failed[*]}" >&2
            return 1
        fi
        echo "已卸载 ${#selected[@]} 项；用户数据目录未被本脚本删除。"
        return 0
    fi

    echo "清单共 $count 项；确认列入待卸载计划 $planned 项，保留 $kept 项。"
    if $apply; then
        echo '未执行任何卸载：--apply 只生成计划；实际卸载请用 --remove。'
        return 2
    fi
    echo 'dry-run：未卸载、未 purge、未删除任何数据。'
    return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    # 仅离线测试通过 SNAP_ROOT 指向私有夹具；真实运行固定为 /。
    snap_main "${SNAP_ROOT:-/}" "$@"
fi
