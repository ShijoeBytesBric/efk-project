# Security model

This repository is a local Kubernetes lab. The controls below are intended to demonstrate secure defaults; they do not make the deployment production-ready by themselves.

## Implemented controls

| Area | Control | Location |
|---|---|---|
| Elasticsearch authentication | ECK-generated `elastic` bootstrap credential; dedicated Fluent Bit user | ECK Secret and `scripts/deploy.sh` |
| Fluent Bit credential | Randomly generated once, stored in a Kubernetes Secret and reused on redeployment; no fixed password in source | `scripts/deploy.sh` |
| Elasticsearch authorization | Fluent Bit role limited to writing documents and viewing metadata for `k8s-logs*` | `scripts/deploy.sh` |
| TLS | Fluent Bit validates the ECK HTTP CA certificate and server hostname | `k8s/fluent-bit/configmap.yaml`, `k8s/fluent-bit/daemonset.yaml` |
| Kubernetes API access | Fluent Bit can get/list/watch pods and namespaces only | `k8s/fluent-bit/clusterrole.yaml` |
| Network boundary | HTTP ingress limited to Fluent Bit, Kibana and the ECK operator namespace; transport ingress limited to cluster peers | `k8s/security/network-policy.yaml` |
| Workload hardening | Sample apps run non-root, drop Linux capabilities and use a read-only root filesystem | `k8s/apps/` |
| Exposure | Elasticsearch and Kibana use internal Kubernetes Services; access is via port-forward in the lab | ECK resources |

## Important limitations

- Kubernetes Secrets are base64-encoded, not encrypted by default. Configure encryption at rest and tightly restrict Kubernetes API access in a real cluster.
- Fluent Bit's state and filesystem buffer use node-local storage. They do not protect against node or disk loss.
- The Elasticsearch bootstrap `elastic` account is used by the deployment script to create the Fluent Bit identity and index lifecycle resources. Treat it as a privileged bootstrap credential.
- NetworkPolicy enforcement depends on the cluster CNI. Kind's default networking should not be treated as proof that every policy is enforced; validate with explicit connectivity tests and a policy-capable CNI.
- Self-signed ECK certificates are appropriate for this local lab. Production deployments should use a managed trust chain and a documented certificate-rotation process.

## Before production

Use an external secret manager or encrypted secret workflow, validate NetworkPolicy with the chosen CNI, define a supported snapshot repository, establish resource sizing from load tests, restrict human Kibana access with role-based identities, and test certificate and credential rotation.
