#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/../lib/packages.sh"
. /etc/os-release
case "$ID:$VERSION_ID" in
    debian:12) packages=(locales) ;;
    ubuntu:24.04) packages=(locales language-pack-en language-pack-zh-hans) ;;
    *) echo '仅支持 Debian 12 / Ubuntu 24.04' >&2; exit 2 ;;
esac
install_distro_packages "${packages[@]}"
for name in en_US zh_CN; do
    if ! locale -a | grep -Fxi "$name.utf8" >/dev/null; then
        localedef -i "$name" -f UTF-8 "$name.UTF-8"
    fi
    locale -a | grep -Fxi "$name.utf8" >/dev/null
done
read -r -p '设置默认语言 en_US.UTF-8 / zh_CN.UTF-8？回车保持：' lang || exit 0
case $lang in '') exit 0 ;; en_US.UTF-8|zh_CN.UTF-8) ;; *) exit 2 ;; esac
read -r -p "写入 LANG=$lang？[y/N] " answer && [[ ${answer,,} == y ]] || exit 0
update-locale LANG="$lang"
grep -Ex "LANG=\"?${lang/./\\.}\"?" /etc/default/locale
