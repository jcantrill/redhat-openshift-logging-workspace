# rhol-release-agent Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build `rhol-release-agent`, an orchestrator skill that drives a RHOL z-stream release end to end by delegating to existing skills, with per-release state and evidence-based lifecycle detection, then validate it against the live 6.5.5 release.

**Architecture:** A pure-instruction skill (no scripts of its own) in `.claude/skills/rhol-release-agent/` — `SKILL.md` for role/stages/gates/state, `references/detection.md` for the evidence chain that locates a release in its lifecycle, `references/phase-map.md` for per-stage sub-skill wiring. It invokes existing skills via the Skill tool and reuses their scripts directly where a single phase is needed (build discovery).

**Tech Stack:** Claude Code skill format (SKILL.md + references, Markdown), Atlassian MCP (Jira), gh CLI, GitLab anonymous API, skillsaw linter (`make lint`).

**Spec:** `docs/superpowers/specs/2026-12-03-rhol-release-agent-design.md`

## Global Constraints

- Stage codes are exactly: `S0` (Planning), `S1a` (Preparation: issue collection), `S1b` (Preparation: builds + staging), `S2` (Validation/QE), `S3` (Release), `S4` (Post-release), `DONE`. State records `stage` and `phase` as separate keys.
- State lives in `.release-agent/state-<version>.json`; schema keys: `version`, `stage`, `phase`, `actions`, `references` (`log_issue`, `art_issue`, `shipment_mr`, `advisory_url`, `fbc_digests`, `eventrouter_nvr`, `prow_job_ids`, `rn_pr`), `gate_decisions`, `updated_at`. Gate decisions are never re-asked on resume.
- Live evidence always wins over recorded state when they disagree.
- Every stage transition is a human gate. The agent never posts to Slack, approves MRs, triggers prod, or transitions Jira without an explicit go-ahead.
- Jira cloudId: `2b9e35e3-6bd3-4cec-b838-f4249ee02432`.
- Per workspace memory rule **ask-before-commit-push**: every commit step below pauses for the user's explicit approval before running.
- Frontmatter must follow the existing skill pattern: `name`, `description` (with trigger phrases), `argument-hint: '<version>'`.
- `.agents/skills/rhol-release-agent` is a relative symlink to `../../.claude/skills/rhol-release-agent` (repo convention, enforced by `make lint-symlinks`).
- Depends on skills from PRs #44/#45/#47; this work is committed on a branch stacked on `pr-47` (which contains the release-day skill; verify `rhol-qe-trigger-e2e-tests` and `rhol-zstream-validation` are also present on that branch — if not, branch from a merge of all three or from main after they land).

## Review Focus

Desk-checks below are the "tests" for an instructions-only skill; each focus line is pinned to its owning task.

1. **Malformed or missing version arg** (`"6.5"`, `"logging 6.5.5"`, `"v6.5.5"`, absent) — agent must normalize (`X.Y.Z`) and confirm with the user, never guess. Pinned in Task 1 desk-check.
2. **State file behind reality** (user did work outside the agent; Jira/MR ahead of recorded stage) — live evidence wins; settled gates are not re-asked. Pinned in Task 2 desk-check.
3. **Wrong or template LOG issue matched** (summary collision, `template` label not removed, different stream) — detection must disambiguate via labels + fix version and ask, not pick. Pinned in Task 2 desk-check.
4. **Missing sub-skill** (PR #44/#45/#47 not merged, skill absent from `.claude/skills/`) — agent must stop with install instructions, never improvise the phase. Pinned in Task 3 desk-check.
5. **Gate re-asked after resume** — resume reads `gate_decisions` before prompting. Pinned in Task 1 desk-check.

---

### Task 1: SKILL.md — orchestration core

**Files:**
- Create: `.claude/skills/rhol-release-agent/SKILL.md`

**Interfaces:**
- Consumes: nothing yet (first task).
- Produces: stage codes (`S0`–`S4`, `DONE`), the state-file schema and path convention, and relative links `references/detection.md` and `references/phase-map.md` (created in Tasks 2–3). SKILL.md must not inline their content — it points to them.

- [ ] **Step 1: Write the frontmatter and role section**

Frontmatter: `name: rhol-release-agent`; `description` triggers on phrases like "release logging 6.5.5", "drive the 6.5.5 z-stream", "continue the release", "where is 6.5.5", "run the release agent"; `argument-hint: '<version>'`. Role section: release manager across the whole lifecycle; gathers evidence, runs mechanical steps via sub-skills, stops at every gate; never approves/merges/triggers/posts without explicit go-ahead.

- [ ] **Step 2: Write the invocation and stage model**

Invocation: accept optional `<version>`; normalize to `X.Y.Z`; if absent or unparseable, ask (never guess). Stage table exactly as the design's (S0 Planning → `rhol-release-plan`; S1a → `release-issue-auditor` + `rhol-add-release-notes`; S1b → `find_fbc_builds.sh` (run directly from rhol-zstream-validation) + `rhol-release-plan`'s fbc-release-pipeline reference; S2 → `rhol-zstream-validation` + IBM-arch checkbox + `rhol-release-day` Phase 1; S3 → `rhol-release-day` Phases 2–4; S4 → `rhol-release-close` + `rhol-version-incrementer`). Each row: delegates-to, evidence of completion.

- [ ] **Step 3: Write state handling and the run procedure**

Run procedure, in order: (1) read `.release-agent/state-<version>.json` if present; (2) run detection per `references/detection.md` — live evidence wins; (3) report current stage + next action to the user; (4) on confirmation, execute the stage per `references/phase-map.md`, invoking sub-skills via the Skill tool; (5) after each stage, update state (Read/Edit/Write the JSON directly — no scripts) and record the gate decision. State section documents the full schema from Global Constraints and the never-re-ask rule.

- [ ] **Step 4: Desk-check SKILL.md**

Walk these five cases against the written file and record results: (a) invoked with no version → asks; (b) invoked with `logging 6.5.5` → normalizes to `6.5.5`; (c) resume flow reads `gate_decisions` before prompting; (d) stage transition requires confirmation; (e) every external action (Slack/MR/prod/Jira transition) is gated. Each must be answerable from SKILL.md text alone.

- [ ] **Step 5: Run `make lint` (skillsaw)**

Run: `make lint`
Expected: no new errors for `rhol-release-agent` (pre-existing errors in other skills may exist).

- [ ] **Step 6: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-agent/SKILL.md
git commit -m "feat(skills): add rhol-release-agent SKILL.md"
```

### Task 2: references/detection.md — evidence chain

**Files:**
- Create: `.claude/skills/rhol-release-agent/references/detection.md`

**Interfaces:**
- Consumes: stage codes and state schema from Task 1.
- Produces: `detect_stage(version) -> {stage, phase, evidence}` procedure used by SKILL.md's run procedure; the exact JQL, MCP calls, and script invocations later tasks and the live 6.5.5 validation rely on.

- [ ] **Step 1: Write the ordered evidence chain**

Ordered checks, each with the exact call: (1) state file exists → recorded stage, then re-verify; (2) JQL `project = LOG AND summary ~ "z-stream: <version>" ORDER BY created DESC` via `mcp__atlassian__searchJiraIssuesUsingJql` — reject/skip issues still carrying the `template` label, disambiguate by fix version `Logging <version>` when multiple match, ask the user when ambiguous; (3) follow LOG issue links to ART issue (summary `Release Logging <version>`) — missing → S1a; (4) ART issue build info (eventrouter NVR + FBC digests) and issue list — partially filled → S1a or S1b accordingly; (5) shipment MR — from ART issue's Git Pull Request field, else GitLab MR search (reuse `rhol-release-day`'s `fetch_shipment_mr.py`); missing → S1b; (6) MR open + `stage-release-success` but LOG issue QE/Before-release checkboxes unticked → S2; (7) QE confirmed + RN PR validated → S3; (8) MR merged / advisory live → S4; (9) LOG issue released + versions bumped → `DONE` (offer next z-stream). Include the rule: when state and evidence disagree, evidence wins and state is corrected without re-asking settled gates.

- [ ] **Step 2: Desk-check detection against all nine outcomes**

Fabricate one evidence scenario per chain step (1)–(9) (e.g., "LOG-12345 exists, no `template` label, no ART link" → S1a) and trace each through the written procedure; record the outcome for each. Also trace: (a) two LOG issues match the summary → procedure asks; (b) state file says S1b but MR shows `stage-release-success` → procedure advances to S2 without re-asking.

- [ ] **Step 3: Run `make lint`**

Expected: no new errors.

- [ ] **Step 4: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-agent/references/detection.md
git commit -m "feat(skills): add rhol-release-agent detection reference"
```

### Task 3: references/phase-map.md — per-stage wiring

**Files:**
- Create: `.claude/skills/rhol-release-agent/references/phase-map.md`

**Interfaces:**
- Consumes: stage codes from Task 1, detection's `references` keys from Task 2.
- Produces: per-stage instructions the run procedure executes: sub-skill name + args, inputs, state keys to capture afterward, completion evidence, failure hand-off.

- [ ] **Step 1: Write one section per stage (S0–S4)**

Each section contains: **Invoke** (exact Skill tool name and argument, e.g. `Skill(skill: "rhol-release-plan", args: "<version>")`; for S1b's build discovery, the direct command `bash <zstream-validation skill dir>/scripts/find_fbc_builds.sh <version>` instead of invoking the whole QE skill); **Inputs** (what the sub-skill needs from state/Jira); **Capture** (which `references` keys to write back: e.g. S1b → `fbc_digests`, `eventrouter_nvr`, `shipment_mr`); **Done when** (the completion evidence from the design's stage table); **On failure** (stop, report, never retry prod-affecting steps without direction); **Gate** (what the user confirms before moving on). Include the missing-sub-skill rule: before invoking, check the skill exists under `.claude/skills/`; if absent, stop and tell the user which PR (#44/#45/#47) provides it. Include the Slack pinned-message drafting rule for S1b/S3 (draft shown, posted only on approval).

- [ ] **Step 2: Desk-check the phase map**

Trace one full happy-path walk S0→DONE: for each stage, confirm the Invoke target exists by name in `.claude/skills/` (or on the stacked branch), the Capture keys match the state schema from Task 1 exactly (`fbc_digests`, `eventrouter_nvr`, `prow_job_ids`, …), and every stage ends with a Gate. Record results. Also trace the missing-skill case: rename one skill dir in a scratch checkout (or simulate) and confirm the instruction tells the user which PR supplies it.

- [ ] **Step 3: Run `make lint`**

Expected: no new errors.

- [ ] **Step 4: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-agent/references/phase-map.md
git commit -m "feat(skills): add rhol-release-agent phase map"
```

### Task 4: Symlink, symlink lint, end-to-end desk walkthrough

**Files:**
- Create: `.agents/skills/rhol-release-agent` (symlink → `../../.claude/skills/rhol-release-agent`)

**Interfaces:**
- Consumes: complete skill from Tasks 1–3.
- Produces: the repo-conventional skill registration lint-clean.

- [ ] **Step 1: Create the symlink and run lints**

```bash
ln -s ../../.claude/skills/rhol-release-agent .agents/skills/rhol-release-agent
make lint && make lint-symlinks
```
Expected: both pass (no new issues).

- [ ] **Step 2: End-to-end desk walkthrough**

Simulate `/rhol-release-agent 6.5.5` on paper against three scenarios: (a) fresh release, nothing exists → starts S0 via `rhol-release-plan`; (b) 6.5.5 mid-Validation (LOG issue + ART issue + merged candidate list + open shipment MR with `stage-release-success`, QE boxes unticked) → enters S2; (c) 6.5.5 shipped (MR merged, advisory live) → S4 via `rhol-release-close`. For each, record which detection step fired, which phase-map section executes, and which state keys get written. Any inconsistency found → fix in the owning file and re-run `make lint`.

- [ ] **Step 3: Commit (ask user first)**

```bash
git add .agents/skills/rhol-release-agent
git commit -m "feat(skills): register rhol-release-agent symlink"
```

### Task 5: Live validation on 6.5.5 (read-only detection)

**Files:**
- No file changes expected (may surface fixes to Tasks 1–3 files).

**Interfaces:**
- Consumes: the complete skill.
- Produces: confirmation that detection lands on the correct live stage for 6.5.5.

- [ ] **Step 1: Run detection against the real 6.5.5 release, read-only**

Execute `references/detection.md`'s chain manually (Jira MCP queries, GitLab anonymous API reads — no writes, no MR actions, no Jira transitions). Record the stage it lands on and the evidence for each chain step.

- [ ] **Step 2: Verify the detected stage matches reality**

Cross-check with the user: is 6.5.5 actually at the detected stage? If detection is wrong, fix `detection.md` (and `phase-map.md` if the wiring was off), re-run `make lint`, amend/commit the fix (ask user first).

- [ ] **Step 3: Report and offer PR**

Report validation results. Offer to push the branch and open a PR (stacked on #47 or against main if #44/#45/#47 have merged) — only on explicit approval per the ask-before-commit-push rule.
