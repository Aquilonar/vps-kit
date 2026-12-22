#!/usr/bin/env bash
set -euo pipefail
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
    echo "创建后状态未验证；请检查网络 $name。" >&2; exit 1
fi
