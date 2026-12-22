#!/usr/bin/env bash
# 共享测试助手（B2 / B4-1 / B5）：降权、rc 断言、失败记录。五个 shell 套件 source 本文件；
# tests/ssh_auth.py 用 `bash tests/_drop.sh --exec <cmd...>` 复用它，使 setpriv 实参只有一处定义。
# 缺 setpriv 一律 exit 2，绝不静默 skip；`--as-65534` 只是“已降权”标记，不能跳过降权。
set -uo pipefail

# 降权目标是常量，不读环境变量：否则“换个 uid/gid 就能过”会成为一条可绕的判据。
# 显式设置成别的值一律拒绝并点名变量——静默忽略会让人排障时看不出被改过。
_drop_env_guard() { # $1=变量名
    local name=$1
    [[ -v $name ]] || return 0
    local val=${!name}
    [[ $val == 65534 ]] && return 0
    echo "拒绝：环境变量 $name=$val 试图改变降权目标（固定为 65534:65534），已中止" >&2
    exit 2
}
_drop_env_guard DROP_UID
_drop_env_guard DROP_GID
unset -f _drop_env_guard
DROP_UID=65534
DROP_GID=65534

# drop_exec <cmd...>：用 setpriv 把当前进程替换为以 65534:65534 运行的 <cmd...>。
drop_exec() {
    local setpriv
    setpriv=$(command -v setpriv 2>/dev/null) || setpriv=
    if [[ -z $setpriv ]]; then
        echo 'root runner needs setpriv to drop to UID 65534; refusing to skip' >&2
        exit 2
    fi
    exec "$setpriv" --reuid=65534 --regid=65534 --clear-groups --no-new-privs -- "$@"
}

# require_dropped [--strict-groups]：读 /proc/self/status 校验 Uid 与 Gid 的
# real/effective/saved/fs 四值，并检查附加组。不用 $EGID（bash 没有）、不用
# ${GROUPS[*]}（bash 会把 egid 塞进去，默认路径反而会被判失败）、不用 id（可被伪造）。
#
# 附加组判据分两档：真实登录（runuser/su/PAM initgroups）必然把主组放进 Groups，
# 那是正常且无特权的，所以默认只拒绝 gid 0（root 组）；当带 --strict-groups（即本
# 进程由 drop_exec 派生、我们确实传了 --clear-groups）时仍要求完全为空。
require_dropped() {
    local strict= gid_bad= uid='' gid='' groups_raw='' groups_shown='' key a b c d rest seen_uid=0 seen_gid=0 token
    [[ ${1-} == --strict-groups ]] && strict=1
    while read -r key a b c d rest; do
        case $key in
            Uid:) seen_uid=1; uid="$a $b $c $d" ;;
            Gid:) seen_gid=1; gid="$a $b $c $d" ;;
            # 保留分隔符：后面要逐字段精确 == 0，不能用去空白的字符串做子串匹配。
            Groups:) groups_raw="$a $b $c $d $rest" ;;
        esac
    done </proc/self/status
    (( seen_uid && seen_gid )) || { echo '降权未生效：/proc/self/status 缺少 Uid/Gid 行，拒绝继续' >&2; exit 2; }
    [[ $uid == '65534 65534 65534 65534' ]] || {
        echo "降权未生效：Uid 非 65534（期望 real/effective/saved/fs 全为 65534），拒绝继续" >&2
        exit 2
    }
    [[ $gid == '65534 65534 65534 65534' ]] || {
        echo "降权未生效：Gid 非 65534（期望 real/effective/saved/fs 全为 65534），拒绝继续" >&2
        exit 2
    }
    # 逐词分词后做精确等值比较（禁止子串匹配）；同时用词分裂把列表重新拼成
    # 空格分隔的可读形式，避免把 0 与 65534 粘成 065534。
    groups_shown=''
    for token in $groups_raw; do
        [[ $token == 0 ]] && gid_bad=0
        groups_shown="${groups_shown:+$groups_shown }$token"
    done
    if [[ -n $gid_bad ]]; then
        echo "降权未生效：附加组含 root 组 gid 0（Groups=${groups_shown:-(none)}），拒绝继续" >&2
        exit 2
    fi
    # 仅对由 drop_exec 派生的进程（带 --as-65534）保留严格判空：我们显式传了 --clear-groups。
    if [[ -n $strict && -n $groups_shown ]]; then
        echo "降权未生效：仍有附加组（Groups=$groups_shown），drop_exec 已传 --clear-groups，拒绝继续" >&2
        exit 2
    fi
    echo "drop: uid=65534 gid=65534 groups=${groups_shown:-(none)}"
}

# ensure_dropped <script> [args...]：root 时降权重跑自己并自证；否则只自证。
ensure_dropped() {
    local script=$1; shift
    local arg
    if (( EUID == 0 )); then
        # --as-65534 只是“已降权”的标记：root 拿它调用等于想跳过降权，必须拒绝。
        for arg in ${@+"$@"}; do
            if [[ $arg == --as-65534 ]]; then
                echo "refusing to run $script as root: --as-65534 is only a marker, not a bypass" >&2
                exit 1
            fi
        done
        drop_exec /bin/bash "$script" ${@+"$@"} --as-65534
    fi
    # 带 --as-65534 说明本进程由 drop_exec 派生，--clear-groups 应已生效：严格判空。
    for arg in ${@+"$@"}; do
        [[ $arg == --as-65534 ]] && { require_dropped --strict-groups; return; }
    done
    require_dropped
}

# expect_rc <用例标识> <实际> <期望>：精确等值比较。失败时打印“哪个用例 / 期望 / 实际”，
# 而不是让 set -e 静默退出、零输出。调用方可用 EXPECT_RC_DETAIL 指向日志文件。
EXPECT_RC_CALLS=0
EXPECT_RC_PROBED=
EXPECT_RC_DETAIL=${EXPECT_RC_DETAIL:-}
expect_rc() { # $1=用例标识 $2=实际 $3=期望
    EXPECT_RC_CALLS=$((EXPECT_RC_CALLS + 1))
    [[ $2 == "$3" ]] || {
        local extra=
        [[ -n $EXPECT_RC_DETAIL && -e $EXPECT_RC_DETAIL ]] && extra="（详情见 $EXPECT_RC_DETAIL）"
        echo "用例 $1 期望 rc=$3，实际 $2$extra" >&2
        exit 1
    }
}

# expect_rc_self_test：用反证集证明 expect_rc 没有退化成“非零即过”或“子串相等”。
# 成功后置 EXPECT_RC_PROBED=1；自检自身的调用不计入 EXPECT_RC_CALLS，
# 这样“只留自检、没有任何真实断言”的孤岛化会被 require_rc_probe 抓住。
expect_rc_self_test() {
    local saved=$EXPECT_RC_CALLS v out rc
    expect_rc '自检:相等' 2 2
    # 0/1/3/124/125 抓“非零即过”；'' 抓 `[[ 2 == *""* ]]` 恒真；1 vs 12 抓子串退化。
    for v in 0 1 3 124 125 ''; do
        rc=0
        out=$( ( expect_rc '自检:反证' "$v" 2 ) 2>&1 ) || rc=$?
        (( rc != 0 )) || { echo "expect_rc 自检失败：实际 '$v' 未被判为失败（断言退化）" >&2; exit 1; }
        [[ $out == *'期望 rc=2'* ]] || { echo "expect_rc 自检失败：缺少诊断（'$v' → $out）" >&2; exit 1; }
        [[ $out == *"实际 $v"* ]] || { echo "expect_rc 自检失败：未打印实际值（'$v' → $out）" >&2; exit 1; }
    done
    rc=0
    out=$( ( expect_rc '自检:子串' 1 12 ) 2>&1 ) || rc=$?
    (( rc != 0 )) || { echo 'expect_rc 自检失败：1 与 12 被判为相等（子串退化）' >&2; exit 1; }
    [[ $out == *'期望 rc=12'* && $out == *'实际 1'* ]] \
        || { echo "expect_rc 自检失败：子串反证缺少诊断（$out）" >&2; exit 1; }
    # RHS 未加引号时 `[[ $2 == $3 ]]` 会把期望当成 glob：通配期望不得匹配任意实际。
    rc=0
    out=$( ( expect_rc '自检:通配' abc '*' ) 2>&1 ) || rc=$?
    (( rc != 0 )) || { echo 'expect_rc 自检失败：通配期望被当作匹配（RHS 未加引号）' >&2; exit 1; }
    [[ $out == *'期望 rc=*'* ]] || { echo "expect_rc 自检失败：通配反证缺少诊断（$out）" >&2; exit 1; }
    EXPECT_RC_CALLS=$saved
    EXPECT_RC_PROBED=1
}

# require_rc_probe：PASS 行前的双闸门。自检没跑过、或真实断言一次都没跑过，都不许报通过。
require_rc_probe() {
    [[ ${EXPECT_RC_PROBED-} == 1 ]] || {
        echo '缺少 expect_rc 自检（EXPECT_RC_PROBED≠1）：断言强度未验证，拒绝报通过' >&2
        exit 1
    }
    (( ${EXPECT_RC_CALLS:-0} > 0 )) || {
        echo '本套件没有执行任何 expect_rc 断言（EXPECT_RC_CALLS=0）：拒绝报通过' >&2
        exit 1
    }
}

# 作为命令而不是被 source 时：bash tests/_drop.sh --exec <cmd...>
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    case ${1-} in
        --exec) shift; drop_exec "$@" ;;
        *) echo 'usage: bash tests/_drop.sh --exec <cmd...>' >&2; exit 2 ;;
    esac
fi
