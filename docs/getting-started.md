# Getting started

## Requirements

Install Docker, Kind, kubectl, curl, jq and openssl. The local cluster needs enough memory for three Elasticsearch pods (2 GiB each), Kibana, Fluent Bit and the sample workloads.

## Create the cluster

```bash
kind create cluster --name efk-observability --config kind-config.yaml
kubectl get nodes
```

## Deploy EFK

```bash
./scripts/deploy.sh
```

The script installs the pinned ECK 3.6.0 operator, deploys Elasticsearch and Kibana 8.12.2, creates a random Fluent Bit service password, stores it in a Kubernetes Secret, configures the Elasticsearch role, ILM policy, index template and write alias, then deploys Fluent Bit and the two workloads. ECK 3.6 supports Kubernetes 1.32–1.37 and Elasticsearch/Kibana 8.x or 9.x; verify compatibility and update the pins deliberately when changing the stack.

The script uses the current kubectl context. Check `kubectl config current-context` before running it.

## Generate and view logs

The worker emits job events continuously. Generate API request events with:

```bash
./scripts/generate-logs.sh 60
```

Port-forward Kibana:

```bash
kubectl -n logging port-forward svc/efk-kibana-kb-http 5601:5601
```

Open `https://localhost:5601`. Retrieve the initial login password:

```bash
kubectl -n logging get secret efk-search-es-elastic-user \
  -o jsonpath='{.data.elastic}' | base64 --decode; echo
```

Create a Kibana data view matching `k8s-logs*` and use `@timestamp` as the time field.

## Verify

```bash
./scripts/verify.sh
```

Verification checks namespaces, application rollouts, ECK readiness, Fluent Bit readiness, network controls, cluster health, ILM policy, write alias and the presence of indexed documents. Generate traffic before running it if the index is empty.

## Controlled node maintenance test

```bash
./scripts/chaos-node-drain.sh
# Or specify a worker node:
./scripts/chaos-node-drain.sh efk-observability-worker
```

The script runs API traffic during the drain, waits for the API, worker and Fluent Bit to recover, and verifies that Elasticsearch indexed additional log documents. It uncordons the node on exit, including error exits.

## Optional snapshot/restore drill

Register a supported shared snapshot repository with Elasticsearch first (for example, an object-storage repository or a shared filesystem mounted on every Elasticsearch node). Then run:

```bash
EFK_SNAPSHOT_REPOSITORY=efk-backup ./scripts/restore-test.sh
```

The script creates a test index with known documents, snapshots it, deletes the index, restores it and verifies both document count and content. It removes the restored test index afterwards but leaves the snapshot in the repository. The repository itself is not provisioned by this local Kind project.

## Teardown

```bash
kind delete cluster --name efk-observability
```

This deletes the local cluster and its persistent volumes. Do not use this command against a shared or production cluster.
