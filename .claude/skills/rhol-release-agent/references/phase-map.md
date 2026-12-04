# Phase map — per-stage wiring

One section per stage. Each names the sub-skill to invoke (or script to run
directly), what it needs, what to capture into state, when the stage is
done, what to do on failure, and the gate to the next stage.

**Before invoking any sub-skill**, confirm it exists under
`.claude/skills/<name>`. If absent, stop and tell the user which PR
provides it: `rhol-qe-trigger-e2e-tests` (#44),
`rhol-zstream-validation` (#45), `rhol-release-day` (#47). Never improvise
a stage.

**Script paths** are relative to the workspace root, e.g.
`.claude/skills/rhol-zstream-validation/scripts/find_fbc_builds.sh`.

**Slack** (#logging-release-status, channel id `C020FFB891S`): the agent
may *draft* pinned-message updates in S1b and S3, shows the draft, and
posts only after the user approves. Never post unattended.

## S0 — Planning

- **Invoke:** Skill tool → `rhol-release-plan`, args `<version>`. It
  creates the LOG release tracking issue (clone of LOG-4933) and the ART
  release request issue, linked.
- **Inputs:** version; release date and sprint if the user has them
  (otherwise the sub-skill asks).
- **Capture:** `references.log_issue`, `references.art_issue` (keys).
- **Done when:** LOG issue exists with dates, fix version, sprint set;
  `template` label removed; subtask `CLONE ` prefixes cleaned.
- **On failure:** sub-skill reports its own errors; stop and relay them.
- **Gate:** user reviews the created issues before moving to S1a.

## S1a — Preparation: issue collection

- **Invoke:** Skill tool → `release-issue-auditor`, args `<version>`. It
  collects the fix-version issues, checks QE-ready statuses, release-note
  fields, private-issue rules, `/hold` on open PRs, sprint assignment, and
  triages findings interactively.
- **Then, for issues missing release-note text:** Skill tool →
  `rhol-add-release-notes` with the issue keys. CVE issues need only RN
  type `CVE`. Private issues are `no-rn` or linked to a public issue.
- **Inputs:** version.
- **Capture:** `references.issue_list` (the surviving audited list, as
  issue keys) and `references.art_issue` if newly found; note audit
  findings in `actions`. **Exclude from `issue_list`** every issue
  labeled `no-rn` or with RN Type "Release Note Not Required" — those do
  not ship in the errata and must not be written to the ART issue or
  passed to `release-from-fbc` (the artcd bot fetches each key, and
  restricted ones fail the whole pipeline with a Jira 404; seen on
  6.5.5: LOG-9872).
- **Done when:** the audit reports no unresolved findings and the
  surviving issue list is recorded in state (`references.issue_list`).
  The ART issue is **not** written in S1a — `rhol-release-plan` writes
  the issue list and build information together in one step-6c edit,
  which is S1b's job.
- **On failure:** unresolved audit findings are the user's triage calls —
  present them, never resolve silently.
- **Gate (`S1a->S1b`):** user confirms the audited issue list is final.

## S1b — Preparation: builds + staging

This stage is `rhol-release-plan`'s steps 6b → 6c → 6d, in order:

- **Step 6b — build discovery:** follow
  `.claude/skills/rhol-release-plan/references/konflux-builds.md`: check
  component builds and staging releases (staging must be newer than the
  components), collect the **eventrouter NVR** from the most recent
  eventrouter staging release's annotations (eventrouter is not in the
  FBCs — it must be collected separately), then for each operator's latest
  successful group of FBC runs note the **FBC IMAGE_DIGEST** from each
  PipelineRun's results — forming digest pullspecs
  `quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc@sha256:<digest>`
  (the stream's OCP-version count × operators, not a fixed eight).
  As a cross-check you may run
  `bash .claude/skills/rhol-zstream-validation/scripts/find_fbc_builds.sh <version> [--package <pkg>]`
  (scope to one package only for single-package z-streams); on success it
  prints nothing — read the result with
  `python3 .claude/skills/rhol-zstream-validation/scripts/lib/state.py <version> get builds`.
  Do **not** enter the full `rhol-zstream-validation` flow.
- **Step 6c — write the ART issue:** `rhol-release-plan` step 6c writes
  the audited issue list (from `references.issue_list`) and the build
  information (eventrouter NVR + FBC digest pullspecs from step 6b) to
  the ART issue in one edit, after showing a **summary of everything that
  will be written** and getting the user's confirmation. Never edit the
  ART issue content yourself outside that confirmed step.
- **Step 6d — staging release:** follow
  `.claude/skills/rhol-release-plan/references/fbc-release-pipeline.md`.
  Show the populated `release-from-fbc` command and get confirmation
  before any non-dry-run — a real run creates the shipment MR.
- **Inputs:** version; ART issue key; `references.issue_list`;
  Konflux cluster access. **Before step 6b, verify access:** run
  `oc whoami` and confirm the context points at the kflux cluster — if it
  errors, times out, or points at another cluster, ask the user to run
  exactly:
  `oc login --web https://api.kflux-ocp-p01.7ayg.p1.openshiftapps.com:6443/`
  (web SSO login — the agent cannot perform it). **Connection to the
  corporate VPN is required to complete the login** — API timeouts during
  `oc login` or `oc whoami` usually mean the VPN is down. A stale
  `art.kubeconfig` or a context pointing at `api.artc2023...` is the ART
  production cluster, **not** Konflux; do not use it for build discovery.
- **Capture:** `references.fbc_pullspecs`, `references.eventrouter_nvr`,
  `references.shipment_mr` once created.
- **Done when:** ART issue carries the issue list + build info; shipment
  MR is open with `stage-release-success`; the MR's advisory YAML checked
  against the issue list; QE pinged that builds are ready; pinned Slack
  message drafted (and posted on approval).
- **On failure:** pipeline failures — report, never re-trigger without
  direction. MR label missing while pipelines run: use
  `.claude/skills/rhol-release-day/scripts/watch_mr_pipelines.sh <mr-ref>`
  to wait for settle.
- **Gate (`S1b->S2`):** user confirms staging is complete and QE has the
  build.

## S2 — Validation (QE)

- **Invoke:** Skill tool → `rhol-zstream-validation`, args `<version>`.
  It drives catalog comparison, cluster deploy + maxOSV, CI triggering,
  failure triage, and the report — with its own five human gates. Let its
  gates run; do not shortcut them.
- **IBM-arch check:** read the LOG issue's "QE testing" checkboxes for
  **IBM P** and **IBM Z**; report the owners (@jdarapu, @arukasar,
  @vdukare) if unticked — the user chases it, not the agent.
- **RN PR check:** run directly —
  `bash .claude/skills/rhol-release-day/scripts/find_rn_pr.sh <version>`,
  then, if found,
  `python3 .claude/skills/rhol-release-day/scripts/compare_release_notes.py --advisory .release-agent/<version>-mr.json --pr <number>`.
  Missing PR → report that docs should be pinged (John Wilkins); never
  ping automatically.
- **Inputs:** version; a cluster kubeconfig for the deploy phase (the
  sub-skill asks at its gate); gangway token for CI.
- **Capture:** `references.prow_job_ids`, `references.rn_pr`.
- **Done when:** the validation report is delivered; RN PR validated or
  docs pinged; and the user gives QE sign-off. The LOG issue's QE
  checkboxes are **advisory** — the team often ships without ticking
  them, so sign-off is the user's spoken decision recorded as the
  `S2->S3:qe_signoff` gate, not a checkbox state.
- **On failure:** the sub-skill's triage gates own it; re-triggering CI
  is always a user decision.
- **Gate (`S2->S3:qe_signoff`):** user confirms QE sign-off and the
  release date.

## S3 — Release

- **Invoke:** Skill tool → `rhol-release-day`, args `<version>`. Its
  Phase 0 re-derives the LOG issue → ART issue → shipment MR chain (fine —
  reads only), then Phase 1 checks the RN PR, Phases 2–4 run the
  pre-trigger gates, the guarded production trigger (dry-run first, real
  run only on the user's explicit approval), and the release watch.
- **Inputs:** version; oc logged into the ART cluster
  (`art-logging-tenant`); tkn on PATH.
- **Capture:** `references.advisory_url` once live; prod release links in
  `actions`.
- **Done when:** shipment MR merged (automerge), advisory live, prod
  links added to the RN PR and the pinned Slack message (drafts shown,
  posted on approval).
- **On failure:** partial FBC failures retry automatically (ART); report
  and wait — never re-trigger the prod pipeline without direction.
- **Gate:** user confirms the release is done (advisory live).

## S4 — Post-release

- **Invoke:** Skill tool → `rhol-release-close`, args `<version>` (or the
  shipment MR URL from state). It sets the release date, marks the
  version released, and closes the LOG tracking issue — and its own
  Steps 6–8 already offer next-version creation (`X.Y.(Z+1)`) and the
  operator version bumps (CLO, loki-operator, plus ocp-build-data).
  Let those offers run inside `rhol-release-close`; do **not** invoke
  `rhol-version-incrementer` or `rhol-release-plan` again on top of them.
- **Inputs:** version; `references.shipment_mr`, `references.advisory_url`.
- **Capture:** final `actions` entries; a declined bump as
  `gate_decisions["S4:bump_declined"]`; stage → `DONE`.
- **Done when:** LOG release closed and version released, with bumps done
  or declined. Bumps are optional — a recorded decline finishes the
  stage.
- **On failure:** relay; Jira write errors are retried only on direction.
- **Gate:** none — report completion and stop. The offer to set up the
  **next** z-stream (`rhol-release-plan`) happens once, at `DONE`.
