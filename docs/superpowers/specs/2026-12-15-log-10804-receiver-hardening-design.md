# LOG-10804: Receiver-only CLF security hardening — Design

Date: 2026-12-15 (revised same day per Jeff's updated instructions)
Status: Approved direction (Jeff Cantrill, from LOG-10804 comment discussion with Robert Jacob / Vitalii Parfonov)

## Intent and why

CVE-2026-133354 (OLMv0 RBAC aggregation class, RHSB-2026-022): a namespace-edit
tenant can create a **receiver-only** ClusterLogForwarder (CLF) and the operator
binds cluster-scoped privileges to a ServiceAccount of the tenant's choosing —
the `metadata-reader` ClusterRole (via a ClusterRoleBinding) and `use` of the
`logging-scc` — without any virtual-permission (SubjectAccessReview) guard.

Receiver-only CLFs are the exploitable shape because they are the only CLFs that
get elevated permissions with **no** permission check today: syslog receivers map
to `collect-infrastructure`, but HTTP receivers map to no input type, and
`validateServiceAccountPermissions` early-returns when the input-type set is
empty but receivers are present.

The fix (per the LOG-10804 action plan, revised):

1. Guard receivers with virtual permissions: `http` → `collect-audit`,
   `syslog` → `collect-infrastructure`.
2. Receiver-only CLFs **always** deploy as a **Deployment** (no annotation,
   no buffering exception) and **never** require `logging-scc` — buffering
   included.
3. Receiver-only CLFs get **no** `metadata-reader` binding.
4. Docs/RN ship with/before the fix; the permission change is a **breaking
   change** for anyone whose receiver CLF SA lacks the virtual permission.

## Goals

- Every declared receiver input requires a `collect` virtual permission SAR
  before the collector deploys.
- Receiver-only CLFs (buffered or not): Deployment, emptyDir data dir, no
  `metadata-reader` CRB creation, no SCC Role/RoleBinding creation, no `spc_t`.
- Mixed CLFs (any non-receiver input): unchanged — DaemonSet, metadata-reader,
  SCC, `spc_t`.

## Non-goals / anti-goals

- **No RBAC deletion/cleanup changes of any kind.** CRBs are cluster-scoped and
  cannot carry ownerRefs from namespaced owners (finalizer/GC does not work),
  so this fix does not attempt to delete or clean up existing
  ClusterRoleBindings — neither on spec transition nor on CLF deletion.
  Stale-grant cleanup (both the lingering metadata-reader CRBs and SCC
  Role/RoleBindings from pre-fix operators) belongs to a separate cluster
  resource cleanup effort. This fix is **creation-gating only**. Consequence
  (documented in RN): grants created by a pre-fix operator linger until that
  separate cleanup (or manual removal).
- No change to how non-receiver CLFs are granted RBAC (broader overhaul is a
  follow-up).
- No OLM/CRD aggregation changes (resolved by disabling aggregation per the KCS).
- No change to output SA-token secrets (`NeedServiceAccountToken`) — output-driven, orthogonal.

## Constraints

- Must not regress any CLF with application/infrastructure/audit inputs
  (including reserved-input pipelines — these are ordinary CLFs, not a special
  singleton case).
- The dev-preview annotation
  `logging.openshift.io/dev-preview-enable-collector-as-deployment` is dropped
  entirely (not honored as an override).

## Definitions (design calls)

- **Receiver-only**: every **declared** input (`spec.inputs`) is a
  receiver-type input. Initializers (`internal/api/initialize/init_inputs.go`)
  run before validations and reconcile, and materialize reserved input refs
  (`application`, `infrastructure`, `audit`) referenced by pipelines into
  `spec.inputs` — so by validation time, declared inputs are the complete set
  of inputs the collector will actually instantiate (the generator iterates
  `spec.inputs` when creating sources). Permission gathering can therefore
  iterate declared inputs only; no separate pipeline-ref pass is needed.
- **Buffering**: `tuning.deliveryMode: AtLeastOnce` (disk buffer in vector).
  Buffering does **not** influence workload type or RBAC for receiver-only
  CLFs; a buffered receiver-only Deployment buffers to its emptyDir data dir
  (buffer survives container restarts, not pod rescheduling — documented
  caveat, accepted).

## Approaches considered

1. **Minimal, CLF-shape-driven (chosen)**: gate the two privileges on the CLF's
   shape (receiver-only) plus add the missing SAR mapping. Smallest blast
   radius; directly closes the reported path.
2. **Broad RBAC overhaul**: metadata-reader only when container-source inputs
   exist; SCC only when a hostPath volume is actually mounted; CRB lifecycle
   management. More correct long-term but wider blast radius and CRB lifecycle
   is blocked by the ownerRef constraint; defer as follow-up.
3. **VAP/webhook-only mitigation**: already covered by the KCS; not a fix.

## Design

### Virtual permissions (`internal/validations/observability/validate_permissions.go`)

- `gatherPipelineInputs` iterates **declared inputs** (`clf.Spec.Inputs`)
  instead of pipeline refs: `application` → `application` (keep the
  infra-namespace `Includes` check), `infrastructure` → `infrastructure`,
  `audit` → `audit`, `receiver` → set `hasReceiverInputs` and switch on
  `input.Receiver.Type`: `http` inserts `audit`, `syslog` inserts
  `infrastructure`.
- Remove the `inputs.Len() == 0 && hasReceiverInputs` early-exit in
  `validateServiceAccountPermissions` — with both receiver types mapped, a
  receiver-only CLF always yields an input type, so the branch is dead;
  removing it guarantees receivers are always SAR-checked.
- Unit tests that previously relied on reserved pipeline refs without declared
  inputs must reflect production ordering (initialize first, or declare the
  inputs explicitly).

### Workload type (`internal/api/observability/forwarder.go`)

- New predicate `Inputs.HasOnlyReceiverSources()` — true iff there are declared
  inputs and all are receivers.
- `DeployAsDeployment(forwarder)` = `HasOnlyReceiverSources()` — no annotation
  check, no buffering exception. Receiver-only **always** deploys as a
  Deployment.

### RBAC (`internal/controller/observability/collector.go`, `internal/auth/rbac.go`)

- `ReconcileRBAC` gains two flags: `needMetadataReader` (true when not
  receiver-only) and `needSCC` (true only when DaemonSet, i.e. not
  receiver-only — buffering is irrelevant).
- **Creation-gating only**: when receiver-only, skip creating both the
  `metadata-reader-<ns>-<sa>` ClusterRoleBinding and the SCC Role/RoleBinding.
  No deletion logic for either — stale-grant cleanup is a separate effort.
- `system:auth-delegator` metrics CRB stays unconditional (metrics auth, not
  part of the finding).

### Volumes / security context (`internal/collector`)

- DaemonSet path: unchanged (hostPath node sources, hostPath data dir, `spc_t`
  via `AddSecurityContextTo`).
- Deployment (receiver-only, buffered or not): data dir volume becomes
  **emptyDir**; no security-context change needed (`AddSecurityContextTo`
  already applies only to DaemonSets); pod runs under the restricted SCC — the
  vector image runs as USER 1000 and `run-vector.sh` only `mkdir -p`s the data
  dir, so emptyDir works.
- The vector `CollectorVisitor` needs to know which data-dir volume source to
  use; wire a `useHostPathDataDir bool` through the `Factory`/`Visitor`
  signature (the Factory knows `isDaemonset`).

### Docs / Release notes

- Breaking change: before upgrading, users with HTTP receiver CLFs must grant
  the SA `collect` on `logs/audit`; syslog receiver SAs already needed
  `collect` on `logs/infrastructure` and continue to. Receiver-only CLFs stop
  being DaemonSets; any node-local expectations change.
- Receiver-only CLFs no longer get the `metadata-reader` binding or
  `logging-scc` use **created**; grants created by earlier operators are not
  removed by this fix (separate cluster resource cleanup) and may need manual
  removal.
- Disk-buffered (`AtLeastOnce`) receiver-only deployments buffer to emptyDir:
  buffer contents do not survive pod rescheduling.
- Declared-but-unreferenced inputs now require their collection permission
  (they generate collector sources, so they were always collected).

## What's left to the builder (plan-level detail)

- Exact test updates: `forwarder_test.go`, `collector_test.go` (both packages),
  `validate_permissions_test.go`, `rbac_test.go`, e2e
  `collector_as_deployment_test.go`.
