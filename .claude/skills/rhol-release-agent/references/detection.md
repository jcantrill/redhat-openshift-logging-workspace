# Detection — locating a release in its lifecycle

Run this chain on **every invocation**, even when a state file exists: the
release may have advanced outside this agent. Work the checks in order; the
first decisive result sets the stage. Every check is read-only.

**Evidence beats state — with two limits.** When a check disagrees with the
recorded stage, the check wins **only moving forward**: correct the state,
populate missing `references` keys, and do not re-ask gates already settled
in `gate_decisions`. Detection never moves a release **backward** on
transient evidence (a wiped MR label, unticked checkboxes) — see Check 5.
A recorded gate decision (`gate_decisions`) is authority for anything Jira
does not record reliably.

At the end, report to the user: detected stage, the evidence that placed it
there, and the next action from the phase map.

## Inputs

- `<version>` — normalized to `X.Y.Z` by SKILL.md.
- Optional state file `.release-agent/state-<version>.json` (workspace root).

## Check 1 — LOG release issue

```
JQL: project = LOG AND summary ~ "\"z-stream: <version>\"" ORDER BY created DESC
Tool: mcp__atlassian__searchJiraIssuesUsingJql (cloudId 2b9e35e3-6bd3-4cec-b838-f4249ee02432)
Fields: key, summary, labels, fixVersions, status, issuelinks
```

Use the **escaped exact-phrase form** (`"\"z-stream: <version>\""`): the
bare `~ "z-stream: 6.5.5"` fuzzy-matches every `6.5.x` issue and buries
the target in pages of wrong versions.

Filter the results:

- **No results** → cross-check the fix version before concluding S0:
  `project = LOG AND fixVersion = "Logging <version>" AND labels = z-stream AND issuetype = Task`
  (bugs and CVEs are targeted at the version long before a ticket exists —
  the `labels`/`issuetype` clauses keep the fallback to tracking issues).
  Still nothing → stage `S0` (Planning). Done.
- A result that still carries the `template` label was mis-cloned: **flag
  it and ask the user** — silently skipping it leads to S0 and a duplicate
  ticket. A `Closed` issue matching this exact version **is** this
  release, finished — continue the chain, do not treat it as "a past
  release".
- If more than one issue survives, show the candidates to the user and
  ask — never pick silently. A wrong LOG issue poisons every later check.
- Record `references.log_issue`.

## Check 2 — ART release issue

1. Follow the LOG issue's issue links for an issue whose summary matches
   `Release Logging <version>` (exact phrase: `summary ~ "\"Release Logging <version>\""`).
2. If no link, search with that same exact-phrase JQL in project ART, and
   verify the find is linked to *this* LOG issue before trusting it; if
   not linked, ask the user whether to adopt it.
3. **Missing entirely** → S0 is incomplete: the ART issue is created by
   `rhol-release-plan` at its step 6 (which has the duplicate check).
   Report stage `S0` with the resume point "rhol-release-plan step 6".
   Done.
- Record `references.art_issue`.

## Check 3 — ART issue content and the audited issue list

The ART issue is filled in one edit (`rhol-release-plan` step 6c) that
writes **both** the issue list and the build information:

- the **issue list** (JIRA issues for the release), and
- the **build information**: one eventrouter NVR (e.g.
  `ose-logging-eventrouter-container-6.5.2-202608131800.p2.ge2c2ae9.assembly.stream.el9`)
  plus the FBC image **digest** pullspecs —
  `quay.io/redhat-user-workloads/ocp-art-tenant/art-fbc@sha256:<digest>`,
  one per FBC PipelineRun's IMAGE_DIGEST result. The expected count is
  2 × the stream's OCP versions for a two-operator release (eight on a
  four-OCP stream, ten on five), or 1 × for a single-package z-stream.
  Never hard-code "eight". Tag-form pullspecs
  (`...art-fbc:v<ocp>__operator_nvr__...`) appear on older ART issues
  (≤ 6.5.4) — accept them as legacy, but new releases are prepared with
  digests.

Stage decision:

- **No audited issue list anywhere** (state's `references.issue_list` is
  empty AND the ART issue's list/build sections are still placeholders) →
  stage `S1a`.
- **Audited list in state but ART issue not yet filled** → stage `S1b`
  (the ART write is S1b's step 6c).
- **ART issue carries both list and build info** → record
  `references.fbc_pullspecs`, `references.eventrouter_nvr`, and
  `references.issue_list`, continue to Check 4.
- If you cannot tell (description format changed), show the user what you
  found and ask — do not guess the boundary.

## Check 4 — Shipment MR

The staging pipeline creates a shipment MR in
`gitlab.cee.redhat.com/hybrid-platforms/art/ocp-shipment-data`, titled
`Shipment for openshift-logging <version> (ship date: YYYY-Mmm-DD)`.

1. Read the ART issue's **Git Pull Request** field for the MR URL.
2. If absent, search the GitLab API (anonymous, read-only):
   `GET https://gitlab.cee.redhat.com/api/v4/projects/hybrid-platforms%2Fart%2Focp-shipment-data/merge_requests?state=opened&search=openshift-logging%20<version>&per_page=20`
   then fall back to `state=merged`, matching the exact title pattern with
   a regex (`^Shipment for openshift-logging <version> \(ship date: ...\)$`).
3. For a found MR, run
   `python3 .claude/skills/rhol-release-day/scripts/fetch_shipment_mr.py <mr-url-or-ref>`
   and save the JSON to `.release-agent/<version>-mr.json` — later stages
   (advisory comparison in S2, release-close in S4) read it from there.
4. **No MR at all** → stage `S1b` (staging release not yet triggered, or
   not yet created). Done.
- Record `references.shipment_mr`.

## Check 5 — MR state and QE sign-off

From the Check 4 JSON and the LOG issue:

- MR `state` is `merged`, or carries `prod-release-success` → stage `S4`.
  Done.
- MR is `opened` **with** `stage-release-success`:
  - QE evidence is **advisory, not blocking**: read the LOG issue
    description's "QE testing" and "Before release" sections, but note the
    section headers are themselves checkbox items and the team often
    ships without ticking them. Treat the stage as `S3` when either
    (a) the QE-testing/Before-release **sub-items** are ticked, or
    (b) `gate_decisions` records `S2->S3:qe_signoff`. Otherwise report
    stage `S2` with the unticked items listed for the user to decide —
    the user's sign-off (recorded as the gate decision) settles it; do
    not re-ask on later invocations.
  - The release-notes PR is not a stage discriminator: if missing at S3,
    report it as an action item (ping docs) and let the user decide.
    Search:
    `bash .claude/skills/rhol-release-day/scripts/find_rn_pr.sh <version>`;
    if found, record `references.rn_pr`.
- MR is `opened` **without** `stage-release-success`: on release day every
  MR push wipes this label and restarts the pipelines — this is normal,
  not a regression. **Never move backward** on it: the stage is
  `max(recorded stage, S2)`. If pipelines are mid-flight, say so and
  offer `.claude/skills/rhol-release-day/scripts/watch_mr_pipelines.sh <mr-ref>`.

## Check 6 — Post-release completion (only when Check 5 said `S4`)

DONE requires all of:

1. The Jira **version** `Logging <version>` (project LOG) is released —
   check with `getJiraProjectVersions` (Atlassian MCP, read-only), not by
   entering `rhol-release-close` (that skill writes).
2. The LOG release issue is `Closed`.
3. Operator version bumps are done **or** the user declined them
   (`gate_decisions` records `S4:bump_declined`). Bumps are optional —
   a decline is a settled decision, not an unfinished stage.

Any missing → stage `S4`. All present → `DONE`. Record
`references.advisory_url` (the prod errata URL from the merged MR's image
advisory YAML — same extraction `rhol-release-close` uses; the next
version, if created, is `X.Y.(Z+1)`).

## Failure handling

- A check errors (API down, permission denied): report the error and the
  last stage you could establish; do not silently fall through to a later
  stage.
- Evidence is self-contradictory (e.g. MR merged but ART issue has no
  build info): report the contradiction to the user with both pieces of
  evidence and ask. Never average two stages.
