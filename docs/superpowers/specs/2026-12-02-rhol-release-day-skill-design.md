# rhol-release-day Skill — Design

Codifies the **Validation** and **Release** sections of the z-stream runbook (Google Doc "OpenShift Logging z-stream Release Steps") into a skill: the release-notes PR check, the pre-trigger gates, triggering the production release, and watching it through. Post-release tasks are out of scope — they are already covered by existing skills (`rhol-release-plan` for the next release ticket, `rhol-version-incrementer` for version bumps).

## Intent and why

Release day currently lives in Calvin's head and in the runbook doc. The two sections in scope are highly mechanical (search a PR, diff issue lists, start a Tekton pipeline with two params, poll runs) but error-prone and easy to forget — 6.0.18 shipped with no release-notes PR from docs because nobody checked 1–2 days ahead. The skill makes the check automatic and the release trigger guarded.

## Goals

- **RN PR check** (runnable 1–2 days before release day, and again on release day): find the release-notes PR in `openshift/openshift-docs` by title pattern (`Add Logging <X.Y.Z> z-stream release notes`) and/or the matching OBSDOCS ticket. If missing, alert the user to ping John Wilkins — never ping automatically.
- **RN PR validation**: when the PR exists, compare its CVE list and fixed-issue content against the ART ticket's issue/CVE list and the shipment MR's advisory YAML; report any mismatch (missing CVE, extra issue, wrong version) for the user to take to docs.
- **Pre-trigger gates**: verify QE confirmation (LOG release issue checkboxes), MR is open, and the MR looks green (approvals present, `stage-release-success` label, `product:` labels on files) — read-only, best-effort via the anonymous GitLab API; the pipeline re-validates anyway.
- **MR approval**: always manual. The skill tells the user to approve in the GitLab UI and waits for confirmation. No GitLab token, no auto-approval.
- **Trigger prod release with guardrail**: start `trigger-prod-release` (Tekton, `art-logging-tenant` on artc2023) with `dry-run=true`, show the output, then re-run with `dry-run=false` only after explicit user approval (AskUserQuestion gate). Final `dry-run=false` re-run after all pipelines succeed is what merges the MR — also behind the approval gate.
- **Watch**: poll the PipelineRuns the skill itself started (old runs get pruned, so never rely on listing historical runs). Watch order: application release (logging-6-0) → FBC releases (fbc-logging-6-0). After the app release completes, surface the prod advisory link so the user can add it to the RN PR and the pinned Slack message; offer to draft those updates (posting is a write — needs go-ahead).
- **LOG issue bookkeeping**: offer to tick the "Production release" checkboxes on the LOG release issue after each step lands (Jira write — needs go-ahead).

## Non-goals / anti-goals

- No automatic Slack pings to docs or anyone (alert the user, who pings).
- No GitLab writes of any kind (MR approval, merge, comments) — manual.
- No triggering of the production release without an explicit approval step in between the dry-run and the real run.
- No post-release cleanup (next-release ticket, version bumps, closing `no-rn` issues) — existing skills cover it.

## Inputs

Single input: the **release version** (e.g. `6.0.18`). Everything else is derived: LOG release issue (search Jira for the z-stream issue with that fix version), ART issue (linked from LOG issue), shipment MR URL (Git Pull Request field on the ART issue), group/assembly (from the ART issue description).

## Mechanics (settled during recon, 2026-12-02)

- RN PR search: `gh search prs --repo openshift/openshift-docs` on the title pattern; OBSDOCS Jira search as fallback (`summary ~ "Z-stream release notes"` + version).
- MR advisory read: anonymous GitLab API v4 on `gitlab.cee.redhat.com` — `merge_requests/<id>/diffs` for the file list, then `repository/files/<path>/raw?ref=<head_sha>` for each file. No auth needed for reads; confirmed working.
- Pipeline: `oc` is already logged into artc2023 with `art-logging-tenant` namespace. `trigger-prod-release` takes `mr-url` and `dry-run` (default `true`). Start via `oc create -f` PipelineRun or `tkn pipeline start`; the skill verifies the context before starting.
- Advisory link: stage advisory URL is in the MR's image yaml; the prod advisory URL appears after the app release (Konflux release page / advisories repo). If it can't be found programmatically, ask the user rather than guessing.
- Slack: updates and drafts for the pinned message in `#logging-release-status` (channel `C020FFB891S`); posting only with go-ahead.

## Approaches considered

1. **One skill covering RN check + trigger + watch** (chosen) — the phases are one continuous runbook with shared derived inputs; splitting them means re-deriving the ART/MR context in each.
2. Separate "rn-pr-check" and "prod-release" skills — rejected: the RN check runs standalone 1–2 days early, but the same skill can be invoked at that time and simply stop after phase 1, so a separate skill buys nothing.
3. Fold post-release in — rejected: already covered by `rhol-release-plan` / `rhol-version-incrementer`.

## What's left to the builder

- Exact prompt/description wording for skill triggering (follow `superpowers:writing-skills`).
- Whether the RN-content validation compares CVE *keys* only or also per-component mapping (the advisory YAML lists CVE × component; the docs PR lists deduplicated CVEs) — recommend keys-only, noting the dedup.
- How to start the PipelineRun (oc manifest vs `tkn`) — pick whichever is present on the machine, verify first.
