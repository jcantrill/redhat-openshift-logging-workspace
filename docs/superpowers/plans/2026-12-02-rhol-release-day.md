# rhol-release-day Skill Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the `rhol-release-day` skill that runs the Validation and Release phases of a RHOL z-stream release: release-notes PR check, shipment-MR/advisory validation, guarded production-release trigger, and release watching.

**Architecture:** A SKILL.md orchestrates four phases and delegates mechanics to five small scripts (gh search, GitLab anonymous API, set-comparison, oc/Tekton). Claude does Jira and Slack work through MCP tools; scripts do everything reachable via CLI. All outward-facing writes (PipelineRun `--apply`, Slack posts, Jira updates, GitHub comments) sit behind explicit user approval.

**Tech Stack:** Bash + Python 3 (stdlib only), `gh` CLI, `oc` CLI, Atlassian MCP, Slack MCP. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-02-rhol-release-day-skill-design.md`

## Global Constraints

- **No commits or pushes without explicit user approval** (Calvin reviews first). Every commit step below asks before running.
- Skill lives in `.claude/skills/rhol-release-day/` (real files) with a symlink `.agents/skills/rhol-release-day -> ../../.claude/skills/rhol-release-day` (mode 120000, matching existing skills).
- Scripts are **read-only by default**; the only write path is `start_prod_release.sh --apply`, and the skill instructions must never call it with `--apply` without a preceding explicit user approval (AskUserQuestion).
- No GitLab writes anywhere (MR approval/merge is manual, in the browser).
- No automatic pings to docs — a missing release-notes PR produces an alert to the user to ping John Wilkins.
- Markdown files use one line per paragraph/list item — no hard wrapping at ~80 columns.
- GitLab base URL `https://gitlab.cee.redhat.com`, project path `hybrid-platforms/art/ocp-shipment-data`. Anonymous API v4 reads work; use them.
- oc context for the release: cluster `api-artc2023-pc3z-p1-openshiftapps.com`, namespace `art-logging-tenant`, pipeline `trigger-prod-release`, params `mr-url` (string) and `dry-run` (string, default `true`).
- Live-data oracles for verification: shipment MR !1218 (6.0.18, state opened, 25 fixed issues = 19 LOG + 6 Bugzilla, 13 CVE entries = 6 unique keys) and merged docs PR openshift/openshift-docs#122086 (6.0.17). All verifications in this plan are read-only.

## Review Focus

Five input classes most likely to bite, each pinned to its task's verification:

1. **MR reference in any shape** — `1218`, `!1218`, or full URL must all work. Pinned in Task 2 verification (run all three forms).
2. **GitLab file-path encoding** — paths contain `/` and must be URL-encoded (`%2F`) in the files API; a wrong encoding returns 404. Pinned in Task 2 verification (advisory file fetched by path).
3. **No docs PR yet on release day** — `find_rn_pr.sh` must exit 1 with a clear "not found" message, not a gh error. Pinned in Task 3 verification (search 6.0.18, which has no PR).
4. **CVE dedup** — the advisory lists CVE × component (13 entries, 6 unique for 6.0.18); comparison must dedup, and the CVE regex must match 5-digit sequence numbers (`CVE-2026-78659`). Pinned in Task 4 verification (fixture with all 6 unique keys passes; one missing key fails).
5. **Wrong oc context** — `start_prod_release.sh` must refuse to run if the current context/namespace isn't artc2023/`art-logging-tenant`. Pinned in Task 5 verification (run with a deliberately wrong namespace override and expect refusal).

---

### Task 1: Scaffold skill directory, symlink, and SKILL.md frontmatter

**Files:**
- Create: `.claude/skills/rhol-release-day/SKILL.md`
- Create: `.claude/skills/rhol-release-day/references/` (empty for now)
- Create: `.claude/skills/rhol-release-day/scripts/` (empty for now)
- Create: symlink `.agents/skills/rhol-release-day -> ../../.claude/skills/rhol-release-day`

**Interfaces:**
- Produces: the skill directory layout later tasks drop files into; SKILL.md frontmatter with `name: rhol-release-day`.

- [ ] **Step 1: Create directories and symlink**

```bash
mkdir -p .claude/skills/rhol-release-day/references .claude/skills/rhol-release-day/scripts
ln -s ../../.claude/skills/rhol-release-day .agents/skills/rhol-release-day
```

- [ ] **Step 2: Write SKILL.md with frontmatter and a stub body**

Frontmatter `name: rhol-release-day`; description triggering on: "release day", "trigger the production release", "ship the z-stream", "check the release-notes PR", "validate the shipment MR", "watch the release". Body at this point: title, Role (release manager for a RHOL z-stream), Inputs (release version like `6.0.18`; everything else derived), and a phase map listing Phase 1–4 names as placeholders. Full instructions come in Task 6.

- [ ] **Step 3: Verify layout and symlink**

Run: `git status --porcelain v1 .agents/skills/rhol-release-day && ls -la .agents/skills/rhol-release-day`
Expected: `.agents/skills/rhol-release-day` listed as a new symlink; `ls` through it shows `SKILL.md`.

- [ ] **Step 4: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day .agents/skills/rhol-release-day
git commit -m "feat(skills): scaffold rhol-release-day skill"
```

Ask the user for approval before running; skip the commit if declined.

### Task 2: `fetch_shipment_mr.py` — shipment MR + advisory reader

**Files:**
- Create: `.claude/skills/rhol-release-day/scripts/fetch_shipment_mr.py`

**Interfaces:**
- Consumes: nothing (first script).
- Produces: `fetch_shipment_mr.py <mr-ref> [--project hybrid-platforms/art/ocp-shipment-data]` printing JSON to stdout with keys: `mr_url`, `state`, `head_sha`, `labels` (list), `assembly`, `group`, `fixed_issues` (list of `{id, source}`), `cves` (list of `{key, component}`), `unique_cves` (sorted list of keys), `stage_advisory_url`, `files` (list of changed paths). `<mr-ref>` accepts `1218`, `!1218`, or a full MR URL. Exit 0 on success, 1 on HTTP error (message on stderr).

- [ ] **Step 1: Implement the script**

Python 3 stdlib only (`urllib.request`, `json`, `re`, `argparse`). Flow: normalize mr-ref → GET `/api/v4/projects/<urlencoded project>/merge_requests/<id>` (state, labels, web_url, `diff_refs.head_sha`, source branch) → GET `.../merge_requests/<id>/diffs` (file list) → for the non-FBC file (the `*.image.*.yaml` under `shipment/.../<group>/<app>/prod/`), GET `.../repository/files/<path with / as %2F>/raw?ref=<head_sha>` → parse the advisory YAML with `re`-based extraction or a minimal YAML read via `yaml`-free parsing (the files are flat enough: fixed-issue ids under `issues.fixed`, cve keys/components under `cves`, `internal_url`/`url` under stage advisory). If PyYAML happens to be importable, prefer it; otherwise fall back to the regex parser — do not add a dependency.

- [ ] **Step 2: Verify against live MR !1218 (read-only)**

Run: `python3 .claude/skills/rhol-release-day/scripts/fetch_shipment_mr.py 1218 | python3 -m json.tool | head -40`
Expected: JSON with `state: "opened"`, `assembly: "6.0.18"`, 25 `fixed_issues`, 13 `cves` entries, `unique_cves` of length 6, `stage_advisory_url` containing `RHSA-2026:182405`, 9 `files`.

- [ ] **Step 3: Verify all three mr-ref forms**

Run the script with `1218`, `!1218`, and the full URL `https://gitlab.cee.redhat.com/hybrid-platforms/art/ocp-shipment-data/-/merge_requests/1218`.
Expected: identical JSON from all three (diff them or compare `unique_cves`).

- [ ] **Step 4: Verify URL-encoding of file paths**

Confirm the advisory fetch used `%2F`-encoded paths (it did if Step 2 returned issues/cves — a wrong encoding yields a 404 error). Expected: no 404.

- [ ] **Step 5: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day/scripts/fetch_shipment_mr.py
git commit -m "feat(skills): add shipment MR reader to rhol-release-day"
```

### Task 3: `find_rn_pr.sh` — release-notes PR finder

**Files:**
- Create: `.claude/skills/rhol-release-day/scripts/find_rn_pr.sh`

**Interfaces:**
- Consumes: nothing.
- Produces: `find_rn_pr.sh <version>` — prints `URL<TAB>number<TAB>state` of the best match, exit 0; no match → prints `NOT FOUND: no release-notes PR for <version>` on stdout, exit 1. Usage error → exit 2.

- [ ] **Step 1: Implement the script**

`set -euo pipefail`. Search order: `gh search prs --repo openshift/openshift-docs --match title "Add Logging <version> z-stream release notes" --json number,url,state` then a looser fallback `--match title "Logging <version> release notes"`. Pick the most recent match (either state — the skill reports state, not just existence). Normalize version input (strip leading `v`, allow `6.0.18` or `v6.0.18`).

- [ ] **Step 2: Verify it finds the 6.0.17 PR**

Run: `.claude/skills/rhol-release-day/scripts/find_rn_pr.sh 6.0.17`
Expected: exit 0, output containing `122086` and `MERGED`.

- [ ] **Step 3: Verify clean not-found for 6.0.18**

Run: `.claude/skills/rhol-release-day/scripts/find_rn_pr.sh 6.0.18; echo "exit=$?"`
Expected: stdout `NOT FOUND: no release-notes PR for 6.0.18`, `exit=1` — no gh error text.

- [ ] **Step 4: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day/scripts/find_rn_pr.sh
git commit -m "feat(skills): add release-notes PR finder to rhol-release-day"
```

### Task 4: `compare_release_notes.py` — docs PR vs advisory set comparison

**Files:**
- Create: `.claude/skills/rhol-release-day/scripts/compare_release_notes.py`

**Interfaces:**
- Consumes: advisory JSON as produced by `fetch_shipment_mr.py` (Task 2).
- Produces: `compare_release_notes.py --advisory <adv.json> (--pr <number> | --docs-content <file>)` → human-readable report on stdout: CVE set diff (docs vs advisory), LOG-issue set diff; exit 0 = match, 1 = mismatch, 2 = usage/parse error. With `--pr`, pulls the PR body and diff via `gh pr view <number> --repo openshift/openshift-docs` / `gh pr diff`; with `--docs-content`, reads a local file (body + adoc concatenated) for offline testing.

- [ ] **Step 1: Implement the script**

CVE regex: `\bCVE-\d{4}-\d{4,7}\b` (matches 5-digit sequences like 78659). Issue regex: `\bLOG-\d+\b`. Dedup both sides into sorted sets before comparing. Compare **unique CVE keys only** (not per-component) and **LOG issue keys only** (ignore Bugzilla ids on the docs side — docs PRs reference LOG issues; report Bugzilla ids from the advisory as informational, not as a failure condition).

- [ ] **Step 2: Verify PASS case with a fixture built from live data**

```bash
python3 .claude/skills/rhol-release-day/scripts/fetch_shipment_mr.py 1218 > /tmp/adv.json
printf 'Includes CVEs: %s\nFixed: LOG-10399 LOG-10459 LOG-10540 LOG-10556 LOG-10609 LOG-10689 LOG-9929 LOG-10304 LOG-10447 LOG-10517 LOG-10520 LOG-10551 LOG-10557 LOG-10558 LOG-10559 LOG-10560 LOG-10561 LOG-10562 LOG-10570\n' "$(python3 -c "import json;print(' '.join(json.load(open('/tmp/adv.json'))['unique_cves']))")" > /tmp/docs-ok.txt
python3 .claude/skills/rhol-release-day/scripts/compare_release_notes.py --advisory /tmp/adv.json --docs-content /tmp/docs-ok.txt; echo "exit=$?"
```

Expected: `exit=0`, report shows no differences.

- [ ] **Step 3: Verify FAIL case (missing CVE)**

Same fixture minus one CVE key (use `head`/`sed` to drop `CVE-2026-78659` from the list).
Expected: `exit=1`, report names `CVE-2026-78659` as present in advisory but missing from docs.

- [ ] **Step 4: Verify live PR mode against 6.0.17 (informational)**

Run with `--pr 122086` and the 6.0.17 advisory if reachable (its shipment MR can be found from OBSDOCS-4074/ART links; if not reachable in reasonable time, `--pr 122086` against a saved 6.0.17 advisory fixture copied from the live repo is acceptable).
Expected: script completes and its CVE extraction finds ≥26 unique CVEs in the PR body.

- [ ] **Step 5: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day/scripts/compare_release_notes.py
git commit -m "feat(skills): add RN-vs-advisory comparator to rhol-release-day"
```

### Task 5: `start_prod_release.sh` + `watch_pipelinerun.sh` — guarded trigger and watcher

**Files:**
- Create: `.claude/skills/rhol-release-day/scripts/start_prod_release.sh`
- Create: `.claude/skills/rhol-release-day/scripts/watch_pipelinerun.sh`

**Interfaces:**
- Consumes: `tkn` CLI (primary) and `oc` CLI (fallback); cluster/ns constants from Global Constraints.
- Produces:
  - `start_prod_release.sh <mr-url> [--dry-run-value true|false] [--apply]` — without `--apply`: validates context and prints what would be started (via `tkn pipeline start --dry-run` if the installed tkn supports it, else a printed PipelineRun manifest), exit 0. With `--apply`: starts the run via `tkn pipeline start trigger-prod-release -n art-logging-tenant -p mr-url=<url> -p dry-run=<value>` (or `oc create -f -` with the equivalent manifest if tkn is unavailable) and prints the run name. Refuses (exit 3) if `oc config current-context` isn't the artc2023 context or the namespace isn't `art-logging-tenant`.
  - `watch_pipelinerun.sh <run-name> [--timeout 3600] [--interval 30]` — streams `tkn pipelinerun logs <name> -f -n art-logging-tenant` when tkn is present (live logs), and in all cases determines the terminal state by polling `oc get pipelinerun <name> -n art-logging-tenant -o jsonpath={.status.conditions[0].type},{...status}`; exit 0 = Succeeded, 1 = Failed, 2 = timeout. Prints one status line per poll.

- [ ] **Step 0: Install `tkn` if missing**

Download from `https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/tektoncd-cli/tkn/latest/` (same mirror convention the `rhol-qe-verify-fbc` skill uses for `opm`), extract to `~/.local/bin` or somewhere on PATH. Verify with `tkn version`. If the download fails, the scripts fall back to the oc-manifest path — record which path is active.

- [ ] **Step 1: Implement `start_prod_release.sh`**

Context check first (`oc config current-context` must contain `api-artc2023-pc3z-p1-openshiftapps.com`; `oc project -q` must print `art-logging-tenant`). Default (no `--apply`) prints the would-be run: try `tkn pipeline start trigger-prod-release -n art-logging-tenant -p mr-url=<url> -p dry-run=<value> --dry-run` (client-side; check the installed tkn supports `--dry-run` — if not, emit the equivalent PipelineRun YAML via heredoc instead). `--apply` runs the same `tkn pipeline start` for real (or `oc create -f -` fallback) and extracts/prints the run name.

- [ ] **Step 3: Verify run preview without applying**

Run: `.claude/skills/rhol-release-day/scripts/start_prod_release.sh https://gitlab.cee.redhat.com/hybrid-platforms/art/ocp-shipment-data/-/merge_requests/1218`
Expected: exit 0, a preview on stdout (tkn `--dry-run` output or the equivalent YAML) with `mr-url` param set and `dry-run: "true"`; **no PipelineRun created** (verify with `oc get pipelineruns -n art-logging-tenant | wc -l` before/after — count unchanged).

- [ ] **Step 4: Verify context guard refuses a wrong namespace**

Run the script with the oc namespace temporarily pointed elsewhere, e.g. `oc project default` first (then restore `oc project art-logging-tenant`).
Expected: exit 3, refusal message naming the required context/namespace, no manifest applied.

- [ ] **Step 5: Verify watcher against an existing terminal run**

Run: `.claude/skills/rhol-release-day/scripts/watch_pipelinerun.sh <name-of-a-recent-succeeded-run> --timeout 10 --interval 2` using a run name from `oc get pipelineruns -n art-logging-tenant` (pick a Succeeded layered-products-scan run).
Expected: exit 0 within one poll, prints `Succeeded`.

- [ ] **Step 6: Verify watcher timeout path**

Run against a currently-Running run name with `--timeout 5 --interval 2` (a running layered-products-scan run exists most of the time; if none is running, skip this step and note it).
Expected: exit 2 after ~5s with last status printed.

- [ ] **Step 7: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day/scripts/start_prod_release.sh .claude/skills/rhol-release-day/scripts/watch_pipelinerun.sh
git commit -m "feat(skills): add guarded prod-release trigger and watcher to rhol-release-day"
```

### Task 6: Full SKILL.md instructions + runbook reference

**Files:**
- Modify: `.claude/skills/rhol-release-day/SKILL.md` (replace stub body from Task 1)
- Create: `.claude/skills/rhol-release-day/references/release-day-runbook.md`

**Interfaces:**
- Consumes: all five scripts (Tasks 2–5) by exact names above.
- Produces: the finished skill.

- [ ] **Step 1: Write `references/release-day-runbook.md`**

Reference material only (no instructions): ART cluster/console URLs, `trigger-prod-release` params, the merge-via-final-rerun behavior, Konflux release-page URL patterns (logging-6-0 / fbc-logging-6-0 releases pages), Slack `#logging-release-status` channel id `C020FFB891S`, Jira cloudId and the LOG-issue→ART-issue→MR derivation chain, the stage-advisory vs prod-advisory URL locations, the "old PipelineRuns get pruned — only watch runs you started" note, and the John-Wilkins alert convention for a missing RN PR.

- [ ] **Step 2: Write the full SKILL.md body**

Four phases, each with exact script invocations and gate wording:

- **Phase 0 — derive context**: from version, find the LOG release issue via Atlassian MCP (`searchJiraIssuesUsingJql`, summary `~ "z-stream: <version>"`, project LOG), follow `issuelinks` to the ART issue, read its Git Pull Request field for the MR URL. If any link is missing, ask the user — do not guess.
- **Phase 1 — RN PR check**: run `find_rn_pr.sh <version>`. Not found → report and tell the user to ping John Wilkins; stop this phase (the rest can proceed on release day). Found → `fetch_shipment_mr.py` + `compare_release_notes.py --pr <number>`; report diffs as action items for the user to raise with docs.
- **Phase 2 — pre-trigger gates**: via MCP, check the LOG issue's QE checkboxes ("Wait for QE confirmation" and the test-matrix subtasks) — report unchecked items and let the user decide; via `fetch_shipment_mr.py` JSON, check MR state is `opened` and report labels. Then instruct the user to approve the MR in the GitLab UI and wait for their confirmation. Never touch the MR.
- **Phase 3 — guarded trigger**: run `start_prod_release.sh <mr-url>` (no `--apply`, dry-run true), show the manifest and any dry-run notes, then **AskUserQuestion** before any `--apply`. On approval, apply with `dry-run true` value first? — no: the pipeline's own `dry-run=true` param IS the pipeline dry-run; so the flow is `--apply` with dry-run value `true`, watch it, show output, AskUserQuestion again, then `--apply` with `--dry-run-value false` for the real release. Make this two-step explicit and unskippable.
- **Phase 4 — watch and finish**: `watch_pipelinerun.sh` the trigger run; then watch for the application release and FBC releases (report Konflux release-page links since old runs prune); once the app release is done, locate the prod advisory link (from the release page / advisories repo; ask the user if not found — never guess an RHSA number); offer to draft (not post): the advisory-link comment on the RN PR, the pinned-message update for `#logging-release-status`, and the LOG-issue checkbox ticks. All posts only after user go-ahead. Final step: the MR merge — remind the user that a last `trigger-prod-release` run with `dry-run=false` merges the MR (behind the approval gate), or they enable auto-merge manually.
- Close with the handoff line: post-release work belongs to `rhol-release-plan` / `rhol-version-incrementer` / the LOG issue's post-release checklist.

- [ ] **Step 3: Verify consistency**

Run: `ls .claude/skills/rhol-release-day/scripts/` and cross-check every script name mentioned in SKILL.md exists; check frontmatter still parses (visually: `---` delimiters, `name:`, `description:`); confirm the AskUserQuestion gates appear before both `--apply` invocations.

- [ ] **Step 4: Commit (ask user first)**

```bash
git add .claude/skills/rhol-release-day
git commit -m "feat(skills): complete rhol-release-day skill instructions"
```

### Task 7: Live dry-run of the whole skill against 6.0.18 (read-only rehearsal)

**Files:**
- No new files.

**Interfaces:**
- Consumes: the finished skill (Tasks 1–6).

- [ ] **Step 1: Rehearse Phases 0–2 against the live 6.0.18 release**

Walk the skill as written: derive LOG-10601 → ART-26077 → MR !1218, run `find_rn_pr.sh 6.0.18` (expect NOT FOUND → the John Wilkins alert fires), run the advisory fetch and report the gates. Everything read-only.
Expected: the walk produces the same findings as today's manual recon (no RN PR, MR open, QE confirmed except IBM P).

- [ ] **Step 2: Rehearse the Phase 3 run preview**

Generate (do not apply) the trigger run preview for MR !1218.
Expected: valid tkn dry-run output (or manifest), dry-run true.

- [ ] **Step 3: Report rehearsal results to the user**

Summarize what the skill would do next (MR approval prompt, guarded trigger) and stop. Today's actual release proceeds only on the user's explicit go-ahead, outside this plan.
