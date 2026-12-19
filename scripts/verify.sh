#!/usr/bin/env bash
# Verify Kubernetes resources and a real end-to-end log query.
set -euo pipefail

TMP_DIR="$(mktemp -d)"
PF_PID=""
PASS=0
FAIL=0
ES_URL="https://efk-search-es-http.logging.svc:19201"
log() { printf '[verify] %s\n' "$*"; }
pass() { PASS=$((PASS + 1)); printf '  PASS %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$*"; }
cleanup() { [[ -z "${PF_PID}" ]] || kill "${PF_PID}" 2>/dev/null || true; rm -rf "${TMP_DIR}"; }
trap cleanup EXIT
for cmd in kubectl curl jq base64; do command -v "$cmd" >/dev/null 2>&1 || { echo "Missing command: $cmd" >&2; exit 2; }; done

log "Checking namespaces and workload readiness"
for ns in logging apps; do
  if kubectl get namespace "$ns" >/dev/null 2>&1; then pass "namespace $ns exists"; else fail "namespace $ns missing"; fi
done
for resource in "deployment/api" "deployment/worker"; do
  if kubectl -n apps rollout status "$resource" --timeout=5s >/dev/null 2>&1; then pass "$resource available"; else fail "$resource unavailable"; fi
done
if kubectl -n logging wait --for=jsonpath='{.status.phase}'=Ready elasticsearch/efk-search --timeout=5s >/dev/null 2>&1 &&
   kubectl -n logging wait --for=jsonpath='{.status.health}'=green elasticsearch/efk-search --timeout=5s >/dev/null 2>&1; then pass "Elasticsearch Ready and green"; else fail "Elasticsearch not Ready and green"; fi
if kubectl -n logging wait --for=jsonpath='{.status.health}'=green kibana/efk-kibana --timeout=5s >/dev/null 2>&1; then pass "Kibana green"; else fail "Kibana not green"; fi
if kubectl -n logging rollout status daemonset/fluent-bit --timeout=5s >/dev/null 2>&1; then pass "Fluent Bit DaemonSet ready"; else fail "Fluent Bit DaemonSet not ready"; fi

if kubectl -n logging get networkpolicy elasticsearch-ingress >/dev/null 2>&1; then pass "Elasticsearch NetworkPolicy exists"; else fail "Elasticsearch NetworkPolicy missing"; fi
if kubectl -n logging get pdb -o json | jq -e 'any(.items[].metadata.ownerReferences[]?; .kind == "Elasticsearch" and .name == "efk-search")' >/dev/null; then pass "ECK-managed Elasticsearch PDB exists"; else fail "ECK-managed Elasticsearch PDB missing"; fi

password="$(kubectl -n logging get secret efk-search-es-elastic-user -o jsonpath='{.data.elastic}' 2>/dev/null | base64 --decode || true)"
if [[ -z "${password}" ]]; then fail "could not retrieve Elasticsearch bootstrap credential"; else
  kubectl -n logging get secret efk-search-es-http-certs-public -o jsonpath='{.data.ca\.crt}' | base64 --decode > "${TMP_DIR}/ca.crt"
  kubectl -n logging port-forward svc/efk-search-es-http 19201:9200 >"${TMP_DIR}/port-forward.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    curl --silent --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_cluster/health" >/dev/null 2>&1 && break
    sleep 1
  done
  health="$(curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_cluster/health" 2>/dev/null | jq -r '.status // "unknown"' || echo unknown)"
  if [[ "${health}" == green ]]; then pass "Elasticsearch cluster health is ${health}"; else fail "Elasticsearch cluster health is ${health}"; fi

  if curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_ilm/policy/k8s-logs-policy" | jq -e '.["k8s-logs-policy"].policy.phases.hot.actions.rollover' >/dev/null; then pass "ILM rollover policy exists"; else fail "ILM rollover policy missing"; fi
  if curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_alias/k8s-logs" | jq -e 'to_entries | length > 0' >/dev/null; then pass "k8s-logs write alias exists"; else fail "k8s-logs write alias missing"; fi
  if curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_security/user/fluent-bit" | jq -e 'has("fluent-bit")' >/dev/null; then pass "dedicated Fluent Bit identity exists"; else fail "Fluent Bit identity missing"; fi
  if curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/_index_template/k8s-logs-template" | jq -e '.index_templates | length > 0' >/dev/null; then pass "index template exists"; else fail "index template missing"; fi

  count="$(curl --silent --show-error --fail --resolve efk-search-es-http.logging.svc:19201:127.0.0.1 --cacert "${TMP_DIR}/ca.crt" -u "elastic:${password}" "${ES_URL}/k8s-logs/_count" 2>/dev/null | jq -r '.count // 0' || echo 0)"
  if [[ "${count}" =~ ^[0-9]+$ ]] && (( count > 0 )); then pass "Elasticsearch contains ${count} log documents"; else fail "No documents found in k8s-logs alias; run scripts/generate-logs.sh"; fi
fi

printf '\nVerification: %s passed, %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
