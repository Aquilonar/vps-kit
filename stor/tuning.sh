#!/usr/bin/env bash
set -euo pipefail
old=$(sysctl -n vm.swappiness)
[[ $old =~ ^[0-9]+$ ]] || exit 1
echo "当前 swappiness=$old；仅修改运行值，不覆盖持久配置。"
[[ -t 0 ]] && read -r -p '新值 0–100（回车取消）：' val && [[ -n $val ]] || exit 0
[[ $val =~ ^(0|[1-9][0-9]?|100)$ ]] || exit 2
read -r -p '仅本次运行生效，继续？[y/N] ' a && [[ ${a,,} == y ]] || exit 0
if sysctl -w "vm.swappiness=$val" && [[ $(sysctl -n vm.swappiness) == "$val" ]]; then echo "已验证运行值：$val"
else
    echo '修改失败，尝试恢复原运行值。' >&2
    sysctl -w "vm.swappiness=$old" && [[ $(sysctl -n vm.swappiness) == "$old" ]] || echo '恢复未验证，请检查。' >&2
    exit 1
fi
