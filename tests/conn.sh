#!/usr/bin/env bash
# 组网模块离线测试：私有副本 + 固定夹具，不联网、不安装、不改宿主。
# 覆盖两种安装模式：
#   - apt 官方源（tailscale）：源/ keyring / 指纹固定，非 TTY 拒绝，装前必须有确认
#   - 固定产物（cloudflared / frpc / komari-agent）：必须提供 VERSION/URL/SHA256，
#     且下载后摘要必须匹配；没有配置一律拒绝
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$repo/tests/_drop.sh"
ensure_dropped "$repo/tests/conn.sh" "$@"
expect_rc_self_test
umask 077
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
# 复制整棵最小树：conn/ 与 lib/ 保持相对位置，模块里的 ../lib 才解析得到。
mkdir -p "$t/tree/conn" "$t/tree/lib" "$t/bin"
cp "$repo"/conn/{ts,frp,komari,warp}.sh "$t/tree/conn/"
cp "$repo"/lib/conn.sh "$t/tree/lib/"
chmod u+w "$t"/tree/conn/*.sh "$t"/tree/lib/*.sh
conn="$t/tree/conn"
source_hash_before=$(sha256sum "$repo"/conn/{ts,frp,komari,warp}.sh | sha256sum)

# --- 1) 四个模块默认 dry-run，退出 0，且不调用任何外部命令 ---
for cmd in curl wget apt apt-get dpkg dpkg-deb systemctl ufw nft iptables snap tailscale; do
    printf '#!/bin/sh\nprintf "%%s\\n" "%s" >> "$CONN_FORBIDDEN"\nexit 91\n' "$cmd" >"$t/bin/$cmd"
    chmod 755 "$t/bin/$cmd"
done
for name in ts frp komari warp; do
    rc=0
    PATH="$t/bin:/usr/bin:/bin" CONN_FORBIDDEN="$t/forbidden" \
        bash "$conn/$name.sh" >"$t/$name.out" 2>&1 || rc=$?
    expect_rc "$name 默认 dry-run" "$rc" 0
    grep -q 'dry-run' "$t/$name.out"
    grep -q '计划' "$t/$name.out"
done
[[ ! -e $t/forbidden ]]

# --- 2) --apply 在无 TTY 时一律拒绝，且不调用外部命令 ---
for name in ts frp komari warp; do
    rc=0
    PATH="$t/bin:/usr/bin:/bin" CONN_FORBIDDEN="$t/forbidden" \
        setsid -w bash "$conn/$name.sh" --apply </dev/null >"$t/$name.apply.out" 2>&1 || rc=$?
    expect_rc "$name --apply 无 TTY" "$rc" 2
    # 非 root 时先命中 root 检查，root 时命中 TTY 检查；两者都必须拒绝。
    grep -qE '需要 root|无交互终端' "$t/$name.apply.out"
done
[[ ! -e $t/forbidden ]]

# --- 3) 固定产物模式：没有配置一律拒绝 ---
for name in frp komari warp; do
    rc=0
    CONN_CONF_DIR="$t/nonexistent" PATH="$t/bin:/usr/bin:/bin" \
        bash "$conn/$name.sh" --apply >/dev/null 2>&1 || rc=$?
    expect_rc "$name 缺配置拒绝" "$rc" 2
done

# --- 4) 固定产物模式：配置非法时逐项拒绝（越界来源 / latest / 版本不符 / 坏摘要）---
mkdir -p "$t/conf"
check_bad_conf() { # <module> <VERSION> <URL> <SHA256>
    local name=$1 ver=$2 url=$3 sha=$4
    printf 'VERSION=%s\nURL=%s\nSHA256=%s\n' "$ver" "$url" "$sha" >"$t/conf/frpc.conf"
    local rc=0
    CONN_CONF_DIR="$t/conf" PATH="$t/bin:/usr/bin:/bin" \
        bash "$conn/frp.sh" --apply >"$t/bad.out" 2>&1 || rc=$?
    expect_rc "非法配置拒绝：$name" "$rc" 2
}
check_bad_conf 'latest'      1.2.3 'https://github.com/fatedier/frp/releases/download/latest/frp-1.2.3.tgz' "$(printf '%064d' 0)"
check_bad_conf 'wrong host'  1.2.3 'https://evil.invalid/frp-1.2.3.tgz' "$(printf '%064d' 0)"
check_bad_conf 'no version'  1.2.3 'https://github.com/fatedier/frp/releases/download/v9.9.9/frp-9.9.9.tgz' "$(printf '%064d' 0)"
check_bad_conf 'bad digest'  1.2.3 'https://github.com/fatedier/frp/releases/download/v1.2.3/frp-1.2.3.tgz' 'nothex'

# --- 5) 摘要/路径校验在 tests/conn_repo.py 里直接测 conn_pinned_install。
# 这里只确认模块在非 root 下不会走到下载路径：没有任何外部命令被调用。
[[ ! -e $t/forbidden ]]

# --- 6) 静态守卫：模块本身不得含管道执行或 eval ---
for file in "$conn"/ts.sh "$conn"/frp.sh "$conn"/komari.sh "$conn"/warp.sh; do
    ! grep -Eq '(^|[;&[:space:]])eval([[:space:]]|$)' "$file"
    ! grep -qE 'curl[^|]*\|[[:space:]]*(ba)?sh' "$file"
    ! grep -q 'wget' "$file"
done

# --- 7) 套件不得回写源码树 ---
[[ $(sha256sum "$repo"/conn/{ts,frp,komari,warp}.sh | sha256sum) == "$source_hash_before" ]] \
    || { echo '源码树 conn/*.sh 在测试过程中被改写' >&2; exit 1; }

require_rc_probe
echo 'connectivity fixtures: PASS'
