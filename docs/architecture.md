# Architecture

## Goal

Collect application container logs centrally without requiring applications to know about Elasticsearch. Applications write structured JSON to stdout/stderr; Fluent Bit reads the container-runtime files from each Kubernetes node, enriches records with Kubernetes metadata and forwards them to Elasticsearch. Kibana is the query interface.

## Components

| Component | Responsibility | Kubernetes pattern |
|---|---|---|
| API | Emits request, status and latency events | Deployment + ClusterIP Service |
| Worker | Emits background-job events and failures | Deployment |
| Fluent Bit | Tails CRI logs, parses JSON, adds pod/namespace metadata and ships logs | DaemonSet + minimal RBAC |
| Elasticsearch | Indexes and retains logs | ECK custom resource |
| Kibana | Searches and explores indexed logs | ECK custom resource |

## Data flow

1. The API and worker write one JSON event per line to stdout/stderr.
2. The container runtime writes CRI-formatted records under `/var/log/containers` (backed by `/var/log/pods`).
3. Fluent Bit tails the files using the CRI parser and a persistent node-local offset database/buffer directory.
4. The Kubernetes filter adds pod, namespace and container metadata. `Merge_Log` parses the application JSON payload.
5. Fluent Bit sends events to the Elasticsearch `k8s-logs` write alias over HTTPS, validating the ECK-generated CA certificate.
6. Elasticsearch indexes events into `k8s-logs-000001` and manages rollover/retention through ILM. Kibana queries the resulting indices.

## Index lifecycle

The deployment creates:

- An ILM policy that rolls over at 5 GB per primary shard or 7 days and deletes rolled-over indices after 30 days.
- An index template that applies the policy and rollover alias to `k8s-logs-*` indices.
- A bootstrap index (`k8s-logs-000001`) with the `k8s-logs` write alias.

Fluent Bit writes to the alias, not to date-suffixed indices. The alias and policy must be verified in Elasticsearch before treating retention as operational.

## Modularity

- `k8s/apps` is a Kustomize module containing only the API, worker and API Service.
- `k8s/fluent-bit` is a Kustomize module containing the collector, configuration and RBAC.
- Elasticsearch, Kibana, namespaces and security controls remain separate manifests because they have distinct lifecycle and privilege boundaries.
- `scripts/deploy.sh` orchestrates named deployment stages; individual Kubernetes resources remain declarative.

## Deliberate trade-offs

- Two workloads are enough to demonstrate different log sources; a third sample application adds maintenance without improving the core learning objective.
- Elasticsearch uses three combined-role nodes for the local resilience exercise. This is a lab topology, not a universal production sizing recommendation.
- Pod anti-affinity is preferred rather than required so the lab can schedule on a small Kind cluster.
- Fluent Bit's node-local buffer and database survive a Fluent Bit pod restart on the same node, but do not guarantee survival of node loss or full node-disk loss.
- Snapshot/restore is outside the verified scope until a repository shared by all Elasticsearch nodes (or a supported object-storage repository) is configured and tested.
