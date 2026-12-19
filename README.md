# Kubernetes Centralized Logging with EFK

A focused Kubernetes logging project built with **Elasticsearch, Fluent Bit and Kibana (EFK)**. Elasticsearch and Kibana are managed by Elastic Cloud on Kubernetes (ECK); Fluent Bit runs as a DaemonSet and collects container logs from each node.

The project is designed as a reproducible local lab for learning Kubernetes operations, log ingestion, access control, retention and controlled failure testing. It is not presented as a production deployment template.

## Architecture

```text
API workload ─┐
              ├─ stdout/stderr ─> container runtime ─> Fluent Bit DaemonSet
Worker       ─┘                                      │
                                                     ▼
                                           Elasticsearch (ECK)
                                                     │
                                                     ▼
                                                   Kibana
```

- **API:** small HTTP service that emits structured JSON request logs.
- **Worker:** background workload that emits structured job-processing logs.
- **Fluent Bit:** tails node container logs, parses CRI records, enriches Kubernetes metadata and forwards events over verified TLS.
- **Elasticsearch:** stores searchable events behind a write alias with an ILM rollover/retention policy.
- **Kibana:** provides log discovery and KQL search.

## Repository layout

```text
.
├── README.md
├── docs/
│   ├── architecture.md
│   ├── getting-started.md
│   ├── operations.md
│   └── security.md
├── k8s/
│   ├── namespaces/
│   ├── elasticsearch/
│   ├── fluent-bit/       # Kustomize module: collector, config and RBAC
│   ├── kibana/
│   ├── apps/             # Kustomize module: API and worker only
│   ├── security/
│   └── ilm/
├── scripts/
│   ├── deploy.sh
│   ├── generate-logs.sh
│   ├── verify.sh
│   ├── chaos-node-drain.sh
│   └── restore-test.sh    # optional real restore drill; needs a shared repository
└── runbooks/
    ├── red-cluster.md
    ├── disk-flood.md
    └── node-drain.md
```

## Prerequisites

- Docker and Kind
- `kubectl` with Kustomize support
- `curl`, `jq`, `openssl` and `base64`
- A machine with sufficient memory for three Elasticsearch nodes (allow at least 6 GiB for Elasticsearch containers, plus Kubernetes and Kibana overhead)

## Quick start

```bash
kind create cluster --name efk-observability --config kind-config.yaml
./scripts/deploy.sh
./scripts/generate-logs.sh 60
./scripts/verify.sh
```

Open Kibana in another terminal:

```bash
kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601
```

Visit `https://localhost:5601`. Retrieve the initial `elastic` password with:

```bash
kubectl -n logging get secret efk-search-es-elastic-user \
  -o jsonpath='{.data.elastic}' | base64 --decode; echo
```

In Kibana Discover, create a data view for `k8s-logs*` and select `@timestamp` as the time field.

## Operational checks

```bash
./scripts/verify.sh
./scripts/chaos-node-drain.sh
```

The node-drain experiment keeps API requests running while a worker is drained, waits for workloads to recover, and checks that the indexed document count increases. It is a controlled maintenance test, not a simulation of sudden power loss.

See [Getting started](docs/getting-started.md), [Architecture](docs/architecture.md), [Security](docs/security.md) and [Operations](docs/operations.md).

## Scope and limitations

- The stack remains EFK; no additional observability platform is required.
- Two workloads are intentionally sufficient to demonstrate request and background-job logs.
- Kibana dashboards and saved searches are not pre-provisioned; create them in Kibana or add exported objects when they are genuinely maintained in the repository.
- Snapshot/restore is optional and requires a shared repository to be registered in Elasticsearch; `scripts/restore-test.sh` performs a real create/snapshot/delete/restore/content-verification drill against that repository.
- Kind is a learning and integration-test environment, not proof of production availability or sizing.
