#!/usr/bin/env bash
set -euo pipefail

CONN_PRODUCT='frp'
CONN_TRUSTED_PREFIX='https://github.com/fatedier/frp/releases/download/'
# The upstream project is identifiable, but no release asset is locked here.
CONN_PINNED_VERSION=''
CONN_PINNED_URL=''
CONN_PINNED_SHA256=''
CONN_BLOCK_REASON='阻塞：FRP 上游仓库可识别，但尚未审核固定版本、目标平台发行物及其 SHA-256；不接受 latest、安装脚本或无摘要资产。'

conn_validate_release_lock() {
    [[ -n $CONN_TRUSTED_PREFIX && -n $CONN_PINNED_VERSION && -n $CONN_PINNED_URL && -n $CONN_PINNED_SHA256 ]] || return 1
    [[ $CONN_PINNED_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+([._+-][A-Za-z0-9.-]+)?$ ]] || return 1
    [[ $CONN_PINNED_URL == "$CONN_TRUSTED_PREFIX"* && $CONN_PINNED_URL == *"$CONN_PINNED_VERSION"* ]] || return 1
    [[ $CONN_PINNED_URL =~ ^https://[A-Za-z0-9._/-]+$ ]] || return 1
    [[ $CONN_PINNED_URL != *..* && $CONN_PINNED_URL != */latest/* ]] || return 1
    [[ $CONN_PINNED_SHA256 =~ ^[[:xdigit:]]{64}$ ]] || return 1
}

# 下载路径未实现：接入需先固定来源 + SHA-256 + 执行门，并重新验收。
# 原先这里只构造 curl argv 而从不执行，属死代码，已删除；模块内不再含 curl 字面量。

conn_verify_download() {
    local file=${1-} result actual
    conn_validate_release_lock || return 2
    [[ -n $file && -f $file && ! -L $file ]] || return 2
    result=$(/usr/bin/sha256sum -- "$file") || return 2
    actual=${result%% *}
    [[ $actual == "$CONN_PINNED_SHA256" ]]
}

conn_main() {
    case ${1-} in
        ''|--dry-run) ;;
        --help|-h) echo '用法：bash conn/frp.sh [--dry-run|--apply]（默认仅预演）'; return 0 ;;
        --apply) echo '阻塞：该模块没有获准的安装/apply 路径；未下载、未安装、未更改系统。' >&2; return 2 ;;
        *) echo '用法：bash conn/frp.sh [--dry-run|--apply]' >&2; return 2 ;;
    esac
    echo "dry-run：$CONN_PRODUCT 安装路径仅在固定来源、版本与 SHA-256 全部审核后才可计划；当前不下载、不安装。"
    if conn_validate_release_lock; then
        printf '已锁定候选：%s %s %s（仅计划；下载未实现）\n' "$CONN_PRODUCT" "$CONN_PINNED_VERSION" "$CONN_PINNED_SHA256"
        return 0
    fi
    echo "$CONN_BLOCK_REASON" >&2
    return 2
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then conn_main "$@"; fi
