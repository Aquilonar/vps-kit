#!/usr/bin/env bash
# 离线验收：SSH 端口迁移（hard/port.sh）。
# 只在私有临时目录内使用固定夹具（假根目录 + 私有 mock 命令）：
# 不调用宿主 sshd/ss/systemctl/journalctl，不写宿主 /etc，不启动真实监听。
# 需要非特权用户（例如 uid 65534）在完整 checkout 中运行：bash tests/port.sh
set -uo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." || exit 1
repo=$PWD
source "$repo/tests/_drop.sh"
# root 时降权重跑并自证（EUID 与 UID 双检）；缺 setpriv 退出 2，
# --as-65534 只是“已降权”标记，不能拿来跳过降权。
ensure_dropped "$repo/tests/port.sh" "$@"

# pty 分支的前提是 script(1)。缺失时必须在任何断言之前硬失败：静默 skip 会让
# 套件在没有覆盖伪终端场景的情况下仍然 PASS，与 `缺 setpriv 一律 exit 2` 同口径。
command -v script >/dev/null 2>&1 || {
    echo '缺少 script(1)，无法运行 pty 分支，拒绝静默跳过' >&2
    exit 2
}
t=$(mktemp -d) || exit 1
st=$t/state
r=$t/root
trap 'rm -rf -- "$t"' EXIT
# C/C3：失败记录写文件而不是变量。变量在子 shell 里会静默丢失（把一段断言改成
# `... | while read -r line; do eq ...; done` 就会丢），事后被清零也可能；追加文件两者都不怕。
FAIL_LOG=$t/fails.log
: >"$FAIL_LOG"
pass() { printf 'ok   %s\n' "$1"; }
bad()  { printf 'FAIL %s\n' "$1"; printf '%s\n' "$1" >>"$FAIL_LOG"; }

# 记录器自检：主 shell 与子 shell 里的 bad 都必须落盘，否则“出现 FAIL 文本但总结 PASS”
# 会重新变成可能。探针写入后回滚，不参与最终判定。
recorder_self_test() {
    local before
    before=$(wc -l <"$FAIL_LOG" | tr -d ' ')
    bad '自检:记录器' >/dev/null
    ( bad '自检:子 shell 记录器' >/dev/null )
    [[ $(wc -l <"$FAIL_LOG" | tr -d ' ') == $((before + 2)) ]] || {
        echo '失败记录器自检失败：主 shell 或子 shell 的 bad 未写入记录文件' >&2
        exit 1
    }
    head -n "$before" "$FAIL_LOG" >"$FAIL_LOG.tmp" && mv -- "$FAIL_LOG.tmp" "$FAIL_LOG"
}
recorder_self_test
eq()   { if [[ $2 == "$3" ]]; then pass "$1"; else bad "$1（得到：$2 期望：$3）"; fi; }
has()  { if grep -qF -- "$2" "$3"; then pass "$1"; else bad "$1（缺少：$2）"; fi; }
absent() { if [[ ! -e $2 && ! -L $2 ]]; then pass "$1"; else bad "$1（仍存在：$2）"; fi; }

mkdir -p "$t/bin" "$t/real"
: >"$t/real/sshd"
: >"$t/real/not-sshd"

# ---------- 固定夹具：只回放 argv/属性，不做任何真实系统操作 ----------
cat >"$t/bin/findmnt" <<'MOCK'
#!/bin/bash
set -u
printf '%s\n' "${FSTYPE_MOCK:-tmpfs}"
MOCK

cat >"$t/bin/systemctl" <<'MOCK'
#!/bin/bash
set -u
printf 'systemctl %s\n' "$*" >>"$STATE/calls"
unit=${!#}
case $1 in
show)
    if [[ $unit == ssh.socket ]]; then
        printf 'LoadState=loaded\nActiveState=%s\nUnitFileState=%s\n' \
            "${SOCKET_ACTIVE:-inactive}" "${SOCKET_ENABLED:-disabled}"
        exit 0
    fi
    [[ $unit == ssh.service ]] || { echo "unknown unit: $unit" >&2; exit 1; }
    printf 'Id=ssh.service\nLoadState=loaded\nActiveState=active\nSubState=running\nMainPID=%s\nFragmentPath=%s\nDropInPaths=%s\n' \
        "$(cat "$STATE/main_pid")" "${FRAGMENT:-/lib/systemd/system/ssh.service}" "${DROPINS:-}"
    ;;
reload)
    printf 'reload\n' >>"$STATE/reloads"
    if [[ ${RELOAD_FAIL:-0} == 1 && ! -f $STATE/reload_failed ]]; then
        : >"$STATE/reload_failed"
        exit 1
    fi
    [[ ${MAIN_PID_SWITCH:-0} == 1 ]] && printf '5151\n' >"$STATE/main_pid"
    if [[ -f $TARGET ]]; then
        printf '%s\n' "$(cat "$STATE/target_port")" >"$STATE/effective_port"
        if [[ ${KEEP_OLD_STATE:-0} == 1 ]]; then
            cat "$STATE/main_port" >>"$STATE/effective_port"
        fi
    else
        cp "$STATE/main_port" "$STATE/effective_port"
    fi
    ;;
*) exit 9 ;;
esac
MOCK

cat >"$t/bin/ss" <<'MOCK'
#!/bin/bash
set -u
[[ ${SS_FAIL:-0} == 1 ]] && exit 1
pid=$(cat "$STATE/main_pid")
emit() { printf 'LISTEN 0 128 0.0.0.0:%s 0.0.0.0:* users:(("%s",pid=%s,fd=3))\n' "$1" "$2" "$3"; }
while IFS= read -r p; do
    [[ -n $p ]] || continue
    [[ ${SS_DROP_OLD:-0} == 1 && $p != "$(cat "$STATE/target_port")" ]] && continue
    [[ ${SS_DROP_OLD_AFTER:-0} == 1 && -f $STATE/reload_failed && $p != "$(cat "$STATE/target_port")" ]] && continue
    emit "$p" sshd "$pid"
done <"$STATE/effective_port"
if [[ -f $STATE/trial_pid && -f $STATE/trial_listening ]]; then
    emit "$(cat "$STATE/trial_port")" sshd "$(cat "$STATE/trial_pid")"
fi
[[ ${FOREIGN_TARGET:-0} == 1 ]] && emit "$(cat "$STATE/target_port")" nginx 99999
exit 0
MOCK

cat >"$t/bin/sshd" <<'MOCK'
#!/bin/bash
set -u
printf 'sshd %s\n' "$*" >>"$STATE/sshd_calls"
case $1 in
-t)
    [[ ${SSHD_T_FAIL:-0} == 1 ]] && exit 1
    exit 0 ;;
-T)
    cfg=${3-}
    ports=''
    [[ -f $cfg ]] && ports=$(awk 'tolower($1)=="port"{print $2}' "$cfg")
    [[ ${SSHD_T_EFFECTIVE_FAIL:-0} == 1 ]] && exit 1
    if [[ -n $ports ]]; then
        printf 'port %s\n' $ports
    else
        printf 'port %s\n' $(cat "$STATE/effective_port")
    fi
    printf 'permitrootlogin prohibit-password\npasswordauthentication no\nkbdinteractiveauthentication no\n'
    exit 0 ;;
-D)
    cfg=${3-}
    port=$(awk 'tolower($1)=="port"{p=$2} END{if(p!="")print p}' "$cfg")
    printf '%s\n' "$$" >"$STATE/trial_pid"
    printf '%s\n' "$port" >"$STATE/trial_port"
    [[ ${TRIAL_NO_LISTEN:-0} == 1 ]] || : >"$STATE/trial_listening"
    trap 'rm -f "$STATE/trial_pid" "$STATE/trial_listening"; exit 0' TERM INT
    while :; do sleep 0.05; done ;;
*) exit 9 ;;
esac
MOCK

cat >"$t/bin/journalctl" <<'MOCK'
#!/bin/bash
set -u
mode=${JOURNAL_MODE:-accept}
[[ $mode == missing ]] && exit 0
trial=$(cat "$STATE/trial_pid")
boot=$(cat "$BOOT_ID_FILE")
ip=$(cat "$STATE/journal_ip")
cport=$(cat "$STATE/journal_cport")
pid=$(cat "$STATE/journal_pid")
exe=$REAL_SSHD
uid=0
comm=sshd
case $mode in
wrong-port) cport=$((cport + 1)) ;;
wrong-boot) boot=00000000-0000-0000-0000-000000000000 ;;
wrong-exe) exe=$STATE/not-sshd ;;
wrong-uid) uid=1000 ;;
wrong-comm) comm=nginx ;;
esac
printf '{"_UID":"%s","_COMM":"%s","_TRANSPORT":"syslog","SYSLOG_IDENTIFIER":"sshd","_PPID":"%s","_BOOT_ID":"%s","_EXE":"%s","_PID":"%s","__REALTIME_TIMESTAMP":"%s","MESSAGE":"Accepted publickey for tester from %s port %s ssh2: ED25519 SHA256:fixture"}\n' \
    "$uid" "$comm" "$trial" "$boot" "$exe" "$pid" "$(( $(date +%s) * 1000000 ))" "$ip" "$cport"
MOCK
chmod +x "$t/bin/"*

# ---------- 私有假根与夹具状态 ----------
setup() {
    rm -rf -- "$r" "$st"
    mkdir -p "$r/etc/ssh/sshd_config.d" "$r/run" "$r/proc/sys/kernel/random" \
             "$r/proc/4242" "$r/proc/4343" "$r/proc/5151" "$st"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nUsePAM yes\nPasswordAuthentication no\n' \
        >"$r/etc/ssh/sshd_config"
    printf '0f0e0d0c-1111-2222-3333-444455556666\n' >"$r/proc/sys/kernel/random/boot_id"
    ln -s "$t/real/sshd" "$r/proc/4242/exe"
    ln -s "$t/real/sshd" "$r/proc/4343/exe"
    ln -s "$t/real/sshd" "$r/proc/5151/exe"
    printf '4242\n' >"$st/main_pid"
    printf '22\n' >"$st/main_port"
    printf '22\n' >"$st/effective_port"
    printf '2222\n' >"$st/target_port"
    printf '4343\n' >"$st/journal_pid"
    printf '198.51.100.9\n' >"$st/journal_ip"
    printf '40444\n' >"$st/journal_cport"
    target=$r/etc/ssh/sshd_config.d/00-vpskit-port.conf
}
cleanup_trial() {
    [[ -f $st/trial_pid ]] || return 0
    local p
    p=$(cat "$st/trial_pid")
    if [[ -r /proc/$p/cmdline ]] && tr '\0' ' ' <"/proc/$p/cmdline" | grep -q "$t/bin/sshd"; then
        kill -TERM "$p" 2>/dev/null || true
    fi
    rm -f "$st/trial_pid" "$st/trial_listening"
}
run() { # run <输入文件>：在私有假根上直接调用真实事务函数
    local input=$1
    ( export PATH="$t/bin:/usr/bin:/bin" STATE="$st" TARGET="$target" REAL_SSHD="$t/real/sshd" \
             BOOT_ID_FILE="$r/proc/sys/kernel/random/boot_id" KEEP_OLD_STATE="${KEEP_OLD_STATE:-0}"
      source "$repo/hard/port.sh"
      apply_transaction "$r" "${NEW_PORT:-2222}" "${KEEP_OLD_FLAG:-false}"
    ) <"$input"
}
reject_case() { # reject_case <标签> <原因关键字> <输入文件> [期望码] [是否检查无持久文件]
    local label=$1 needle=$2 input=$3 want=${4:-2} check_target=${5:-1} rc=0
    run "$input" >"$t/out" 2>"$t/err" || rc=$?
    eq "$label：拒绝码" "$rc" "$want"
    has "$label：原因" "$needle" "$t/err"
    if (( check_target )); then absent "$label：未写持久配置" "$target"; fi
    cleanup_trial
}

printf '== 1. 默认 dry-run 与参数/控制台门槛 ==\n'
mkdir -p "$t/noexec"
for c in sshd ss systemctl journalctl findmnt; do
    printf '#!/bin/bash\ntouch "$CALLED"\nexit 9\n' >"$t/noexec/$c"
    chmod +x "$t/noexec/$c"
done
called=$t/called
run_cli() { env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT PATH="$t/noexec:/usr/bin:/bin" CALLED="$called" bash hard/port.sh "$@"; }
rc=0; run_cli >"$t/out" 2>"$t/err" || rc=$?
eq '默认预演退出 0' "$rc" 0
has '默认预演打印 dry-run' 'dry-run' "$t/out"
absent '默认预演不调用系统命令' "$called"
rc=0; run_cli --dry-run --port 2222 >"$t/out" 2>&1 || rc=$?
eq '显式预演退出 0' "$rc" 0
has '预演回显候选端口' '候选端口：2222' "$t/out"
for p in 0 70000 abc 0222 -1 ''; do
    rc=0; run_cli --dry-run --port "$p" >"$t/out" 2>"$t/err" || rc=$?
    eq "拒绝非法端口 [$p]" "$rc" 2
done
rc=0; run_cli --port >"$t/out" 2>"$t/err" || rc=$?
eq '缺少端口值时拒绝' "$rc" 2
rc=0; run_cli --bogus >"$t/out" 2>"$t/err" || rc=$?
eq '未知参数拒绝' "$rc" 2
rc=0; run_cli --help >"$t/out" 2>&1 || rc=$?
eq '--help 退出 0' "$rc" 0
# The public --apply spelling never reaches the transaction, with or without a tty.
rc=0; run_cli --apply --port 2222 </dev/null >"$t/out" 2>"$t/err" || rc=$?
eq '直接 --apply 一律拒绝' "$rc" 2
has '拒绝时指向实验入口' '--experimental-apply' "$t/err"
absent '直接 --apply 拒绝前无任何系统调用' "$called"
# script(1) 已由文件头的守卫保证存在，这里无条件执行，不再有静默 skip 分支。
rc=0
env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT PATH="$t/noexec:/usr/bin:/bin" CALLED="$called" \
    script -qec 'bash hard/port.sh --apply --port 2222' /dev/null >"$t/out" 2>&1 || rc=$?
eq '本地伪终端下仍拒绝 --apply' "$rc" 2
has '伪终端拒绝同样指向实验入口' '--experimental-apply' "$t/out"
absent '伪终端拒绝前无任何系统调用' "$called"
rc=0; run_cli --experimental-apply --port 2222 </dev/null >"$t/out" 2>"$t/err" || rc=$?
eq '实验入口无终端拒绝' "$rc" 3
absent '实验入口无终端时无任何系统调用' "$called"
rc=0; env -u SSH_CLIENT PATH="$t/noexec:/usr/bin:/bin" CALLED="$called" \
     SSH_CONNECTION='203.0.113.7 40444 198.51.100.9 22' SSH_TTY=/dev/pts/3 \
     bash hard/port.sh --experimental-apply --port 2222 </dev/null >"$t/out" 2>"$t/err" || rc=$?
eq 'SSH 会话中拒绝迁移' "$rc" 2
has 'SSH 会话拒绝说明' '拒绝在 SSH 会话中迁移 SSH 端口' "$t/err"
rc=0
env -u SSH_CONNECTION -u SSH_TTY -u SSH_CLIENT PATH="$t/noexec:/usr/bin:/bin" CALLED="$called" \
    script -qec 'bash hard/port.sh --experimental-apply --port 2222' /dev/null >"$t/out" 2>&1 || rc=$?
eq 'pts 伪终端被拒绝' "$rc" 2
has 'pts 拒绝说明' '不是本地控制台' "$t/out"
absent '门槛路径均未调用系统命令' "$called"

# ---------- 源码级零调用断言：PATH 哨兵看不见绝对路径调用 ----------
# 允许清单只有 shebang 的 /usr/bin/env，以及本模块确实需要的 /usr/bin/python3；
# 除这些以外，/bin、/sbin、/usr/bin、/usr/sbin、/usr/local/bin 下的可执行字面量必须为零。
absolutes() { grep -oE '/(usr/)?(local/)?(s)?bin/[A-Za-z0-9._+-]+' "$1" | sort -u; }
extra_absolutes() {   # $1=文件；其余参数=允许清单
    local file=$1; shift
    local allowed
    allowed=$(printf '%s\n' "$@")
    absolutes "$file" | grep -vxF "$allowed" || true
}
if out=$(extra_absolutes hard/port.sh /usr/bin/env /usr/bin/python3); [[ -z $out ]]; then
    pass '源码无允许清单外的绝对可执行字面量'
else
    bad "源码出现绝对路径字面量：$(printf '%s ' $out)"
fi
# 非空转证明：在函数体内注入一条绝对路径调用后，同一断言必须失败。
mut=$t/mutated-port.sh
{ cat hard/port.sh; printf '_injected_absolute() { : /usr/bin/touch %s/injected; }\n' "$t"; } >"$mut"
if [[ -z $(extra_absolutes "$mut" /usr/bin/env /usr/bin/python3) ]]; then
    bad '注入 /usr/bin/touch 后断言仍通过（断言可能是空转）'
else
    pass '注入 /usr/bin/touch 后断言失败（非空转）'
fi
rm -f "$mut"

printf '== 2. 不安全配置/服务拓扑一律阻断 ==\n'
setup
printf 'MIGRATE 22 2222\n198.51.100.9 40444 203.0.113.7 2222\n' >"$t/in"

place() { printf '%s\n' "$2" >"$1"; }
setup
place "$r/etc/ssh/sshd_config" 'Include /etc/ssh/sshd_config.d/*.conf
Port 22'
reject_case '主配置含 Port' '含显式 Port 指令' "$t/in"
setup
place "$r/etc/ssh/sshd_config" 'UsePAM yes'
reject_case '主配置缺标准 Include' '必须恰有一条标准 Include' "$t/in"
setup
place "$r/etc/ssh/sshd_config" 'Include /etc/ssh/extra/*.conf
Include /etc/ssh/sshd_config.d/*.conf'
reject_case '主配置含非标准 Include' '含非标准 Include' "$t/in"
setup
place "$r/etc/ssh/sshd_config.d/30-site.conf" 'Match User ops'
reject_case 'drop-in 含 Match' '含 Match 指令' "$t/in"
setup
place "$r/etc/ssh/sshd_config.d/30-site.conf" 'ListenAddress 0.0.0.0'
reject_case 'drop-in 含 ListenAddress' '含 ListenAddress 指令' "$t/in"
setup
printf 'Port 2222\n' >"$target"
reject_case '已存在受管文件' '已有受管端口文件' "$t/in" 2 0
eq '已存在受管文件：内容保持原样' "$(cat "$target")" 'Port 2222'
setup
SOCKET_ACTIVE=active reject_case 'socket 已激活' 'socket 激活' "$t/in"
setup
SOCKET_ENABLED=enabled reject_case 'ssh.socket 已启用' 'socket 激活' "$t/in"
setup
FRAGMENT=/etc/systemd/system/ssh.service reject_case '非标准服务定义' '非标准 ssh.service 定义' "$t/in"
setup
DROPINS=/etc/systemd/system/ssh.service.d/override.conf reject_case '服务 drop-in' '存在服务 drop-in' "$t/in"
setup
rm -f "$r/proc/4242/exe"; ln -s "$t/real/not-sshd" "$r/proc/4242/exe"
reject_case '主进程不是 sshd' '主进程不是 sshd' "$t/in"
setup
NEW_PORT=22 reject_case '新端口等于旧端口' '新端口与当前端口相同' "$t/in"
setup
FOREIGN_TARGET=1 reject_case '新端口已被占用' '已有监听' "$t/in"
setup
SS_DROP_OLD=1 reject_case '旧端口监听归属不符' '监听不属于已核验的 sshd 主进程' "$t/in"
setup
SS_FAIL=1 reject_case '无法读取监听' '无法读取活动监听' "$t/in"
setup
FSTYPE_MOCK=ext4 reject_case '/run 非 tmpfs' '不是 tmpfs' "$t/in"
setup
TRIAL_NO_LISTEN=1 reject_case '候选中未监听新端口' '未能在新端口 2222 监听' "$t/in"

printf '== 3. 授权与连接输入 ==\n'
setup
printf 'MIGRATE 2222\n' >"$t/in-auth"
reject_case '授权口令不匹配' '授权口令不匹配' "$t/in-auth" 3
setup
: >"$t/in-eof"
reject_case '授权输入 EOF' '已取消（EOF）' "$t/in-eof" 3
absent '授权失败未发起重载' "$st/reloads"

for line in '198.51.100.9 40444 203.0.113.7 22' '198.51.100.9 40444 203.0.113.7' \
            '198.51.100.9 40444 203.0.113.7 2222 extra' 'not-an-ip 40444 203.0.113.7 2222' \
            '198.51.100.9 0 203.0.113.7 2222' '198.51.100.9 abc 203.0.113.7 2222'; do
    setup
    printf 'MIGRATE 22 2222\n%s\n' "$line" >"$t/in-bad"
    reject_case "拒绝连接输入 [$line]" '连接输入无效或服务器端口不匹配' "$t/in-bad"
done

printf '== 4. 第二连接证据不足不落持久变更 ==\n'
for mode in missing wrong-port wrong-boot wrong-uid wrong-comm wrong-exe; do
    setup
    JOURNAL_MODE="$mode" reject_case "证据不足 [$mode]" '未核验到候选监听进程的本次新连接 journal 证据' "$t/in"
    absent "证据不足 [$mode]：试验监听已停止" "$st/trial_listening"
    absent "证据不足 [$mode]：未发起重载" "$st/reloads"
    eq "证据不足 [$mode]：有效配置仍为旧端口" "$(cat "$st/effective_port")" 22
done

printf '== 5. 成功提交与保留旧端口 ==\n'
setup
rc=0; run "$t/in" >"$t/out" 2>"$t/err" || rc=$?
eq '正常迁移退出 0' "$rc" 0
eq '持久配置只含新端口' "$(cat "$target" 2>/dev/null)" 'Port 2222'
eq '只发起一次重载' "$(cat "$st/reloads" 2>/dev/null | wc -l | tr -d ' ')" 1
eq '读回唯一新端口' "$(cat "$st/effective_port")" 2222
absent '试验监听已回收' "$st/trial_listening"
eq '临时目录已清理' "$(find "$r/run" -maxdepth 1 -name 'vpskit-port.*' -print -quit)" ''
has '输出完成提示' '完成：SSH 已迁移到端口 2222' "$t/out"
has '提示保留救援控制台并再次验证' '请保留独立救援控制台并再次验证新连接' "$t/out"
PATH="$t/bin:/usr/bin:/bin" STATE="$st" ss -H -ltnp >"$t/ssout"
has '会话层复核新端口监听' ':2222' "$t/ssout"

setup
rc=0; KEEP_OLD_FLAG=true KEEP_OLD_STATE=1 run "$t/in" >"$t/out" 2>"$t/err" || rc=$?
eq '保留旧端口退出 0' "$rc" 0
eq '保留旧端口的持久内容' "$(cat "$target" 2>/dev/null)" "$(printf 'Port 2222\nPort 22')"
eq '保留旧端口的读回端口' "$(cat "$st/effective_port" | tr '\n' ' ')" '2222 22 '

printf '== 6. 失败恢复与身份核验 ==\n'
setup
RELOAD_FAIL=1 reject_case '重载失败触发回滚' '回滚：ssh.service 重载失败' "$t/in"
has '回滚已核验旧监听' '已回滚到原配置；旧端口 22 监听已核验' "$t/err"
eq '回滚后读回旧端口' "$(cat "$st/effective_port")" 22
eq '回滚包含两次重载' "$(cat "$st/reloads" | wc -l | tr -d ' ')" 2

setup
MAIN_PID_SWITCH=1 reject_case '重载后主进程变化' '重载后 sshd 主进程变化（4242 -> 5151）' "$t/in" 1

setup
RELOAD_FAIL=1 SS_DROP_OLD_AFTER=1 reject_case '回滚无法核验' '回滚未确认：旧端口 22 未恢复到原 sshd 监听' "$t/in" 1

printf '\n'
# 判定只看记录文件；“输出里出现 FAIL 文本”本身不作为通过/失败依据。
n=$(wc -l <"$FAIL_LOG" | tr -d ' ')
if (( n )); then
    echo "port migration offline tests: FAIL（$n 条失败）"
    exit 1
fi
echo 'port migration offline tests: PASS'
