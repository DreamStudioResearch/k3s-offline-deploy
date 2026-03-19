#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

K3S_VERSION="${K3S_VERSION:-v1.34.5+k3s1}"
ARTIFACT_DIR="${ARTIFACT_DIR:-${ROOT_DIR}/artifacts/k3s-v1.34.5+k3s1}"

SSH_USER="${SSH_USER:-root}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/k3s_deploy}"
SSH_PORT="${SSH_PORT:-22}"

SERVER_IP="${SERVER_IP:-192.168.15.230}"
NEW_NODE_IP="${NEW_NODE_IP:-${1:-}}"

SSH_OPTS=(
  -i "${SSH_KEY}"
  -p "${SSH_PORT}"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=8
)

SCP_OPTS=(
  -i "${SSH_KEY}"
  -P "${SSH_PORT}"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=8
)

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "缺少命令: $1" >&2
    exit 1
  }
}

remote() {
  local ip="$1"
  shift
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"
}

usage() {
  cat <<EOF
用法:
  NEW_NODE_IP=192.168.15.160 [SERVER_IP=192.168.15.230] [SSH_KEY=~/.ssh/k3s_deploy] $0

示例:
  NEW_NODE_IP=192.168.15.160 SSH_KEY=~/.ssh/k3s_deploy SERVER_IP=192.168.15.230 $0
EOF
}

check_prereq() {
  require_cmd ssh
  require_cmd scp
  require_cmd sed

  [[ -n "${NEW_NODE_IP}" ]] || {
    usage
    exit 1
  }
  [[ -f "${SSH_KEY}" ]] || {
    echo "SSH 私钥不存在: ${SSH_KEY}" >&2
    exit 1
  }
  [[ -f "${ARTIFACT_DIR}/k3s-amd64" ]] || {
    echo "缺少离线文件: ${ARTIFACT_DIR}/k3s-amd64" >&2
    exit 1
  }
  [[ -f "${ARTIFACT_DIR}/k3s-install.sh" ]] || {
    echo "缺少离线文件: ${ARTIFACT_DIR}/k3s-install.sh" >&2
    exit 1
  }
}

prepare_local_configs() {
  REGISTRY_TMP="$(mktemp)"
  K3S_CFG_TMP="$(mktemp)"
  trap 'rm -f "${REGISTRY_TMP}" "${K3S_CFG_TMP}"' EXIT

  cat >"${REGISTRY_TMP}" <<'EOF'
mirrors:
  docker.io:
    endpoint:
      - "https://docker.1ms.run"
      - "https://dockerproxy.net"
      - "https://registry-1.docker.io"
  ghcr.io:
    endpoint:
      - "https://ghcr.m.daocloud.io"
      - "https://ghcr.io"
  quay.io:
    endpoint:
      - "https://quay.m.daocloud.io"
      - "https://quay.io"
  gcr.io:
    endpoint:
      - "https://gcr.m.daocloud.io"
      - "https://gcr.io"
  registry.k8s.io:
    endpoint:
      - "https://k8s.m.daocloud.io"
      - "https://registry.k8s.io"
EOF

  cat >"${K3S_CFG_TMP}" <<'EOF'
pause-image: docker.1ms.run/rancher/mirrored-pause:3.6
EOF
}

prepare_new_node() {
  echo "== 准备新节点 ${NEW_NODE_IP} =="
  scp "${SCP_OPTS[@]}" \
    "${ARTIFACT_DIR}/k3s-amd64" \
    "${ARTIFACT_DIR}/k3s-install.sh" \
    "${REGISTRY_TMP}" \
    "${K3S_CFG_TMP}" \
    "${SSH_USER}@${NEW_NODE_IP}:/tmp/"

  remote "${NEW_NODE_IP}" "set -e
    swapoff -a || true
    sed -ri '/\\sswap\\s/s/^#?/#/' /etc/fstab || true
    mkdir -p /etc/rancher/k3s
    install -m 755 /tmp/k3s-amd64 /usr/local/bin/k3s
    chmod 755 /tmp/k3s-install.sh
    install -m 644 /tmp/$(basename "${REGISTRY_TMP}") /etc/rancher/k3s/registries.yaml
    install -m 644 /tmp/$(basename "${K3S_CFG_TMP}") /etc/rancher/k3s/config.yaml
  "
}

join_cluster_as_agent() {
  echo "== 从 server 获取 token =="
  local token
  token="$(remote "${SERVER_IP}" "cat /var/lib/rancher/k3s/server/node-token")"

  echo "== 新节点加入集群（agent） =="
  remote "${NEW_NODE_IP}" "set -e
    K3S_URL='https://${SERVER_IP}:6443' \
    K3S_TOKEN='${token}' \
    INSTALL_K3S_SKIP_DOWNLOAD=true \
    INSTALL_K3S_VERSION='${K3S_VERSION}' \
    INSTALL_K3S_EXEC='agent --node-ip ${NEW_NODE_IP}' \
    sh /tmp/k3s-install.sh
    systemctl restart k3s-agent
    systemctl is-active k3s-agent >/dev/null
  "
}

wait_new_node_ready() {
  local node_name
  node_name="$(remote "${NEW_NODE_IP}" "hostnamectl --static 2>/dev/null || hostname")"
  echo "== 等待节点 Ready: ${node_name} (${NEW_NODE_IP}) =="

  local i output
  for i in $(seq 1 40); do
    output="$(remote "${SERVER_IP}" "/usr/local/bin/k3s kubectl get nodes -o wide --no-headers 2>/dev/null || true")"
    echo "  wait ${i}"
    if awk -v n="${node_name}" -v ip="${NEW_NODE_IP}" '$1==n && $2 ~ /^Ready/ {ok=1} $6==ip && $2 ~ /^Ready/ {ok=1} END{exit ok?0:1}' <<<"${output}"; then
      remote "${SERVER_IP}" "/usr/local/bin/k3s kubectl get nodes -o wide"
      return 0
    fi
    sleep 3
  done

  echo "新节点暂未 Ready，请检查日志：" >&2
  echo "  ssh -i ${SSH_KEY} ${SSH_USER}@${NEW_NODE_IP} 'journalctl -u k3s-agent -n 200 --no-pager'" >&2
  remote "${SERVER_IP}" "/usr/local/bin/k3s kubectl get nodes -o wide" || true
  exit 1
}

main() {
  check_prereq
  prepare_local_configs
  prepare_new_node
  join_cluster_as_agent
  wait_new_node_ready

  cat <<EOF

完成：新节点 ${NEW_NODE_IP} 已加入 k3s 集群（worker/agent）。
EOF
}

main "$@"
