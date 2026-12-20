#!/usr/bin/env bash
# Offline deploy regressions. No Docker, Kubernetes, or credentials required.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../deploy.sh"
TMP_DIR="$(mktemp -d)"
trap cleanup EXIT
es='{"metadata":{"generation":2},"spec":{"version":"8.12.2","nodeSets":[{"count":3}]},"status":{"observedGeneration":2,"health":"green","phase":"Ready","version":"8.12.2","availableNodes":3}}'
eck_ready elasticsearch/efk-search "$es"
for change in '.status.observedGeneration=1' '.status.phase="ApplyingChanges"' '.status.health="red"' '.status.availableNodes=2' '.status.version="8.11.0"'; do
  if eck_ready elasticsearch/efk-search "$(jq "$change" <<< "$es")"; then
    fail "Accepted invalid readiness snapshot: $change"
  fi
done
kb='{"metadata":{"generation":1},"spec":{"version":"8.12.2","count":1},"status":{"observedGeneration":1,"health":"green","version":"8.12.2","availableNodes":1}}'
eck_ready kibana/efk-kibana "$kb"
if eck_ready kibana/efk-kibana "$(jq '.status.observedGeneration=0' <<< "$kb")"; then
  fail "Accepted stale Kibana status"
fi
log "PASS: ECK readiness rejects stale and unhealthy snapshots"

# Exercise HTTP response classification without a real endpoint.
ES_PORT=12345
curl() {
  local output="" arg
  while (( $# )); do
    case "$1" in
      -o) output="$2"; shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s' '{"error":{"type":"security_exception","reason":"denied"}}' > "$output"
  printf '%s' "$MOCK_STATUS"
}
MOCK_STATUS=404
es_request GET '/_alias/k8s-logs' '200 404'
[[ "$HTTP_STATUS" == 404 ]]
MOCK_STATUS=403
if (es_request GET '/_alias/k8s-logs' '200 404') 2>/dev/null; then
  fail "Accepted permanent HTTP 403"
fi
unset -f curl
log "PASS: HTTP 404 is allowed only when requested; permanent failures stop deployment"


# Disk preflight respects the low watermark and headroom cap.
gib=$((1024 * 1024))
[[ "$(disk_required_kib "$((100 * gib))")" == "$((20 * gib))" ]]
[[ "$(disk_required_kib "$((2000 * gib))")" == "$((205 * gib))" ]]
(
  kind() { printf '%s\n' node-1 node-2; }
  docker() {
    local free="$((160 * gib))"
    if [[ "$2" == node-2 && "$DISK_FULL" == yes ]]; then free=$((12 * gib)); fi
    printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
    printf '/dev/mock %s 0 %s 0%% /var\n' "$((953 * gib))" "$free"
  }
  DISK_FULL=no
  check_kind_disks
  DISK_FULL=yes
  if check_kind_disks; then fail "Accepted disk below the low watermark"; fi
)
log "PASS: disk preflight rejects insufficient capacity across Kind nodes"

green='{"status":"green","timed_out":false,"number_of_nodes":3,"unassigned_shards":0,"relocating_shards":1}'
printf '%s\n' "$green" > "$TMP_DIR/response.json"
es_health_ready 3
for change in '.timed_out=true' '.status="red"' '.number_of_nodes=2' '.unassigned_shards=1'; do
  jq "$change" <<< "$green" > "$TMP_DIR/response.json"
  if es_health_ready 3; then fail "Accepted invalid API health: $change"; fi
done
log "PASS: authenticated health allows normal relocation but rejects unhealthy or timed-out responses"

# 408 is a health response, not permission to continue provisioning.
if (
  k() { printf '%s\n' '{"spec":{"nodeSets":[{"count":3}]}}'; }
  es_request() {
    [[ "$2" == /_cluster/health* ]] || fail "Unexpected API call after health timeout"
    HTTP_STATUS=408
    printf '%s\n' '{"status":"red","timed_out":true,"number_of_nodes":3,"unassigned_shards":1}' > "$TMP_DIR/response.json"
  }
  check_kind_disks() { return 1; }
  diagnostics() { :; }
  wait_es_api
) > "$TMP_DIR/health-timeout.log" 2>&1; then fail "Accepted HTTP 408"; fi
grep -q 'HTTP 408' "$TMP_DIR/health-timeout.log"
grep -q '"unassigned_shards":1' "$TMP_DIR/health-timeout.log"
grep -q 'did not reach green health' "$TMP_DIR/health-timeout.log"
log "PASS: HTTP 408 prints shard diagnostics and stops deployment"

# Mock API/Kubernetes calls to exercise ingestion rather than the real cluster.
k() {
  case "$*" in
    *'get secret fluent-bit-es-credentials'*) printf '%s' "$EXISTING_SECRET" ;;
    *'create secret generic fluent-bit-es-credentials'*) echo created >> "$TMP_DIR/calls" ;;
    *) fail "Unexpected kubectl call: $*" ;;
  esac
}
es_request() {
  printf '%s %s\n' "$1" "$2" >> "$TMP_DIR/calls"
  HTTP_STATUS=200
  if [[ "$2" == '/_security/user/fluent-bit' ]]; then
    [[ -s "$TMP_DIR/fluent-password" ]]
    jq -e --rawfile password "$TMP_DIR/fluent-password" '.password == $password' "$TMP_DIR/user.json" >/dev/null
  elif [[ "$2" == '/_alias/k8s-logs' ]]; then
    if [[ "$ALIAS_EXISTS" == yes || -e "$TMP_DIR/created-index" ]]; then
      printf '%s\n' '{"k8s-logs-000004":{"aliases":{"k8s-logs":{"is_write_index":true}}}}' > "$TMP_DIR/response.json"
    else
      HTTP_STATUS=404
      printf '{}\n' > "$TMP_DIR/response.json"
    fi
  elif [[ "$2" == '/k8s-logs-000001' ]]; then
    touch "$TMP_DIR/created-index"
  fi
}
EXISTING_SECRET='{"data":{"username":"Zmx1ZW50LWJpdA==","password":"dGVzdC1wYXNzd29yZA=="}}'
ALIAS_EXISTS=yes
configure_ingestion
[[ "$(cat "$TMP_DIR/fluent-password")" == test-password ]]
! grep -q '^created$' "$TMP_DIR/calls"
! grep -q 'PUT /k8s-logs-000001' "$TMP_DIR/calls"
log "PASS: rerun preserves credentials and rolled-over alias"

EXISTING_SECRET=""
ALIAS_EXISTS=no
: > "$TMP_DIR/calls"
configure_ingestion
[[ "$(head -n1 "$TMP_DIR/calls")" == created ]]
grep -q '^PUT /k8s-logs-000001$' "$TMP_DIR/calls"
log "PASS: first run persists credentials before API calls and bootstraps alias"
