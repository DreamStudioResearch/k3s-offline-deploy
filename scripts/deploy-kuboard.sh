#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

KUBECONFIG_PATH="${KUBECONFIG_PATH:-${ROOT_DIR}/kubeconfig-k3s.yaml}"
KUBOARD_MANIFEST="${KUBOARD_MANIFEST:-${ROOT_DIR}/artifacts/kuboard-v3/kuboard-v3-upstream.yaml}"
CONTROL_PLANE_NODE="${CONTROL_PLANE_NODE:-k8s-node-1}"
KUBOARD_NODEPORT="${KUBOARD_NODEPORT:-30080}"

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "missing command: $1" >&2
    exit 1
  }
}

kubectl_safe() {
  KUBECONFIG="${KUBECONFIG_PATH}" kubectl "$@"
}

patch_pull_policy_if_exists() {
  local kind="$1"
  local name="$2"
  kubectl_safe -n kuboard get "${kind}" "${name}" >/dev/null 2>&1 || return 0
  kubectl_safe -n kuboard patch "${kind}" "${name}" --type='json' \
    -p='[{"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"IfNotPresent"}]' \
    >/dev/null
}

set_image_if_exists() {
  local kind="$1"
  local name="$2"
  local image="$3"
  kubectl_safe -n kuboard get "${kind}" "${name}" >/dev/null 2>&1 || return 0
  kubectl_safe -n kuboard set image "${kind}/${name}" "${name#kuboard-}=${image}" >/dev/null 2>&1 || true
}

main() {
  require_cmd kubectl
  [[ -f "${KUBECONFIG_PATH}" ]] || {
    echo "kubeconfig not found: ${KUBECONFIG_PATH}" >&2
    exit 1
  }
  [[ -f "${KUBOARD_MANIFEST}" ]] || {
    echo "kuboard manifest not found: ${KUBOARD_MANIFEST}" >&2
    exit 1
  }

  echo "== apply kuboard manifest =="
  kubectl_safe apply -f "${KUBOARD_MANIFEST}"

  echo "== label control-plane node for kuboard v3 compatibility =="
  kubectl_safe label node "${CONTROL_PLANE_NODE}" node-role.kubernetes.io/master=true --overwrite

  echo "== switch kuboard images to docker.1ms.run =="
  kubectl_safe -n kuboard set image deployment/kuboard-v3 kuboard=docker.1ms.run/eipwork/kuboard:v3
  kubectl_safe -n kuboard set image daemonset/kuboard-etcd etcd=docker.1ms.run/eipwork/etcd-host:3.4.16-2

  patch_pull_policy_if_exists deployment kuboard-v3
  patch_pull_policy_if_exists daemonset kuboard-etcd

  echo "== wait core workloads =="
  kubectl_safe -n kuboard rollout status daemonset/kuboard-etcd --timeout=10m
  kubectl_safe -n kuboard rollout status deployment/kuboard-v3 --timeout=10m

  echo "== wait kuboard-agent deployments to appear =="
  for _ in $(seq 1 40); do
    if kubectl_safe -n kuboard get deploy kuboard-agent kuboard-agent-2 >/dev/null 2>&1; then
      break
    fi
    sleep 3
  done

  kubectl_safe -n kuboard get deploy kuboard-agent >/dev/null 2>&1 && \
    kubectl_safe -n kuboard set image deployment/kuboard-agent kuboard-agent=docker.1ms.run/eipwork/kuboard-agent:v3
  kubectl_safe -n kuboard get deploy kuboard-agent-2 >/dev/null 2>&1 && \
    kubectl_safe -n kuboard set image deployment/kuboard-agent-2 kuboard-agent=docker.1ms.run/eipwork/kuboard-agent:v3

  patch_pull_policy_if_exists deployment kuboard-agent
  patch_pull_policy_if_exists deployment kuboard-agent-2

  kubectl_safe -n kuboard rollout status deployment/kuboard-agent --timeout=10m || true
  kubectl_safe -n kuboard rollout status deployment/kuboard-agent-2 --timeout=10m || true

  echo "== current kuboard status =="
  kubectl_safe -n kuboard get deploy,svc,pod -o wide

  local server_url api_host url
  server_url="$(kubectl_safe config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
  api_host="$(sed -E 's#https?://([^:/]+).*#\1#' <<<"${server_url}")"
  url="http://${api_host}:${KUBOARD_NODEPORT}"

  echo
  echo "Kuboard URL: ${url}"
  echo "Default user: admin"
  echo "Default pass: Kuboard123"
  echo
  echo "Version endpoint:"
  echo "  ${url}/kuboard-resources/version.json"
}

main "$@"
