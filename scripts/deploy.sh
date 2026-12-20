#!/usr/bin/env bash
# Deploy the EFK lab to its local Kind cluster. Safe to rerun after a failed stage.
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ECK_VERSION=3.6.0
KIND_CLUSTER=efk-observability
CONTEXT="kind-$KIND_CLUSTER"
ES_RESOURCE=elasticsearch/efk-search
ES_HOST=efk-search-es-http.logging.svc
TMP_DIR=""
PF_PID=""
STAGE=preflight

log() { printf '[deploy] %s\n' "$*"; }
fail() { printf '[deploy][ERROR] %s\n' "$*" >&2; exit 1; }
k() { kubectl --context "$CONTEXT" "$@"; }
cleanup() {
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" 2>/dev/null || true
    wait "$PF_PID" 2>/dev/null || true
  fi
  [[ -z "$TMP_DIR" ]] || rm -rf "$TMP_DIR"
}
diagnostics() {
  local ns="$1"
  k -n "$ns" get pods -o wide --request-timeout=10s >&2 || true
  k -n "$ns" get events --sort-by=.lastTimestamp --request-timeout=10s >&2 || true
}
# Kind local-path volumes normally live under /var/local-path-provisioner.
# Check the backing filesystem inside each node, not the caller's root disk.
# Elasticsearch 8.12 defaults: 85% low watermark capped at 200 GiB headroom.
# Reserve another 5 GiB for images, system indices and lab growth.
disk_required_kib() {
  local total="$1" low cap=$((200 * 1024 * 1024))
  low=$(((total * 15 + 99) / 100))
  if (( low > cap )); then low=$cap; fi
  printf '%s\n' "$((low + 5 * 1024 * 1024))"
}
check_node_disk() {
  local node="$1" output total available required
  if ! output="$(docker exec "$node" sh -c '
    path=/var/local-path-provisioner
    [ -d "$path" ] || path=/var
    df -Pk "$path"
  ')"; then
    log "Cannot inspect disk capacity on $node"
    return 1
  fi
  read -r total available < <(awk 'NR == 2 {print $2, $4}' <<< "$output") || return 1
  if [[ ! "$total" =~ ^[1-9][0-9]*$ || ! "$available" =~ ^[0-9]+$ ]]; then
    log "Cannot parse disk capacity on $node"
    return 1
  fi
  required="$(disk_required_kib "$total")"
  log "$node disk: $((available / 1024 / 1024)) GiB free; need at least $(((required + 1048575) / 1048576)) GiB (default ES low watermark + lab reserve)"
  if (( available < required )); then return 1; fi
}
check_kind_disks() {
  local nodes node failed=0
  if ! nodes="$(kind get nodes --name "$KIND_CLUSTER")" || [[ -z "$nodes" ]]; then
    log "Cannot enumerate Kind nodes"
    return 1
  fi
  while IFS= read -r node; do
    [[ -n "$node" ]] || continue
    check_node_disk "$node" || failed=1
  done <<< "$nodes"
  if (( failed )); then
    log "Insufficient or unverifiable Kind disk space. Inspect df -h and docker system df; free space before retrying. Do not delete PVCs or disable disk watermarks."
    return 1
  fi
}
warn_memory() {
  local total
  total="$(docker info --format '{{.MemTotal}}')" || return 0
  if [[ "$total" =~ ^[0-9]+$ ]] && (( total < 12 * 1024 * 1024 * 1024 )); then
    log "WARNING: Docker reports less than 12 GiB of total memory; the three-node lab may be resource constrained"
  fi
}
preflight() {
  local cmd context
  for cmd in kubectl curl jq openssl base64 docker kind sha256sum awk; do
    command -v "$cmd" >/dev/null || fail "Required command not found: $cmd"
  done
  context="$(kubectl config current-context)"
  [[ "$context" == "$CONTEXT" ]] || fail "Expected context $CONTEXT, got $context"
  docker info >/dev/null || fail "Docker is unavailable"
  check_kind_disks || fail "Disk preflight failed; no Kubernetes resources were changed"
  warn_memory
  k cluster-info --request-timeout=15s >/dev/null || fail "Cannot reach $CONTEXT"
}
wait_rollout() {
  local ns="$1" resource="$2" timeout="$3"
  log "Waiting for $resource (timeout: $timeout)"
  if ! k -n "$ns" rollout status "$resource" --timeout="$timeout"; then
    diagnostics "$ns"
    fail "$resource rollout failed"
  fi
}
install_eck() {
  local base="https://download.elastic.co/downloads/eck/$ECK_VERSION"
  log "Installing ECK $ECK_VERSION"
  k apply -f "$base/crds.yaml"
  k wait --for=condition=Established crd/elasticsearches.elasticsearch.k8s.elastic.co crd/kibanas.kibana.k8s.elastic.co --timeout=120s
  k apply -f "$base/operator.yaml"
  wait_rollout elastic-system statefulset/elastic-operator 300s
}

# Check a single status snapshot: old green health cannot satisfy a new spec.
eck_ready() {
  local resource="$1" snapshot="$2"
  jq -e --arg resource "$resource" '
    .status.observedGeneration == .metadata.generation
    and .status.health == "green"
    and .status.version == .spec.version
    and (if ($resource | startswith("elasticsearch/")) then
      .status.phase == "Ready"
      and .status.availableNodes == ([.spec.nodeSets[].count] | add)
    else .status.availableNodes == .spec.count end)
  ' <<< "$snapshot" >/dev/null
}
wait_eck() {
  local resource="$1" timeout="$2" snapshot="" deadline=$((SECONDS + $2))
  log "Waiting for $resource to reconcile its current generation (timeout: ${timeout}s)"
  while (( SECONDS < deadline )); do
    if snapshot="$(k -n logging get "$resource" -o json --request-timeout=10s)" &&
        eck_ready "$resource" "$snapshot"; then
      log "$resource reconciled and green"
      return 0
    fi
    sleep 5
  done
  k -n logging get "$resource" -o wide >&2 || true
  diagnostics logging
  check_kind_disks || true
  fail "$resource did not reconcile to green health"
}
deploy_core() {
  k apply -k "$ROOT_DIR/k8s/elasticsearch"
  wait_eck "$ES_RESOURCE" 900
  # ECK provides a health-aware PDB; remove only the legacy lab PDB once
  # the replacement is present (overlapping PDBs can block evictions).
  k -n logging get pdb -o json | jq -e 'any(.items[].metadata.ownerReferences[]?; .kind == "Elasticsearch" and .name == "efk-search")' >/dev/null ||
    fail "ECK-managed disruption budget not found"
  k -n logging delete pdb elasticsearch --ignore-not-found
  k apply -k "$ROOT_DIR/k8s/kibana"
  wait_eck kibana/efk-kibana 600
  # Kibana initialization creates system indices; check ES again before writes.
  wait_eck "$ES_RESOURCE" 900
}
start_es_tunnel() {
  local password port deadline=$((SECONDS + 45))
  k -n logging get secret efk-search-es-http-certs-public \
    -o jsonpath='{.data.ca\.crt}' | base64 --decode > "$TMP_DIR/ca.crt"
  [[ -s "$TMP_DIR/ca.crt" ]] || fail "Missing Elasticsearch CA"
  password="$(k -n logging get secret efk-search-es-elastic-user \
    -o jsonpath='{.data.elastic}' | base64 --decode)"
  [[ -n "$password" ]] || fail "Missing Elasticsearch bootstrap credential"
  printf 'machine %s login elastic password %s\n' "$ES_HOST" "$password" > "$TMP_DIR/netrc"
  unset password
  # Let kubectl choose an unused loopback port; never connect to a stale tunnel.
  kubectl --context "$CONTEXT" -n logging port-forward --address 127.0.0.1 svc/efk-search-es-http :9200 \
    > "$TMP_DIR/port-forward.log" 2>&1 &
  PF_PID=$!
  while (( SECONDS < deadline )); do
    kill -0 "$PF_PID" 2>/dev/null || break
    port="$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) -> 9200$/\1/p' "$TMP_DIR/port-forward.log")"
    if [[ -n "$port" ]]; then
      ES_PORT="$port"
      return 0
    fi
    sleep 1
  done
  cat "$TMP_DIR/port-forward.log" >&2
  fail "Elasticsearch port-forward failed"
}

# Only GET and repeatable PUT requests use this helper. curl retries transient
# HTTP/transport errors, not permanent 400/401/403 errors. Inspect final status.
es_request() {
  local method="$1" path="$2" allowed="$3" status
  shift 3
  if ! status="$(curl --silent --show-error --noproxy '*' \
      --resolve "$ES_HOST:$ES_PORT:127.0.0.1" --cacert "$TMP_DIR/ca.crt" \
      --netrc-file "$TMP_DIR/netrc" --connect-timeout 5 --max-time 75 \
      --retry 5 --retry-max-time 120 --retry-connrefused \
      -X "$method" -H 'Content-Type: application/json' \
      -o "$TMP_DIR/response.json" -w '%{http_code}' "$@" \
      "https://$ES_HOST:$ES_PORT$path")"; then
    fail "$method $path: Elasticsearch transport failed; rerun after recovery"
  fi
  HTTP_STATUS="$status"
  case " $allowed " in
    *" $status "*) return 0 ;;
  esac
  # Do not dump submitted credential payloads or raw responses into terminal logs.
  jq -r 'if .error | type == "object" then
      .error.type // "unknown Elasticsearch error"
    else "Unexpected Elasticsearch response" end' "$TMP_DIR/response.json" >&2 || true
  if [[ "$path" != /_security/user/* ]]; then
    jq -r '.error.reason // empty' "$TMP_DIR/response.json" >&2 || true
  fi
  fail "$method $path returned HTTP $status"
}
# Green with all expected nodes is sufficient; relocation may occur normally.
es_health_ready() {
  local expected="$1"
  jq -e --argjson expected "$expected" '
    .status == "green" and .timed_out == false
    and .number_of_nodes == $expected and .unassigned_shards == 0
  ' "$TMP_DIR/response.json" >/dev/null
}
report_es_health() {
  jq -c '{status,timed_out,number_of_nodes,number_of_data_nodes,active_primary_shards,unassigned_shards,initializing_shards,relocating_shards}' \
    "$TMP_DIR/response.json" >&2 || true
}
wait_es_api() {
  local expected_nodes
  expected_nodes="$(k -n logging get "$ES_RESOURCE" -o json | jq -er '[.spec.nodeSets[].count] | add')"
  log "Checking authenticated Elasticsearch cluster and security APIs"
  es_request GET "/_cluster/health?wait_for_status=green&wait_for_nodes=$expected_nodes&timeout=30s" '200 408'
  if [[ "$HTTP_STATUS" != 200 ]] || ! es_health_ready "$expected_nodes"; then
    log "Elasticsearch health gate failed (HTTP $HTTP_STATUS); cluster health snapshot:"
    report_es_health
    check_kind_disks || true
    diagnostics logging
    fail "Elasticsearch did not reach green health with all expected nodes; inspect shard allocation and disk capacity before retrying"
  fi
  es_request GET '/_security/_authenticate' 200
  jq -e '.username == "elastic"' "$TMP_DIR/response.json" >/dev/null ||
    fail "Elasticsearch authentication check failed"
}
configure_ingestion() {
  local secret
  log "Reconciling dedicated Fluent Bit credentials"
  secret="$(k -n logging get secret fluent-bit-es-credentials --ignore-not-found -o json)"
  if [[ -z "$secret" ]]; then
    # Persist before creating the ES user so interrupted runs reuse the password.
    openssl rand -hex 32 | tr -d '\n' > "$TMP_DIR/fluent-password"
    k -n logging create secret generic fluent-bit-es-credentials \
      --from-literal=username=fluent-bit --from-file=password="$TMP_DIR/fluent-password"
  else
    jq -e '.data.username == "Zmx1ZW50LWJpdA==" and (.data.password | type == "string" and length > 0)' <<< "$secret" >/dev/null ||
      fail "Existing Fluent Bit Secret is invalid; inspect it without printing its password"
    jq -r '.data.password' <<< "$secret" | base64 --decode > "$TMP_DIR/fluent-password"
  fi
  es_request PUT '/_security/role/fluent-bit-writer' 200 \
    -d '{"cluster":[],"indices":[{"names":["k8s-logs*"],"privileges":["create_doc","auto_configure","view_index_metadata"]}]}'
  jq -n --rawfile password "$TMP_DIR/fluent-password" \
    '{password:$password,roles:["fluent-bit-writer"],full_name:"Fluent Bit log collector"}' > "$TMP_DIR/user.json"
  es_request PUT '/_security/user/fluent-bit' 200 --data-binary "@$TMP_DIR/user.json"

  log "Reconciling ILM and index template"
  es_request PUT '/_ilm/policy/k8s-logs-policy' 200 --data-binary "@$ROOT_DIR/k8s/ilm/policy.json"
  es_request PUT '/_index_template/k8s-logs-template' 200 \
    -d '{"index_patterns":["k8s-logs-*"],"template":{"settings":{"index.lifecycle.name":"k8s-logs-policy","index.lifecycle.rollover_alias":"k8s-logs","number_of_shards":1,"number_of_replicas":1}}}'
  es_request GET '/_alias/k8s-logs' '200 404'
  if [[ "$HTTP_STATUS" == 404 ]]; then
    log "Creating initial write index"
    es_request PUT '/k8s-logs-000001' 200 -d '{"aliases":{"k8s-logs":{"is_write_index":true}}}'
    es_request GET '/_alias/k8s-logs' 200
  fi
  jq -e '[.[] | .aliases["k8s-logs"] | select(.is_write_index == true)] | length == 1' "$TMP_DIR/response.json" >/dev/null ||
    fail "Expected exactly one k8s-logs write index; inspect the alias before continuing"
}
deploy_collectors() {
  local config_hash secret_version patch
  k apply -k "$ROOT_DIR/k8s/fluent-bit"
  # Mounted configuration and env-var Secrets are not rollout triggers by themselves.
  config_hash="$(k -n logging get configmap fluent-bit-config -o json | jq -cS '.data' | sha256sum)"
  secret_version="$(k -n logging get secret fluent-bit-es-credentials -o jsonpath='{.metadata.resourceVersion}')"
  patch="$(jq -n --arg config "${config_hash%% *}" --arg secret "$secret_version" \
    '{spec:{template:{metadata:{annotations:{"efk.lab/config-hash":$config,"efk.lab/credentials-version":$secret}}}}}')"
  k -n logging patch daemonset fluent-bit --type=merge -p "$patch"
  wait_rollout logging daemonset/fluent-bit 300s
}
deploy_workloads() {
  local app id tag
  # Render a temporary Kustomize copy with immutable, content-derived image tags.
  # Rebuilding the same image does not restart existing workloads.
  cp -R "$ROOT_DIR/k8s/apps" "$TMP_DIR/apps"
  printf '\nimages:\n' >> "$TMP_DIR/apps/kustomization.yaml"
  for app in api worker; do
    docker build -t "efk-$app:dev" "$ROOT_DIR/apps/$app"
    id="$(docker image inspect --format '{{.Id}}' "efk-$app:dev")"
    [[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "Could not determine $app image ID"
    tag="sha-${id#sha256:}"
    docker tag "efk-$app:dev" "efk-$app:$tag"
    kind load docker-image "efk-$app:$tag" --name "$KIND_CLUSTER"
    printf '  - name: efk-%s\n    newTag: %s\n' "$app" "$tag" >> "$TMP_DIR/apps/kustomization.yaml"
  done
  k apply -k "$TMP_DIR/apps"
  wait_rollout apps deployment/worker 180s
  wait_rollout apps deployment/api 180s
}
main() {
  umask 077
  TMP_DIR="$(mktemp -d)"
  trap cleanup EXIT
  trap 'printf "[deploy][ERROR] Stage %s failed (line %s)\n" "$STAGE" "$LINENO" >&2' ERR
  trap 'exit 130' INT
  trap 'exit 143' TERM
  preflight
  log "Starting EFK deployment on $CONTEXT"
  STAGE=operator
  k apply -k "$ROOT_DIR/k8s/namespaces"
  install_eck
  STAGE=security
  k apply -k "$ROOT_DIR/k8s/security"
  STAGE=core
  deploy_core
  STAGE=ingestion
  start_es_tunnel
  wait_es_api
  configure_ingestion
  STAGE=collectors
  deploy_collectors
  STAGE=workloads
  deploy_workloads
  STAGE=final-check
  wait_eck "$ES_RESOURCE" 300
  wait_es_api
  log "Deployment complete; run traffic generation and verification to prove ingestion."
  printf '\n./scripts/generate-logs.sh 60\n./scripts/verify.sh\n'
  printf '\nKibana: kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601\n'
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
