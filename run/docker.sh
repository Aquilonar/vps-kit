#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
source "$root/lib/args.sh"
if ! parse_module_args run/docker.sh "$@"; then exit 2; fi
if [[ $MODE == dry ]]; then
    echo 'dry-run：只打印将安装的包与校验步骤；不安装、不建网络。'
    exit 0
fi
source "$(dirname -- "$0")/../lib/packages.sh"
# No legacy docker-compose fallback. Refuse when no Compose v2 candidate.
install_distro_packages docker.io docker-compose-v2
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_TLS_VERIFY DOCKER_CERT_PATH
systemctl start docker
systemctl is-active --quiet docker
/usr/bin/docker --host unix:///var/run/docker.sock info --format '{{.ServerVersion}}'
/usr/bin/docker compose version
read -r -p '新建本地 bridge 网络？输入名称（回车跳过）：' name || exit 0
[[ -n $name ]] || exit 0
[[ $name =~ ^[a-z][a-z0-9_-]{0,40}$ ]] || exit 2
localdocker=(/usr/bin/docker --host unix:///var/run/docker.sock)
names=$("${localdocker[@]}" network ls --format '{{.Name}}')
if grep -Fxq "$name" <<< "$names"; then echo '已有同名网络，不接管' >&2; exit 2; fi
read -r -p "创建 $name，子网由 daemon 选择？[y/N] " a && [[ ${a,,} == y ]] || exit 0
network_id=$("${localdocker[@]}" network create --driver bridge "$name")
if [[ ${network_id} =~ ^[0-9a-f]{64}$ ]] && [[ $("${localdocker[@]}" network inspect --format '{{.Name}}:{{.Driver}}' "$network_id") == "$name:bridge" ]]; then
    echo "已验证网络 $name"
else
    # 已经创建成功但校验失败：不清理就会留下一个“已有同名网络”，
    # 下次运行被自己的残留挡住，只能手动删。按 ID 精确回滚（不用名字，避免误删）。
    echo "创建后状态未验证；尝试按 ID 清理刚创建的网络。" >&2
    if [[ ${network_id} =~ ^[0-9a-f]{32}([0-9a-f]{32})?$ ]]; then
        if "${localdocker[@]}" network rm "$network_id" >/dev/null 2>&1; then
            echo "已清理网络 $network_id。" >&2
        else
            echo "清理失败：请手动执行 docker network rm $network_id" >&2
        fi
    else
        echo "无法确认新网络 ID（$network_id），未自动清理；请手动检查 docker network ls。" >&2
    fi
    exit 1
fi
