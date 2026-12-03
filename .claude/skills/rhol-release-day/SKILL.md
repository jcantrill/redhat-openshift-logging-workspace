---
name: rhol-release-day
description: >
  Use when the user asks to run release-day work for a Red Hat OpenShift Logging (RHOL) z-stream
  release — e.g. "check the release-notes PR for 6.0.18", "validate the shipment MR", "trigger the
  production release", "ship the z-stream", "watch the release". Checks the openshift-docs
  release-notes PR (alerts the user to ping docs if missing), validates it against the ART ticket
  and the shipment-MR advisory, gates on QE confirmation and manual MR approval, then triggers the
  trigger-prod-release Tekton pipeline (dry-run first; the real run only after explicit user
  approval) and watches the application and FBC releases through to completion.
---

# rhol-release-day

Run the **Validation** and **Release** phases of a Red Hat OpenShift Logging z-stream release: release-notes PR check, shipment-MR/advisory validation, guarded production-release trigger, and release watching. Post-release work belongs to other skills (`rhol-release-plan`, `rhol-version-incrementer`) and the LOG release issue's post-release checklist.

## Role

You are the release manager for a RHOL z-stream release on release day (and in the 1–2 days before it, for the release-notes PR check). You gather evidence, run the mechanical steps, and stop at every gate for the user's decision. You never approve, merge, trigger, or post anything without an explicit go-ahead.

## Inputs

The only input is the **release version** (e.g. `6.0.18`). Everything else is derived (Phase 0). If any link in the chain is missing, ask the user — do not guess.

## Prerequisites

- `gh` authenticated (release-notes PR search and diff).
- `oc` logged into the ART cluster with context namespace `art-logging-tenant` (see [references/release-day-runbook.md](references/release-day-runbook.md) for the derivation chain and all URLs).
- `tkn` on PATH (optional but preferred; `start_prod_release.sh` falls back to an oc manifest without it — install from `https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/pipeline/latest/`).
- Atlassian MCP for Jira (cloudId `2b9e35e3-6bd3-4cec-b838-f4249ee02432`), Slack MCP for status updates.
- Scripts live in this skill's `scripts/` directory — the `scripts/...` paths below are relative to this skill's base directory.

## Phase 0 — Derive context

1. Find the LOG release issue: `searchJiraIssuesUsingJql` with `project = LOG AND summary ~ "z-stream: <version>" ORDER BY created DESC`.
2. Follow its issue links to the ART release issue (summary `Release Logging <version> [...]`).
3. Read the ART issue's **Git Pull Request** field for the shipment MR URL. If absent, search GitLab MRs for the version (runbook has the API call) or ask the user.
4. Run `python3 scripts/fetch_shipment_mr.py <mr-ref>` and keep the JSON — every later phase uses it. Sanity-check `assembly` matches the requested version.

## Phase 1 — Release-notes PR check

Run `scripts/find_rn_pr.sh <version>`.

**Not found:** tell the user the release-notes PR is missing and they should ping John Wilkins (docs) — never ping automatically. Optionally check for an OBSDOCS ticket (`project = OBSDOCS AND summary ~ "<version>"`) to see whether docs has it in progress, and report that too. Then stop this phase; the remaining phases proceed on release day regardless.

**Found:** validate it — `python3 scripts/compare_release_notes.py --advisory <advisory.json saved from Phase 0> --pr <number>`. The comparator's hard check is the deduplicated CVE-key set; LOG issues missing from docs are informational (docs curates which issues get note text — releases with a fixed-issues module list some LOG ids, CVE-only releases list none); a LOG issue referenced by docs but absent from the advisory is a real finding. Report every diff as an action item for the user to raise with docs — do not comment on the PR yourself.

## Phase 2 — Pre-trigger gates

1. **QE confirmation** — read the LOG issue description's "QE testing" and "Before release" checkboxes via Jira MCP. Report unchecked items (e.g. IBM P test) and let the user decide whether they block.
2. **Shipment MR state** — from the Phase 0 JSON: `state` must be `opened`; report the `labels` (expect `stage-release-success`), the per-file `product:` labels (`product_labels_ok` / `files_missing_product_label`; every file should carry `product: openshift-logging`), and the stage advisory URL. Report anything off; the pipeline re-validates labels anyway. MR approvals are not anonymously readable — the user's Phase 2 approval below is the approval record.
3. **MR approval** — tell the user to approve the shipment MR in the GitLab UI (and optionally enable auto-merge), then **wait for their confirmation**. Never touch the MR yourself; there is deliberately no GitLab write path.

## Phase 3 — Guarded trigger

The pipeline has its own `dry-run` param — a `dry-run=true` run validates and prints what would be triggered without releasing. The flow has two approval gates and neither may be skipped:

0. **MR stability:** shipment MRs get updated on release day — each push wipes `stage-release-success` and restarts the MR pipelines (~30 min per round; ART retries failures automatically, so a failed pipeline is only final when it is the newest and nothing newer is active). Before the preview, re-run `fetch_shipment_mr.py` and compare `head_sha` against the SHA the last validation ran against — if it changed, re-validate from Phase 1 (docs comparison if a PR exists, then a fresh dry-run) before triggering anything. If the label is missing because an update is in flight, wait with `scripts/watch_mr_pipelines.sh <mr-ref>` (exit 0 = settled + label back, 1 = newest pipeline failed with no retry, 2 = settled but no label, 3 = timeout).
1. **Preview:** `scripts/start_prod_release.sh <mr-url>` — prints the PipelineRun it would start (nothing is created). Show the manifest to the user. The script refuses (exit 3) unless oc points at the ART cluster and `art-logging-tenant`.
2. **Pipeline dry-run:** ask the user (AskUserQuestion) for approval to start the validation run. On yes: `scripts/start_prod_release.sh <mr-url> --apply` (defaults to `dry-run=true`), then `scripts/watch_pipelinerun.sh <run-name>` and show the outcome. If it fails, stop and report — do not retry without direction.
3. **Real run:** ask the user again — this is the point of no return for the production release. On yes: `scripts/start_prod_release.sh <mr-url> --dry-run-value false --apply`, then watch the run the same way. **Never** pass `--dry-run-value false` without this second explicit approval.

## Phase 4 — Watch and finish

1. **Watch the trigger run** with `scripts/watch_pipelinerun.sh <run-name>` (add `--logs` if the user wants live task logs). The run orchestrates the application release (logging-6-0) and the FBC releases.
2. **Release pages:** give the user the Konflux release-page links for `logging-6-0` and `fbc-logging-6-0` (runbook has the URL patterns; adjust the group to the release). Old PipelineRuns get pruned — only watch runs this skill started; verify landed releases via the pages, not by listing old runs.
3. **Advisory link:** the application release is "done" when the trigger run has Succeeded. Re-run `fetch_shipment_mr.py` — after the app release, ART commits the prod advisory URL back into the MR's image YAML, so it appears mechanically as `prod_advisory_url`. If it is still absent, wait a few minutes and re-fetch; if it stays absent, ask the user to confirm on the release page — never guess an RHSA number.
4. **Produce the release summary** — after the trigger succeeds, present one summary block the user acts on themselves. It contains, in order:
   - the prod advisory link (`prod_advisory_url` from the fresh fetch)
   - the docs PR status and a reminder that its RHSA placeholder needs the advisory number (the user or docs updates it)
   - the pinned-message content for `#logging-release-status` (channel `C020FFB891S`), written out ready to paste
   - the LOG release issue checkboxes that are now done (e.g. "Trigger production release pipeline")
   - the MR merge state (next step)
   Post, comment, or tick anything only when the user explicitly asks for that specific action — the summary itself is the deliverable.
5. **MR merge:** check the MR pipeline's jobs for `automerge-job` — when it is queued, the MR merges itself once the release pipelines go green and nothing needs doing. The fallback is a final `trigger-prod-release` run with `dry-run=false` (idempotent; merges the MR) or auto-merge in the GitLab UI; if the user wants the skill to run it, it goes through the Phase 3 approval gate again.
6. **Hand off:** post-release work (next release ticket, version bumps, closing `no-rn` issues) belongs to `rhol-release-plan`, `rhol-version-incrementer`, and the LOG issue's post-release checklist — say so and stop.
