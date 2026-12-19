# Architecture

## Goal

Collect application container logs centrally without requiring applications to know about Elasticsearch. The API and worker emit structured JSON to stdout/stderr; Fluent Bit reads the container-runtime files from each Kubernetes node, enriches records with Kubernetes metadata and forwards them to Elasticsearch. Kibana is the query interface.

## Components

| Component | Responsibility | Kubernetes pattern |
|---|---|---|
| API | Validates order requests, assigns a job ID and hands work to the worker | Deployment + ClusterIP Service |
| Worker | Accepts jobs into a bounded in-memory queue and processes them asynchronously | Deployment + internal ClusterIP Service |
| Fluent Bit | Tails CRI logs, parses JSON, adds pod/namespace metadata and ships logs | DaemonSet + minimal RBAC |
| Elasticsearch | Indexes and retains logs | ECK custom resource |
| Kibana | Searches and explores indexed logs | ECK custom resource |

## Application job flow

1. A client sends `POST /orders` to the API.
2. The API validates the payload and generates a job ID.
3. The API sends the job to the worker's internal `POST /jobs` endpoint.
4. The worker accepts the job only if its bounded queue has capacity. It returns HTTP 202 to the API.
5. The API returns HTTP 202 to the client only after worker acceptance. If the worker is unavailable or its queue is full, the API returns an error rather than claiming the job was accepted.
6. The worker processes the job and writes structured lifecycle events to stdout.

The worker has one replica because its queue is process-local. The API can have multiple replicas because it does not hold job state.

## No shared database: deliberate limitation

This initial lab intentionally has no PostgreSQL, Redis or message broker. The worker's queue is in memory and is not durable or shared:

- Jobs waiting in the queue can be lost if the worker process or pod restarts.
- A worker restart does not provide a persistent order-status history.
- The API cannot query durable job status after acceptance.
- Increasing worker replicas would create independent queues; this design does not coordinate or balance queue state across replicas.

This is a bounded, best-effort background-work demonstration, not a durable job-processing system. Test and document the restart behaviour. If durable jobs, status queries or retry recovery become requirements, introduce a persistent job store or message broker as a separate design change.

## Log pipeline

1. API and worker write one JSON event per line to stdout/stderr.
2. The container runtime writes CRI-formatted records under `/var/log/containers` (backed by `/var/log/pods`).
3. Fluent Bit tails the files using the CRI parser and a persistent node-local offset database/buffer directory.
4. The Kubernetes filter adds pod, namespace and container metadata. `Merge_Log` parses the application JSON payload.
5. Fluent Bit sends events to the Elasticsearch `k8s-logs` write alias over HTTPS, validating the ECK-generated CA certificate.
6. Elasticsearch indexes events and manages rollover/retention through ILM. Kibana queries the resulting indices.

Useful application fields include `service`, `event`, `request_id`, `job_id`, `status_code`, `duration_ms` and `processing_duration_ms`. These support log-based Kibana aggregations; they are not a replacement for a dedicated metrics backend.

## Index lifecycle

The deployment creates an ILM policy, an index template and a bootstrap index with the `k8s-logs` write alias. Fluent Bit writes to the alias, not to date-suffixed indices. Verify the alias and policy in Elasticsearch before treating retention as operational.

## Modularity

- `apps/api` and `apps/worker` contain Python source, tests, dependencies and Dockerfiles.
- `k8s/apps` contains only Deployments and Services.
- `k8s/fluent-bit` contains the collector, configuration and RBAC.
- Elasticsearch, Kibana, namespaces and security controls remain separate manifests because they have distinct lifecycle and privilege boundaries.
- `scripts/deploy.sh` orchestrates named deployment stages; individual Kubernetes resources remain declarative.

## Deliberate trade-offs

- Two workloads demonstrate request handling and background processing without adding a database or broker.
- Elasticsearch uses three combined-role nodes for the local resilience exercise. This is a lab topology, not a universal production sizing recommendation.
- Fluent Bit's node-local buffer and database do not guarantee survival of node or disk loss.
- Snapshot/restore requires a supported repository shared by all Elasticsearch nodes and is not provisioned by this local Kind project.
