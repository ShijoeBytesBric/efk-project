# Runbook: Elasticsearch disk pressure

## Symptoms

Elasticsearch reports high disk usage, shard allocation stops, indices may become read-only at the flood-stage watermark, and log ingestion can fail.

## Diagnose

```text
GET /_cat/nodes?v&h=name,disk.used,disk.avail,disk.used_percent
GET /_cat/indices?v&expand_wildcards=all
GET /_cluster/health
```

Check PVC capacity and Kubernetes events:

```bash
kubectl -n logging get pvc
kubectl -n logging describe pods -l elasticsearch.k8s.elastic.co/cluster-name=efk-search
```

## Recovery

1. Identify the node or PVC consuming space.
2. Check whether ILM is attached to the `k8s-logs-*` indices using `GET /k8s-logs-*/_ilm/explain`.
3. If retention is not progressing, inspect the ILM policy, write alias and index template before changing data.
4. Reduce ingestion volume or increase storage capacity as appropriate.
5. Remove only data that has been explicitly approved for deletion; never delete active write indices blindly.
6. Once disk usage falls below Elasticsearch watermarks, verify shard allocation and write availability recover.

Do not disable disk allocation safeguards as a routine fix. This lab's ILM retention is configured for 30 days; verify it is actually operating before relying on it.
