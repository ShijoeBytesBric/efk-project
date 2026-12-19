#!/usr/bin/env bash
# Generate real API requests and background jobs for the EFK pipeline.
set -euo pipefail
DURATION="${1:-60}"
[[ "${DURATION}" =~ ^[0-9]+$ ]] || { echo "Usage: $0 [duration_seconds]" >&2; exit 2; }

PF_LOG="$(mktemp)"
kubectl -n apps port-forward svc/api 18080:80 >"${PF_LOG}" 2>&1 &
PF_PID=$!
cleanup() { kill "${PF_PID}" 2>/dev/null || true; rm -f "${PF_LOG}"; }
trap cleanup EXIT

for _ in $(seq 1 30); do
  curl --silent --fail http://127.0.0.1:18080/health >/dev/null 2>&1 && break
  sleep 1
done
curl --silent --fail http://127.0.0.1:18080/health >/dev/null || {
  cat "${PF_LOG}" >&2
  echo "API port-forward did not become ready" >&2
  exit 1
}

printf '[generate-logs] Creating API requests and worker jobs for %s seconds.\n' "${DURATION}"
END=$((SECONDS + DURATION))
COUNT=0
while (( SECONDS < END )); do
  COUNT=$((COUNT + 1))
  curl --silent --show-error --output /dev/null --request POST \
    --header 'Content-Type: application/json' \
    --data "{\"item\":\"demo-item-${COUNT}\",\"quantity\":1}" \
    http://127.0.0.1:18080/orders || true
  curl --silent --output /dev/null http://127.0.0.1:18080/simulate/slow || true
  sleep 1
done
printf '[generate-logs] Submitted %s order jobs. Search service:api and service:worker in Kibana.\n' "${COUNT}"
