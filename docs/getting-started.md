# Getting started

## Requirements

Install Docker, Kind, kubectl, curl, jq, openssl and base64. The local cluster needs enough memory for three Elasticsearch pods (2 GiB each), Kibana, Fluent Bit and the sample workloads.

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

The deployment script builds the API and worker images locally, loads them into the Kind cluster, then deploys the EFK stack and workloads. The script uses the current kubectl context; check `kubectl config current-context` before running it.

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

```bash
python -m venv .venv
source .venv/bin/activate
pip install -r apps/api/requirements.txt pytest
(cd apps/api && pytest)
pip install -r apps/worker/requirements.txt httpx pytest
(cd apps/worker && pytest)
```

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
