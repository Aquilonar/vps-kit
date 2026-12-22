#!/usr/bin/env bash
set -euo pipefail

# The caller supplies a hosts path only in local fixture tests.
change_name() (
    local hosts=$1 old=$2 new=$3 tmp static signature
    static=$(hostnamectl --static) || return 1
    [[ $static == "$old" ]] || { echo '静态名与运行名不同；请手动处理。' >&2; return 1; }
    [[ -f $hosts && ! -L $hosts ]] || return 1
    signature=$(stat -c '%d:%i:%s:%y:%z' "$hosts") || return 1
    tmp=$(mktemp -- "${hosts}.XXXXXX") || return 1
    local attempted=false staged_id
    finish_name() {
        local rc=$? current_id
        trap '' INT TERM
        trap - EXIT
        if ((rc != 0)) && $attempted; then
            current_id=$(stat -c '%d:%i' -- "$hosts") || current_id=unknown
            if [[ $current_id == "$staged_id" ]]; then
                echo 'hosts 已提交，保留新主机名。' >&2
            elif [[ $current_id == "${signature%%:*}:${original_inode}" ]]; then
                if [[ $(hostname) != "$old" || $(hostnamectl --static) != "$static" ]]; then
                    if hostnamectl set-hostname -- "$old" && [[ $(hostname) == "$old" && $(hostnamectl --static) == "$static" ]]; then
                        echo '已恢复原主机名。' >&2
                    else
                        printf '回滚未验证：检查 hostname、hostnamectl --static 和 %q；确认后用 hostnamectl set-hostname -- %q 恢复。\n' "$hosts" "$old" >&2
                    fi
                fi
            else
                echo 'hosts 身份不确定，未自动回滚。请核对 hostnamectl --static 与 hosts 映射。' >&2
            fi
        fi
        rm -f -- "$tmp"
        exit "$rc"
    }
    trap finish_name EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local original_inode
    IFS=: read -r _ original_inode _ <<< "$signature"
    staged_id=$(stat -c '%d:%i' -- "$tmp") || return 1
    cp --preserve=all -- "$hosts" "$tmp" || return 1
    awk -v n="$new" -v old="$old" '
      $1=="127.0.1.1" {
        if (++seen>1 || NF<2 || $2 ~ /^#/) exit 1
        if ($2!=old && $2!=n) {sub(/^[[:space:]]*127\.0\.1\.1[[:space:]]+/, "127.0.1.1 " n " "); print; next}
        sub(/^[[:space:]]*127\.0\.1\.1[[:space:]]+[^[:space:]#]+/, "127.0.1.1 " n)
      }
      {print}
      END {if(!seen) print "127.0.1.1",n}
    ' "$hosts" > "$tmp" || return 1
    awk -v old="$old" -v new="$new" '
      {sub(/#.*/, "")}
      $1=="127.0.1.1" && FILENAME==ARGV[1] {
        for(i=(($2==old || $2==new)?3:2);i<=NF;i++) alias[++n]=$i
      }
      $1=="127.0.1.1" && FILENAME==ARGV[2] {
        count++; if($2!=new || NF!=2+n) bad=1
        for(i=1;i<=n;i++) if($(i+2)!=alias[i]) bad=1
      }
      END{exit (count!=1 || bad)}
    ' "$hosts" "$tmp" || return 1
    attempted=true
    if hostnamectl set-hostname -- "$new" && [[ $(hostname) == "$new" && $(hostnamectl --static) == "$new" ]] &&
       [[ ! -L $hosts && $(stat -c '%d:%i:%s:%y:%z' "$hosts") == "$signature" ]] &&
       mv -T -- "$tmp" "$hosts"; then
        printf '已更新主机名及 hosts：%s\n' "$new"
    else
        echo '主机名事务未正常完成。' >&2
        return 1
    fi
)

hostname_prompt() {
    local old answer new
    old=$(hostname) || return 1
    printf '当前主机名 %q。修改？[y/N，q退出] ' "$old" >&2
    IFS= read -r answer || return 0
    [[ ${answer,,} == y ]] || return 0
    printf '新的单标签主机名（q取消）：' >&2
    IFS= read -r new || return 0
    [[ -n $new && ${new,,} != q ]] || return 0
    local LC_ALL=C
    [[ $new =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || { echo '无效主机名' >&2; return 1; }
    [[ $new != "$old" ]] || return 0
    change_name "$1" "$old" "$new"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    [[ -t 0 ]] || { echo '无交互终端：保持主机名、时区及 NTP 不变。' >&2; exit 3; }
    hostname_prompt /etc/hosts
fi
