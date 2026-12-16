# LOG-10804 Receiver-Only CLF Hardening — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the LOG-10804 / CVE-2026-133354 receiver-only ClusterLogForwarder privilege-escalation path: guard receivers with virtual permissions, always deploy receiver-only collectors as Deployments, and stop creating the metadata-reader ClusterRoleBinding and logging-scc grants for them.

**Architecture:** Two privileges become creation-gated on the CLF's shape: (1) the SubjectAccessReview validation now derives input types from *declared inputs* (initializers materialize reserved refs into `spec.inputs` before validation runs) and maps HTTP receivers → `collect-audit`, syslog receivers → `collect-infrastructure`; (2) `DeployAsDeployment` becomes "all declared inputs are receivers" — no annotation, no buffering exception — and `ReconcileRBAC` plus the vector data-dir volume follow from that: DaemonSet keeps hostPath + SCC + `spc_t`; receiver-only Deployments get emptyDir and no SCC. No RBAC deletion/lifecycle changes of any kind — stale-grant cleanup belongs to a separate cluster resource cleanup effort (CRBs additionally cannot be owner-ref'd from namespaced owners).

**Tech Stack:** Go, controller-runtime fake clients, Ginkgo/Gomega, existing operator test harness.

**Spec:** `docs/superpowers/specs/2026-12-15-log-10804-receiver-hardening-design.md`

## Global Constraints

- Run package tests with the operator's env: `env $(make -s test-env) go test ./<pkg>/...`
- Do not modify anything under `hack/` (user's uncommitted work) or the untracked `clf.deleteme`, `deleteme.yaml`, `.claude/worktrees/`.
- Work on a branch created from `origin/master` named `LOG-10804-receiver-only-hardening` (confirm with Jeff whether the PR should target `master` or `release-6.7` before opening it — the CVE tracks openshift-logging-6.7).
- Commit messages: `LOG-10804: <summary>`, ending with `Co-Authored-By: Claude Code <noreply@anthropic.com>`.
- No changes to non-receiver CLF behavior: audit-only, application-only, and reserved-input-pipeline CLFs (ordinary CLFs — the former `openshift-logging/instance` singleton is not a special case) keep DaemonSet + metadata-reader + SCC exactly as today.
- **No RBAC deletion, cleanup, or ownerRef changes** — CRBs are cluster-scoped and cannot be owner-ref'd by namespaced owners; SCC Role/RoleBinding cleanup is deferred to the separate cluster resource cleanup effort. Creation-gating only. Do not touch `cleanupClusterScopedResources` and do not add any delete paths for grants.
- The design and plan docs live in the workspace repo (`redhat-openshift-logging-workspace` under `docs/superpowers/`); do not commit them to `cluster-logging-operator`.

## Review Focus

Five input classes the tests must pin (each mapped to its owning task):

1. **Declared-but-unreferenced inputs**: an `application` input declared but not referenced by any pipeline still generates a collector source, so it must still require the `collect-application` SAR and must still force a DaemonSet (pre-existing hole; otherwise the receiver fix is bypassable). → Task 1 (SAR) and Task 2 (DaemonSet) tests.
2. **Initializer ordering**: permission validation must see the post-initialization `spec.inputs` — tests that exercise reserved pipeline refs must initialize or declare the inputs, pinning the production ordering guarantee. → Task 1 tests.
3. **Upgrade transition**: this fix must not *create* the grants for receiver-only CLFs, and must not attempt to delete pre-existing ones — stale grants from pre-fix operators linger by design (deferred to the separate cluster resource cleanup effort, noted in RN). → Task 3 tests.
4. **Non-receiver CLF regression**: any CLF with non-receiver inputs — e.g. reserved-input pipelines (`application`/`infrastructure`/`audit` refs) or declared application inputs — must remain a DaemonSet with metadata-reader CRB and SCC RBAC present. These are ordinary CLFs; the `openshift-logging/instance` singleton is not a special case. → Task 3 test.
5. **Breaking-change blast radius**: after the fix, a receiver-only CLF whose SA lacks the virtual permission must go `Authorized=false` and have its collector undeployed (`MustUndeployCollector` path). → Task 5 e2e + release-note content in Task 6.

---

### Task 1: Receiver virtual permissions + declared-input gathering

**Files:**
- Modify: `internal/validations/observability/validate_permissions.go`
- Test: `internal/validations/observability/validate_permissions_test.go`

**Interfaces:**
- Consumes: `obs.ReceiverTypeHTTP` / `obs.ReceiverTypeSyslog`, `obs.InputType*` constants.
- Produces: `gatherPipelineInputs(clf obs.ClusterLogForwarder) (sets.String, bool)` keeping its current name/shape, new semantics (declared inputs only); `validateServiceAccountPermissions(k8sClient client.Client, inputs sets.String, serviceAccount corev1.ServiceAccount, clfNamespace, name string) error` — the `hasReceiverInputs bool` parameter is removed.

- [ ] **Step 1: Write the failing tests**

In `validate_permissions_test.go` (follow the existing `mockSARClient` / `mockAuditSARClient` pattern):

- "should fail validation when the service account cannot collect audit logs and there is an HTTP receiver": receiver-only CLF with an HTTP receiver (reuse the existing http-receiver spec), client whose SAR denies `audit` → `HaveCondition(obs.ConditionTypeAuthorized, false, obs.ReasonClusterRoleMissing, ...)`.
- "should fail validation when the service account cannot collect infrastructure logs and there is a Syslog receiver": same shape with a denying client for `infrastructure`.
- "should fail validation when an unreferenced declared application input exists and the SA cannot collect application logs": declared `application` input, pipeline references only a receiver, denying client → `Authorized=false`.
- Update the existing reserved-ref tests ("should pass validation for application logs", "…when missing spec", etc.) to reflect declared-input gathering: either declare the inputs in the spec or run `internalinit.ClusterLogForwarder(clf, utils.Options{})` before `ValidatePermissions` — pick one approach and use it consistently.
- Update the two existing receiver tests to state the requirement in their names (e.g. "requires the collect-audit permission for an HTTP receiver") since they now genuinely exercise the SAR.

- [ ] **Step 2: Run tests to verify they fail**

Run: `env $(make -s test-env) go test ./internal/validations/observability/...`
Expected: FAIL — HTTP-receiver and unreferenced-declared-input cases pass validation today (the gap this task closes).

- [ ] **Step 3: Implement the gathering change in `validate_permissions.go`**

Restructure `gatherPipelineInputs` to a single pass over `clf.Spec.Inputs` (drop the pipeline-ref loop entirely — initializers guarantee declared inputs are complete at validation time):

- `application` → insert `application` (keep the infra-namespace `Includes` check)
- `infrastructure` → insert `infrastructure`
- `audit` → insert `audit`
- `receiver` → set `hasReceiverInputs = true`; switch on `input.Receiver.Type`: `obs.ReceiverTypeHTTP` inserts `audit`, `obs.ReceiverTypeSyslog` inserts `infrastructure`

In `validateServiceAccountPermissions`: drop the `hasReceiverInputs` parameter and the `if inputs.Len() == 0 && hasReceiverInputs { return nil }` early-exit. Keep the `inputs.Len() == 0` validation-error branch. Update the call site in `ValidatePermissions`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `env $(make -s test-env) go test ./internal/validations/observability/...`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add internal/validations/observability/validate_permissions.go internal/validations/observability/validate_permissions_test.go
git commit -m "LOG-10804: require virtual permissions for receiver and declared inputs

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 2: Receiver-only predicate; drop the deployment annotation

**Files:**
- Modify: `internal/api/observability/input_types.go`, `internal/api/observability/forwarder.go`, `internal/constants/annotations.go`
- Test: `internal/api/observability/forwarder_test.go`, `internal/controller/observability/collector_test.go`

**Interfaces:**
- Consumes: Task 1 semantics only (no code).
- Produces (consumed by Tasks 3–5):
  - `func (inputs Inputs) HasOnlyReceiverSources() bool` — true iff `len(inputs) > 0` and every input `Type == obs.InputTypeReceiver`.
  - `func DeployAsDeployment(forwarder obs.ClusterLogForwarder) bool` — returns `Inputs(forwarder.Spec.Inputs).HasOnlyReceiverSources()`; no annotation check, no buffering exception (receiver-only is **always** a Deployment).
  - Removes constant `constants.AnnotationEnableCollectorAsDeployment` and all references.

- [ ] **Step 1: Write the failing tests**

In `forwarder_test.go`, replace the `#DeployAsDeployment` Context:

- "should be a deployment when all declared inputs are receivers" (no annotations, no pipelines needed).
- "should be a deployment when all declared inputs are receivers and an output uses AtLeastOnce delivery" (buffering must not change the decision).
- "should not be a deployment when any declared input is not a receiver" (e.g. one `application` + one receiver, even if the pipeline references only the receiver).
- "should not be a deployment when there are no inputs".

In `internal/controller/observability/collector_test.go`: remove the `clf.Annotations = map[string]string{constants.AnnotationEnableCollectorAsDeployment: ""}` line from `receiverForwarder` (it is receiver-only by declared inputs now) and confirm the receiver-forwarder expectations still hold.

- [ ] **Step 2: Run tests to verify they fail**

Run: `env $(make -s test-env) go test ./internal/api/observability/... ./internal/controller/observability/...`
Expected: FAIL — `HasOnlyReceiverSources` undefined; deployment cases fail while the annotation gate is still in place.

- [ ] **Step 3: Implement the predicates**

- `input_types.go`: add `HasOnlyReceiverSources` next to `HasReceiverSource`.
- `forwarder.go`: `DeployAsDeployment` body becomes `return Inputs(forwarder.Spec.Inputs).HasOnlyReceiverSources()`.
- `internal/constants/annotations.go`: delete `AnnotationEnableCollectorAsDeployment`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `env $(make -s test-env) go test ./internal/api/observability/... ./internal/controller/observability/...`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add internal/api/observability/input_types.go internal/api/observability/forwarder.go internal/constants/annotations.go internal/api/observability/forwarder_test.go internal/controller/observability/collector_test.go
git commit -m "LOG-10804: deploy receiver-only collectors as Deployments without annotation

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 3: Gate metadata-reader and SCC RBAC creation

**Files:**
- Modify: `internal/auth/rbac.go`, `internal/controller/observability/collector.go`
- Test: `internal/auth/rbac_test.go`, `internal/controller/observability/collector_test.go`

**Interfaces:**
- Consumes: `DeployAsDeployment` (Task 2).
- Produces: `func auth.ReconcileRBAC(k8sClient client.Client, rbacName, saNamespace, saName string, owner metav1.OwnerReference, needMetadataReader, needSCC bool) error` — create-or-skip for both grants; **no delete paths**.

- [ ] **Step 1: Write the failing tests**

`internal/auth/rbac_test.go` (add fake-client based tests; the file currently tests constructors only, so import `sigs.k8s.io/controller-runtime/pkg/client/fake` with the rbac scheme):

- "should create the metadata-reader binding when needed": `ReconcileRBAC(..., true, true)` → CRB `metadata-reader-<ns>-<sa>` exists.
- "should not create the metadata-reader binding when not needed": `ReconcileRBAC(..., false, true)` → CRB absent.
- "should create the SCC role/rolebinding when needed" and "should not create the SCC role/rolebinding when not needed": same create-or-skip pattern for role `<rbacName>-<saName>-scc` and rolebinding `<rbacName>-scc`.
- "should leave pre-existing grants untouched when not needed": seed the fake client with the CRB and SCC Role/RoleBinding, run `ReconcileRBAC(..., false, false)` → all three still exist (pins the no-cleanup boundary).

`internal/controller/observability/collector_test.go` (full `ReconcileCollector` harness):

- Receiver-only CLF (buffered and unbuffered variants): after reconcile, the `metadata-reader-<ns>-<sa>` CRB must NOT exist, the SCC Role/RoleBinding must NOT exist, and the workload is a Deployment (not a DaemonSet).
- Non-receiver CLF (reserved-input pipelines or a declared application input — an ordinary CLF, not a singleton special case): CRB + SCC RBAC exist and workload is a DaemonSet (regression pin).

- [ ] **Step 2: Run tests to verify they fail**

Run: `env $(make -s test-env) go test ./internal/auth/... ./internal/controller/observability/...`
Expected: FAIL — `ReconcileRBAC` signature mismatch, no gating.

- [ ] **Step 3: Implement**

- `internal/auth/rbac.go`: rework `ReconcileRBAC` to the new signature:
  - `if needMetadataReader` → existing `reconcile.ClusterRoleBinding(...)` call; else → skip entirely.
  - `if needSCC` → existing Role + RoleBinding reconciliation; else → skip entirely.
  - Keep the legacy `<sa>-scc` Role cleanup loop as-is (it predates this fix).
- `internal/controller/observability/collector.go` `ReconcileCollector`: move the workload-shape computation above the RBAC call and reuse it:

```go
isDaemonSet := !internalobs.DeployAsDeployment(*context.Forwarder) // receiver-only ⇒ Deployment
auth.ReconcileRBAC(context.Client, context.Forwarder.Name, context.Forwarder.Namespace,
    context.Forwarder.Spec.ServiceAccount.Name, ownerRef, /*needMetadataReader*/ isDaemonSet, /*needSCC*/ isDaemonSet)
```

  (delete the later duplicate `isDaemonSet := ...` line at ~109).
- Do **not** touch `cleanupClusterScopedResources` and do not add delete paths for any grant.

- [ ] **Step 4: Run tests to verify they pass**

Run: `env $(make -s test-env) go test ./internal/auth/... ./internal/controller/observability/...`
Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add internal/auth/rbac.go internal/controller/observability/collector.go internal/auth/rbac_test.go internal/controller/observability/collector_test.go
git commit -m "LOG-10804: stop granting metadata-reader and logging-scc to receiver-only collectors

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 4: Data-dir volume follows workload type

**Files:**
- Modify: `internal/collector/collector.go`, `internal/collector/vector/visitors.go`
- Test: `internal/collector/collector_test.go`

**Interfaces:**
- Consumes: Task 2 predicate (indirectly, via `Factory.isDaemonset`).
- Produces:
  - `type Visitor func(collector *v1.Container, podSpec *v1.PodSpec, resNames *factory.ForwarderResourceNames, namespace, logLevel string, useHostPathDataDir bool)` (signature change; vector's `CollectorVisitor` is the only implementation).
  - `Factory.NewPodSpec` computes `useHostPathDataDir := f.isDaemonset` (buffering is irrelevant: receiver-only Deployments always use emptyDir) and passes it to `f.Visit`.

- [ ] **Step 1: Write the failing tests**

In `internal/collector/collector_test.go` `#NewPodSpec` (follow the existing `Factory` construction pattern in `Factory#Daemonset`):

- "should use an emptyDir data dir for a deployment": build the Factory with `isDaemonset=false`; assert the data-dir volume (name `common.DataDir`) is `EmptyDir` (and no longer `HostPath`).
- "should use a hostPath data dir for a daemonset": `isDaemonset=true`; assert the volume is `HostPath` at `GetDataPath(ns, name)`.
- "should not apply the spc_t security context for a deployment": `isDaemonset=false`; assert the container has no SELinux `spc_t` context (already true today — pins it against regressions from this task).

- [ ] **Step 2: Run tests to verify they fail**

Run: `env $(make -s test-env) go test ./internal/collector/...`
Expected: FAIL — volume is always hostPath today; `Visitor` signature lacks the new param.

- [ ] **Step 3: Implement**

- `internal/collector/collector.go`:
  - Extend the `Visitor` type signature with `useHostPathDataDir bool`.
  - In `NewPodSpec`, pass `f.isDaemonset` as that argument to `f.Visit`.
  - Leave `AddSecurityContextTo` gated on `f.isDaemonset` inside `NewCollectorContainer` — unchanged.
- `internal/collector/vector/visitors.go` `CollectorVisitor`: accept the new param; when true add the existing `HostPath` volume, otherwise an `EmptyDir` volume source. The data-dir `VolumeMount` keeps `ReadOnly: false` and `MountPath: GetDataPath(namespace, resNames.ForwarderName)`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `env $(make -s test-env) go test ./internal/collector/...`
Expected: PASS

- [ ] **Step 5: Run the full unit suite for cross-package fallout**

Run: `env $(make -s test-env) go test ./internal/... ./api/...` and `make build`
Expected: PASS / clean build (the Visitor signature change may surface additional call sites — fix mechanically).

- [ ] **Step 6: Commit**

```bash
git add internal/collector/collector.go internal/collector/vector/visitors.go internal/collector/collector_test.go
git commit -m "LOG-10804: use an emptyDir data dir for receiver-only deployments

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 5: End-to-end verification and e2e test updates

**Files:**
- Modify: `test/e2e/collection/deployment/collector_as_deployment_test.go`

**Interfaces:**
- Consumes: everything from Tasks 1–4 (behavioral, no code).

- [ ] **Step 1: Update the e2e test**

- Remove the `deploymentAnnotation` and its use on the forwarder.
- Change the SA authorization from `framework.ClusterRoleCollectInfrastructureLogs` to `framework.ClusterRoleCollectAuditLogs` (HTTP receiver → audit virtual permission; constant exists in `test/framework/e2e/auth.go`).
- Add assertions after the collector is deployed: the workload is a `Deployment` (no DaemonSet); the `metadata-reader-<ns>-<sa>` ClusterRoleBinding does not exist; the SCC Role/RoleBinding do not exist.
- Add a `When("an output is tuned for AtLeastOnce delivery")` variant that adds `Tuning: &obs.BaseOutputTuningSpec{DeliveryMode: obs.DeliveryModeAtLeastOnce}` to the HTTP output and asserts the same RBAC absence (buffering changes nothing) and that logs still forward end-to-end.

- [ ] **Step 2: Run the e2e suite against a cluster (manual gate)**

Run: `env $(make -s test-env) go test ./test/e2e/collection/deployment/... -v` (requires a test cluster; if none is available in this environment, mark this step as pending and say so — do not claim it passed).
Expected: PASS. Also verify the negative case by hand once: remove the `AllowClusterRole` grant and confirm the CLF reports `Authorized=false` and no collector runs (breaking-change behavior).

- [ ] **Step 3: Commit**

```bash
git add test/e2e/collection/deployment/collector_as_deployment_test.go
git commit -m "LOG-10804: update e2e for receiver-only deployment behavior

Co-Authored-By: Claude Code <noreply@anthropic.com>"
```

---

### Task 6: Release notes and Jira documentation (breaking change)

**Files:**
- Create: release-note draft (via the `add-release-notes` skill) — content posted to LOG-10804, not committed to the repo unless the repo's RN convention requires it (check with the skill's output).

**Interfaces:**
- Consumes: final behavior from Tasks 1–5.

- [ ] **Step 1: Generate the release note**

Invoke the `add-release-notes` skill for LOG-10804. Content must cover, at minimum:
  - **Breaking change**: receiver inputs now require virtual permissions — HTTP receivers require `collect audit logs`, syslog receivers require `collect infrastructure logs` on the CLF's ServiceAccount. Advise creating the permission **before** upgrading; otherwise the CLF reports `Authorized=false` and the collector is not deployed.
  - Receiver-only CLFs are now deployed as a Deployment (previously a DaemonSet, or Deployment only with the dev-preview annotation `logging.openshift.io/dev-preview-enable-collector-as-deployment`, which is removed).
  - Receiver-only CLFs no longer get the `metadata-reader` ClusterRoleBinding or `logging-scc` use **created**; grants created by earlier operators are not removed by this fix (stale-grant cleanup is tracked as separate cluster resource cleanup work) and can be deleted manually if desired.
  - Disk-buffered (`AtLeastOnce`) receiver-only deployments buffer to emptyDir: buffer contents survive container restarts but not pod rescheduling.
  - Declared-but-unreferenced inputs now require their collection permission.

- [ ] **Step 2: Post to Jira and update the KCS**

Add the RN draft as a comment on LOG-10804 (via `addOrEditJiraIssueComment`) and note the doc implications for the existing KCS mitigation article. Flag to Jeff that docs/RN sign-off should precede the code PR merge per the action plan.

- [ ] **Step 3: No commit** (Jira content only) — report the comment URL back.

## Post-implementation revision (2026-12-16)

After the final review, the constraint "creation-gating only — no RBAC deletion" was revised per a follow-up instruction: the implementation (rebased onto upstream master as a single squashed commit) now also **prunes** the `metadata-reader` ClusterRoleBinding for a receiver-only CLF's service account, following the LOG-10824 pattern — discovered by RoleRef + subject (never by name), guarded against sibling CLFs that still need the binding and against the LogFileMetricExporter's binding, and executed on the reconcile, validation-failure (undeploy), and forwarder-deletion paths. The SCC Role/RoleBinding remains creation-gated only; the CLF finalizer, operator RBAC regen, and container-source scoping remain in LOG-10824.

Additionally (2026-12-16, follow-up instruction): the receiver-only Deployment's **replica count is preserved across reconciles** — `reconcile.Deployment` keeps whatever is already running so users can adjust it directly on the Deployment (e.g. `kubectl scale`, including scale-to-zero); the operator's default (2) applies only when the Deployment is first created. Covered by `internal/reconcile/deployment_test.go`.
