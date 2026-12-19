#!/usr/bin/env bash
# Real snapshot/restore drill against an already registered shared repository.
# Usage: EFK_SNAPSHOT_REPOSITORY=efk-backup ./scripts/restore-test.sh
set -euo pipefail

REPOSITORY="${EFK_SNAPSHOT_REPOSITORY:-efk-backup}"
ES_URL="https://efk-search-es-http.logging.svc:19203"
TMP_DIR="$(mktemp -d)"
PF_PID=""
INDEX="efk-restore-drill-$(date +%s)"
SNAPSHOT="${INDEX}-snapshot"

log() { printf '[restore-test] %s\n' "$*"; }
cleanup() {
  if [[ -n "${PF_PID}" ]]; then kill "${PF_PID}" 2>/dev/null || true; fi
  # Remove the restored test index, but retain the snapshot as evidence in the repository.
  if [[ -n "${PASSWORD:-}" && -f "${TMP_DIR}/ca.crt" ]]; then
    curl --silent --show-error --resolve efk-search-es-http.logging.svc:19203:127.0.0.1 \
      --cacert "${TMP_DIR}/ca.crt" -u "elastic:${PASSWORD}" -X DELETE \
      "${ES_URL}/${INDEX}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

for cmd in kubectl curl jq base64; do command -v "$cmd" >/dev/null 2>&1 || { echo "Missing command: $cmd" >&2; exit 2; }; done
PASSWORD="$(kubectl -n logging get secret efk-search-es-elastic-user -o jsonpath='{.data.elastic}' | base64 --decode)"
[[ -n "${PASSWORD}" ]] || { echo "Could not retrieve Elasticsearch credential" >&2; exit 1; }
kubectl -n logging get secret efk-search-es-http-certs-public -o jsonpath='{.data.ca\.crt}' | base64 --decode > "${TMP_DIR}/ca.crt"
kubectl -n logging port-forward svc/efk-search-es-http 19203:9200 >"${TMP_DIR}/port-forward.log" 2>&1 &
PF_PID=$!

request() {
  curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19203:127.0.0.1 \
    --cacert "${TMP_DIR}/ca.crt" -u "elastic:${PASSWORD}" "$@"
}

READY=0
for _ in $(seq 1 30); do
  if request "${ES_URL}/_cluster/health" >/dev/null 2>&1; then READY=1; break; fi
  sleep 1
done
(( READY == 1 )) || { cat "${TMP_DIR}/port-forward.log" >&2; echo "Elasticsearch port-forward unavailable" >&2; exit 1; }

log "Checking that snapshot repository '${REPOSITORY}' is registered and shared"
request -X POST "${ES_URL}/_snapshot/${REPOSITORY}/_verify" | jq -e '.nodes | length > 0' >/dev/null || {
  echo "Snapshot repository is missing or cannot be verified. Register a shared repository first." >&2
  exit 1
}

log "Creating a test index and three known documents"
request -X PUT "${ES_URL}/${INDEX}" -H 'Content-Type: application/json' \
  -d '{"settings":{"number_of_shards":1,"number_of_replicas":0}}' >/dev/null
for id in 1 2 3; do
  request -X PUT "${ES_URL}/${INDEX}/_doc/${id}?refresh=true" \
    -H 'Content-Type: application/json' \
    -d "{\"message\":\"restore-check-${id}\",\"sequence\":${id}}" >/dev/null
done
BEFORE="$(request "${ES_URL}/${INDEX}/_count" | jq -r '.count')"
[[ "${BEFORE}" == 3 ]] || { echo "Expected 3 source documents, found ${BEFORE}" >&2; exit 1; }

log "Taking snapshot '${SNAPSHOT}'"
SNAP_RESULT="$(request -X PUT "${ES_URL}/_snapshot/${REPOSITORY}/${SNAPSHOT}?wait_for_completion=true" \
  -H 'Content-Type: application/json' \
  -d "{\"indices\":\"${INDEX}\",\"include_global_state\":false}")"
echo "${SNAP_RESULT}" | jq -e '.snapshot.state == "SUCCESS" and .snapshot.shards.failed == 0' >/dev/null

log "Deleting the source index"
request -X DELETE "${ES_URL}/${INDEX}" | jq -e '.acknowledged == true' >/dev/null

log "Restoring the snapshot"
RESTORE_RESULT="$(request -X POST "${ES_URL}/_snapshot/${REPOSITORY}/${SNAPSHOT}/_restore?wait_for_completion=true" \
  -H 'Content-Type: application/json' \
  -d "{\"indices\":\"${INDEX}\",\"include_global_state\":false}")"
echo "${RESTORE_RESULT}" | jq -e '.accepted == true or ((.snapshot.shards.failed // .shards.failed // 0) == 0)' >/dev/null

AFTER=0
for _ in $(seq 1 30); do
  AFTER="$(request "${ES_URL}/${INDEX}/_count" 2>/dev/null | jq -r '.count // 0' || echo 0)"
  [[ "${AFTER}" == 3 ]] && break
  sleep 1
done
[[ "${AFTER}" == 3 ]] || { echo "Restore verification failed: expected 3 documents, found ${AFTER}" >&2; exit 1; }
for id in 1 2 3; do
  request "${ES_URL}/${INDEX}/_doc/${id}" | jq -e --arg message "restore-check-${id}" '._source.message == $message' >/dev/null
done

log "PASS: snapshot '${SNAPSHOT}' restored ${AFTER} documents with expected content"
log "The restored test index will be removed on exit; the snapshot remains in '${REPOSITORY}'."
