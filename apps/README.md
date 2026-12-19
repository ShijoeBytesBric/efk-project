# Application workloads

The API and worker are separate Python containers. Application source and Dockerfiles live here; Kubernetes resources live under `k8s/apps`.

Each application manages dependencies independently using `pyproject.toml` and `uv.lock`. See [Getting started](../docs/getting-started.md#run-application-tests) for local virtual environments and tests. Docker builds use uv in a separate builder stage and exclude development dependencies.

## Build and load into Kind

From the repository root:

```bash
docker build -t efk-api:dev ./apps/api
docker build -t efk-worker:dev ./apps/worker
kind load docker-image efk-api:dev efk-worker:dev --name efk-observability
```

The deployment manifests use these local image tags with `imagePullPolicy: IfNotPresent`.

## API example

After deployment and port-forwarding `svc/api` to local port 8080:

```bash
curl -i http://localhost:8080/health
curl -i -X POST http://localhost:8080/orders \
  -H 'Content-Type: application/json' \
  -d '{"item":"Laptop","quantity":1}'
```

The API returns HTTP 202 only after the worker accepts the job into its bounded in-memory queue. The worker processes jobs asynchronously and writes structured JSON events to stdout.
