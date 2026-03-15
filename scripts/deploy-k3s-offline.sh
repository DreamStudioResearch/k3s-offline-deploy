#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

K3S_VERSION="${K3S_VERSION:-v1.34.5+k3s1}"
ARTIFACT_DIR="${ARTIFACT_DIR:-${ROOT_DIR}/artifacts/k3s-v1.34.5+k3s1}"

SSH_USER="${SSH_USER:-root}"
SSH_KEY="${SSH_KEY:-/tmp/k3s_cluster_key}"
SSH_PORT="${SSH_PORT:-22}"

SERVER_IP="${SERVER_IP:-192.168.15.230}"
AGENT_IPS="${AGENT_IPS:-192.168.15.117 192.168.15.150}"
KUBECONFIG_OUT="${KUBECONFIG_OUT:-${ROOT_DIR}/kubeconfig-k3s.yaml}"

SSH_OPTS=(
  -i "${SSH_KEY}"
  -p "${SSH_PORT}"
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=8
)

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing command: $1" >&2
    exit 1
  }
}

remote() {
  local ip="$1"
  shift
  ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" "$@"
}

copy_to_node() {
  local ip="$1"
  shift
  scp "${SSH_OPTS[@]}" "$@" "${SSH_USER}@${ip}:/tmp/"
}

check_prereq() {
  require_cmd ssh
  require_cmd scp
  require_cmd sed
  [[ -f "${SSH_KEY}" ]] || {
    echo "ssh key not found: ${SSH_KEY}" >&2
    exit 1
  }
  [[ -f "${ARTIFACT_DIR}/k3s-amd64" ]] || {
    echo "missing artifact: ${ARTIFACT_DIR}/k3s-amd64" >&2
    exit 1
  }
  [[ -f "${ARTIFACT_DIR}/k3s-install.sh" ]] || {
    echo "missing artifact: ${ARTIFACT_DIR}/k3s-install.sh" >&2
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

prepare_node() {
  local ip="$1"
  echo "== prepare ${ip} =="
  copy_to_node "${ip}" \
    "${ARTIFACT_DIR}/k3s-amd64" \
    "${ARTIFACT_DIR}/k3s-install.sh" \
    "${REGISTRY_TMP}" \
    "${K3S_CFG_TMP}"

  remote "${ip}" "set -e
    swapoff -a || true
    sed -ri '/\\sswap\\s/s/^#?/#/' /etc/fstab || true
    mkdir -p /etc/rancher/k3s
    install -m 755 /tmp/k3s-amd64 /usr/local/bin/k3s
    install -m 755 /tmp/k3s-install.sh /tmp/k3s-install.sh
    install -m 644 /tmp/$(basename "${REGISTRY_TMP}") /etc/rancher/k3s/registries.yaml
    install -m 644 /tmp/$(basename "${K3S_CFG_TMP}") /etc/rancher/k3s/config.yaml
  "
}

install_server() {
  echo "== install server ${SERVER_IP} =="
  remote "${SERVER_IP}" "set -e
    INSTALL_K3S_SKIP_DOWNLOAD=true \
    INSTALL_K3S_VERSION='${K3S_VERSION}' \
    INSTALL_K3S_EXEC='server --write-kubeconfig-mode 644 --node-ip ${SERVER_IP} --tls-san ${SERVER_IP}' \
    sh /tmp/k3s-install.sh
    systemctl restart k3s
    systemctl is-active k3s >/dev/null
  "
}

install_agents() {
  local token="$1"
  local ip
  for ip in ${AGENT_IPS}; do
    echo "== install agent ${ip} =="
    remote "${ip}" "set -e
      K3S_URL='https://${SERVER_IP}:6443' \
      K3S_TOKEN='${token}' \
      INSTALL_K3S_SKIP_DOWNLOAD=true \
      INSTALL_K3S_VERSION='${K3S_VERSION}' \
      INSTALL_K3S_EXEC='agent --node-ip ${ip}' \
      sh /tmp/k3s-install.sh
      systemctl restart k3s-agent
      systemctl is-active k3s-agent >/dev/null
    "
  done
}

wait_nodes_ready() {
  local expected
  expected=$((1 + $(wc -w <<<"${AGENT_IPS}")))

  echo "== wait nodes ready =="
  local i output ready total
  for i in $(seq 1 40); do
    output="$(remote "${SERVER_IP}" "/usr/local/bin/k3s kubectl get nodes --no-headers 2>/dev/null || true")"
    ready="$(awk 'BEGIN{c=0} {if ($2 ~ /^Ready/) c++} END{print c+0}' <<<"${output}")"
    total="$(awk 'BEGIN{c=0} NF{c++} END{print c+0}' <<<"${output}")"
    echo "  wait ${i}: ready=${ready}/${expected}, total=${total}"
    if [[ "${ready}" -ge "${expected}" ]]; then
      break
    fi
    sleep 3
  done

  remote "${SERVER_IP}" "/usr/local/bin/k3s kubectl get nodes -o wide"
}

fetch_kubeconfig() {
  echo "== fetch kubeconfig =="
  scp "${SSH_OPTS[@]}" "${SSH_USER}@${SERVER_IP}:/etc/rancher/k3s/k3s.yaml" "${KUBECONFIG_OUT}"
  local tmp
  tmp="$(mktemp)"
  sed "s/127.0.0.1/${SERVER_IP}/g" "${KUBECONFIG_OUT}" >"${tmp}"
  mv "${tmp}" "${KUBECONFIG_OUT}"
  chmod 600 "${KUBECONFIG_OUT}"
}

main() {
  check_prereq
  prepare_local_configs

  prepare_node "${SERVER_IP}"
  local ip
  for ip in ${AGENT_IPS}; do
    prepare_node "${ip}"
  done

  install_server
  local token
  token="$(remote "${SERVER_IP}" "cat /var/lib/rancher/k3s/server/node-token")"
  install_agents "${token}"
  wait_nodes_ready
  fetch_kubeconfig

  cat <<EOF

Done.
KUBECONFIG: ${KUBECONFIG_OUT}
Use:
  export KUBECONFIG='${KUBECONFIG_OUT}'
  kubectl get nodes -o wide
EOF
}

main "$@"
