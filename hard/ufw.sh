#!/usr/bin/env bash
# =================================================================
# VPSKit Module: hard/ufw.sh
# 安全加固 - UFW 防火墙配置（默认只预演；真实启用需可核验证据与显式确认）
#
# 设计原则（fail-closed）：
#   1. 无参数或 --dry-run 只打印预检与计划，不修改任何系统状态。
#   2. --apply 只接受：root、独立救援控制台（非 SSH/pts/tmux）、可核验的
#      sshd 主进程监听端口、可见的现有 SSH 连接、显式确认令牌。
#   3. 任一前提无法核验（缺少 ss/systemd/ufw 证据、监听归属不明、其他监听
#      端口未声明、SSH 端口集合为空、socket 激活等）立即阻断，不猜测端口、
#      不盲目切换默认拒绝。
#   4. 变更顺序：先加放行规则并读回校验，再设默认策略，最后 --force enable；
#      任一步失败按已记录动作逆序回滚并读回校验，未核验则不报成功。
#   5. 只以固定 argv 调用 ss/systemctl/ufw；不安装软件、不联网、不用 sh -c。
# =================================================================
set -euo pipefail

SSH_SPECS=()
ALLOW_SPECS=()
RULES=()
REASONS=()
ROLLBACK=()
CONN_LINES=()
OTHER_LINES=()
BEFORE=''

say()   { printf '%s\n' "$*"; }
warn()  { printf '%s\n' "$*" >&2; }
block() { REASONS+=("$*"); }

usage() {
    say '用法：bash hard/ufw.sh [--dry-run | --experimental-apply [--allow 端口[/tcp|udp]]...]'
    say '  默认与 --dry-run：只预演，不修改系统。'
    say '  直接 --apply 一律拒绝（退出 2）；写路径只有手动实验入口 --experimental-apply，'
    say '  需 root、独立救援控制台、可核验的 sshd 监听/连接证据及显式确认令牌；生产未放行。'
    say '  --allow：声明除 SSH 外需要保留的监听端口（可重复）。'
}

# --- 唯一的外部执行出口；离线测试整体替换这两个函数 ---
probe()  { "$@"; }   # 只读查询
change() { "$@"; }   # 变更动作（固定 argv，不经 shell 解释）

# --- 解析辅助 ---
port_of() {
    local ep=$1 port
    port=${ep##*:}
    [[ $port =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 )) || return 1
    printf '%s\n' "$((10#$port))"
}

addr_of() {
    local a=${1%:*}
    a=${a#[}
    a=${a%]}
    [[ -n $a ]] || return 1
    printf '%s\n' "$a"
}

is_loopback() {
    case $1 in
        127.*|::1|::ffff:127.*) return 0 ;;
    esac
    return 1
}

owner_pid() {
    [[ $1 =~ pid=([0-9]+) ]] && printf '%s\n' "${BASH_REMATCH[1]}"
}

has_item() {
    local needle=$1 item
    shift
    for item in ${1+"$@"}; do
        [[ $item == "$needle" ]] && return 0
    done
    return 1
}

normalize_spec() {
    local v=$1 port proto
    [[ $v =~ ^([0-9]{1,5})(/(tcp|udp))?$ ]] || return 1
    port=$((10#${BASH_REMATCH[1]}))
    (( port >= 1 && port <= 65535 )) || return 1
    proto=${BASH_REMATCH[3]:-tcp}
    printf '%s/%s\n' "$port" "$proto"
}

# --- 前提检查 ---
ufw_root() { (( EUID == 0 )); }

ufw_console() {
    if [[ ! -t 0 || ! -t 1 || ! -t 2 ]]; then
        warn '需要交互救援控制台（stdin/stdout/stderr 均为终端）；未执行。'
        return 1
    fi
    if [[ ! $(tty 2>/dev/null || true) =~ ^/dev/(console|tty[0-9]+|ttyS[0-9]+|hvc[0-9]+|ttyAMA[0-9]+)$ ]]; then
        warn '需要直接本地控制台（VT/串口）；不接受 SSH、pts 或 tmux。'
        return 1
    fi
    if [[ -n ${SSH_CONNECTION:-}${SSH_TTY:-}${SSH_CLIENT:-} ]]; then
        warn '检测到 SSH 会话；请从独立救援控制台执行。'
        return 1
    fi
}

# --- UFW 状态读取 ---
status_text() { LC_ALL=C probe ufw status verbose 2>/dev/null; }

# 把 ufw status verbose 解析成 "To|Action|From" 行。
# 不靠数第 2/3 个字段：To 可能是 "22/tcp (v6)"、"22,80/tcp"、应用名（OpenSSH）或 "Anywhere"，
# From 也可能是 "Anywhere" 或具体来源。老写法只认四字段无来源形式，会把
# "22/tcp ALLOW IN 10.0.0.0/8" 当成全局放行，并完全漏掉 "OpenSSH DENY IN"。
ufw_rows() {
    awk '
        { sub(/\r$/, "") }
        /^[ \t]*$/ { next }
        /^Status:/ { next }
        /^[ \t]*To[ \t]+Action/ { next }
        /^[ \t]*-+[ \t]+-+/ { next }
        {
            n = split($0, f, /[ \t]+/)
            if (n > 0 && f[1] == "") { for (i = 1; i < n; i++) f[i] = f[i+1]; n-- }
            ai = 0
            for (i = 1; i <= n; i++) if (f[i] ~ /^(ALLOW|DENY|REJECT|LIMIT)$/) { ai = i; break }
            if (ai == 0) next
            to = ""
            for (i = 1; i < ai; i++) to = to (to == "" ? "" : " ") f[i]
            gsub(/\(v6\)/, "", to); sub(/[ \t]+$/, "", to)
            from = ""; seen = 0
            for (i = ai + 1; i <= n; i++) {
                if (!seen && (f[i] == "IN" || f[i] == "OUT")) { seen = 1; continue }
                if (seen) from = from (from == "" ? "" : " ") f[i]
            }
            gsub(/\(v6\)/, "", from); sub(/[ \t]+$/, "", from)
            print to "|" f[ai] "|" from
        }'
}

# 默认策略。UFW 未启用时 `ufw status verbose` 只有 "Status: inactive" 一行，
# 没有 Default: 行；此时只能退回去读 /etc/default/ufw 的持久策略，
# 否则新机器上唯一的写路径会永远以「无法解析默认策略」阻断。
defaults_of() {
    local line value
    line=$(grep -m1 '^Default: ' <<<"$1" || true)
    if [[ -n $line ]]; then
        value=$(sed -n 's/^Default: \([a-z]*\) (incoming), \([a-z]*\) (outgoing).*/\1 \2/p' <<<"$line")
        [[ -n $value ]] || return 1
        printf '%s\n' "$value"
        return 0
    fi
    is_active "$1" && return 1
    ufw_defaults_file
}

# 从 /etc/default/ufw 读取持久默认策略（只在 UFW 未启用时作为 before 状态使用）。
# 该文件用 ACCEPT/DROP/REJECT，而 `ufw status` 用 allow/deny/reject；必须统一术语，
# 否则会把 ACCEPT 当成“非 allow”，从而多发一条 ufw default allow outgoing。
ufw_defaults_file() {
    local f=${UFW_DEFAULTS_FILE:-/etc/default/ufw} inc outg
    [[ -r $f ]] || return 1
    inc=$(sed -n 's/^DEFAULT_INPUT_POLICY="\{0,1\}\([A-Za-z]*\)"\{0,1\}.*/\1/p' "$f" | head -1)
    outg=$(sed -n 's/^DEFAULT_OUTPUT_POLICY="\{0,1\}\([A-Za-z]*\)"\{0,1\}.*/\1/p' "$f" | head -1)
    [[ -n $inc && -n $outg ]] || return 1
    printf '%s %s\n' "$(ufw_term "$inc")" "$(ufw_term "$outg")"
}

# /etc/default/ufw 的术语 -> ufw status 的术语
ufw_term() {
    case ${1,,} in
        accept|allow) printf 'allow' ;;
        drop|deny)    printf 'deny' ;;
        reject)       printf 'reject' ;;
        *) return 1 ;;
    esac
}

# 只有 From 恰好是 Anywhere 才算「对所有来源放行」。
# 带来源限制的 ALLOW 不能当成已放行：翻成默认拒绝后，该端口就只剩受限来源可达，
# 而读回校验也会因为同一份解析而误判成功（SSH 锁死 + 报已完成）。
allowed_specs() {
    ufw_rows <<<"$1" | awk -F'|' '
        $2 == "ALLOW" && $3 == "Anywhere" {
            n = split($1, parts, ",")
            for (i = 1; i <= n; i++) {
                p = parts[i]; gsub(/[ \t]/, "", p)
                if (p ~ /^[0-9]+\/(tcp|udp)$/) print p
            }
        }' | sort -u
}

# 把 ufw 的 To 字段解析成 port/proto 规格。应用名（OpenSSH）用 `ufw app info` 解析；
# 解析不出来才算「覆盖范围未知」。
to_specs() {
    local to=$1 p found=0
    to=${to//,/ }
    for p in $to; do
        if [[ $p =~ ^[0-9]+/(tcp|udp)$ ]]; then
            printf '%s\n' "$p"; found=1
        elif [[ -n $p ]]; then
            local -a ports=()
            mapfile -t ports < <(app_specs "$p")
            if ((${#ports[@]})); then
                printf '%s\n' "${ports[@]}"; found=1
            else
                return 1     # 无法解析：调用方按“覆盖一切”处理
            fi
        fi
    done
    (( found ))
}

app_specs() {
    local name=$1 out
    [[ -n $name && $name != Anywhere ]] || return 1
    out=$(probe ufw app info "$name" 2>/dev/null) || return 1
    sed -n 's/^[[:space:]]*Port:[[:space:]]*//p' <<<"$out" |
        tr ',' '\n' | sed 's/[[:space:]]//g' | grep -E '^[0-9]+/(tcp|udp)$'
}

# 冲突判定：任何 DENY/REJECT/LIMIT 都可能锁死；LIMIT 是限速放行，追加无条件
# ALLOW 会改变策略。To 解析不出来（Anywhere / 未知应用名）时按「覆盖一切」处理。
conflict_hits() {
    local spec=$1 status=$2 to action from row
    while IFS='|' read -r to action from; do
        [[ -n $action ]] || continue
        case $action in DENY|REJECT|LIMIT) ;; *) continue ;; esac
        [[ $to == Anywhere ]] && return 0
        if ! row=$(to_specs "$to"); then
            return 0     # 覆盖范围未知 -> 宁可拒绝，也不要猜
        fi
        grep -Fxq -- "$spec" <<<"$row" && return 0
    done < <(ufw_rows <<<"$status")
    return 1
}

is_active() { grep -qx 'Status: active' <<<"$1"; }

# --- 证据收集：只读；任何不确定都追加阻断原因 ---
collect_evidence() {
    local listen='' ulisten='' conns='' props='' sock='' state='' sub='' mainpid=''
    local st rq sq laddr paddr rest port pid key p a owner
    local -a unattributed=()
    local -A sshport=()
    local -A other=()     # key "port addr" -> owner field
    local -A needed=()    # port -> 需要放行（存在非回环监听）

    REASONS=()
    SSH_SPECS=()
    CONN_LINES=()
    OTHER_LINES=()

    if ! listen=$(probe ss -H -lntp 2>/dev/null); then
        block '无法读取监听套接字（ss -H -lntp 失败）'
        listen=''
    fi
    # UDP 监听单独采集：默认拒绝入站会连 UDP 一起掐断（WireGuard/DNS/QUIC）。
    # 只看 ss -lntp 会让这些服务完全隐形，随后被静默切断还报“已完成”。
    if ! ulisten=$(probe ss -H -lnup 2>/dev/null); then
        block '无法读取 UDP 监听套接字（ss -H -lnup 失败）'
        ulisten=''
    fi
    if ! conns=$(probe ss -H -ntp state established 2>/dev/null); then
        block '无法读取现有 TCP 连接（ss -ntp state established 失败）'
        conns=''
    fi
    if ! props=$(probe systemctl show ssh.service --property=ActiveState --property=SubState --property=MainPID 2>/dev/null); then
        block '无法核验 ssh.service 的运行状态'
        props=''
    fi
    while IFS='=' read -r key owner; do
        case ${key:-} in
            ActiveState) state=${owner:-} ;;
            SubState) sub=${owner:-} ;;
            MainPID) mainpid=${owner:-} ;;
        esac
    done <<<"$props"

    if [[ $state != active || $sub != running || ! $mainpid =~ ^[1-9][0-9]{0,9}$ ]]; then
        sock=$(probe systemctl show ssh.socket --property=ActiveState 2>/dev/null || true)
        if [[ $sock == *ActiveState=active* ]]; then
            block 'sshd 由 socket 激活（ssh.socket active），无法核验唯一的监听主进程'
        else
            block 'ssh.service 不在 active/running，或 MainPID 不可核验'
        fi
        mainpid=''
    fi

    # 监听套接字：必须能归属到进程，否则不猜测
    while read -r st rq sq laddr paddr rest; do
        [[ -n ${laddr:-} ]] || continue
        if ! port=$(port_of "$laddr"); then
            unattributed+=("$laddr")
            continue
        fi
        pid=''
        if [[ ${rest:-} == *users:* ]]; then
            pid=$(owner_pid "$rest" || true)
        fi
        if [[ -z $pid ]]; then
            unattributed+=("$laddr")
        elif [[ -n $mainpid && $pid == "$mainpid" ]]; then
            sshport[$port]=1
        else
            a=$(addr_of "$laddr" || printf '%s' '?')
            other["$port/tcp $a"]=${rest:-unknown}
        fi
    done <<<"$listen"

    # UDP 监听：不要求归属到 sshd，但必须让用户看见，并纳入放行计划。
    while read -r st rq sq laddr paddr rest; do
        [[ -n ${laddr:-} ]] || continue
        port=$(port_of "$laddr" || true)
        [[ -n $port ]] || continue
        a=$(addr_of "$laddr" || printf '%s' '?')
        other["$port/udp $a"]=${rest:-unknown}
    done <<<"$ulisten"

    if (( ${#unattributed[@]} )); then
        for key in "${unattributed[@]}"; do
            block "监听套接字归属不可核验：$key"
        done
    fi

    if (( ${#sshport[@]} == 0 )); then
        block '未发现 sshd 主进程的任何监听端口：SSH 放行集合为空（空规则），拒绝切换默认拒绝'
    else
        mapfile -t SSH_SPECS < <(printf '%s\n' "${!sshport[@]}" | sort -n | awk '{print $1"/tcp"}')
    fi

    # 其他监听端口：非回环且未声明即阻断（默认拒绝会中断这些服务）
    if (( ${#other[@]} )); then
        for key in "${!other[@]}"; do
            p=${key%% *}          # port/proto
            a=${key#* }
            OTHER_LINES+=("$p $a ${other[$key]}")
            is_loopback "$a" || needed[$p]=1
        done
    fi
    local declared
    if (( ${#needed[@]} )); then
        for p in "${!needed[@]}"; do
            declared=0
            for key in ${ALLOW_SPECS[@]+"${ALLOW_SPECS[@]}"}; do
                [[ $key == "$p" ]] && { declared=1; break; }
            done
            if (( ! declared )); then
                block "其他监听端口 $p 未在放行计划内：默认拒绝会中断该服务；确认后加 --allow $p，或先停用该服务"
            fi
        done
    fi
    if (( ${#OTHER_LINES[@]} )); then
        mapfile -t OTHER_LINES < <(printf '%s\n' "${OTHER_LINES[@]}" | sort -k1,1n -k2,2)
    fi

    # 现有 SSH 连接：本地端口必须在已核验的监听集合内
    if [[ -n $conns ]]; then
        while read -r st rq sq laddr paddr rest; do
            [[ -n ${laddr:-} ]] || continue
            port=$(port_of "$laddr" || true)
            [[ -n $port ]] || continue
            pid=''
            if [[ ${rest:-} == *users:* ]]; then
                pid=$(owner_pid "$rest" || true)
            fi
            if [[ -n ${sshport[$port]:-} ]] || [[ -n $mainpid && $pid == "$mainpid" ]]; then
                if [[ -z ${sshport[$port]:-} ]]; then
                    block "SSH 连接使用了未在监听集合内的端口 $port"
                fi
                CONN_LINES+=("$laddr -> $paddr")
            fi
        done <<<"$conns"
    fi
    if (( ${#CONN_LINES[@]} )); then
        mapfile -t CONN_LINES < <(printf '%s\n' "${CONN_LINES[@]}" | sort -u)
    fi
    if (( ${#CONN_LINES[@]} == 0 )); then
        block '无法核验当前 SSH 连接：没有可归属到已核验 sshd 监听端口的 established 连接'
    fi

    # 当前进程若在 SSH 会话内，其服务端端口必须已核验
    if [[ -n ${SSH_CONNECTION:-} ]]; then
        local cip cport sip sport
        read -r cip cport sip sport <<<"${SSH_CONNECTION}" || true
        if [[ ${sport:-} =~ ^[0-9]{1,5}$ ]] && (( 10#$sport >= 1 )); then
            if [[ -z ${sshport[$((10#$sport))]:-} ]]; then
                block "当前 SSH 会话的服务端口 ${sport} 不在已核验的 sshd 监听端口内"
            fi
        else
            block 'SSH_CONNECTION 无法解析，不能核验当前会话端口'
        fi
    fi

    (( ${#REASONS[@]} == 0 ))
}

plan_rules() {
    local spec
    local -a merged=()
    RULES=()
    for spec in ${SSH_SPECS[@]+"${SSH_SPECS[@]}"} ${ALLOW_SPECS[@]+"${ALLOW_SPECS[@]}"}; do
        has_item "$spec" ${merged[@]+"${merged[@]}"} || merged+=("$spec")
    done
    if (( ${#merged[@]} == 0 )); then
        block '放行规则集合为空：拒绝在无 SSH 放行规则时启用默认拒绝'
        return 1
    fi
    mapfile -t RULES < <(printf '%s\n' "${merged[@]}" | sort -t/ -k1,1n -k2,2)
    (( ${#REASONS[@]} == 0 ))
}

ufw_preview() {
    local c o r
    say '预检结果：'
    say "  sshd 监听端口（必须保留）：${SSH_SPECS[*]:-无}"
    if (( ${#CONN_LINES[@]} )); then
        say '  现有 SSH 连接：'
        for c in "${CONN_LINES[@]}"; do say "    $c"; done
    else
        say '  现有 SSH 连接：不可见或无（预检阻断）'
    fi
    if (( ${#OTHER_LINES[@]} )); then
        say '  其他监听端口（回环无需放行；其余需 --allow 或在确认前核对）：'
        for o in "${OTHER_LINES[@]}"; do say "    $o"; done
    fi
    say '计划动作（按顺序，固定 argv）：'
    for r in "${RULES[@]}"; do say "  ufw allow $r"; done
    say '  ufw default deny incoming'
    say '  ufw default allow outgoing'
    say '  ufw --force enable'
    say '回滚方式：本次新增的放行规则逐条 delete allow，默认策略恢复原值，若本次启用则 --force disable。'
    say '注意：仅命令失败可自动回滚；进程被强杀或断电时需人工恢复。'
}

ufw_confirm() {
    local answer
    printf '输入 "%s" 执行；其他输入取消且不修改系统：' "$1" >&2
    if ! IFS= read -r answer; then
        warn '未确认（EOF），已取消；系统未更改。'
        return 3
    fi
    if [[ $answer != "$1" ]]; then
        warn '未确认，已取消；系统未更改。'
        return 3
    fi
}

do_step() {
    say "  + $*"
    change "$@"
}

# --- 变更：只做已核验的最小动作，并记录可逆步骤 ---
ufw_apply_changes() {
    local status defaults inc outg r
    local -a existing=()
    ROLLBACK=()

    if ! status=$(status_text); then
        warn '阻断：无法读取当前 UFW 状态（未安装或不可用；本脚本不安装软件）。'
        return 2
    fi
    if ! defaults=$(defaults_of "$status"); then
        warn '阻断：无法解析当前 UFW 默认策略，不能保证回滚。'
        return 2
    fi
    BEFORE=$status
    read -r inc outg <<<"$defaults"
    mapfile -t existing < <(allowed_specs "$status")

    # UFW 按顺序匹配：已存在针对 SSH 端口的 DENY/REJECT/LIMIT 时，追加 allow
    # 不能保证不锁死或维持原限速策略；无法安全排序即阻断。
    for r in "${RULES[@]}"; do
        if conflict_hits "$r" "$status"; then
            warn "阻断：已存在针对 $r 的 DENY/REJECT/LIMIT 规则，无法保证 SSH 策略不被破坏"
            return 2
        fi
    done

    say '开始变更：'
    for r in "${RULES[@]}"; do
        if has_item "$r" ${existing[@]+"${existing[@]}"}; then
            say "  已存在规则，跳过（不纳入回滚）：$r"
            continue
        fi
        if ! do_step ufw allow "$r"; then
            warn "变更失败：ufw allow $r"
            return 1
        fi
        ROLLBACK+=("ufw delete allow $r")
    done

    if [[ $inc != deny ]]; then
        if ! do_step ufw default deny incoming; then
            warn '变更失败：ufw default deny incoming'
            return 1
        fi
        ROLLBACK+=("ufw default $inc incoming")
    fi
    if [[ $outg != allow ]]; then
        if ! do_step ufw default allow outgoing; then
            warn '变更失败：ufw default allow outgoing'
            return 1
        fi
        ROLLBACK+=("ufw default $outg outgoing")
    fi

    if ! status=$(status_text); then
        warn '变更后无法读回 UFW 状态'
        return 1
    fi
    for r in "${RULES[@]}"; do
        if ! has_item "$r" $(allowed_specs "$status"); then
            warn "读回校验失败：规则 $r 未生效"
            return 1
        fi
    done

    if ! is_active "$status"; then
        if ! do_step ufw --force enable; then
            warn '变更失败：ufw --force enable'
            return 1
        fi
        ROLLBACK+=("ufw --force disable")
    fi

    if ! status=$(status_text); then
        warn '启用后无法读回 UFW 状态'
        return 1
    fi
    if ! is_active "$status"; then
        warn '读回校验失败：UFW 未处于 active'
        return 1
    fi
    if ! defaults=$(defaults_of "$status"); then
        warn '读回校验失败：默认策略不可解析'
        return 1
    fi
    if [[ $defaults != 'deny allow' ]]; then
        warn "读回校验失败：默认策略为 $defaults（期望 deny incoming / allow outgoing）"
        return 1
    fi
    for r in "${RULES[@]}"; do
        if ! has_item "$r" $(allowed_specs "$status"); then
            warn "读回校验失败：规则 $r 未生效"
            return 1
        fi
        if conflict_hits "$r" "$status"; then
            warn "读回校验失败：规则 $r 同时存在 DENY/REJECT/LIMIT"
            return 1
        fi
    done
    return 0
}

ufw_rollback() {
    local i rc=0
    local -a argv=()
    for (( i=${#ROLLBACK[@]}-1; i>=0; i-- )); do
        read -r -a argv <<<"${ROLLBACK[i]}"
        if ! change "${argv[@]}"; then
            warn "回滚动作失败：${ROLLBACK[i]}"
            rc=1
        fi
    done
    return "$rc"
}

ufw_verify_restored() {
    local status defaults
    [[ -n $BEFORE ]] || return 1
    status=$(status_text) || return 1
    defaults=$(defaults_of "$status") || return 1
    [[ $defaults == "$(defaults_of "$BEFORE")" ]] || return 1
    [[ $(allowed_specs "$status") == "$(allowed_specs "$BEFORE")" ]] || return 1
    if is_active "$BEFORE"; then
        is_active "$status" || return 1
    else
        if is_active "$status"; then return 1; fi
    fi
    return 0
}

main() {
    local mode=dry rc spec r
    SSH_SPECS=()
    ALLOW_SPECS=()
    RULES=()
    REASONS=()
    ROLLBACK=()
    CONN_LINES=()
    OTHER_LINES=()
    BEFORE=''

    while (( $# )); do
        case $1 in
            --dry-run) mode=dry ;;
            # Refuse before any probe: no ss/systemctl/ufw call may happen here.
            --apply)
                warn '未执行：直接 --apply 不放行 UFW 变更。仅有手动实验入口 --experimental-apply（需本地 root 救援控制台与可核验证据，生产未放行）。'
                return 2 ;;
            --experimental-apply) mode=apply ;;
            --allow)
                if (( $# < 2 )); then
                    warn '--allow 缺少取值'
                    usage >&2
                    return 2
                fi
                if ! spec=$(normalize_spec "$2"); then
                    warn "无效的 --allow 取值：$2（需要 1-65535 或 1-65535/tcp|udp）"
                    return 2
                fi
                has_item "$spec" ${ALLOW_SPECS[@]+"${ALLOW_SPECS[@]}"} || ALLOW_SPECS+=("$spec")
                shift ;;
            -h|--help) usage; return 0 ;;
            *)
                warn "未知参数：$1"
                usage >&2
                return 2 ;;
        esac
        shift
    done

    if [[ $mode == apply ]]; then
        # Console identity is checked first so a non-interactive caller is refused
        # as "no console" (3) instead of being told it merely lacks root.
        if ! ufw_console; then
            return 3
        fi
        if ! ufw_root; then
            warn '阻断：需要 root；未执行。'
            return 2
        fi
    fi

    if ! collect_evidence; then
        warn '预检未通过，以下前提无法核验（fail-closed）：'
        for r in "${REASONS[@]}"; do warn "  - $r"; done
        if [[ $mode == apply ]]; then
            warn '未执行任何变更；系统未更改。'
            return 2
        fi
        say 'dry-run：仅预演，未执行、未修改系统。'
        return 0
    fi

    if ! plan_rules; then
        warn '放行计划无法成立（fail-closed）：'
        for r in "${REASONS[@]}"; do warn "  - $r"; done
        if [[ $mode == apply ]]; then
            warn '未执行任何变更；系统未更改。'
            return 2
        fi
        say 'dry-run：仅预演，未执行、未修改系统。'
        return 0
    fi

    if [[ $mode == apply ]]; then
        local status_pre
        if ! status_pre=$(status_text); then
            warn '阻断：无法读取 UFW 状态（未安装或不可用；本脚本不安装软件）。'
            return 2
        fi
        if ! defaults_of "$status_pre" >/dev/null; then
            warn '阻断：无法解析当前 UFW 默认策略，不能保证回滚。'
            return 2
        fi
        for r in "${RULES[@]}"; do
            if conflict_hits "$r" "$status_pre"; then
                warn "阻断：已存在针对 $r 的 DENY/REJECT/LIMIT 规则，无法保证 SSH 策略不被破坏"
                return 2
            fi
        done
        say "当前 UFW 状态：${status_pre%%$'\n'*}"
    fi

    ufw_preview
    if [[ $mode == dry ]]; then
        say 'dry-run：以上仅为计划；未执行、未修改系统。'
        return 0
    fi

    ufw_confirm "ALLOW ${RULES[*]}" || return 3

    # 确认与变更之间再次核验：监听端口、现有连接或规则计划变化则确认失效。
    local -a c_ssh=("${SSH_SPECS[@]}") c_conn=("${CONN_LINES[@]}") c_rules=("${RULES[@]}")
    if ! collect_evidence || ! plan_rules; then
        warn '确认后复核失败，确认已失效（fail-closed）：'
        for r in "${REASONS[@]}"; do warn "  - $r"; done
        warn '未执行任何变更；系统未更改。'
        return 2
    fi
    if [[ "${SSH_SPECS[*]}" != "${c_ssh[*]}" || "${CONN_LINES[*]}" != "${c_conn[*]}" || "${RULES[*]}" != "${c_rules[*]}" ]]; then
        warn '确认后 SSH 监听端口、现有连接或规则计划发生变化，确认已失效。'
        warn '未执行任何变更；请重新运行并确认新的计划。'
        return 2
    fi

    rc=0
    ufw_apply_changes || rc=$?
    if (( rc != 0 )); then
        if (( rc == 2 )); then
            warn '变更前预检阻断；系统未更改。'
            return 2
        fi
        if (( ${#ROLLBACK[@]} == 0 )); then
            warn '变更在发出任何动作前失败；系统未改变。'
            return 1
        fi
        warn '变更未完成，按已记录动作逆序回滚……'
        rc=0
        ufw_rollback || rc=1
        if (( rc == 0 )) && ufw_verify_restored; then
            warn '回滚已核验：默认策略与放行规则已恢复到变更前状态。'
            return 1
        fi
        warn '回滚未验证！请保留救援控制台，人工核对 ufw status verbose 与默认策略。'
        return 1
    fi

    say '已完成：默认拒绝入站、放行 SSH 与已声明端口、UFW 已启用并读回校验。'
    say '请保持救援控制台与当前 SSH 会话，另开会话验证登录后再关闭控制台。'
    return 0
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    rc=0
    main "$@" || rc=$?
    exit "$rc"
fi
