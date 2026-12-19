# Runbook: Elasticsearch cluster red

## Impact

A red cluster has at least one unallocated primary shard. Some log data may be unavailable for search; ingestion may also be affected.

## Diagnose

Port-forward Elasticsearch and use the ECK-generated CA certificate and `elastic` credential (see `docs/operations.md`). Then inspect:

```text
GET /_cluster/health
GET /_cat/nodes?v
GET /_cat/shards?v
GET /_cluster/allocation/explain
```

Also inspect Kubernetes events and pod state:

```bash
kubectl -n logging get pods -o wide
kubectl -n logging describe elasticsearch efk-search
kubectl -n logging get events --sort-by=.lastTimestamp
```

## Recovery

1. Identify the unassigned primary shard and its allocation explanation.
2. Correct the underlying cause (node unavailable, PVC issue, disk watermark, incompatible shard allocation or resource pressure).
3. Do not delete indices or disable allocation safeguards as a first response.
4. Wait for shard recovery and verify cluster health returns to green or the expected yellow state for the lab.
5. Confirm new documents are being indexed through the `k8s-logs` alias.

## Escalation

If a primary shard is permanently lost, preserve the cluster state and logs before attempting destructive recovery. Snapshot restoration is not currently configured in this repository; do not assume a backup exists.
