# Release-Day Runbook Reference

Reference material for the `rhol-release-day` skill. Facts and URLs only — the instructions live in `SKILL.md`.

## Context derivation chain

- **LOG release issue**: Jira (cloudId `2b9e35e3-6bd3-4cec-b838-f4249ee02432`, site redhat.atlassian.net), project `LOG`, summary matches `OpenShift Logging z-stream: <version>` (e.g. LOG-10601 for 6.0.18). JQL: `project = LOG AND summary ~ "z-stream: <version>" ORDER BY created DESC`.
- **ART release issue**: linked from the LOG issue (`relates to`), summary `Release Logging <version> [<date>]`. Its **Git Pull Request** custom field holds the shipment MR URL. Fallback: search GitLab (`/api/v4/projects/hybrid-platforms%2Fart%2Focp-shipment-data/merge_requests?search=<version>&state=opened`) or ask the user.
- The ART issue description also holds the authoritative build list (FBC pullspecs per OCP version, eventrouter NVR) and the issue/CVE lists.

## ART cluster (ocp-shipment-data pipeline host)

- Server: `https://api.artc2023.pc3z.p1.openshiftapps.com:6443`, namespace `art-logging-tenant`. Teams can only access their own namespace.
- Pipeline: `trigger-prod-release` — params: `mr-url` (full GitLab MR URL) and `dry-run` (string, default `true`; `true` = validate only and print what would be triggered, `false` = perform the production release).
- Console: `https://console-openshift-console.apps.artc2023.pc3z.p1.openshiftapps.com/k8s/ns/art-logging-tenant/tekton.dev~v1~Pipeline/trigger-prod-release`
- ART docs: https://art-docs.engineering.redhat.com/konflux/self-service-fbc-release/
- **MR merge**: production success does not merge the shipment MR. After all prod pipelines succeed, re-run `trigger-prod-release` with `dry-run=false` — the pipeline detects the successful state and merges the MR (idempotent; skips releases that already succeeded). Auto-merge on the MR is the alternative.
- Retries: for production failures, re-run `trigger-prod-release` with `dry-run=false`; it is idempotent. If a known infra outage caused it, wait for recovery; if unclear, contact ART.

## Shipment MR

- Repo: `https://gitlab.cee.redhat.com/hybrid-platforms/art/ocp-shipment-data`, anonymous API v4 reads work (no token needed for reads; writes always need the user in the browser).
- Structure: one advisory YAML per `shipment/openshift-logging/<group>/<app>/prod/<assembly>.image.*.yaml` (non-FBC; holds the fixed-issue and CVE lists, stage advisory URL) plus one YAML per OCP version per operator under `.../fbc-<group>/prod/`.
- MR labels to look for before triggering: `stage-release-success`, and every file needs the correct `product:` label — the pipeline re-validates these and refuses to proceed otherwise.
- **Release-day MR updates:** ART may update the shipment on release day (new CVE rounds, advisory cleanups). Each push wipes `stage-release-success` and restarts the MR pipelines; a round takes ~30 minutes, and ART retries failed pipelines automatically — treat a failed pipeline as final only when it is the newest with nothing newer active. A pipeline parked at `manual` has finished its stage work (`prod-job` waits there on purpose) and counts as settled. `watch_mr_pipelines.sh` encodes all of this.
- The MR pipeline includes an `automerge-job` — when queued, the MR merges itself once the release pipelines go green. The final `trigger-prod-release` `dry-run=false` re-run is only the fallback merge path.
- **Release-completion signal:** the `prod-release-success` label on the MR — added by ART once every prod release (app + all FBCs) has succeeded, via an `add-prod-release-success-label` job. A "Refresh pipeline after prod release success" commit then starts the final pipeline whose `automerge-job` merges the MR. Partial failures skip the label (seen on 6.0.18: two loki FBC watch-prod failures skipped it until ART's automatic retries landed them).

## Konflux release pages (where releases land)

- Application release: `https://konflux-ui.apps.kflux-ocp-p01.7ayg.p1.openshiftapps.com/ns/art-logging-tenant/applications/logging-6-0/releases` (substitute the group, e.g. `logging-6-6` for 6.6.z).
- FBC releases: same URL with `fbc-logging-6-0` as the application.
- These live on the kflux-ocp-p01 cluster, not the artc2023 cluster the oc context points at — watch via the web pages, not oc.
- **PipelineRun pruning**: old PipelineRuns disappear from art-logging-tenant (e.g. the 6.0.18 staging run was gone within days). Only watch runs the skill itself started; for anything older, use the release pages or GitLab.

## Advisories

- **Stage advisory URL** is in the MR's image YAML (`environments.stage.advisory.url`), e.g. `https://access.stage.redhat.com/errata/RHSA-2026:182405`. `fetch_shipment_mr.py` extracts it. The section is removed and re-added as the shipment is updated and re-validated.
- **Prod advisory** is created during the production release and committed back into the MR's image YAML (`environments.prod.advisory.url`) shortly after the app release — `fetch_shipment_mr.py` extracts it as `prod_advisory_url`; re-fetch to pick it up. (The `releng/advisories` GitLab repo referenced by the YAML's `internal_url` is NOT anonymously readable — 404 — so the MR YAML is the mechanical source.) If still absent after the run succeeds, ask the user — never guess an RHSA number.
- The docs release-notes module adoc gains a line like `This release includes link:https://access.redhat.com/errata/RHSA-...[RHSA-...]` after the app release completes.

## Release-notes PR (openshift-docs)

- Repo: `openshift/openshift-docs`. Title pattern: `OBSDOCS-<n>: Add Logging <version> z-stream release notes` (example: PR #122086 for 6.0.17, OBSDOCS-4074).
- Docs counterpart: John Wilkins (jowilkin) writes them from an OBSDOCS ticket (project `OBSDOCS`, summary ~ `Z-stream release notes ... <version>`).
- **If no PR/ticket exists 1–2 days before release, the user pings John Wilkins** — nothing in the pipeline notifies docs automatically.
- Module content varies by release: some include a `fixed-issues` module listing LOG issue links (6.5.4, PR #124203) plus deprecated-feature notices; CVE-heavy ones list CVE links and the RHSA link only (6.0.17, PR #122086). CVE comparison is the hard check; LOG-issue comparison is informational in the missing direction (docs curates which issues get note text) and a failure in the extra direction.
- Known drift: the 6.0.17 docs PR listed 26 CVEs vs 23 in the advisory — the comparator surfaces such diffs for human follow-up with docs; they are not always errors.
- Comparator caveat: CVE/LOG ids that appear only in the PR body's "CVEs Excluded" or similar explanatory text are counted as "in docs" — check whether a flagged "extra" is actually an exclusion mention before escalating.

## Slack

- Release status channel: `#logging-release-status`, channel id `C020FFB891S`. The current release's pinned message holds links (JIRA, ART issue, staging release, FBCs, issues/CVEs, advisories) and gets updated as release day progresses: production release link, advisory link, release-notes PR link.
- Post updates only after explicit user go-ahead.
