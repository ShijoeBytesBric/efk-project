# Operations

## Inspect the stack

```bash
kubectl -n logging get elasticsearch,kibana,pods,daemonset,pdb,networkpolicy
kubectl -n apps get deployments,pods,service
```

## Elasticsearch health

```bash
kubectl -n logging port-forward svc/efk-search-es-http 9200:9200
```

In another terminal, set the bootstrap password and query the HTTPS endpoint (the local ECK certificate is self-signed):

```bash
ES_PASSWORD="$(kubectl -n logging get secret efk-search-es-elastic-user -o jsonpath='{.data.elastic}' | base64 --decode)"
curl --cacert <path-to-efk-search-es-http-certs-public-ca.crt> -u "elastic:${ES_PASSWORD}" https://localhost:9200/_cluster/health?pretty
```

For a quick local-only inspection, retrieve the public CA certificate from the `efk-search-es-http-certs-public` Secret and save its `ca.crt` key to a file.

## Fluent Bit

```bash
kubectl -n logging get daemonset fluent-bit
kubectl -n logging logs daemonset/fluent-bit --tail=100
```

Investigate output retries, authentication errors, certificate errors, parser failures and Kubernetes metadata lookup errors.

## Index lifecycle

Check the write alias, template and ILM policy through the Elasticsearch API:

```text
GET /_alias/k8s-logs
GET /_index_template/k8s-logs-template
GET /_ilm/policy/k8s-logs-policy
GET /k8s-logs/_ilm/explain
```

The intended policy rolls over at 5 GB or 7 days and deletes rolled-over indices after 30 days. Confirm actual ILM state rather than assuming policy creation means retention is working.

## Credential rotation

Generate a new random password, update the `fluent-bit` Elasticsearch user, update the `fluent-bit-es-credentials` Secret, restart the Fluent Bit DaemonSet, confirm successful ingestion, then retire the old credential. Perform the sequence during a controlled maintenance window.

## Recovery

Use the runbooks for red cluster state, disk watermarks and node maintenance. The optional `scripts/restore-test.sh` performs an end-to-end restore drill after a shared repository has been registered. The local deployment does not provision that repository.
