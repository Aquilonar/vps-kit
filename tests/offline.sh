#!/usr/bin/env bash
# No privileged commands: only shell mocks see the apply transaction.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$repo/tests/_drop.sh"
# Root callers re-run as UID 65534 and must prove it (EUID and UID, not `id -u`);
# without setpriv this exits 2 instead of printing a green skip. A root shell cannot
# pass --as-65534 to opt out: that flag is only a marker for an already-dropped run.
ensure_dropped "$repo/tests/offline.sh" "$@"
cd "$repo"
# A hang in any suite must surface as rc 124, never an unbounded wait.
command -v timeout >/dev/null 2>&1 || { echo '缺少 timeout(1)，套件挂起将无法表现为失败' >&2; exit 2; }
# 断言强度自检 + 结构门禁。门禁用文件系统通配（不是 git ls-files）：新增且未跟踪的
# 套件在 git 口径下是隐形的，等于把探针放空。
expect_rc_self_test
for f in tests/*.sh; do
    [[ $f == tests/_drop.sh ]] && continue
    # 只用行首锢定的“调用形态”，不用裸词：提示文本里出现这些词不应把自己当成调用点。
    grep -qE '^[[:space:]]*expect_rc[[:space:]]' "$f" || continue
    grep -qE '^[[:space:]]*expect_rc_self_test[[:space:]]*$' "$f" \
        || { echo "结构门禁失败：$f 使用 expect_rc 但没有接入自检调用" >&2; exit 1; }
    grep -qE '^[[:space:]]*require_rc_probe[[:space:]]*$' "$f" \
        || { echo "结构门禁失败：$f 使用 expect_rc 但 PASS 前没有双闸门调用" >&2; exit 1; }
    order=$(grep -nE '^[[:space:]]*(expect_rc|expect_rc_self_test)([[:space:]]|$)' "$f" | head -2 | cut -d: -f2 | tr '\n' ' ')
    [[ $order == expect_rc_self_test* ]] \
        || { echo "结构门禁失败：$f 的自检调用不在第一条 expect_rc 之前（顺序：$order）" >&2; exit 1; }
done
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
mkdir "$t/bin"
for c in systemctl systemd-detect-virt modprobe swapon swapoff curl apt apt-get docker clear mkdir touch rm; do
    printf '#!/bin/sh\necho "%s" >> "$FORBIDDEN"\nexit 90\n' "$c" > "$t/bin/$c"
    chmod +x "$t/bin/$c"
done
# 入口默认直接执行；预演必须显式 --dry-run（这是本门禁要固定下来的语义）。
for f in main.sh init.sh install.sh flow/recommended.sh stor/swap.sh; do
    args=(--dry-run)
    [[ $f == stor/* ]] || args+=(--cache-dir "$t/no-cache")
    PATH="$t/bin:$PATH" FORBIDDEN="$t/forbidden" bash "$f" "${args[@]}" >"$t/out" 2>&1
    grep -q 'dry-run' "$t/out"
done
[[ ! -e "$t/forbidden" && ! -e "$t/no-cache" ]]
# The menu and the recommended flow must keep both manual write paths blocked and
# must never pass --apply/--experimental-apply to them.
for rel in hard/port.sh hard/ufw.sh; do
    PATH="$t/bin:$PATH" FORBIDDEN="$t/forbidden" bash main.sh --dry-run > "$t/menu" 2>&1
    grep -q "\[阻塞\] .*$rel" "$t/menu"
    PATH="$t/bin:$PATH" FORBIDDEN="$t/forbidden" bash flow/recommended.sh --dry-run > "$t/rec" 2>&1
    grep -q "跳过（阻塞）.*$rel" "$t/rec"
done
if grep -nE 'hard/(port|ufw)\.sh[^|]*--(experimental-)?apply' main.sh flow/recommended.sh; then
    echo '发现入口直接调度写路径' >&2; exit 1
fi
[[ ! -e "$t/forbidden" ]]
bash install.sh --recommended --dry-run > "$t/out" 2>&1
grep -q '计划: .*stor/swap.sh' "$t/out"
# A missing flow or symlink must never select a remote fallback.
mkdir -p "$t/checkout/flow"
cp main.sh "$t/checkout/"
for i in missing symlink; do
    if [[ $i == symlink ]]; then ln -s "$repo/flow/recommended.sh" "$t/checkout/flow/recommended.sh"; fi
    if PATH="$t/bin:$PATH" FORBIDDEN="$t/forbidden" bash "$t/checkout/main.sh" >"$t/out" 2>&1; then exit 1; fi
done
[[ ! -e "$t/forbidden" ]]
# 默认执行路径在无终端时必须拒绝（返回 3），不能静默地做什么。
for entry in main.sh stor/swap.sh; do
    rc=0; bash "$entry" </dev/null || rc=$?
    expect_rc "$entry 无终端拒绝" "$rc" 3
done
# Every suite runs under a hard wall-clock cap (300s): a hang must surface as rc 124
# instead of an unbounded wait.
# All four module fixtures refuse to assert anything under root; each re-execs itself
# as UID 65534 when called as root, and this script already dropped privileges above.
timeout 300 bash tests/hostname.sh
timeout 300 bash tests/port.sh
timeout 300 bash tests/conn.sh
timeout 300 bash tests/ufw.sh
timeout 300 bash tests/snap.sh
timeout 300 python3 -IB tests/ssh_auth.py
timeout 300 bash tests/modules.sh
timeout 300 bash tests/packages.sh
timeout 300 python3 -IB tests/mirror.py
timeout 300 python3 -IB tests/bbr3.py
timeout 300 python3 -IB tests/conn_repo.py
timeout 300 python3 -IB tests/archive.py

source stor/swap.sh
r="$t/root"
mkdir -p "$r"/{etc/systemd,proc,run/systemd/system,lib/systemd/system-generators}
conf="$r/etc/systemd/zram-generator.conf"
gen="$r/lib/systemd/system-generators/zram-generator"
printf 'Filename Type Size Used Priority\n/swapfile file 1024 0 -2\n' >"$r/proc/swaps"
systemd-detect-virt() { if [[ $mode == container ]]; then echo docker; else echo none; return 1; fi; }
systemctl() {
    echo "$*" >>"$t/calls"
    case "$1" in
        show) if [[ $3 == ActiveState ]]; then if [[ -f $r/setup ]]; then
            [[ $mode != setupunknown ]] || return 1
            echo active
        else echo inactive; fi; elif [[ $mode == legacy && ${!#} == zramswap.service ]]; then echo loaded; else echo not-found; fi ;;
        daemon-reload) : ;;
        stop)
            if [[ $2 == systemd-zram-setup@zram0.service ]]; then
                case $mode in setupfail) return 1;; setupnoop|setupunknown) return 0;; esac
                rm -f "$r/setup"
                [[ $mode == deviceleft ]] || rm -rf "$r/sys/block/zram0"
                return 0
            fi
            case $mode in
                stopfail) return 1 ;;
                stopnoop) : ;;
                *) sed -i '\|^/dev/zram0 |d' "$r/proc/swaps" ;;
            esac ;;
        start)
            [[ "$2" == dev-zram0.swap ]] || return 99
            grep -Fxq 'zram-size = 768' "$conf" || return 98
            case "$mode" in
                startfail) return 1 ;;
                inactive|setupfail|setupnoop|setupunknown|deviceleft)
                    touch "$r/setup"
                    case $mode in deviceleft|inactive) mkdir -p "$r/sys/block/zram0";; esac ;;
                success|wrongprio|wrongsize|stopfail|stopnoop)
                    mkdir -p "$r/sys/block/zram0"
                    echo "$((768*1048576))" >"$r/sys/block/zram0/disksize"
                    prio=100
                    [[ $mode == success ]] || prio=1
                    [[ $mode != wrongsize ]] || echo 1 >"$r/sys/block/zram0/disksize"
                    echo "/dev/zram0 partition 786428 0 $prio" >>"$r/proc/swaps" ;;
                *) return 99 ;;
            esac ;;
        *) return 99 ;;
    esac
}
expect_failure() {
    # Never invoke apply_zram as an if-condition (Bash suppresses errexit).
    set +e
    ( set -e; apply_zram "$r" 768 ) >"$t/out" 2>&1
    local rc=$?
    set -e
    (( rc != 0 ))
}
mode=missing
touch "$gen.conf"; chmod +x "$gen.conf"
expect_failure
grep -q '手动安装' "$t/out"
touch "$gen"; chmod +x "$gen"
for mode in container legacy; do expect_failure; [[ ! -e "$conf" ]]; done
echo original >"$conf"
expect_failure
grep -Fxq original "$conf"
rm "$conf"
for mode in startfail inactive wrongprio wrongsize; do
    mkdir -p "$r/sys/block" "$r/dev"
    : >"$t/calls"
    expect_failure
    [[ ! -e "$conf" && ! -e "$r/setup" && ! -e "$r/sys/block/zram0" ]]
    grep -Fxq 'stop dev-zram0.swap' "$t/calls"
    grep -q '^/swapfile ' "$r/proc/swaps"
    rm -rf -- "$r/sys"
    sed -i '\|^/dev/zram0 |d' "$r/proc/swaps"
done
for mode in setupfail setupnoop setupunknown deviceleft; do
    mkdir -p "$r/sys/block"
    expect_failure
    [[ -e $conf && $(swap_state "$r" /dev/zram0) == inactive ]]
    grep -q '保留 ZRAM 配置' "$t/out"
    rm -rf "$r/sys/block/zram0" "$r/setup" "$conf"
done
for mode in stopfail stopnoop; do
    expect_failure
    grep -q '保留 ZRAM 配置' "$t/out"
    [[ -e $conf ]] && grep -q '^/dev/zram0 ' "$r/proc/swaps" || exit 1
    rm -rf -- "$r/sys"; rm -- "$conf"; sed -i '\|^/dev/zram0 |d' "$r/proc/swaps"
done
mode=success
apply_zram "$r" 768
grep -Fxq 'zram-size = 768' "$conf"
grep -q '^/dev/zram0 ' "$r/proc/swaps"
# Disk branch uses only fake swap commands and one small fixture file.
mkswap() { :; }
swapon() { [[ $1 == -p && $2 == 10 && $3 == "$r/swapfile" ]] && echo "$3 file 1020 0 10" >> "$r/proc/swaps"; }
swapoff() {
    [[ $1 == "$r/swapfile" ]] || return 1
    case $failure in off_fail) return 1 ;; off_noop) : ;; *) sed -i '2,$d' "$r/proc/swaps" ;; esac
}
: >"$r/etc/fstab"
printf 'Filename Type Size Used Priority\n' >"$r/proc/swaps"
# 磁盘余量用固定 stub 回放，不读宿主磁盘：否则 TMPDIR 所在盘 < 257 MiB 时假红，
# 且失败时没有任何输出。df -Pm 的第 4 列就是 add_swapfile 要的可用 MiB。
DF_AVAIL=${DF_AVAIL:-99999}
df() {
    printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n'
    printf '/dev/fake 99999 1 %s 1%% /\n' "$DF_AVAIL"
}
diagnose() {
    echo "swap 夹具断言失败：$*" >&2
    sed 's/^/    /' "$t/out" >&2 2>/dev/null || true
    exit 1
}
for failure in off_fail off_noop before after; do
    mv() {
        if [[ $failure == after ]]; then command mv "$@"; kill -TERM "$BASHPID"; fi
        return 1
    }
    if add_swapfile "$r" 1 >"$t/out" 2>&1; then diagnose "（$failure）add_swapfile 应失败"; fi
    if [[ $failure == off_* ]]; then
        [[ ! -s "$r/etc/fstab" && -e "$r/swapfile" ]] \
            || diagnose "（$failure）不应写 fstab 且应保留 swapfile"
        grep -Fq "保留 $r/swapfile" "$t/out" || diagnose "（$failure）缺少保留 swapfile 的说明"
        grep -Fq "$r/swapfile file" "$r/proc/swaps" || diagnose "（$failure）swapfile 未出现在 swaps"
        rm -- "$r/swapfile"; sed -i '2,$d' "$r/proc/swaps"
    elif [[ $failure == before ]]; then
        [[ ! -s "$r/etc/fstab" && ! -e "$r/swapfile" ]] || diagnose "（before）不应留下 fstab/swapfile"
    else
        [[ -s "$r/etc/fstab" && -e "$r/swapfile" ]] || diagnose "（$failure）应写入 fstab 并保留 swapfile"
    fi
done
unset -f mv
grep -Fxq '/swapfile none swap sw,pri=10 0 0' "$r/etc/fstab"
# 反向用例：可用空间不足时必须失败并说明原因，而不是静默假红。放在最终断言之后，
# 因为它会把夹具状态清空。
: >"$r/etc/fstab"; rm -f -- "$r/swapfile"; sed -i '2,$d' "$r/proc/swaps"
DF_AVAIL=1
if add_swapfile "$r" 1 >"$t/out" 2>&1; then diagnose '（空间不足）不应成功'; fi
grep -Fq '空间不足（保留 256 MiB）' "$t/out" || diagnose '（空间不足）缺少明确报错'
[[ ! -s "$r/etc/fstab" && ! -e "$r/swapfile" ]] || diagnose '（空间不足）不应留下文件'
DF_AVAIL=99999
unset -f df
require_rc_probe
echo 'offline regression: PASS'
