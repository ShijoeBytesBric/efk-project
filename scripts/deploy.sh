#!/usr/bin/env bash
# Deploy the EFK stack to the local efk-observability Kind cluster.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ECK_VERSION="${ECK_VERSION:-3.6.0}"
CLUSTER_NAME="efk-search"
KIND_CLUSTER="efk-observability"
ES_URL="https://efk-search-es-http.logging.svc:19200"
TMP_DIR="$(mktemp -d)"
PF_PID=""

log() { printf '[deploy] %s\n' "$*"; }
fail() { printf '[deploy][ERROR] %s\n' "$*" >&2; exit 1; }
cleanup() {
  [[ -z "${PF_PID}" ]] || kill "${PF_PID}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT
require() { command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"; }

for cmd in kubectl curl jq openssl base64 docker kind; do require "$cmd"; done
context="$(kubectl config current-context)" || fail "No Kubernetes context selected"
[[ "${context}" == "kind-${KIND_CLUSTER}" ]] || fail "Expected context kind-${KIND_CLUSTER}, got ${context}. Select the local Kind cluster first."
kubectl cluster-info >/dev/null 2>&1 || fail "kubectl cannot reach the current cluster. Create/start your Kind cluster first."

# Keep waits bounded and print useful Kubernetes diagnostics on failure.
wait_for() {
  local namespace="$1" timeout="$2"
  shift 2
  log "Waiting in ${namespace} (timeout: ${timeout}): $*"
  if ! kubectl -n "${namespace}" "$@" --timeout="${timeout}"; then
    kubectl -n "${namespace}" get pods -o wide >&2 || true
    kubectl -n "${namespace}" get events --sort-by=.lastTimestamp >&2 || true
    fail "Readiness check failed in ${namespace}: $*"
  fi
}

install_eck() {
  log "Installing ECK ${ECK_VERSION}"
  kubectl apply -f "https://download.elastic.co/downloads/eck/${ECK_VERSION}/crds.yaml"
  kubectl apply -f "https://download.elastic.co/downloads/eck/${ECK_VERSION}/operator.yaml"
  wait_for elastic-system 300s rollout status statefulset/elastic-operator
}

deploy_core() {
  log "Deploying Elasticsearch"
  kubectl apply -k "${ROOT_DIR}/k8s/elasticsearch"
  wait_for logging 900s wait --for=jsonpath='{.status.phase}'=Ready "elasticsearch/${CLUSTER_NAME}"
  wait_for logging 900s wait --for=jsonpath='{.status.health}'=green "elasticsearch/${CLUSTER_NAME}"

  log "Deploying Kibana"
  kubectl apply -k "${ROOT_DIR}/k8s/kibana"
  wait_for logging 600s wait --for=jsonpath='{.status.health}'=green kibana/efk-kibana
}

start_es_tunnel() {
  log "Opening a temporary authenticated Elasticsearch port-forward"
  kubectl -n logging get secret "${CLUSTER_NAME}-es-http-certs-public" \
    -o jsonpath='{.data.ca\.crt}' | base64 --decode > "${TMP_DIR}/es-ca.crt"
  kubectl -n logging port-forward "svc/${CLUSTER_NAME}-es-http" 19200:9200 \
    >"${TMP_DIR}/port-forward.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    code="$(curl --silent --show-error --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" -o /dev/null -w '%{http_code}' "${ES_URL}" 2>/dev/null || true)"
    if [[ "${code}" == "200" || "${code}" == "401" ]]; then return; fi
    sleep 2
  done
  cat "${TMP_DIR}/port-forward.log" >&2 || true
  fail "Elasticsearch port-forward did not become ready"
}

configure_ingestion() {
  local elastic_password fluent_password role_payload user_payload
  elastic_password="$(kubectl -n logging get secret "${CLUSTER_NAME}-es-elastic-user" \
    -o jsonpath='{.data.elastic}' | base64 --decode)"
  [[ -n "${elastic_password}" ]] || fail "Could not read ECK-generated elastic password"
  fluent_password="$(openssl rand -hex 32)"

  log "Creating a dedicated Fluent Bit writer identity"
  role_payload='{"cluster":[],"indices":[{"names":["k8s-logs*"],"privileges":["create_doc","auto_configure","view_index_metadata"]}]}'
  user_payload="$(jq -n --arg password "${fluent_password}" \
    '{password:$password,roles:["fluent-bit-writer"],full_name:"Fluent Bit log collector"}')"

  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
    -u "elastic:${elastic_password}" -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_security/role/fluent-bit-writer" -d "${role_payload}" >/dev/null
  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
    -u "elastic:${elastic_password}" -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_security/user/fluent-bit" -d "${user_payload}" >/dev/null

  kubectl -n logging create secret generic fluent-bit-es-credentials \
    --from-literal=username=fluent-bit \
    --from-literal=password="${fluent_password}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  log "Applying ILM policy, index template and initial write-alias index"
  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
    -u "elastic:${elastic_password}" -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_ilm/policy/k8s-logs-policy" \
    --data-binary "@${ROOT_DIR}/k8s/ilm/policy.json" >/dev/null

  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
    -u "elastic:${elastic_password}" -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_index_template/k8s-logs-template" \
    -d '{"index_patterns":["k8s-logs-*"],"template":{"settings":{"index.lifecycle.name":"k8s-logs-policy","index.lifecycle.rollover_alias":"k8s-logs","number_of_shards":1,"number_of_replicas":1}}}' >/dev/null

  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
    -u "elastic:${elastic_password}" -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/k8s-logs-000001" \
    -d '{"aliases":{"k8s-logs":{"is_write_index":true}}}' >/dev/null || {
      # A pre-existing bootstrap index is expected on repeat deployments.
      curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19200:127.0.0.1 --cacert "${TMP_DIR}/es-ca.crt" \
        -u "elastic:${elastic_password}" "${ES_URL}/_alias/k8s-logs" >/dev/null || fail "Could not create or find the k8s-logs write alias"
    }
}

deploy_collectors_and_workloads() {
  log "Building application images and loading them into Kind"
  docker build -t efk-api:dev "${ROOT_DIR}/apps/api"
  docker build -t efk-worker:dev "${ROOT_DIR}/apps/worker"
  kind load docker-image efk-api:dev efk-worker:dev --name "${KIND_CLUSTER}"

  log "Deploying Fluent Bit and its minimal RBAC"
  kubectl apply -k "${ROOT_DIR}/k8s/fluent-bit"
  wait_for logging 300s rollout status daemonset/fluent-bit

  log "Deploying the API and background worker workloads"
  kubectl apply -k "${ROOT_DIR}/k8s/apps"
  wait_for apps 180s rollout status deployment/api
  wait_for apps 180s rollout status deployment/worker
}

apply_security() {
  log "Applying Elasticsearch ingress policy and disruption budget"
  kubectl apply -k "${ROOT_DIR}/k8s/security"
}

log "Starting EFK deployment on ${context}"
kubectl apply -k "${ROOT_DIR}/k8s/namespaces"
install_eck
deploy_core
start_es_tunnel
configure_ingestion
deploy_collectors_and_workloads
apply_security

log "Deployment completed. Credentials are stored in Kubernetes Secrets."
printf '\nElasticsearch: kubectl -n logging port-forward svc/efk-search-es-http 9200:9200\n'
printf 'Kibana:        kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601\n'
printf 'API:           kubectl -n apps port-forward svc/api 8080:80\n'
printf 'Verify:        ./scripts/verify.sh\n'
printf 'Generate:      ./scripts/generate-logs.sh 60\n'
printf '\nRetrieve the Kibana login password with:\n'
printf "kubectl -n logging get secret efk-search-es-elastic-user -o jsonpath='{.data.elastic}' | base64 --decode; echo\n"
