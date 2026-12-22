#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source base/system.sh
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
hostname() { cat "$t/name"; }
hostnamectl() {
    if [[ $1 == --static ]]; then hostname; return; fi
    [[ $1 == set-hostname && $2 == -- ]] || return 1
    [[ $3 != fail ]] || return 1
    printf '%s\n' "$3" > "$t/name"
    [[ $3 != partial ]]
}
for name in localhost node invalid_name; do
    echo "$name" > "$t/name"
    for input in '' q n; do
        hostname_prompt "$t/missing" <<< "$input"
        [[ $(hostname) == "$name" && ! -e $t/missing ]]
    done
    hostname_prompt "$t/missing" </dev/null
done
echo '127.0.0.1 localhost' > "$t/hosts"
for name in 'bad/input' fail partial; do
    if hostname_prompt "$t/hosts" <<< $'y\n'"$name"; then exit 1; fi
    [[ $(hostname) == invalid_name && $(<"$t/hosts") == '127.0.0.1 localhost' ]]
done
hostname_prompt "$t/hosts" <<< $'y\nnode'
grep -Fxq '127.0.1.1 node' "$t/hosts"
[[ $(hostname) == node ]]
echo '127.0.1.1 existing alias # local' > "$t/hosts"
change_name "$t/hosts" node next
grep -Fxq '127.0.1.1 next existing alias # local' "$t/hosts"
echo '127.0.1.1 duplicate' >> "$t/hosts"
if change_name "$t/hosts" next bad; then exit 1; fi
echo node > "$t/name"
echo '127.0.1.1 node' > "$t/hosts"
mv() { return 1; }
if hostname_prompt "$t/hosts" <<< $'y\nother'; then exit 1; fi
[[ $(hostname) == node ]]
for signal in TERM INT; do
    for interrupt in setter before after restore_fail; do
        echo old > "$t/name"
        echo '127.0.1.1 old alias' > "$t/hosts"
        hostnamectl() {
            if [[ $1 == --static ]]; then hostname; return; fi
            if [[ $interrupt == restore_fail && $3 == old ]]; then return 1; fi
            echo "$3" > "$t/name"
            if [[ $3 == new && ( $interrupt == setter || $interrupt == restore_fail ) ]]; then kill -s "$signal" "$BASHPID"; fi
        }
        mv() {
            if [[ $interrupt == before ]]; then kill -s "$signal" "$BASHPID"; fi
            command mv "$@"
            if [[ $interrupt == after ]]; then kill -s "$signal" "$BASHPID"; fi
        }
        rc=0; change_name "$t/hosts" old new >"$t/out" 2>&1 || rc=$?
        if [[ $signal == INT ]]; then [[ $rc == 130 ]]; else [[ $rc == 143 ]]; fi
        case $interrupt in
            after) [[ $(hostname) == new && $(<"$t/hosts") == '127.0.1.1 new alias' ]] ;;
            restore_fail) [[ $(hostname) == new && $(<"$t/hosts") == '127.0.1.1 old alias' ]]; grep -q '回滚未验证' "$t/out" ;;
            *) [[ $(hostname) == old && $(<"$t/hosts") == '127.0.1.1 old alias' ]] ;;
        esac
    done
done
# 无交互终端 = 未执行，必须返回 3（不能返回 0 让调用方以为改过了）。
rc=0
bash base/system.sh </dev/null >"$t/out" 2>&1 || rc=$?
[[ $rc == 3 ]] || { cat "$t/out" >&2; echo "base/system.sh 无终端应返回 3，实际 $rc" >&2; exit 1; }
grep -q '无交互终端' "$t/out"
echo 'hostname fixture: PASS'
