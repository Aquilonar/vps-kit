#!/usr/bin/env bash
set -euo pipefail
echo '仅处理已归档的本机 journal；不截断当前日志，不删除临时目录或用户文件。'
journalctl --disk-usage
journalctl --header --no-pager | grep -E '^ *File [Pp]ath:' || { echo '无法列出 journal 文件，取消。' >&2; exit 1; }
[[ -t 0 ]] && read -r -p '清理超过 7 天的归档 journal？[y/N] ' a && [[ ${a,,} == y ]] || exit 0
journalctl --vacuum-time=7d
journalctl --disk-usage
