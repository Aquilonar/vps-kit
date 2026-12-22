#!/usr/bin/env bash
set -euo pipefail

fail() { printf '错误: %s\n' "$*" >&2; return 1; }

# Only the fixture harness calls these functions with a nonempty root.
generator_available() {
    local root=$1 dir name path
    for name in zram-generator systemd-zram-generator; do
        for dir in run/systemd etc/systemd usr/local/lib/systemd usr/lib/systemd lib/systemd; do
            path="$root/$dir/system-generators/$name"
            [[ -e "$path" || -L "$path" ]] || continue
            [[ -f "$path" && -x "$path" ]] && return 0
            break
        done
    done
    return 1
}

check_container() {
    local root=$1 virt rc
    [[ ! -e "$root/.dockerenv" && ! -e "$root/run/.containerenv" ]] || { fail "拒绝容器环境"; return 1; }
    command -v systemd-detect-virt >/dev/null || { fail "无法判断容器环境"; return 1; }
    rc=0
    virt=$(systemd-detect-virt --container) || rc=$?
    if (( rc == 0 )); then
        fail "拒绝容器环境: $virt"; return 1
    fi
    (( rc == 1 )) && [[ $virt == none ]] || { fail "无法判断容器环境"; return 1; }
}

# 预演用的只读前提检查：把真实执行会拒绝的理由当场打印出来。
# 与 hard/ufw.sh --dry-run 的既有约定一致：预演仍返回 0，但结论必须显式。
dry_check() {
    local root='' mode=$1 mib=$2 blocked=0 avail path state unit
    # 预演必须是纯文件读取：不调 systemd-detect-virt / systemctl / df 等外部命令，
    # 这样“预演不改系统、也不依赖外部程序”这条契约仍然成立。
    # systemctl 才能确认的项（已有单元、setup 服务状态）留到真实执行时判定。
    if [[ -e /.dockerenv || -e /run/.containerenv ]]; then
        printf '  阻断：容器环境（检测到容器标记）\n'; blocked=1
    fi
    case $mode in
        zram)
            [[ -d /run/systemd/system ]] || { printf '  阻断：需要运行中的 systemd\n'; blocked=1; }
            local gen=0
            for path in /usr/lib/systemd/system-generators/zram-generator \
                        /usr/local/lib/systemd/system-generators/zram-generator \
                        /lib/systemd/system-generators/zram-generator; do
                [[ -x $path ]] && { gen=1; break; }
            done
            (( gen )) || { printf '  阻断：未找到 zram-generator（发行版包 systemd-zram-generator）\n'; blocked=1; }
            for path in /etc/systemd/zram-generator.conf /run/systemd/zram-generator.conf \
                        /usr/local/lib/systemd/zram-generator.conf /usr/lib/systemd/zram-generator.conf \
                        /lib/systemd/zram-generator.conf /sys/block/zram0 /dev/zram0 \
                        /usr/local/sbin/zram-swap-start.sh /usr/local/sbin/zram-swap-stop.sh; do
                [[ ! -e $path && ! -L $path ]] || { printf '  阻断：已有配置或设备 %s\n' "$path"; blocked=1; }
            done
            if [[ -r /proc/swaps ]] && awk '$1 ~ /^\/dev\/zram[0-9]+$/ {found=1} END{exit found}' /proc/swaps; then
                printf '  阻断：已有 ZRAM swap\n'; blocked=1
            fi
            ;;
        swapfile)
            [[ -f /etc/fstab ]] || { printf '  阻断：/etc/fstab 不可读\n'; blocked=1; }
            if [[ -e /swapfile || -L /swapfile ]]; then
                printf '  阻断：已存在 /swapfile\n'; blocked=1
            fi
            if [[ -f /etc/fstab ]] && awk '$1 == "/swapfile" {found=1} END{exit found}' /etc/fstab; then
                printf '  阻断：/etc/fstab 已有 /swapfile 配置\n'; blocked=1
            fi
            if [[ -r /proc/swaps ]] && awk '$1 == "/swapfile" {found=1} END{exit found}' /proc/swaps; then
                printf '  阻断：已有活动 /swapfile\n'; blocked=1
            fi
            ;;
    esac
    if (( blocked )); then
        printf '  预演结论：存在阻断项，真实执行会在这些检查处中止。\n'
    else
        printf '  预演结论：文件层面的检查未发现阻断项。\n'
    fi
    return 0
}

check_host() {
    local root=$1 path state unit
    check_container "$root" || return 1
    [[ -d "$root/run/systemd/system" ]] || { fail "需要运行中的 systemd"; return 1; }
    generator_available "$root" || {
        fail "未找到可执行的 zram-generator。请通过发行版手动安装 systemd-zram-generator 或 zram-generator，再重试。"; return 1
    }
    for path in "$root"/{etc,run,usr/local/lib,usr/lib,lib}/systemd/zram-generator.conf{,.d/*.conf} \
                "$root"/sys/block/zram0 "$root"/dev/zram0 "$root"/usr/local/sbin/zram-swap-{start,stop}.sh; do
        [[ ! -e "$path" && ! -L "$path" ]] || { fail "已有配置或设备: $path"; return 1; }
    done
    awk '$1 ~ /^\/dev\/zram[0-9]+$/ {found=1} END{exit found}' "$root/proc/swaps" || {
        fail "已有 ZRAM swap 或无法读取 swap 列表"; return 1
    }
    state=$(systemctl show -p ActiveState --value systemd-zram-setup@zram0.service) || [[ $? == 4 ]] || { fail "无法检查 setup 服务"; return 1; }
    [[ "$state" == inactive ]] || { fail "已有 setup 服务: $state"; return 1; }
    for unit in zram-swap.service zramswap.service dev-zram0.swap; do
        state=$(systemctl show -p LoadState --value "$unit") || [[ $? == 4 ]] || { fail "无法检查 $unit"; return 1; }
        [[ "$state" == not-found ]] || { fail "已有单元: $unit ($state)"; return 1; }
    done
}

swap_state() {
    awk -v p="$2" 'NR==1 {valid=($1=="Filename" && $5=="Priority")}
        NR>1 && $1==p {active=1}
        END {if(!valid) exit 2; print active ? "active" : "inactive"}' "$1/proc/swaps"
}

apply_zram() (
    set -e
    local root=$1 mib=$2 conf tmp attempted=false
    conf="$root/etc/systemd/zram-generator.conf"
    check_host "$root" || return 1
    tmp=$(mktemp "${conf}.XXXXXX") || return 1
    cleanup() {
        local rc=$?
        trap '' INT TERM
        trap - EXIT
        if [[ "$tmp" -ef "$conf" && $rc != 0 ]]; then
            if [[ "$attempted" == true ]]; then
                local stopped=true setup path
                systemctl stop dev-zram0.swap || stopped=false
                if [[ $(swap_state "$root" /dev/zram0) == inactive ]]; then
                    systemctl stop systemd-zram-setup@zram0.service || stopped=false
                else
                    stopped=false
                fi
                setup=$(systemctl show -p ActiveState --value systemd-zram-setup@zram0.service) || stopped=false
                for path in "$root/sys/block/zram0" "$root/dev/zram0"; do
                    [[ -x ${path%/*} && ! -e $path && ! -L $path ]] || stopped=false
                done
                if [[ $stopped != true || $setup != inactive || $(swap_state "$root" /dev/zram0) != inactive ]]; then
                    echo '保留 ZRAM 配置：请人工核对 /proc/swaps、systemctl status dev-zram0.swap systemd-zram-setup@zram0.service 和 /sys/block/zram0、/dev/zram0；恢复原状态后再清理配置。' >&2
                    rm -f -- "$tmp"
                    exit "$rc"
                fi
            fi
            rm -- "$conf"
            systemctl daemon-reload || echo '回滚后 daemon-reload 失败' >&2
        fi
        rm -f -- "$tmp"
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    printf '[zram0]\nzram-size = %s\nswap-priority = 100\n' "$mib" > "$tmp" || return 1
    ln -T -- "$tmp" "$conf" || return 1
    systemctl daemon-reload || return 1
    attempted=true
    systemctl start dev-zram0.swap || return 1
    [[ $(<"$root/sys/block/zram0/disksize") == "$((mib * 1048576))" ]] || { fail "ZRAM 大小不符"; return 1; }
    awk '$1 == "/dev/zram0" && $5 == 100 && $3 > 0 {active=1} END {exit !active}' "$root/proc/swaps" || { fail "/dev/zram0 未成为活动 swap"; return 1; }
    echo "已启用 /dev/zram0 ($mib MiB)"
)

# A separate opt-in operation. Never replace or resize an existing swapfile.
add_swapfile() (
    set -e
    local root=$1 mib=$2 path="$1/swapfile" fstab="$1/etc/fstab" tmp stage available signature stage_id
    check_container "$root" || return 1
    [[ -f "$fstab" && ! -L "$fstab" && ! -e "$path" && ! -L "$path" ]] || { fail "已有 swapfile 或 fstab 不可安全修改"; return 1; }
    awk '$1 == "/swapfile" {found=1} END{exit found}' "$fstab" || { fail "已有 /swapfile 配置"; return 1; }
    awk '$1 == "/swapfile" {found=1} END{exit found}' "$root/proc/swaps" || { fail "已有活动 /swapfile"; return 1; }
    available=$(df -Pm -- "${root:-/}" | awk 'NR==2{print $4}') || return 1
    [[ $available =~ ^[0-9]+$ && $mib =~ ^[1-9][0-9]{0,8}$ ]] && ((available >= mib + 256)) || { fail "空间不足（保留 256 MiB）"; return 1; }
    signature=$(stat -c '%d:%i:%s:%y:%z' "$fstab") || return 1
    tmp=$(mktemp "$root/.vpskit-swap.XXXXXXXX") || return 1
    stage=$(mktemp "${fstab}.XXXXXX") || { rm -f -- "$tmp"; return 1; }
    stage_id=$(stat -c %d:%i "$stage") || { rm -f -- "$tmp" "$stage"; return 1; }
    rollback_file() {
        local rc=$?
        trap '' INT TERM
        trap - EXIT
        if (( rc != 0 )) && [[ "$path" -ef "$tmp" && $(stat -c %d:%i "$fstab") != "$stage_id" ]]; then
            if [[ $(swap_state "$root" "$path") == active ]]; then
                swapoff "$path" || echo "swapoff 失败：$path" >&2
            fi
            if [[ $(swap_state "$root" "$path") == inactive ]]; then
                rm -- "$path"
            else
                echo "仍活动或不可读：保留 $path。请检查 /proc/swaps，确认已停用后再删除。" >&2
            fi
        fi
        rm -f -- "$tmp" "$stage"
        exit "$rc"
    }
    trap rollback_file EXIT
    cp --preserve=all -- "$fstab" "$stage" || return 1
    printf '\n/swapfile none swap sw,pri=10 0 0\n' >> "$stage" || return 1
    trap 'exit 130' INT
    trap 'exit 143' TERM
    dd if=/dev/zero of="$tmp" bs=1M count="$mib" status=none || return 1
    mkswap "$tmp" || return 1
    ln -T -- "$tmp" "$path" || return 1
    swapon -p 10 "$path" || return 1
    awk -v p="$path" '$1==p && $5==10 && $3>0 {ok=1} END{exit !ok}' "$root/proc/swaps" || { fail "swapfile 未验证"; return 1; }
    [[ $(stat -c '%d:%i:%s:%y:%z' "$fstab") == "$signature" ]] || { fail "fstab 已变化"; return 1; }
    mv -T -- "$stage" "$fstab" || return 1
    echo "已新增 /swapfile ($mib MiB)"
)

main() {
    local apply=true mib='' disk='' answer
    while (($#)); do
        case $1 in
            --apply) : ;;  # 兼容旧调用
            --dry-run) apply=false ;;
            --swapfile-mib) disk=${2:?缺少 MiB}; shift ;;
            --size-mib) mib=${2:?缺少 MiB}; shift ;;
            -h|--help) echo "用法: bash stor/swap.sh [--dry-run] [--size-mib 正整数 | --swapfile-mib 正整数]（默认执行）"; return ;;
            *) fail "未知参数: $1"; return 1 ;;
        esac
        shift
    done
    if [[ $apply == true && ! -t 0 ]]; then echo "无 TTY，不执行。" >&2; return 3; fi
    if [[ -n "$disk" ]]; then
        [[ -z "$mib" && "$disk" =~ ^[1-9][0-9]*$ ]] || { fail "单独指定正整数 --swapfile-mib"; return 1; }
        if [[ "$apply" == false ]]; then
            echo "dry-run：新增 /swapfile ($disk MiB)，不替换已有 swap"
            dry_check swapfile "$disk"
            return
        fi
        (( EUID == 0 )) || { fail "--apply 需要 root"; return 1; }
        read -r -p "新增 /swapfile ($disk MiB)？[y/N] " answer && [[ ${answer,,} == y ]] || return 0
        add_swapfile "" "$disk"
        return
    fi
    if [[ -z "$mib" ]]; then
        # 默认值：小内存等量，4 GiB 以下 3/4，8 GiB 以下半量，16 GiB 以下 1/4，再大固定 4 GiB。
        mib=$(awk '/^MemTotal:/ {r = int($2 / 1024)
            if (r <= 2048) print r
            else if (r <= 4096) print int(r * .75)
            else if (r <= 8192) print int(r * .5)
            else if (r <= 16384) print int(r * .25)
            else print 4096}' /proc/meminfo)
    fi
    [[ "$mib" =~ ^[1-9][0-9]*$ ]] || { fail "大小必须为正整数 MiB"; return 1; }
    if [[ "$apply" == false ]]; then
        echo "dry-run：计划通过 zram-generator 创建 $mib MiB，启动 dev-zram0.swap 并验证 /proc/swaps。不修改已有 swap。"
        dry_check zram "$mib"
        return
    fi
    (( EUID == 0 )) || { fail "--apply 需要 root"; return 1; }
    read -r -p "创建 $mib MiB ZRAM 并启用 swap？[y/N] " answer && [[ ${answer,,} == y ]] || return 0
    apply_zram "" "$mib"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
