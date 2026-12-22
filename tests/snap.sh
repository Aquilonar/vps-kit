#!/usr/bin/env bash
# Snap 清理离线测试：私有临时目录 + 固定夹具，不触碰宿主，不调用真实系统变更命令。
# 可在普通用户 / UID 65534 下复跑。TTY 夹具用 script(1) 在私有副本内伪造 pty，
# 无 TTY 场景用 setsid 脱离控制终端；都不接触宿主的真实终端。
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/tests/_drop.sh"

# 以 UID 65534 重跑并自证（EUID 与 UID 双检，不看 `id -u`）；--as-65534 只是标记，
# root 不能拿它跳过降权；缺 setpriv 退出 2，不 skip。放在工具检查之前，缺 setpriv 时
# 报出的原因才是真的原因。
ensure_dropped "$root/tests/snap.sh" "$@"

# 夹具必须能失败而不是挂住：缺工具就直接报错，不静默降级。
command -v script  >/dev/null 2>&1 || { echo '缺少 script(1)，无法构造私有 pty 夹具' >&2; exit 2; }
command -v timeout >/dev/null 2>&1 || { echo '缺少 timeout(1)，无法给 pty 夹具设上限' >&2; exit 2; }
cd "$root"
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT

# B3 / B4-2：expect_rc（精确等值）与它的自检都定义在 tests/_drop.sh，四个套件共用一份。
# 这里只声明失败时要打印的日志路径，然后先跑自检：断言一旦退化成“非零即过”，
# 套件在自检处就会失败，而不是放过后面的用例。
EXPECT_RC_DETAIL=$t/out
expect_rc_self_test

# --- 私有夹具 ---
fx=$t/fx
mkdir -p "$fx/etc" "$fx/var/snap/a1" "$fx/var/snap/b2" "$fx/root/snap/c3" "$fx/home/alice/snap/a1"
printf 'ID=debian\nID_LIKE=debian\n' >"$fx/etc/os-release"
mkdir -p "$fx/var/snap/a1/current" "$fx/home/alice/snap/a1/42"
echo keep >"$fx/var/snap/a1/current/user-data"
echo keep >"$fx/home/alice/snap/a1/42/user-data"
mkdir "$t/bin"
cat >"$t/bin/snap" <<'MOCK'
#!/bin/sh
echo "$*" >>"$SNAP_LOG"
case "$1" in
    list) cat "$SNAP_LIST_FILE" ;;
    remove)
        printf '%s\n' "$2" >>"$SNAP_REMOVED"
        # 卸载后从清单里消失（保持表头）
        { head -n 1 "$SNAP_LIST_FILE"; grep -v "^$2  " "$SNAP_LIST_FILE" | tail -n +2; } >"$SNAP_LIST_FILE.new"
        mv "$SNAP_LIST_FILE.new" "$SNAP_LIST_FILE"
        ;;
    *) echo "forbidden snap call: $*" >&2; exit 99 ;;
esac
MOCK
for c in apt-get apt systemctl nft iptables ufw snap-confine; do
    printf '#!/bin/sh\nprintf "%%s\\n" "%s" >>"$FORBIDDEN"\nexit 90\n' "$c" >"$t/bin/$c"
done
chmod +x "$t/bin/"*
export SNAP_LIST_FILE="$t/list" SNAP_REMOVED="$t/removed"
: >"$t/removed"

# 每次运行前的公共准备：清空日志/哨兵并拒绝任何禁止命令被调用。
_before() { : >"$t/snap.log"; rm -f "$t/forbidden" "$t/out"; : >"$t/removed"; }
_after() {
    [[ ! -e $t/forbidden ]] || { echo '触发禁止命令:' >&2; cat "$t/forbidden" >&2; exit 1; }
}

# run <fixture-root> <snap-list-output> [args...]：无 TTY，stdin 为 /dev/null。
run() {
    local r=$1 out=$2; shift 2
    _before
    printf '%s' "$out" >"$t/list"
    local rc=0
    SNAP_ROOT="$r" SNAP_LIST_OUTPUT="$out" SNAP_LOG="$t/snap.log" FORBIDDEN="$t/forbidden" \
        PATH="$t/bin:$PATH" bash "$root/clean/snap.sh" "$@" </dev/null >"$t/out" 2>&1 || rc=$?
    _after
    return $rc
}

# apply_notty <fixture-root> <snap-list-output>：用 setsid 脱离控制终端，模拟“无 TTY”。
apply_notty() {
    local r=$1 out=$2
    _before
    printf '%s' "$out" >"$t/list"
    local rc=0
    SNAP_ROOT="$r" SNAP_LIST_OUTPUT="$out" SNAP_LOG="$t/snap.log" FORBIDDEN="$t/forbidden" \
        PATH="$t/bin:$PATH" setsid -w bash "$root/clean/snap.sh" --apply </dev/null >"$t/out" 2>&1 || rc=$?
    _after
    return $rc
}

# apply_tty <fixture-root> <snap-list-output> <input> [confirm-seconds]
# 私有副本内的 pty，输入按 %b 解释；只缩短确认等待，不绕过 tty 要求。
apply_tty() {
    local r=$1 out=$2 input=$3 wait=${4:-120}
    _before
    printf '%s' "$out" >"$t/list"
    local rc=0
    # `timeout 30` turns a pty that never answers into rc 124 instead of a hang.
    printf '%b' "$input" | SNAP_CONFIRM_SECONDS="$wait" SNAP_ROOT="$r" SNAP_LIST_OUTPUT="$out" \
        SNAP_LIST_FILE="$t/list" SNAP_REMOVED="$t/removed" \
        SNAP_LOG="$t/snap.log" FORBIDDEN="$t/forbidden" \
        PATH="$t/bin:$PATH" timeout 30 script -qec "bash '$root/clean/snap.sh' --apply" /dev/null >"$t/out" 2>&1 || rc=$?
    _after
    return $rc
}

# remove_tty <fixture-root> <snap-list-output> <input> [confirm-seconds]
# 与 apply_tty 相同，只是调用 --remove。
remove_tty() {
    local r=$1 out=$2 input=$3 wait=${4:-120}
    _before
    printf '%s' "$out" >"$t/list"
    local rc=0
    printf '%b' "$input" | SNAP_CONFIRM_SECONDS="$wait" SNAP_ROOT="$r" SNAP_LIST_OUTPUT="$out" \
        SNAP_LIST_FILE="$t/list" SNAP_REMOVED="$t/removed" \
        SNAP_LOG="$t/snap.log" FORBIDDEN="$t/forbidden" \
        PATH="$t/bin:$PATH" timeout 30 script -qec "bash '$root/clean/snap.sh' --remove" /dev/null >"$t/out" 2>&1 || rc=$?
    _after
    return $rc
}

# snap 命令只允许被调用为 `list`。
check_snap_only_list() {
    local line n=0
    while IFS= read -r line; do
        [[ $line == list || $line == remove* ]] || { echo "snap 调用异常: $line" >&2; exit 1; }
        n=$((n + 1))
    done <"$t/snap.log"
    ((n == 1)) || { echo "snap 调用次数异常: $n" >&2; exit 1; }
}

HDR='Name  Version  Rev  Tracking  Publisher  Notes'
LIST="$HDR
a1  1.2.3  1  latest/stable  acme  -
b2  2.0    2  latest/stable  acme  -
c3  3.0    3  latest/stable  acme  base"

# 1) 默认 dry-run：三项全部列出 + 数据路径，退出 0，不改动任何文件。
before=$(find "$fx" -type f | sort)
run "$fx" "$LIST"
grep -q 'a1' "$t/out"
grep -q 'b2' "$t/out"
grep -q 'c3' "$t/out"
grep -q "$fx/var/snap/a1" "$t/out"
grep -q "$fx/home/alice/snap/a1" "$t/out"
grep -q "$fx/root/snap/c3" "$t/out"
grep -q '清单共 3 项' "$t/out"
grep -q 'dry-run' "$t/out"
check_snap_only_list
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 2) 无 TTY 的 --apply 必须 fail-closed：非零退出、无 snap 调用、无修改。
apply_notty "$fx" "$LIST" && { echo '无 TTY 的 --apply 应拒绝'; exit 1; } || rc=$?
expect_rc '2) 无 TTY 的 --apply' "$rc" 2
grep -q '/dev/tty' "$t/out"
[[ ! -s $t/snap.log ]]
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 3) TTY + 全 y：三项全显示、三项进计划、仍阻断真实卸载、数据不变。
apply_tty "$fx" "$LIST" 'y\ny\ny\n' && { echo '应阻断真实卸载'; exit 1; } || rc=$?
expect_rc '3) TTY 全 y' "$rc" 2
grep -q '\[1\] a1' "$t/out"
grep -q '\[2\] b2' "$t/out"
grep -q '\[3\] c3' "$t/out"
grep -q '确认列入待卸载计划 3 项' "$t/out"
grep -q '未执行任何卸载' "$t/out"
grep -q '用户数据保留' "$t/out"
check_snap_only_list
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 4) TTY + y/n/n：只 1 项进计划，其余保留；逐项都打印决定。
apply_tty "$fx" "$LIST" 'y\nn\nn\n' && { echo '应阻断真实卸载'; exit 1; } || rc=$?
expect_rc '4) TTY y/n/n' "$rc" 2
grep -q '确认列入待卸载计划 1 项' "$t/out"
[[ $(grep -c '决定: 保留（未确认或拒绝）' "$t/out") == 2 ]]
[[ $(grep -c '决定: 已确认列入待卸载计划' "$t/out") == 1 ]]
check_snap_only_list
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 5) TTY + 逐项拒绝（每项一个 n）：全部保留，0 项进计划，无修改。
apply_tty "$fx" "$LIST" 'n\nn\nn\n' && { echo '应阻断真实卸载'; exit 1; } || rc=$?
expect_rc '5) TTY 逐项 n' "$rc" 2
grep -q '确认列入待卸载计划 0 项' "$t/out"
grep -q '清单共 3 项' "$t/out"
check_snap_only_list
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 5b) TTY + 立即 EOF（^D 一次）：不应把清单行当答案，也不应吞项。
# ^D 只给一次 EOF；终端上 EOF 不是粘滞的，后续项靠 1 秒确认超时收尾。
apply_tty "$fx" "$LIST" '\004' 1 && { echo '应阻断真实卸载'; exit 1; } || rc=$?
expect_rc '5b) TTY 单次 ^D' "$rc" 2
grep -q '清单共 3 项' "$t/out"
grep -q '\[1\] a1' "$t/out"
grep -q '\[2\] b2' "$t/out"
grep -q '\[3\] c3' "$t/out"
check_snap_only_list

# 5c) TTY 已打开但始终无输入：确认必须超时（按取消），不得永久阻塞。
start=$SECONDS
apply_tty "$fx" "$LIST" '' 1 && { echo '应阻断真实卸载'; exit 1; } || rc=$?
expect_rc '5c) TTY 无输入超时' "$rc" 2
(( SECONDS - start < 30 )) || { echo '确认超时未生效（可能永久阻塞）' >&2; exit 1; }
grep -q '未在 1 秒内收到确认' "$t/out"
grep -q '确认列入待卸载计划 0 项' "$t/out"
check_snap_only_list
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 6) 空清单：dry-run 退出 0；TTY --apply 仍阻断。
run "$fx" "$HDR"
grep -q '未发现已安装的 snap' "$t/out"
check_snap_only_list
apply_tty "$fx" "$HDR" 'y\n' && { echo '空清单 apply 应阻断'; exit 1; } || rc=$?
expect_rc '6) 空清单 apply' "$rc" 2
grep -q '未执行任何卸载' "$t/out"
check_snap_only_list

# 6b) --remove 无 TTY 必须 fail-closed：不调用 remove、不改清单。
settings_before=$(cat "$t/list" 2>/dev/null || true)
_before
rc=0
SNAP_ROOT="$fx" SNAP_LIST_OUTPUT="$LIST" SNAP_LIST_FILE="$t/list" SNAP_REMOVED="$t/removed" \
    SNAP_LOG="$t/snap.log" FORBIDDEN="$t/forbidden" PATH="$t/bin:$PATH" \
    setsid -w bash "$root/clean/snap.sh" --remove </dev/null >"$t/out" 2>&1 || rc=$?
expect_rc '6b) 无 TTY 的 --remove' "$rc" 2
grep -q '/dev/tty' "$t/out"
[[ ! -s $t/snap.log ]]
[[ $(find "$fx" -type f | sort) == "$before" ]]

# 6c) --remove + 只确认第一项 + 最后确认 y：只卸载 a1，其余保留，数据目录不删。
printf '%s' "$LIST" >"$t/list"
rc=0
remove_tty "$fx" "$LIST" 'y\nn\nn\ny\n' || rc=$?
expect_rc '6c) --remove 单项' "$rc" 0
[[ $(cat "$t/removed") == "a1" ]]
grep -q '已卸载 a1' "$t/out"
# 数据目录仍在
[[ -f "$fx/var/snap/a1/current/user-data" ]]
[[ -f "$fx/home/alice/snap/a1/42/user-data" ]]

# 6d) --remove + 逐项确认但最后取消：一个都不卸载。
printf '%s' "$LIST" >"$t/list"
: >"$t/removed"
rc=0
remove_tty "$fx" "$LIST" 'y\nn\nn\nn\n' || rc=$?
expect_rc '6d) 末次确认取消' "$rc" 3
[[ ! -s $t/removed ]]
grep -q '已取消' "$t/out"

# 6e) --remove 指定了不存在的项时仍以 snap list 读回为准（这里只验证不误报成功）。
printf '%s' "$HDR" >"$t/list"
: >"$t/removed"
rc=0
remove_tty "$fx" "$HDR" 'y\n' || rc=$?
expect_rc '6e) 空清单 --remove' "$rc" 0
grep -q '没有可卸载' "$t/out"
[[ ! -s $t/removed ]]

# 7) 环境不可识别 fail-closed。
mkdir -p "$t/other/etc"; printf 'ID=alpine\n' >"$t/other/etc/os-release"
run "$t/other" "$LIST" && { echo '非 Debian/Ubuntu 应拒绝'; exit 1; } || rc=$?
expect_rc '7) 非 Debian/Ubuntu' "$rc" 2
mkdir -p "$t/none/etc"
run "$t/none" "$LIST" && { echo '缺少 os-release 应拒绝'; exit 1; } || rc=$?
expect_rc '7) 缺少 os-release' "$rc" 2

# 8) snap list 失败 / 格式不确定 fail-closed。
run "$fx" 'snap failed' && { echo '错误清单应拒绝'; exit 1; } || rc=$?
expect_rc '8) 错误清单' "$rc" 2
run "$fx" 'BadHeader' && { echo '错误表头应拒绝'; exit 1; } || rc=$?
expect_rc '8) 错误表头' "$rc" 2
run "$fx" "$HDR
Bad_Name  1  2  x  y  -" && { echo '非法名称应拒绝'; exit 1; } || rc=$?
expect_rc '8) 非法名称' "$rc" 2
run "$fx" "$HDR
dup  1  1  x  y  -
dup  2  2  x  y  -" && { echo '重复项应拒绝'; exit 1; } || rc=$?
expect_rc '8) 重复项' "$rc" 2
run "$fx" "$HDR
ok  ver  notrev  x  y  -" && { echo '非法 rev 应拒绝'; exit 1; } || rc=$?
expect_rc '8) 非法 rev' "$rc" 2
run "$fx" "$HDR
ok  1  1  a  b  c  d" && { echo '字段过多应拒绝'; exit 1; } || rc=$?
expect_rc '8) 字段过多' "$rc" 2

# 9) 非法参数拒绝；缺 snap 命令 fail-closed。
run "$fx" "$LIST" --purge && { echo '未知参数应拒绝'; exit 1; } || rc=$?
expect_rc '9) 未知参数' "$rc" 2
# 受控 PATH：只提供脚本自身需要的 sed/head/awk，宿主是否装有 snap 完全不影响结论。
mkdir -p "$t/nosnap" "$t/minbin"
for u in awk sed head bash; do ln -s "$(command -v "$u")" "$t/minbin/$u"; done
# 9b) 确无 snap/snapd：报告“无 snap 可清理”，退出 0，不做任何修改。
mkdir -p "$t/nosnapd/etc"; cp "$fx/etc/os-release" "$t/nosnapd/etc/os-release"
_before
SNAP_ROOT="$t/nosnapd" PATH="$t/nosnap:$t/minbin" FORBIDDEN="$t/forbidden" \
    "$t/minbin/bash" "$root/clean/snap.sh" </dev/null >"$t/out" 2>&1 && rc=0 || rc=$?
expect_rc '9b) 无 snap/snapd' "$rc" 0
grep -q '未检测到 snap/snapd' "$t/out"
[[ ! -e $t/forbidden ]]

# 9c) 有 snapd 痕迹却无 snap 命令：状态不确定，fail-closed。
mkdir -p "$t/halfsnapd/etc" "$t/halfsnapd/var/lib/snapd"
cp "$fx/etc/os-release" "$t/halfsnapd/etc/os-release"
_before
SNAP_ROOT="$t/halfsnapd" PATH="$t/nosnap:$t/minbin" FORBIDDEN="$t/forbidden" \
    "$t/minbin/bash" "$root/clean/snap.sh" </dev/null >"$t/out" 2>&1 && { echo 'snapd 残留应拒绝'; exit 1; } || rc=$?
expect_rc '9c) snapd 残留无 snap' "$rc" 2
grep -q '状态不确定' "$t/out"

# 10) 源脚本静态审计：不得含真实变更命令。
! grep -Eq '(snap[[:space:]]+remove|snap[[:space:]]+purge|apt-get|apt[[:space:]]+purge|systemctl|rm[[:space:]]+-[rf]|nft[[:space:]]|iptables|ufw[[:space:]])' "$root/clean/snap.sh"
# 确认输入只来自终端 fd，循环体内不得从 fd 0 读确认。
! grep -Eq 'read -r [a-z]+ *< *&?0|done *< *<\(printf .*\$parsed' "$root/clean/snap.sh"

require_rc_probe
echo 'snap clean fixture: PASS'
