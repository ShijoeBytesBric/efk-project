# Kubernetes Centralized Logging with EFK

A focused Kubernetes logging lab built with **Elasticsearch, Fluent Bit and Kibana (EFK)**. Elasticsearch and Kibana are managed by Elastic Cloud on Kubernetes (ECK); Fluent Bit runs as a DaemonSet and collects container logs from each node.

The project demonstrates real application request handling, asynchronous background work, structured logging, Kubernetes operations, log ingestion, retention and controlled failure testing. It is a reproducible local lab, not a production deployment template.

## Architecture

```text
Client
  |
  v
FastAPI API (2 pods) -- internal HTTP --> Worker (1 pod, bounded in-memory queue)
  |                                           |
  +---------------- stdout/stderr ------------+
                      |
                      v
             Fluent Bit DaemonSet
                      |
                      v
              Elasticsearch
                      |
                      v
                   Kibana
```

- **API:** validates order requests, assigns a job ID and hands work to the worker.
- **Worker:** accepts jobs into a bounded in-memory queue and processes them asynchronously.
- **Fluent Bit:** tails node container logs, parses CRI records, enriches Kubernetes metadata and forwards events over verified TLS.
- **Elasticsearch:** stores searchable events behind a write alias with an ILM rollover/retention policy.
- **Kibana:** provides log discovery and KQL search.

## Repository layout

```text
apps/
  api/                 # FastAPI source, tests, dependencies and Dockerfile
  worker/              # Worker source, tests, dependencies and Dockerfile
k8s/
  namespaces/
  elasticsearch/
  fluent-bit/
  kibana/
  apps/                # Deployments and Services only
  security/
  ilm/
scripts/
  deploy.sh
  generate-logs.sh
  verify.sh
  chaos-node-drain.sh
  restore-test.sh
docs/
  images/               # Demonstration screenshots
  architecture.md
  getting-started.md
  operations.md
  security.md
runbooks/
```

The Python applications use uv with independent lockfiles and isolated virtual environments. See [local testing](docs/getting-started.md#run-application-tests).

## Prerequisites

- Docker, Kind and kubectl
- `curl`, `jq`, `openssl` and `base64`
- Enough memory for three Elasticsearch pods, Kibana, Fluent Bit and the sample workloads

## Quick start

```bash
kind create cluster --name efk-observability --config kind-config.yaml
./scripts/deploy.sh
./scripts/generate-logs.sh 60
./scripts/verify.sh
```

The deploy script requires the `kind-efk-observability` context. It waits for ECK to reconcile the current resource generation and checks authenticated Elasticsearch health before provisioning ingestion. It reuses Fluent Bit credentials and the existing ILM write alias on reruns, and loads content-tagged application images into Kind. Run traffic generation and verification to confirm ingestion; deployment readiness alone does not prove that logs are indexed.

Port-forward Kibana:

```bash
kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601
```

Visit `https://localhost:5601`. Retrieve the initial `elastic` password:

```bash
kubectl -n logging get secret efk-search-es-elastic-user \
  -o jsonpath='{.data.elastic}' | base64 --decode; echo
```

Create a Kibana data view for `k8s-logs*` and select `@timestamp` as the time field. Search for `service:api` and `service:worker`.

## Submit a job manually

```bash
kubectl -n apps port-forward svc/api 8080:80
```

In another terminal:

```bash
curl -i -X POST http://localhost:8080/orders \
  -H 'Content-Type: application/json' \
  -d '{"item":"Laptop","quantity":1}'
```

The API returns HTTP 202 only after the worker accepts the job. See [Architecture](docs/architecture.md) for the job flow and limitations.

## Demonstration

### Kubernetes cluster health

Elasticsearch and Kibana health, Fluent Bit DaemonSet pods, and application readiness.

![Kubernetes cluster health](docs/images/cluster-health.png)

### Deployment verification

Results from the automated deployment and log-ingestion checks.

![Deployment verification](docs/images/deployment-verification.png)

### Centralized application logs

Kibana Discover view of structured API and worker events collected through Fluent Bit.

![Centralized application logs](docs/images/kibana-discover.png)

### Cross-service request correlation

API acceptance and worker processing events for the same request ID.

![Cross-service request correlation](docs/images/request-correlation.png)

## Documentation

- [Getting started](docs/getting-started.md)
- [Architecture and trade-offs](docs/architecture.md)
- [Operations](docs/operations.md)
- [Security](docs/security.md)

## Scope and limitations

- EFK remains the only observability stack.
- The application layer intentionally has no PostgreSQL, Redis or message broker.
- The worker queue is in memory. Pending jobs can be lost on worker restart; there is no durable order-status history or restart recovery. This is a best-effort background-work demonstration, not a durable job system.
- Kibana dashboards are not pre-provisioned; use Discover and KQL for the initial lab.
- Kind is a local learning and integration-test environment, not proof of production availability or sizing.
