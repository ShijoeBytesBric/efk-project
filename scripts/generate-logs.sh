#!/usr/bin/env bash
# Generate realistic API request logs; the worker emits background-job logs continuously.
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

printf '[generate-logs] Sending requests for %s seconds. Worker logs are generated continuously.\n' "${DURATION}"
END=$((SECONDS + DURATION))
while (( SECONDS < END )); do
  curl --silent --output /dev/null http://127.0.0.1:18080/orders || true
  curl --silent --output /dev/null http://127.0.0.1:18080/payments || true
  sleep 1
done
printf '[generate-logs] Complete. Query the k8s-logs data in Kibana Discover.\n'
