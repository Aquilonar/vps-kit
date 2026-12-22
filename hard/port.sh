#!/usr/bin/env bash
set -euo pipefail

# SSH port migration is fail-closed: nothing persistent is written until a new
# connection on the candidate port has been observed in journal evidence.
MODE=dry-run
PORT=''
PORT_SET=false
KEEP_OLD=false
MANAGED_NAME=00-vpskit-port.conf

usage() {
    echo '用法：bash hard/port.sh [--dry-run | --experimental-apply] [--port 端口] [--keep-old-port]'
    echo '默认 dry-run，不调用系统命令、不写文件。'
    echo '直接 --apply 一律拒绝（退出 2）；写路径只有手动实验入口 --experimental-apply，'
    echo '仅限本地 root 救援控制台，生产未放行。'
}
die() { local code=$1; shift; printf '%s\n' "$*" >&2; exit "$code"; }
valid_port() {
    [[ ${1-} =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}
console_name_ok() {
    # ttyAMA* 是 ARM 串口（Ampere/Graviton）；与 hard/ufw.sh、lib/ssh_evidence.py 保持一致。
    [[ ${1-} =~ ^/dev/(console|tty[0-9]+|ttyS[0-9]+|ttyAMA[0-9]+|hvc[0-9]+)$ ]]
}
require_console() {
    [[ -z ${SSH_CONNECTION:-}${SSH_TTY:-}${SSH_CLIENT:-} ]] || \
        die 2 '拒绝在 SSH 会话中迁移 SSH 端口；请使用独立本地救援控制台。未更改系统。'
    [[ -t 0 && -t 1 && -t 2 ]] || die 3 '需要交互式独立救援控制台；未更改系统。'
    local name
    name=$(tty 2>/dev/null) || die 3 '无法核验当前终端；未更改系统。'
    console_name_ok "$name" || die 2 "当前终端 $name 不是本地控制台/tty/串口；未更改系统。"
}
authorize() {
    local new=$1 old=$2 keep=$3 expected answer
    expected="MIGRATE $old $new"
    printf '\n计划：SSH 监听端口 %s -> %s；%s。\n' "$old" "$new" \
        "$($keep && echo '保留旧端口' || echo '提交成功后移除旧端口')"
    printf '请保持独立救援控制台和旧连接；输入 %s 授权：' "$expected"
    IFS= read -r answer || die 3 '已取消（EOF）；未更改系统。'
    [[ $answer == "$expected" ]] || die 3 '授权口令不匹配；未更改系统。'
}

need_cmd() {
    local name=$1 path
    path=$(command -v -- "$name" 2>/dev/null) || die 2 "缺少命令 $name；未更改系统。"
    [[ $path == /* && -x $path && -f $path && ! -L $path ]] || die 2 "不安全或非普通可执行文件：$name ($path)"
    printf '%s\n' "$path"
}
# Scan one sshd config file for directives this migration cannot safely edit.
check_config_file() {
    local file=$1 kind=$2 line lower
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line#"${line%%[![:space:]]*}"}
        [[ -z $line || $line == \#* ]] && continue
        lower=${line,,}
        case $lower in
            port[[:space:]]*) die 2 "$kind 含显式 Port 指令，无法安全迁移：$file";;
            match[[:space:]]*) die 2 "$kind 含 Match 指令，拒绝修改：$file";;
            listenaddress[[:space:]]*) die 2 "$kind 含 ListenAddress 指令，拒绝修改：$file";;
            include[[:space:]]*)
                [[ $kind == main && $lower =~ ^include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf[[:space:]]*$ ]] || \
                    die 2 "$kind 含非标准 Include，拒绝修改：$file"
                INCLUDE_COUNT=$((INCLUDE_COUNT + 1)) ;;
        esac
    done < "$file"
}
check_layout() {
    local root=$1 main=$2 dir=$3 target=$4
    [[ -d $dir && ! -L $dir ]] || die 2 "缺少或不可信 drop-in 目录：$dir；未更改系统。"
    [[ -f $main && ! -L $main ]] || die 2 "缺少或不可信主配置：$main；未更改系统。"
    [[ ! -e $target && ! -L $target ]] || die 2 "已有受管端口文件 $target，不接管；未更改系统。"
    INCLUDE_COUNT=0
    check_config_file "$main" main
    (( INCLUDE_COUNT == 1 )) || die 2 "主配置必须恰有一条标准 Include /etc/ssh/sshd_config.d/*.conf；未更改系统。"
    local file
    shopt -s nullglob
    for file in "$dir"/*.conf; do
        [[ -f $file && ! -L $file ]] || die 2 "drop-in 不是普通文件：$file；未更改系统。"
        check_config_file "$file" drop-in
    done
    shopt -u nullglob
}
parse_props() { # reads "Key=Value" lines; rejects duplicates/unknown/non-single values
    local data=$1; shift
    local key value line
    declare -gA PROPS=()
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        [[ $line == *=* ]] || die 2 "无法解析 systemctl 输出：$line；未更改系统。"
        key=${line%%=*}; value=${line#*=}
        [[ -z ${PROPS[$key]+x} ]] || die 2 "重复的服务属性：$key；未更改系统。"
        PROPS[$key]=$value
    done <<<"$data"
    for key in "$@"; do
        [[ -n ${PROPS[$key]+x} ]] || die 2 "缺少服务属性：$key；未更改系统。"
    done
}
get_service() {
    local root=$1 systemctl_bin=$2 out target
    out=$("$systemctl_bin" show --no-pager --all \
        --property=Id --property=LoadState --property=ActiveState --property=SubState \
        --property=MainPID --property=FragmentPath --property=DropInPaths ssh.service) || \
        die 2 '无法读取 ssh.service 属性；未更改系统。'
    parse_props "$out" Id LoadState ActiveState SubState MainPID FragmentPath DropInPaths
    [[ ${PROPS[Id]} == ssh.service && ${PROPS[LoadState]} == loaded &&
       ${PROPS[ActiveState]} == active && ${PROPS[SubState]} == running ]] || \
        die 2 'ssh.service 不是由 systemd 管理的活动标准服务；未更改系统。'
    [[ ${PROPS[MainPID]} =~ ^[1-9][0-9]*$ ]] || die 2 'ssh.service 主进程 PID 不可信；未更改系统。'
    [[ ${PROPS[FragmentPath]} == /lib/systemd/system/ssh.service ||
       ${PROPS[FragmentPath]} == /usr/lib/systemd/system/ssh.service ]] || \
        die 2 "非标准 ssh.service 定义：${PROPS[FragmentPath]}；未更改系统。"
    [[ -z ${PROPS[DropInPaths]} ]] || die 2 '存在服务 drop-in，拒绝迁移；未更改系统。'
    target=$(readlink -- "$root/proc/${PROPS[MainPID]}/exe" 2>/dev/null) || \
        die 2 '无法核验 sshd 主进程可执行身份；未更改系统。'
    [[ ${target##*/} == sshd ]] || die 2 "ssh.service 主进程不是 sshd：$target；未更改系统。"
    MAIN_PID=${PROPS[MainPID]}
    out=$("$systemctl_bin" show --no-pager --all \
        --property=LoadState --property=ActiveState --property=UnitFileState ssh.socket) || \
        die 2 '无法核验 ssh.socket；未更改系统。'
    parse_props "$out" LoadState ActiveState UnitFileState
    [[ ${PROPS[ActiveState]} != active && ${PROPS[UnitFileState]} != enabled ]] || \
        die 2 '检测到 socket 激活的 ssh.socket，拒绝迁移；未更改系统。'
}
get_current_main_pid() {
    local root=$1 systemctl_bin=$2 out target pid
    out=$("$systemctl_bin" show --no-pager --all \
        --property=Id --property=ActiveState --property=SubState --property=MainPID ssh.service) || return 1
    parse_props "$out" Id ActiveState SubState MainPID || return 1
    pid=${PROPS[MainPID]}
    [[ ${PROPS[Id]} == ssh.service && ${PROPS[ActiveState]} == active &&
       ${PROPS[SubState]} == running && $pid =~ ^[1-9][0-9]*$ ]] || return 1
    target=$(readlink -- "$root/proc/$pid/exe" 2>/dev/null) || return 1
    [[ ${target##*/} == sshd ]] || return 1
    printf '%s\n' "$pid"
}
effective_to_file() {
    local sshd_bin=$1 cfg=$2 out=$3
    "$sshd_bin" -t -f "$cfg" >/dev/null 2>&1 || die 2 "sshd 配置解析失败：$cfg；未更改系统。"
    "$sshd_bin" -T -f "$cfg" >"$out" 2>/dev/null || die 2 "sshd 有效配置读取失败：$cfg；未更改系统。"
    [[ -s $out ]] || die 2 "sshd 有效配置输出为空：$cfg；未更改系统。"
}
ports_of() {
    awk 'tolower($1)=="port" {print $2}' "$1" | sort -n | uniq
}
nonport_of() {
    awk 'tolower($1)!="port" && NF' "$1" | sort
}
ss_lines_for_port() {
    local out=$1 port=$2 line
    local -a f
    while IFS= read -r line; do
        [[ -n $line ]] || continue
        read -r -a f <<<"$line"
        [[ ${f[3]-} == *":$port" ]] || continue
        printf '%s\n' "$line"
    done <<<"$out"
}
listener_owned_by() {
    local out=$1 port=$2 pid=$3 lines pids
    lines=$(ss_lines_for_port "$out" "$port")
    [[ -n $lines ]] || return 1
    pids=$(grep -o 'pid=[0-9][0-9]*' <<<"$lines" | cut -d= -f2 | sort -u | tr '\n' ' ') || return 1
    [[ $pids == "$pid " && $lines == *'"sshd"'* && $lines == *"pid=$pid,"* ]]
}
listener_absent() {
    local out=$1 port=$2
    [[ -z $(ss_lines_for_port "$out" "$port") ]]
}
wait_listener_owned() {
    local ss_bin=$1 port=$2 pid=$3 i out
    for ((i = 0; i < 50; i++)); do
        if out=$("$ss_bin" -H -ltnp 2>/dev/null) && listener_owned_by "$out" "$port" "$pid"; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}
wait_listener_absent() {
    local ss_bin=$1 port=$2 i out
    for ((i = 0; i < 50; i++)); do
        if out=$("$ss_bin" -H -ltnp 2>/dev/null) && listener_absent "$out" "$port"; then
            return 0
        fi
        sleep 0.1
    done
    return 1
}
validate_connection_input() {
    local new=$1 input=$2 cip cport sip sport extra
    [[ $input =~ ^[0-9A-Fa-f:.]+[[:space:]]+[1-9][0-9]{0,4}[[:space:]]+[0-9A-Fa-f:.]+[[:space:]]+[1-9][0-9]{0,4}$ ]] || return 1
    read -r cip cport sip sport extra <<<"$input"
    [[ -z ${extra:-} ]] || return 1
    valid_port "$cport" && valid_port "$sport" && (( 10#$sport == 10#$new ))
}
JOURNAL_CHECK='
import json, os, re, sys
procroot, trial, ip, cport, port, boot, since = sys.argv[1:]
lines = sys.stdin.read().splitlines()
for line in lines:
    try:
        e = json.loads(line)
    except Exception:
        continue
    if not isinstance(e, dict):
        continue
    if str(e.get("_UID")) != "0" or e.get("_COMM") != "sshd" or e.get("_TRANSPORT") != "syslog":
        continue
    if e.get("SYSLOG_IDENTIFIER") != "sshd" or str(e.get("_PPID")) != trial or e.get("_BOOT_ID") != boot:
        continue
    exe = e.get("_EXE", "")
    pid = str(e.get("_PID", ""))
    if not isinstance(exe, str) or os.path.basename(exe) != "sshd":
        continue
    if not pid.isdigit() or pid == trial:
        continue
    try:
        rt = int(e.get("__REALTIME_TIMESTAMP"))
        if rt < int(since) * 1000000:
            continue
        linked = os.readlink(os.path.join(procroot, pid, "exe"))
    except Exception:
        continue
    if os.path.basename(linked) != "sshd":
        continue
    msg = e.get("MESSAGE", "")
    if not isinstance(msg, str):
        continue
    pat = r"^Accepted (publickey|password) for \S+ from %s port %s ssh2(?::.*)?$" % (re.escape(ip), cport)
    if re.match(pat, msg):
        print(pid)
        sys.exit(0)
sys.exit(1)
'
verify_journal_connection() {
    local root=$1 journalctl_bin=$2 trial_pid=$3 cip=$4 cport=$5 new=$6 boot=$7 since=$8 json
    json=$("$journalctl_bin" -b --no-pager -o json -t sshd --since "@$since") || return 1
    printf '%s\n' "$json" | /usr/bin/python3 -IB -c "$JOURNAL_CHECK" \
        "$root/proc" "$trial_pid" "$cip" "$cport" "$new" "$boot" "$since" >/dev/null
}
stop_pid() {
    local pid=$1 i
    kill -0 "$pid" 2>/dev/null || return 0
    kill -TERM "$pid" 2>/dev/null || true
    for ((i = 0; i < 50; i++)); do
        kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null || true; return 0; }
        sleep 0.1
    done
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    ! kill -0 "$pid" 2>/dev/null
}
remove_our_target() {
    local target=$1 expected=$2 actual
    expected=${expected%$'\n'}
    [[ -e $target || -L $target ]] || return 0
    [[ -f $target && ! -L $target ]] || { echo "诊断：目标 $target 非普通文件，拒绝删除。" >&2; return 1; }
    actual=$(cat -- "$target") || return 1
    [[ $actual == "$expected" ]] || { echo "诊断：目标 $target 内容已被外部更改，拒绝删除。" >&2; return 1; }
    rm -f -- "$target"
}
rollback_persistent() {
    local root=$1 main=$2 target=$3 expected=$4 old=$5 new=$6 keep=$7
    local sshd_bin=$8 ss_bin=$9 systemctl_bin=${10} reason=${11}
    local cur_pid my_run=${12}
    echo "回滚：$reason" >&2
    if ! remove_our_target "$target" "$expected"; then
        echo "回滚未确认：未能安全移除本次文件；诊断保留在 $my_run。" >&2
        return 1
    fi
    if ! "$sshd_bin" -t -f "$main" >/dev/null 2>&1; then
        echo "回滚未确认：原配置解析失败；诊断保留在 $my_run。" >&2
        return 1
    fi
    if ! "$systemctl_bin" reload ssh.service >/dev/null 2>&1; then
        echo "回滚未确认：ssh.service 重载失败；诊断保留在 $my_run。" >&2
        return 1
    fi
    cur_pid=$(get_current_main_pid "$root" "$systemctl_bin" 2>/dev/null) || {
        echo "回滚未确认：无法核验 sshd 主进程；诊断保留在 $my_run。" >&2; return 1;
    }
    if ! wait_listener_owned "$ss_bin" "$old" "$cur_pid"; then
        echo "回滚未确认：旧端口 $old 未恢复到原 sshd 监听；诊断保留在 $my_run。" >&2
        return 1
    fi
    if ! wait_listener_absent "$ss_bin" "$new"; then
        echo "回滚未确认：新端口 $new 仍未释放；诊断保留在 $my_run。" >&2
        return 1
    fi
    echo "已回滚到原配置；旧端口 $old 监听已核验。" >&2
    return 0
}
apply_transaction() {
    local root=$1 new=$2 keep=$3
    local sshd_bin ss_bin systemctl_bin journalctl_bin findmnt_bin
    local main dropdir target old run_dir candidate base_eff cand_eff
    local main_pid trial_pid content expected cur_pid fstype boot since input cip cport
    sshd_bin=$(need_cmd sshd)
    ss_bin=$(need_cmd ss)
    systemctl_bin=$(need_cmd systemctl)
    journalctl_bin=$(need_cmd journalctl)
    findmnt_bin=$(need_cmd findmnt)
    [[ -x /usr/bin/python3 ]] || die 2 '缺少 /usr/bin/python3；未更改系统。'
    [[ -d $root/run && ! -L $root/run ]] || die 2 '缺少安全 /run 目录；未更改系统。'
    fstype=$("$findmnt_bin" -no FSTYPE --target "$root/run") || die 2 '无法核验 /run 文件系统；未更改系统。'
    [[ $fstype == tmpfs ]] || die 2 "/run 不是 tmpfs（$fstype），拒绝暂存试验配置；未更改系统。"
    main=$root/etc/ssh/sshd_config
    dropdir=$root/etc/ssh/sshd_config.d
    target=$dropdir/$MANAGED_NAME
    check_layout "$root" "$main" "$dropdir" "$target"
    get_service "$root" "$systemctl_bin"
    main_pid=$MAIN_PID
    run_dir=$(mktemp -d "$root/run/vpskit-port.XXXXXX") || die 2 '无法创建私有暂存目录；未更改系统。'
    chmod 700 "$run_dir"
    base_eff=$run_dir/base.eff
    cand_eff=$run_dir/cand.eff
    candidate=$run_dir/candidate.conf
    effective_to_file "$sshd_bin" "$main" "$base_eff"
    old=$(ports_of "$base_eff")
    [[ $old =~ ^[0-9]+$ ]] || die 2 "无法唯一确定当前 SSH 监听端口：$old；未更改系统。"
    valid_port "$old" || die 2 "当前 SSH 端口不可信：$old；未更改系统。"
    (( 10#$old != 10#$new )) || die 2 '新端口与当前端口相同；未更改系统。'
    local ss_now
    ss_now=$("$ss_bin" -H -ltnp) || die 2 '无法读取活动监听；未更改系统。'
    listener_owned_by "$ss_now" "$old" "$main_pid" || \
        die 2 "旧端口 $old 的监听不属于已核验的 sshd 主进程 $main_pid；未更改系统。"
    listener_absent "$ss_now" "$new" || die 2 "新端口 $new 已有监听，拒绝迁移；未更改系统。"
    boot=$(cat -- "$root/proc/sys/kernel/random/boot_id" 2>/dev/null) || boot=''
    [[ $boot =~ ^[0-9a-f-]{36}$ ]] || die 2 '无法核验本次启动 ID；未更改系统。'
    authorize "$new" "$old" "$keep"
    # Candidate is volatile and listens only on the new port. The original
    # sshd keeps listening on the old port until proof is obtained.
    printf 'Include %s\nPort %s\n' "$main" "$new" >"$candidate"
    chmod 600 "$candidate"
    effective_to_file "$sshd_bin" "$candidate" "$cand_eff"
    [[ $(ports_of "$cand_eff") == "$new" ]] || die 2 '候选配置有效端口不是唯一的新端口；未更改系统。'
    cmp -s <(nonport_of "$base_eff") <(nonport_of "$cand_eff") || \
        die 2 '候选配置除端口外改变了其他有效 sshd 设置，拒绝；未更改系统。'
    ss_now=$("$ss_bin" -H -ltnp) || die 2 '无法读取活动监听；未更改系统。'
    listener_owned_by "$ss_now" "$old" "$main_pid" || die 2 '预检后旧监听发生漂移；未更改系统。'
    listener_absent "$ss_now" "$new" || die 2 '预检后新端口被占用；未更改系统。'
    "$sshd_bin" -D -f "$candidate" -o "PidFile=$run_dir/sshd.pid" >"$run_dir/sshd.log" 2>&1 &
    trial_pid=$!
    if ! wait_listener_owned "$ss_bin" "$new" "$trial_pid"; then
        stop_pid "$trial_pid" || true
        echo "候选 sshd 未能在新端口 $new 监听；未提交持久变更。诊断：$run_dir" >&2
        exit 2
    fi
    since=$(date +%s)
    printf '\n请从管理端另开 SSH 连接：ssh -p %s 用户@主机\n' "$new"
    printf '在该新连接执行 echo "$SSH_CONNECTION" 并粘贴输出（客户端IP 客户端端口 服务器IP 服务器端口）：'
    if ! IFS= read -r -t 180 input; then
        stop_pid "$trial_pid" || true
        echo "等待新连接证明超时或取消；未提交持久变更。诊断：$run_dir" >&2
        exit 3
    fi
    if ! validate_connection_input "$new" "$input"; then
        stop_pid "$trial_pid" || true
        echo "连接输入无效或服务器端口不匹配；未提交持久变更。诊断：$run_dir" >&2
        exit 2
    fi
    read -r cip cport _ _ <<<"$input"
    if ! verify_journal_connection "$root" "$journalctl_bin" "$trial_pid" "$cip" "$cport" "$new" "$boot" "$since"; then
        stop_pid "$trial_pid" || true
        echo "未核验到候选监听进程的本次新连接 journal 证据；未提交持久变更。诊断：$run_dir" >&2
        exit 2
    fi
    ss_now=$("$ss_bin" -H -ltnp) || { stop_pid "$trial_pid" || true; die 2 '无法复核监听；未提交持久变更。'; }
    listener_owned_by "$ss_now" "$new" "$trial_pid" && listener_owned_by "$ss_now" "$old" "$main_pid" || {
        stop_pid "$trial_pid" || true
        echo '证明后监听身份发生漂移；未提交持久变更。' >&2
        exit 2
    }
    if ! stop_pid "$trial_pid"; then
        echo '无法停止候选监听；未提交持久变更。' >&2
        exit 2
    fi
    if ! wait_listener_absent "$ss_bin" "$new"; then
        echo '候选监听已停止但新端口仍被占用；未提交持久变更。' >&2
        exit 2
    fi
    content="Port $new"$'\n'
    if $keep; then content+="Port $old"$'\n'; fi
    local tmp="$dropdir/.vpskit-port.$$.$RANDOM.tmp"
    ( umask 077; printf '%s' "$content" >"$tmp" ) || die 2 '无法准备持久配置；未更改系统。'
    if ! ln -- "$tmp" "$target"; then
        rm -f -- "$tmp"
        echo "无法无覆盖地发布 $target；未提交。诊断：$run_dir" >&2
        exit 2
    fi
    rm -f -- "$tmp"
    if ! "$sshd_bin" -t -f "$main" >/dev/null 2>&1; then
        if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" '新配置解析失败' "$run_dir"; then exit 2; else exit 1; fi
    fi
    if ! "$systemctl_bin" reload ssh.service >/dev/null 2>&1; then
        if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" 'ssh.service 重载失败' "$run_dir"; then exit 2; else exit 1; fi
    fi
    cur_pid=$(get_current_main_pid "$root" "$systemctl_bin" 2>/dev/null) || {
        rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" '无法核验重载后的 sshd 主进程' "$run_dir" || true
        exit 1
    }
    if [[ $cur_pid != "$main_pid" ]]; then
        rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" "重载后 sshd 主进程变化（$main_pid -> $cur_pid）" "$run_dir" || true
        exit 1
    fi
    if ! wait_listener_owned "$ss_bin" "$new" "$main_pid"; then
        if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" '重载后新端口监听未核验' "$run_dir"; then exit 2; else exit 1; fi
    fi
    if $keep; then
        if ! wait_listener_owned "$ss_bin" "$old" "$main_pid"; then
            if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
                "$sshd_bin" "$ss_bin" "$systemctl_bin" '重载后旧端口未保持监听' "$run_dir"; then exit 2; else exit 1; fi
        fi
    else
        if ! wait_listener_absent "$ss_bin" "$old"; then
            if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
                "$sshd_bin" "$ss_bin" "$systemctl_bin" '重载后旧端口未按计划移除' "$run_dir"; then exit 2; else exit 1; fi
        fi
    fi
    effective_to_file "$sshd_bin" "$main" "$base_eff"
    expected=$(printf '%s\n%s\n' "$new" "$old" | sort -n | uniq)
    if $keep; then :; else expected=$new; fi
    if [[ $(ports_of "$base_eff") != "$expected" ]]; then
        if rollback_persistent "$root" "$main" "$target" "$content" "$old" "$new" "$keep" \
            "$sshd_bin" "$ss_bin" "$systemctl_bin" '持久配置读回端口不符' "$run_dir"; then exit 2; else exit 1; fi
    fi
    rm -rf -- "$run_dir"
    echo "完成：SSH 已迁移到端口 $new（$( $keep && echo "保留 $old" || echo "已移除 $old" )）；"
    echo "已核验持久配置、sshd 主进程身份和监听。请保留独立救援控制台并再次验证新连接。"
}

main() {
    while (($#)); do
        case $1 in
            --dry-run) MODE=dry-run ;;
            # Refuse before touching any external command or reading system state.
            --apply) die 2 '未执行：直接 --apply 不放行 SSH 端口迁移。仅有手动实验入口 --experimental-apply（需本地 root 救援控制台，生产未放行）。' ;;
            --experimental-apply) MODE=apply ;;
            --port)
                (($# >= 2)) || die 2 '缺少端口参数；未更改系统。'
                PORT=$2; PORT_SET=true; shift ;;
            --port=*) PORT=${1#*=}; PORT_SET=true ;;
            --keep-old-port) KEEP_OLD=true ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; die 2 "未知参数：$1" ;;
        esac
        shift
    done
    if [[ $MODE == dry-run ]]; then
        echo 'dry-run：仅预演 SSH 端口迁移，不调用系统命令、不写文件。'
        echo '计划门槛：独立本地救援控制台、明确授权、私有 /run 试验监听、第二连接 journal 证据；未证明前不写持久配置。'
        if $PORT_SET; then
            valid_port "$PORT" || die 2 "端口非法：$PORT (必须是 1-65535)"
            echo "候选端口：$PORT"
        fi
        exit 0
    fi
    $PORT_SET || die 2 '--experimental-apply 需要 --port 端口；未更改系统。'
    valid_port "$PORT" || die 2 "端口非法：$PORT (必须是 1-65535)"
    require_console
    (( EUID == 0 )) || die 2 '需要 root；未更改系统。'
    apply_transaction / "$PORT" "$KEEP_OLD"
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
