#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args stor/tuning.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印当前 swappiness 与将执行的动作；不修改运行值。'
    exit 0
fi
old=$(sysctl -n vm.swappiness)
[[ $old =~ ^[0-9]+$ ]] || exit 1
echo "当前 swappiness=$old；仅修改运行值，不覆盖持久配置。"
[[ -t 0 ]] || { echo '无交互终端，不执行。' >&2; exit 3; }
read -r -p '新值 0–100（回车取消）：' val || { echo 'EOF：取消' >&2; exit 3; }
[[ -n $val ]] || { echo '已取消；未修改。' >&2; exit 3; }
[[ $val =~ ^(0|[1-9][0-9]?|100)$ ]] || exit 2
read -r -p '仅本次运行生效，继续？[y/N] ' a || { echo 'EOF：取消' >&2; exit 3; }
[[ ${a,,} == y ]] || { echo '已取消；未修改。' >&2; exit 3; }
if sysctl -w "vm.swappiness=$val" && [[ $(sysctl -n vm.swappiness) == "$val" ]]; then echo "已验证运行值：$val"
else
    echo '修改失败，尝试恢复原运行值。' >&2
    sysctl -w "vm.swappiness=$old" && [[ $(sysctl -n vm.swappiness) == "$old" ]] || echo '恢复未验证，请检查。' >&2
    exit 1
fi
