# Collector Permissions

ClusterLogForwarder (CLF) collectors receive the minimum privileges their declared inputs justify. Every grant — virtual collection permissions, RBAC bindings, and the security context — is derived from `spec.inputs`, and no collector receives a grant its inputs do not require. This file is authoritative for the collector's permission model; input types and workload behavior are specified in `what/log-collection.md`.

## Behavioral Rules

### Virtual Permissions (Authorization)

1. Before deploying a collector, the operator validates the CLF's ServiceAccount via SubjectAccessReview for each log type its declared inputs produce: verb `collect` on resource `logs/<type>` in group `logging.openshift.io`, where `<type>` is `application`, `infrastructure`, or `audit`. `[GA]`
2. If the ServiceAccount lacks any required permission, the CLF's `Authorized` condition is set to `false` and the collector is not deployed — or is undeployed if already running. `[GA]`
3. Permission evaluation considers all **declared** inputs (`spec.inputs`), including declared-but-unreferenced inputs, because initializers materialize reserved input names into `spec.inputs` before validation and the collector instantiates a source for every declared input. `[PLANNED: LOG-10804]`
4. HTTP receiver inputs produce audit-type logs and require the `audit` virtual permission. `[PLANNED: LOG-10804]`
5. Syslog receiver inputs produce infrastructure-type logs and require the `infrastructure` virtual permission. `[GA]`
6. Application inputs that include infrastructure namespaces (`default`, `kube-*`, `openshift-*`) require both the `application` and `infrastructure` permissions. `[GA]`

### Workload Shape

7. A CLF whose declared inputs are all receivers ("receiver-only") deploys its collector as a Deployment; every other CLF deploys a DaemonSet. `[PLANNED: LOG-10804]`
8. Receiver-only CLFs deploy as a Deployment regardless of output buffering (`tuning.deliveryMode`). `[PLANNED: LOG-10804]`
9. The `logging.openshift.io/dev-preview-enable-collector-as-deployment` annotation is not required and no longer honored; receiver-only Deployments are the default behavior. `[PLANNED: LOG-10804]`

### RBAC Grants and Security Context

10. The `metadata-reader` ClusterRoleBinding (cluster-wide read of pod/node metadata for kubernetes-metadata enrichment) is created only for CLFs with at least one non-receiver declared input. Receiver-only CLFs do not receive it, and a stale `metadata-reader` binding for their service account is pruned during reconciliation, when validation fails, and on CLF deletion — discovered by RoleRef and subject (never by name), never pruning a binding another CLF in the namespace still needs or the LogFileMetricExporter's binding. `[PLANNED: LOG-10804]`
11. The `logging-scc` `use` grant (Role/RoleBinding) and the `spc_t` SELinux security context are applied only to DaemonSet collectors. Receiver-only Deployments run without them under the restricted SCC. `[PLANNED: LOG-10804]`
12. Receiver-only Deployments use an emptyDir data dir; DaemonSet collectors use a hostPath data dir. Disk-buffered (`deliveryMode: AtLeastOnce`) receiver-only Deployments buffer to emptyDir: buffer contents survive container restarts but not pod rescheduling. `[PLANNED: LOG-10804]`
13. `metadata-reader` grants are created or pruned per rule 10. The `logging-scc` grant is **creation-gated only**: it is created for DaemonSet collectors and skipped for receiver-only Deployments, but a stale `logging-scc` grant is never deleted — its cleanup, along with the CLF finalizer, operator RBAC regen, and container-source input scoping, belongs to the separate cluster resource cleanup effort (LOG-10824). `[PLANNED: LOG-10804]`
14. The `system:auth-delegator` ClusterRoleBinding for metrics-endpoint authentication is created for every collector regardless of inputs. `[GA]`

## Configuration Surface

| Field | Type | Description |
|---|---|---|
| `spec.serviceAccount.name` | string | ServiceAccount validated against the virtual permissions and granted RBAC. |
| `spec.inputs[].type` | enum | `application`, `infrastructure`, `audit`, `receiver` — determines required virtual permissions and workload shape. |
| `spec.inputs[].receiver.type` | enum | `http` (requires `audit` permission) or `syslog` (requires `infrastructure` permission). |
| `spec.outputs[].tuning.deliveryMode` | enum | `AtLeastOnce` enables the disk buffer; does not affect workload shape or grants. |

## Constraints

- **ClusterRoleBindings cannot be owner-referenced** by namespaced owners (the CLF), so the `metadata-reader` binding cannot rely on garbage collection and is pruned explicitly instead; deletion-time pruning is best-effort until the CLF finalizer lands (LOG-10824).
- The breaking change in LOG-10804 (rules 3–4, 7–12) requires users to grant receiver CLF ServiceAccounts the appropriate virtual permission **before** upgrading; otherwise the CLF reports `Authorized=false` and collection stops.

## Cross-References

- Input types and workload behavior: `what/log-collection.md` (rules 21–22)
- Feature support status: `what/feature-support-matrix.md`
- Design and implementation plan: `docs/superpowers/specs/2026-12-15-log-10804-receiver-hardening-design.md`, `docs/superpowers/plans/2026-12-15-log-10804-receiver-hardening.md`
