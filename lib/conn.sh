#!/usr/bin/env bash
# 组网模块的共用安装器。两种模式，都 fail-closed：
#
#   1) apt 官方源：来源 URL、Signed-By keyring、指纹全部固定，装完后用 dpkg 状态核验。
#   2) 固定产物：版本、URL、SHA-256 由运维提供（/etc/vps-kit/conn/<name>.conf），
#      下载后必须摘要匹配才安装；不执行任何远程脚本。
#
# 两种模式都不接受“latest”、不接受无摘要资产、不接受管道执行。
set -uo pipefail

# 允许测试/打包覆盖：未设置时用真实路径。
CONN_CONF_DIR=${CONN_CONF_DIR:-/etc/vps-kit/conn}

conn_die() { printf '%s\n' "$*" >&2; exit 2; }
conn_say() { printf '%s\n' "$*"; }

# --- 模式 1：apt 官方源 ---
# conn_repo_install <name> <keyring> <fingerprint> <url> <suite> <component> <package>...
conn_repo_install() {
    local name=$1 keyring=$2 fpr=$3 url=$4 suite=$5 component=$6; shift 6
    local -a packages=("$@")
    local list=/etc/apt/sources.list.d/vpskit-$name.list
    local line="deb [signed-by=$keyring] $url $suite $component"

    [[ -f $keyring && ! -L $keyring ]] || conn_die "缺少 $name 的 keyring：$keyring；未做任何修改"
    # 只比第一行指纹是不够的：gpg 会为每把 key（含子钥）输出多行 fpr，
    # keyring 里多塞一把 key 时 head -n1 仍然匹配，signed-by 的信任集合就被悄悄扩大。
    # 这里要求恰好一把 key，且该 key 的主指纹完全等于期望值。
    local count got out gpg_rc=0
    out=$(gpg --no-default-keyring --keyring "$keyring" --with-colons --fixed-list-mode --list-keys 2>/dev/null) || gpg_rc=$?
    (( gpg_rc == 0 )) || conn_die "无法读取 $name keyring 指纹（gpg 退出 $gpg_rc）；未做任何修改"
    read -r count got < <(
        awk -F: '
            $1 == "pub" { n++; next }
            $1 == "fpr" && n == 1 && !p { p = $10 }
            END { printf "%d %s\n", n + 0, (p == "" ? "-" : p) }' <<<"$out")
    [[ -n ${count:-} && $count =~ ^[0-9]+$ ]] || conn_die "无法读取 $name keyring 指纹；未做任何修改"
    (( count == 1 )) || conn_die "$name keyring 含 $count 把 key（期望恰好 1 把）；未做任何修改"
    [[ $got == "$fpr" ]] || conn_die "$name keyring 指纹不匹配（期望 $fpr，实际 $got）；未做任何修改"

    if [[ -e $list && ! -L $list ]]; then
        [[ $(cat "$list") == "$line" ]] || conn_die "$list 已存在且内容不同；拒绝覆盖，请手动核对"
    elif [[ -L $list ]]; then
        conn_die "$list 是符号链接；拒绝修改"
    else
        printf '%s\n' "$line" >"$list"
        chmod 644 "$list"
    fi

    conn_say "刷新 APT 索引…"
    apt-get update -o APT::Update::Error-Mode=any || conn_die "apt-get update 失败；已写入的源保留，请手动检查"

    conn_say "安装 ${packages[*]} …"
    apt-get install -y --no-install-recommends --no-remove "${packages[@]}" ||
        conn_die "安装失败；源文件保留在 $list，可重试或手动处理"

    local pkg missing=()
    for pkg in "${packages[@]}"; do
        [[ $(dpkg-query -W -f='${db:Status-Status}' -- "$pkg" 2>/dev/null) == installed ]] || missing+=("$pkg")
    done
    ((${#missing[@]} == 0)) || conn_die "安装后未核验到：${missing[*]}"
    conn_say "已安装并核验：${packages[*]}"
}

# --- 模式 2：固定产物 ---
# conn_conf_get <file> <key>：从 KEY=VALUE 配置读取，只接受单行、无引号、无空白边界。
conn_conf_get() {
    local file=$1 key=$2 value
    [[ -f $file && ! -L $file ]] || return 1
    value=$(sed -n "s/^$key=//p" "$file" | head -n1)
    [[ -n $value ]] || return 1
    [[ $value =~ ^[A-Za-z0-9._:/+~-]+$ ]] || return 1
    printf '%s\n' "$value"
}

# conn_pinned_install <name> <expected-prefix> <dest-path> <verify-cmd> [args...]
conn_pinned_install() {
    local name=$1 prefix=$2 dest=$3 verify=$4; shift 4
    local conf=$CONN_CONF_DIR/$name.conf
    local version url sha tmp

    version=$(conn_conf_get "$conf" VERSION) || conn_die "缺少 $conf 的 VERSION；未做任何修改"
    url=$(conn_conf_get "$conf" URL) || conn_die "缺少 $conf 的 URL；未做任何修改"
    sha=$(conn_conf_get "$conf" SHA256) || conn_die "缺少 $conf 的 SHA256；未做任何修改"

    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]] || conn_die "VERSION 格式不合法：$version"
    [[ $url == "$prefix"* ]] || conn_die "URL 不在允许的来源前缀内：$prefix"
    [[ $url == *"$version"* ]] || conn_die "URL 不含声明的版本号 $version"
    [[ $url != *..* && $url != */latest/* ]] || conn_die "拒绝 latest 或含 .. 的 URL"
    [[ $sha =~ ^[[:xdigit:]]{64}$ ]] || conn_die "SHA256 必须是 64 位十六进制"

    tmp=$(mktemp) || conn_die "无法创建临时文件"
    # shellcheck disable=SC2064
    trap "rm -f -- '$tmp'" EXIT

    conn_say "下载 $name $version …"
    curl --fail --silent --show-error --location \
         --proto '=https' --proto-redir '=https' --tlsv1.2 --max-redirs 3 \
         --output "$tmp" "$url" || conn_die "下载失败：$url"

    local actual
    actual=$(sha256sum -- "$tmp" | cut -d' ' -f1)
    [[ $actual == "$sha" ]] || conn_die "摘要不匹配（期望 $sha，实际 $actual）；未安装"

    conn_say "摘要已核验，安装到 $dest …"
    # verify 是对最终路径做检查（可能是 `--version` 之类的调用），所以必须先落到 $dest。
    # 但核验失败时不能把一个未通过验证的 0755 可执行文件留在系统上：
    # 备份旧文件，失败就恢复；原本没有旧文件就删除。
    local had_old=false
    if [[ -e $dest ]]; then
        had_old=true
        cp -a -- "$dest" "$dest.vpskit-bak" || conn_die "无法备份 $dest；未安装"
    fi
    if ! install -m 0755 -- "$tmp" "$dest"; then
        $had_old && mv -f -- "$dest.vpskit-bak" "$dest"
        conn_die "安装到 $dest 失败"
    fi
    if ! "$verify" "$@"; then
        if $had_old; then
            mv -f -- "$dest.vpskit-bak" "$dest"
            conn_die "安装后核验失败：$dest；已恢复原文件"
        fi
        rm -f -- "$dest"
        conn_die "安装后核验失败：$dest；已删除未通过验证的文件"
    fi
    rm -f -- "$dest.vpskit-bak"
    conn_say "已安装并核验：$dest ($version)"
}

conn_conf_template() {
    local name=$1 prefix=$2
    printf '# %s 固定产物配置；由运维审核后填写。\n' "$name"
    printf '# VERSION=1.2.3\n'
    printf '# URL=%s/...\n' "$prefix"
    printf '# SHA256=<64 位十六进制>\n'
}
