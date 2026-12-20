# Getting started

## Requirements

Install Docker, Kind, kubectl, curl, jq, openssl and base64. The local cluster needs enough memory for three Elasticsearch pods (2 GiB each), Kibana, Fluent Bit and the sample workloads; 12 GiB or more of Docker memory is recommended. The deploy script checks Docker memory and the backing filesystem of every Kind node before applying resources. At least the Elasticsearch default low-watermark free space (15% of the filesystem, capped at 200 GiB) plus a 5 GiB lab reserve must be available; the standard Kind local-path storage location is assumed.

## Create the cluster

```bash
kind create cluster --name efk-observability --config kind-config.yaml
kubectl get nodes
```

## Deploy EFK and the applications

From the repository root:

```bash
./scripts/deploy.sh
```

The deployment script requires the `kind-efk-observability` kubectl context. It deploys ECK and the network policy, waits for the current Elasticsearch and Kibana generations to reconcile with green health, checks the authenticated Elasticsearch APIs, configures ingestion, then deploys Fluent Bit and the locally built applications. It uses ECK's own disruption budget, removing the legacy duplicate only after the ECK budget exists.

Rerun the script after correcting a failed stage; it reuses existing credentials and a valid write alias. Application images use content-derived tags, and Fluent Bit rolls out when its configuration or Secret changes. Readiness waits and transient HTTP retries are bounded; failures stop the script instead of silently continuing. Do not run simultaneous deployments against the same cluster.

### Diagnose insufficient disk capacity

If preflight fails, check `df -h /` and `docker system df`, then free space on the Docker storage filesystem or expand it. On a 953 GiB filesystem the check requires about 148 GiB free. Do not delete persistent volumes, prune unknown Docker volumes, or disable disk watermarks to bypass this failure. After freeing space, let existing Elasticsearch nodes recover and rerun deployment. The authenticated cluster health gate prints shard counts and disk diagnostics on HTTP 408; it allows normal shard relocation but rejects red/yellow health or missing nodes.

To exercise the offline deployment regressions without Kubernetes or Docker:

```bash
bash scripts/tests/test-deploy.sh
```

These tests check readiness snapshots, disk thresholds, HTTP status and health-timeout handling, credential reuse and alias initialization. They are not an end-to-end test.

## Submit a background job

Port-forward the API:

```bash
kubectl -n apps port-forward svc/api 8080:80
```

In another terminal:

```bash
curl -i http://localhost:8080/health
curl -i -X POST http://localhost:8080/orders \
  -H 'Content-Type: application/json' \
  -d '{"item":"Laptop","quantity":1}'
```

A successful submission returns HTTP 202 and an order ID only after the worker has accepted the job. The worker then processes it asynchronously. There is no persistent job store: queued jobs can be lost if the worker restarts, and the API does not provide durable order-status lookup.

Generate a larger volume of traffic with:

```bash
./scripts/generate-logs.sh 60
```

## View logs in Kibana

```bash
kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601
```

Open `https://localhost:5601`. Retrieve the initial login password:

```bash
kubectl -n logging get secret efk-search-es-elastic-user \
  -o jsonpath='{.data.elastic}' | base64 --decode; echo
```

Create a Kibana data view matching `k8s-logs*` and use `@timestamp` as the time field. Search for `service:api` and `service:worker`; useful events include `order_accepted`, `job_accepted`, `job_started` and `job_processed`.

## Run application tests

From the repository root, create an isolated tooling environment and install uv:

```bash
python -m venv .venv
source .venv/bin/activate
python -m pip install uv
uv python install 3.12
```

Each application has its own Python 3.12 virtual environment and committed lockfile:

```bash
(cd apps/api && env -u VIRTUAL_ENV uv sync --locked && env -u VIRTUAL_ENV uv run --locked python -m pytest)
(cd apps/worker && env -u VIRTUAL_ENV uv sync --locked && env -u VIRTUAL_ENV uv run --locked python -m pytest)
deactivate
```

Docker builds install only locked runtime dependencies; local virtual environments are excluded from build contexts.

## Verify and run the maintenance experiment

```bash
./scripts/verify.sh
./scripts/chaos-node-drain.sh
```

The node-drain experiment is a controlled maintenance test, not a simulation of sudden power loss.

## Teardown

```bash
kind delete cluster --name efk-observability
```

This deletes the local cluster and its persistent volumes. Do not use it against a shared or production cluster.
