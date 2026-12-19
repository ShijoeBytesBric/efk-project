#!/usr/bin/env bash
# Controlled maintenance experiment: drain one worker while API requests continue.
# This measures workload recovery and verifies that new logs reach Elasticsearch.
set -euo pipefail

NODE="${1:-}"
ES_URL="https://efk-search-es-http.logging.svc:19202"
TMP_DIR="$(mktemp -d)"
ES_PID=""
API_PID=""
LOAD_PID=""
DRAIN_STARTED=0

log() { printf '[chaos] %s\n' "$*"; }
cleanup() {
  if (( DRAIN_STARTED )); then kubectl uncordon "$NODE" >/dev/null 2>&1 || true; fi
  [[ -z "${LOAD_PID}" ]] || kill "${LOAD_PID}" 2>/dev/null || true
  [[ -z "${API_PID}" ]] || kill "${API_PID}" 2>/dev/null || true
  [[ -z "${ES_PID}" ]] || kill "${ES_PID}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

for cmd in kubectl curl jq base64; do command -v "$cmd" >/dev/null 2>&1 || { echo "Missing command: $cmd" >&2; exit 2; }; done
if [[ -z "${NODE}" ]]; then
  NODE="$(kubectl get nodes -o json | jq -r '.items[] | select((.metadata.labels | has("node-role.kubernetes.io/control-plane")) | not) | .metadata.name' | head -n1)"
fi
[[ -n "${NODE}" ]] || { echo "No worker node found; pass a node name explicitly." >&2; exit 1; }
kubectl get node "${NODE}" >/dev/null
log "Target worker: ${NODE}"

PASSWORD="$(kubectl -n logging get secret efk-search-es-elastic-user -o jsonpath='{.data.elastic}' | base64 --decode)"
kubectl -n logging get secret efk-search-es-http-certs-public -o jsonpath='{.data.ca\.crt}' | base64 --decode > "${TMP_DIR}/ca.crt"
kubectl -n logging port-forward svc/efk-search-es-http 19202:9200 >"${TMP_DIR}/es-pf.log" 2>&1 & ES_PID=$!
kubectl -n apps port-forward svc/api 18082:80 >"${TMP_DIR}/api-pf.log" 2>&1 & API_PID=$!
for _ in $(seq 1 30); do
  curl --silent --resolve efk-search-es-http.logging.svc:19202:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${PASSWORD}" "${ES_URL}/_cluster/health" >/dev/null 2>&1 && \
    curl --silent --fail http://127.0.0.1:18082/health >/dev/null 2>&1 && break
  sleep 1
done

count_logs() {
  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19202:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${PASSWORD}" \
    "${ES_URL}/k8s-logs/_count" | jq -r '.count // 0'
}
BASELINE="$(count_logs)"
log "Baseline indexed log documents: ${BASELINE}"

# Keep generating real API traffic throughout the maintenance operation.
(
  while true; do
    curl --silent --output /dev/null http://127.0.0.1:18082/chaos-test || true
    sleep 0.5
  done
) & LOAD_PID=$!

log "Cordoning and draining ${NODE}"
DRAIN_STARTED=1
kubectl cordon "${NODE}"
kubectl drain "${NODE}" --ignore-daemonsets --delete-emptydir-data --grace-period=30 --timeout=300s

log "Uncordoning ${NODE}"
kubectl uncordon "${NODE}"
DRAIN_STARTED=0

log "Waiting for API and worker deployments to recover"
kubectl -n apps rollout status deployment/api --timeout=300s
kubectl -n apps rollout status deployment/worker --timeout=300s
kubectl -n logging rollout status daemonset/fluent-bit --timeout=300s

log "Waiting for new log documents to be indexed"
RECOVERED=0
for _ in $(seq 1 60); do
  CURRENT="$(count_logs)"
  if (( CURRENT > BASELINE )); then
    log "Indexed document count increased from ${BASELINE} to ${CURRENT}"
    RECOVERED=1
    break
  fi
  sleep 2
done
(( RECOVERED == 1 )) || { echo "No increase in indexed logs after node drain" >&2; exit 1; }
log "PASS: workloads recovered and Elasticsearch indexed new logs after node maintenance"
