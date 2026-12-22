#!/usr/bin/env bash
# UFW offline fixture tests. Run as an ordinary user (for example UID 65534).
# No real ufw/ss/systemctl state is touched: probe/change are private fixtures.
set -euo pipefail
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$repo/tests/_drop.sh"
# Root callers re-run under UID 65534 and must prove it; --as-65534 is only a marker,
# so a root shell cannot use it to skip the drop. Missing setpriv exits 2.
ensure_dropped "$repo/tests/ufw.sh" "$@"
# 断言强度自检：必须早于本文件第一条 expect_rc 调用；结果由 PASS 前的 require_rc_probe 验收。
expect_rc_self_test
cd "$repo"
t=$(mktemp -d)
# UFW 未启用时没有 Default 行，代码会读 /etc/default/ufw 的持久策略；
# 夹具用独立文件，既不依赖宿主是否装了 ufw，也不改真实配置。
export UFW_DEFAULTS_FILE="$t/ufw.default"
printf 'DEFAULT_INPUT_POLICY="ALLOW"\nDEFAULT_OUTPUT_POLICY="ACCEPT"\n' >"$UFW_DEFAULTS_FILE"
trap 'rm -rf -- "$t"' EXIT

# PATH sentinel: any sshd/ss/systemctl/journalctl/findmnt/ufw invocation is recorded
# and fails, so a refusal that touches an external command cannot pass unnoticed.
mkdir "$t/bin"
for c in ufw ss systemctl journalctl findmnt; do
    printf '#!/bin/sh\nprintf "%%s\\n" "%s $*" >> "%s"\nexit 90\n' "$c" "$t/calls" >"$t/bin/$c"
    chmod +x "$t/bin/$c"
done
: >"$t/calls"

# --- entry-level: the public --apply spelling must refuse before any probe ---
set +e
PATH="$t/bin:$PATH" bash hard/ufw.sh --apply </dev/null >"$t/direct" 2>&1
rc=$?
set -e
expect_rc '1) 直接 --apply 拒绝' "$rc" 2
grep -q -- '--experimental-apply' "$t/direct"
[[ ! -s $t/calls ]]

# The experimental entry still needs a real local console: no tty means rc 3.
set +e
PATH="$t/bin:$PATH" bash hard/ufw.sh --experimental-apply </dev/null >"$t/exp" 2>&1
rc=$?
set -e
expect_rc '2) 实验入口无终端拒绝' "$rc" 3
grep -q '救援控制台' "$t/exp"
[[ ! -s $t/calls ]]

# --- entry-level: usage, unknown flags and unsafe --allow values fail closed ---
bash hard/ufw.sh --help >"$t/help" 2>&1
grep -q '用法' "$t/help"
set +e
bash hard/ufw.sh --bogus >/dev/null 2>&1; rc=$?
expect_rc '3) 未知参数拒绝' "$rc" 2
bash hard/ufw.sh --dry-run --allow '22/tcp;rm' >/dev/null 2>&1; rc=$?
expect_rc '4) 不安全 --allow 拒绝' "$rc" 2
set -e

# --- entry-level dry-run must not invoke ufw at all ---
: >"$t/calls"
PATH="$t/bin:$PATH" bash hard/ufw.sh >"$t/entry_out" 2>&1
grep -q 'dry-run' "$t/entry_out"
grep -q 'fail-closed' "$t/entry_out"
if grep -q '^ufw ' "$t/calls" 2>/dev/null; then echo 'dry-run invoked ufw' >&2; exit 1; fi

# shellcheck source=../hard/ufw.sh
source hard/ufw.sh

LISTEN=''
ULISTEN=''
CONNS=''
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
STATE_DENY=()
SVC_STATE=active
SVC_SUB=running
SVC_PID=100
SOCK_STATE=inactive
change_log=()
fail_action=''

fixture_status() {
    local rule entry spec from
    # 真实的 ufw：未启用时只有 Status 一行，没有 Default 行。
    printf 'Status: %s\n' "$STATE_ACTIVE"
    if [[ $STATE_ACTIVE == active ]]; then
        printf 'Default: %s (incoming), %s (outgoing), deny (routed)\n\n' "$STATE_INCOMING" "$STATE_OUTGOING"
    else
        printf '\n'
    fi
    printf 'To                         Action      From\n'
    printf -- '--                         ------      ----\n'
    # 条目可以是 "22/tcp"（对所有来源放行）或 "22/tcp@10.0.0.0/8"（仅该来源）。
    for entry in ${STATE_RULES[@]+"${STATE_RULES[@]}"}; do
        spec=${entry%%@*}
        from=Anywhere
        [[ $entry == *@* ]] && from=${entry#*@}
        printf '%s                     ALLOW IN    %s\n' "$spec" "$from"
    done
    for rule in ${STATE_DENY[@]+"${STATE_DENY[@]}"}; do
        printf '%s                     DENY IN     Anywhere\n' "$rule"
    done
}

probe() {
    case "$1" in
        ss)
            case "$*" in
                'ss -H -lntp') printf '%s\n' "$LISTEN" ;;
                'ss -H -lnup') printf '%s\n' "$ULISTEN" ;;
                'ss -H -ntp state established') printf '%s\n' "$CONNS" ;;
                *) return 91 ;;
            esac
            ;;
        systemctl)
            case "$*" in
                'systemctl show ssh.service --property=ActiveState --property=SubState --property=MainPID')
                    printf 'ActiveState=%s\nSubState=%s\nMainPID=%s\n' "$SVC_STATE" "$SVC_SUB" "$SVC_PID" ;;
                'systemctl show ssh.socket --property=ActiveState')
                    printf 'ActiveState=%s\n' "$SOCK_STATE" ;;
                *) return 92 ;;
            esac
            ;;
        ufw)
            case "$*" in
                'ufw status verbose') fixture_status ;;
                'ufw app info OpenSSH') printf 'Port: 22/tcp\n' ;;
                'ufw app info Samba') printf 'Port: 137,138/udp|139,445/tcp\n' ;;
                *) return 93 ;;
            esac
            ;;
        *) return 94 ;;
    esac
}

change() {
    change_log+=("$(printf '%q ' "$@")")
    case "$*" in
        *';'*|*'|'*|*'$('*) return 95 ;;
    esac
    local pat
    if [[ -n $fail_action ]]; then
        while IFS= read -r pat; do
            [[ -z $pat || "$*" != "$pat" ]] || return 77
        done <<<"$fail_action"
    fi
    case "$*" in
        'ufw allow '*)
            STATE_RULES+=("$3")
            ;;
        'ufw delete allow '*)
            local keep=() rule
            for rule in "${STATE_RULES[@]}"; do [[ ${rule%%@*} == "$4" ]] || keep+=("$rule"); done
            STATE_RULES=(${keep[@]+"${keep[@]}"})
            ;;
        'ufw default deny incoming') STATE_INCOMING=deny ;;
        'ufw default allow incoming') STATE_INCOMING=allow ;;
        'ufw default deny outgoing') STATE_OUTGOING=deny ;;
        'ufw default allow outgoing') STATE_OUTGOING=allow ;;
        'ufw --force enable') STATE_ACTIVE=active ;;
        'ufw --force disable') STATE_ACTIVE=inactive ;;
        *) return 96 ;;
    esac
    return 0
}

# These two gates are redefined only inside this fixture; the real entry keeps them.
ufw_root() { return 0; }
ufw_console() { return 0; }

reset_fixture() {
    ULISTEN=''
    LISTEN=$'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=100,fd=3))\nLISTEN 0 128 [::]:2222 [::]:* users:(("sshd",pid=100,fd=4))\nLISTEN 0 128 0.0.0.0:8080 0.0.0.0:* users:(("web",pid=200,fd=5))'
    CONNS=$'ESTAB 0 0 192.0.2.10:22 198.51.100.9:50000 users:(("sshd",pid=301,fd=7))\nESTAB 0 0 [2001:db8::10]:2222 [2001:db8::9]:50001 users:(("sshd",pid=302,fd=8))'
    STATE_ACTIVE=active
    STATE_INCOMING=deny
    STATE_OUTGOING=allow
    STATE_RULES=(22/tcp 2222/tcp 8080/tcp)
    STATE_DENY=()
    SVC_STATE=active
    SVC_SUB=running
    SVC_PID=100
    SOCK_STATE=inactive
    change_log=()
    fail_action=''
    unset SSH_CONNECTION || true
}

run_main() {
    local expected=$1
    shift
    set +e
    main "$@" >"$t/out" 2>&1
    local got=$?
    set -e
    if [[ $got != "$expected" ]]; then cat "$t/out" >&2; echo "expected rc $expected, got $got" >&2; exit 1; fi
}

# 1) dry-run: multiple SSH listen ports and multiple current connections; no change.
reset_fixture
run_main 0 --dry-run --allow 8080/tcp
grep -q '22/tcp' "$t/out"
grep -q '2222/tcp' "$t/out"
grep -q '192.0.2.10:22 -> 198.51.100.9:50000' "$t/out"
grep -q '2001:db8::10]:2222 -> \[2001:db8::9\]:50001' "$t/out"
(( ${#change_log[@]} == 0 ))

# 2) explicit confirmation with the exact plan token; fixed argv, deterministic order.
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
change_log=()
run_main 0 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
[[ $STATE_ACTIVE == active && $STATE_INCOMING == deny && $STATE_OUTGOING == allow ]]
[[ ${STATE_RULES[*]} == '22/tcp 2222/tcp 8080/tcp' ]]
[[ ${#change_log[@]} == 5 ]]
[[ ${change_log[0]} == 'ufw allow 22/tcp ' ]]
[[ ${change_log[1]} == 'ufw allow 2222/tcp ' ]]
[[ ${change_log[2]} == 'ufw allow 8080/tcp ' ]]
[[ ${change_log[3]} == 'ufw default deny incoming ' ]]
[[ ${change_log[4]} == 'ufw --force enable ' ]]

# 3) wrong confirmation token: nothing changes.
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_RULES=()
change_log=()
run_main 3 --experimental-apply --allow 8080/tcp <<< 'NO'
[[ $STATE_ACTIVE == inactive && $STATE_INCOMING == allow && ${#STATE_RULES[@]} == 0 ]]
(( ${#change_log[@]} == 0 ))

# 4) empty SSH port set blocks apply before any change.
reset_fixture
LISTEN='LISTEN 0 128 0.0.0.0:8080 0.0.0.0:* users:(("web",pid=200,fd=5))'
CONNS=''
change_log=()
run_main 0 --dry-run --allow 8080/tcp
grep -q 'SSH 放行集合为空' "$t/out"
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 8080/tcp'
grep -q '未执行任何变更' "$t/out"
(( ${#change_log[@]} == 0 ))

# 5) ambiguous evidence blocks apply: no visible SSH connection / no socket owner.
reset_fixture
CONNS=''
if collect_evidence; then exit 1; fi
grep -q '当前 SSH 连接' <<<"${REASONS[*]}"
change_log=()
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
(( ${#change_log[@]} == 0 ))

reset_fixture
LISTEN='LISTEN 0 128 0.0.0.0:22 0.0.0.0:*'
if collect_evidence; then exit 1; fi
grep -q '监听套接字归属不可核验' <<<"${REASONS[*]}"

# 6) unattributed / undeclared listeners and socket activation are fail-closed.
reset_fixture
run_main 2 --experimental-apply <<< 'ALLOW 22/tcp 2222/tcp'
grep -q '其他监听端口 8080' "$t/out"
(( ${#change_log[@]} == 0 ))
run_main 2 --experimental-apply --allow 8080/udp <<< 'ALLOW 22/tcp 2222/tcp 8080/udp'
grep -q '其他监听端口 8080/tcp' "$t/out"
(( ${#change_log[@]} == 0 ))

reset_fixture
SVC_STATE=inactive
SVC_SUB=dead
SVC_PID=0
SOCK_STATE=active
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q 'socket 激活' "$t/out"
(( ${#change_log[@]} == 0 ))

# 7) a mismatched SSH_CONNECTION port is fail-closed.
reset_fixture
SSH_CONNECTION='198.51.100.9 50000 192.0.2.10 2200'
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q '当前 SSH 会话的服务端口' "$t/out"
(( ${#change_log[@]} == 0 ))

# 8) failure after partial change: only recorded actions reversed and verified.
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
change_log=()
fail_action='ufw allow 2222/tcp'
run_main 1 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
[[ $STATE_ACTIVE == inactive && $STATE_INCOMING == allow && ${#STATE_RULES[@]} == 0 ]]
grep -q '回滚已核验' "$t/out"
grep -q 'ufw delete allow 22/tcp' <<<"${change_log[*]}"

# 9) failure at enable still rolls back the already added rules.
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
change_log=()
fail_action='ufw --force enable'
run_main 1 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
[[ $STATE_ACTIVE == inactive && ${#STATE_RULES[@]} == 0 ]]
grep -q '回滚已核验' "$t/out"

# 10) pre-existing rules are not added nor deleted by rollback.
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=(22/tcp)
change_log=()
fail_action='ufw --force enable'
run_main 1 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
[[ ${STATE_RULES[*]} == '22/tcp' ]]
if grep -q 'delete allow 22/tcp' <<<"${change_log[*]}"; then echo 'deleted a pre-existing rule' >&2; exit 1; fi

# 11) a failing rollback command is reported, never claimed as verified.
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_RULES=()
change_log=()
fail_action=$'ufw --force enable\nufw delete allow 22/tcp'
run_main 1 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q '回滚未验证' "$t/out"

# 12) evidence changes after confirmation: confirmation is invalidated, no change.
(
    reset_fixture
    STATE_ACTIVE=inactive
    STATE_INCOMING=allow
    STATE_RULES=()
    change_log=()
    ufw_confirm() {
        LISTEN+=$'\nLISTEN 0 128 0.0.0.0:23 0.0.0.0:* users:(("sshd",pid=100,fd=9))'
        return 0
    }
    run_main 2 --experimental-apply --allow 8080/tcp </dev/null
    grep -q '确认已失效' "$t/out"
    (( ${#change_log[@]} == 0 ))
)

# 13) an existing DENY/REJECT for a required SSH port is fail-closed (rule order).
reset_fixture
STATE_DENY=(22/tcp)
change_log=()
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q 'DENY/REJECT' "$t/out"
(( ${#change_log[@]} == 0 ))
STATE_DENY=()

# 13b) 带来源限制的 ALLOW 不算“已放行”：翻成默认拒绝后该端口只剩受限来源可达。
#      老解析只数字段、忽略 From 列，会把它当作全局放行，读回校验也一起误判（SSH 锁死）。
reset_fixture
STATE_RULES=('22/tcp@10.0.0.0/8' '2222/tcp' '8080/tcp')
change_log=()
run_main 0 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
# 必须补一条真正的全局 22/tcp 放行，而不是跳过。
grep -qx 'ufw allow 22/tcp ' <(printf '%s\n' "${change_log[@]}") \
    || { cat "$t/out" >&2; echo '带来源的 22/tcp 放行被误判为全局放行（未补放行）' >&2; exit 1; }
# 读回后确实存在 Anywhere 形式，且受限条目仍在（没有被悄悄删掉）。
[[ " ${STATE_RULES[*]} " == *' 22/tcp '* ]]
[[ " ${STATE_RULES[*]} " == *' 22/tcp@10.0.0.0/8 '* ]]

# 13c) 应用名形式的 DENY 要能映射到端口：OpenSSH -> 22/tcp 阻断，无关端口不受影响。
reset_fixture
STATE_DENY=('OpenSSH')
change_log=()
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q 'DENY/REJECT' "$t/out"
(( ${#change_log[@]} == 0 ))

# 13d) 无法映射到端口的 DENY（未知应用名）按“覆盖一切”阻断，不能猜。
reset_fixture
STATE_DENY=('SomeUnknownApp')
change_log=()
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
(( ${#change_log[@]} == 0 ))
STATE_DENY=()

# 13e) UFW 未启用时 ufw status 没有 Default 行，必须回退到 /etc/default/ufw，
#      否则新机器上唯一的写路径永远被“无法解析默认策略”挡住。
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
change_log=()
run_main 0 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -qv '无法解析当前 UFW 默认策略' "$t/out"
[[ $STATE_ACTIVE == active ]]
# 持久策略是 ALLOW/ACCEPT -> 需要把 incoming 收紧成 deny；outgoing 已是 ACCEPT(=allow)，
# 不应再发 ufw default allow outgoing（术语没统一时这里会多发一条）。
[[ ${change_log[*]} == 'ufw allow 22/tcp  ufw allow 2222/tcp  ufw allow 8080/tcp  ufw default deny incoming  ufw --force enable ' ]]

# 13f) UDP 监听必须可见：默认拒绝会连 UDP 一起掐断，而 ss -lntp 看不到它们。
reset_fixture
ULISTEN=$'UNCONN 0 0 0.0.0.0:51820 0.0.0.0:* users:(("wg-quick",pid=400,fd=4))'
change_log=()
run_main 2 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
grep -q '51820/udp' "$t/out" \
    || { cat "$t/out" >&2; echo '未声明的 UDP 监听没有出现在阻断原因里' >&2; exit 1; }
(( ${#change_log[@]} == 0 ))

# 13g) 声明了 udp 就应放行，且计划里带 /udp 规格（不能只比 /tcp）。
reset_fixture
ULISTEN=$'UNCONN 0 0 0.0.0.0:51820 0.0.0.0:* users:(("wg-quick",pid=400,fd=4))'
change_log=()
run_main 0 --experimental-apply --allow 8080/tcp --allow 51820/udp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp 51820/udp'
grep -qx 'ufw allow 51820/udp ' <(printf '%s\n' "${change_log[@]}") \
    || { cat "$t/out" >&2; echo 'UDP 放行没有进入执行计划' >&2; exit 1; }
ULISTEN=''

# 14) every mutating fixture invocation stayed within the fixed UFW argv vocabulary.
reset_fixture
STATE_ACTIVE=inactive
STATE_INCOMING=allow
STATE_OUTGOING=allow
STATE_RULES=()
change_log=()
run_main 0 --experimental-apply --allow 8080/tcp <<< 'ALLOW 22/tcp 2222/tcp 8080/tcp'
(( ${#change_log[@]} == 5 ))
for call in "${change_log[@]}"; do
    [[ $call =~ ^ufw\ (allow\ [0-9]+/(tcp|udp)|delete\ allow\ [0-9]+/(tcp|udp)|default\ (deny|allow)\ (incoming|outgoing)|--force\ (enable|disable))\ $ ]] \
        || { echo "unsafe argv: $call" >&2; exit 1; }
done

# --- source-level zero-call assertion: a PATH sentinel cannot see absolute paths ---
# Allow-list: only the shebang's /usr/bin/env. Any other /bin, /sbin, /usr/bin,
# /usr/sbin or /usr/local/bin executable literal would bypass the sentinel.
absolutes() { grep -oE '/(usr/)?(local/)?(s)?bin/[A-Za-z0-9._+-]+' "$1" | sort -u; }
extra_absolutes() {
    local file=$1; shift
    local allowed
    allowed=$(printf '%s\n' "$@")
    absolutes "$file" | grep -vxF "$allowed" || true
}
out=$(extra_absolutes hard/ufw.sh /usr/bin/env)
[[ -z $out ]] || { echo "hard/ufw.sh 出现允许清单外的绝对路径字面量: $out" >&2; exit 1; }
# Non-vacuity: one absolute literal injected inside a function body must be found.
mut=$t/mutated-ufw.sh
{ cat hard/ufw.sh; printf '_injected_absolute() { : /usr/bin/touch %s/injected; }\n' "$t"; } >"$mut"
[[ -n $(extra_absolutes "$mut" /usr/bin/env) ]] \
    || { echo '注入 /usr/bin/touch 后断言仍通过（断言可能是空转）' >&2; exit 1; }
rm -f "$mut"
echo 'absolute-path source audit: PASS（注入的 /usr/bin/touch 已被判失败）'

require_rc_probe
echo 'ufw fixture: PASS'
