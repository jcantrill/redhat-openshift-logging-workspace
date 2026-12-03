# rhol-release-agent — Design

Date: 2026-12-03
Status: draft (awaiting approval)

## Intent

A single orchestrator skill that acts as the release manager for a RHOL z-stream
release from triage decision to closed ticket. It composes the existing,
battle-tested skills instead of duplicating them, follows the two runbook docs
("OpenShift Logging z-stream Release Steps" and "Z-stream QE Testing"), and can
be invoked at any point in the lifecycle — it detects where the release already
is and continues from there. First live test target: Logging 6.5.5.

## Why

Every phase of a z-stream release already has a skill, but nothing connects
them. A release spans weeks (planning → candidate day → validation → release
day → post-release); without a conductor with persistent state, each session
re-derives context from scratch. The two Google-Docs runbooks describe the
whole process for humans; this skill encodes their stage order and hand-offs.

## Goals

- `/rhol-release-agent [version]` as the single entry point for a release.
- Follows doc 1's stage structure exactly: Planning → Preparation →
  Validation → Release → Post-release, with doc 2 as the embedded QE
  sub-process during Validation.
- Delegates every phase's mechanics to the authoritative sub-skill via the
  Skill tool; sub-skills stay the source of truth.
- Persists per-release state in `.release-agent/state-<version>.json`
  (pattern proven by rhol-zstream-validation).
- On invocation, detects the release's current lifecycle position from live
  evidence (LOG issue, ART issue, shipment MR, QE checkboxes, advisory) and
  resumes there — even if the agent never drove the earlier stages and no
  state file exists.
- Stops at every stage transition for a human decision. Never approves MRs,
  triggers prod releases, posts to Slack, or transitions Jira without an
  explicit go-ahead.

## Non-goals

- No duplication or forking of sub-skill logic or scripts.
- No unattended operation, no auto-retry of prod pipelines.
- y-stream releases are out of scope (z-stream only).

## Anti-goals

- Absorbing the seven sub-skills into one mega-skill (duplication, drift).
- A static checklist with no state or detection (re-derivation problem).

## Constraints

- Depends on skills from open PRs #44 (rhol-qe-trigger-e2e-tests),
  #45 (rhol-zstream-validation), #47 (rhol-release-day). The new skill's PR
  must stack on those branches or land after they merge.
- Jira via Atlassian MCP (cloudId 2b9e35e3-6bd3-4cec-b838-f4249ee02432);
  gh CLI; oc/tkn on the ART cluster; gangway token for CI; Slack MCP for the
  pinned status message.
- Workspace rule: ask before commits/pushes (memory: ask-before-commit-push).

## Approaches

1. **Orchestrator with per-release state + evidence-based detection**
   (chosen) — SKILL.md + references; invokes sub-skills; state file per
   version; detection from live Jira/MR evidence. Sub-skills stay
   authoritative; release can start mid-lifecycle.
2. **Mega-skill absorbing all content** — rejected: forks seven skills'
   logic and scripts; drifts immediately; the PR skills are battle-tested
   and shouldn't be duplicated.
3. **Runbook-only checklist** — rejected: no resume across a multi-week
   lifecycle; no detection; re-derives context every invocation.

## Design

### Stage model (doc 1)

| Stage | Name | Delegates to | Evidence of completion |
|---|---|---|---|
| S0 | Planning | `rhol-release-plan` | LOG release issue exists, dates/sprint set |
| S1a | Preparation: issue collection | `release-issue-auditor`, `rhol-add-release-notes` for missing RNs | issue list written to ART issue; no flagged issues |
| S1b | Preparation: builds + staging | `find_fbc_builds.sh` (from rhol-zstream-validation, run directly); ART issue build info; `rhol-release-plan` fbc-release-pipeline reference for the staging trigger | shipment MR open with `stage-release-success`, advisory YAML checked against issue list |
| S2 | Validation (QE) | `rhol-zstream-validation` (compare → deploy/maxOSV → CI → triage → report); IBM-arch checkbox check via Jira; `rhol-release-day` Phase 1 for the RN PR | QE checkboxes ticked on LOG issue; RN PR validated (or docs pinged) |
| S3 | Release | `rhol-release-day` Phases 2–4 (gates, guarded trigger, watch) | shipment MR merged; advisory live; prod links posted |
| S4 | Post-release | `rhol-release-close` (+ optional next-version creation, `rhol-version-incrementer`) | LOG release closed; versions bumped |

### Detection (where to continue)

Ordered evidence chain, checked live on every invocation — state file first,
then Jira/GitLab evidence (reality may have advanced past recorded state):

1. State file exists → resume recorded stage, re-verified against evidence.
2. LOG release issue for version missing → S0.
3. ART issue missing/not linked → S0 incomplete (resume `rhol-release-plan` step 6, which creates it).
4. Audited issue list not yet in state and ART issue unfilled → S1a.
5. Shipment MR missing → S1b (staging trigger).
6. MR open + `stage-release-success` without recorded QE sign-off → S2
   (QE checkboxes are advisory — sign-off is a recorded gate decision).
7. QE sign-off recorded + RN PR validated → S3.
8. MR merged / advisory live → S4.
9. LOG issue closed + version released + bumps done or declined → done
   (offer next z-stream setup once).

### State schema

`.release-agent/state-<version>.json`: `{ version, stage, phase, actions[],
references: { log_issue, art_issue, issue_list, shipment_mr, advisory_url,
fbc_pullspecs, eventrouter_nvr, prow_job_ids, rn_pr }, gate_decisions: {},
updated_at }`. Gate decisions are never re-asked on resume, and detection
never moves a release backward on transient evidence (wiped MR label,
unticked advisory checkboxes).

### Gates

Every stage transition requires explicit user confirmation. The agent may
draft Slack pinned-message updates and Jira comments but never posts without
approval. All sub-skill gates (dry-run before prod, MR approval in UI, QE
triage decisions) are honored as-is.

### Skill layout

- `SKILL.md` — role, invocation, stage table, detection procedure, gates,
  state handling.
- `references/phase-map.md` — per-stage wiring: sub-skill invoked, inputs,
  completion evidence, failure hand-off.
- `references/detection.md` — the evidence chain in detail (JQL, MR API
  calls, checkbox locations).

## What's left to the builder

- Exact JQL / field IDs for detection (reuse release-issue-auditor's static
  field map and release-day's Phase 0 derivation chain).
- Whether S1a/S1b split needs a sub-phase state marker.
- PR stacking order against #44/#45/#47.

## Testing plan

Drive the real 6.5.5 release: invoke `/rhol-release-agent 6.5.5`, verify it
correctly detects the current stage (ticket likely exists already), and run
the next phase under supervision.
