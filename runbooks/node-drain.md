# Runbook: Kubernetes worker maintenance

## Purpose

Safely drain a worker for planned maintenance and verify that application workloads recover. This is not equivalent to sudden node or power failure.

## Pre-checks

```bash
kubectl get nodes
kubectl -n logging get pods -o wide
kubectl -n logging get pdb
kubectl -n apps get deployments,pods -o wide
```

Confirm Elasticsearch is healthy and that the target node is a worker. Do not proceed if the cluster is already degraded.

## Execute

```bash
./scripts/chaos-node-drain.sh <worker-node-name>
```

The experiment sends API requests while the node is cordoned and drained, uncordons the node, waits for API/worker/Fluent Bit recovery and confirms the indexed document count increases.

## Manual recovery

If the experiment is interrupted, ensure the node is schedulable:

```bash
kubectl uncordon <worker-node-name>
```

Then inspect pod placement, Elasticsearch health and Fluent Bit output logs. Confirm new events appear in Elasticsearch before declaring recovery complete.
