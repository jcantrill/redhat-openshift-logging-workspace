#!/usr/bin/env python3
"""Compare a docs release-notes PR against the shipment-MR advisory.

Usage:
    compare_release_notes.py --advisory <adv.json> (--pr <number> | --docs-content <file>)

    --advisory     JSON as produced by fetch_shipment_mr.py
    --pr           PR number in openshift/openshift-docs; body and diff are
                   fetched with gh and combined as the docs-side text
    --docs-content local file holding the docs-side text (body + adoc), for
                   offline testing

Compares unique CVE keys and LOG issue keys between the two sides.
CVE differences are a hard failure. LOG-issue differences are soft in the
missing direction: docs curates which issues get user-facing note text (some
advisory issues get none, and CVE-only releases list none at all), so LOG
issues missing from docs are informational. A LOG issue referenced by docs
but absent from the advisory IS a failure (docs describing something not
shipping). Bugzilla ids from the advisory are informational only.

Exit codes: 0 sets match, 1 mismatch, 2 usage/parse error.
"""

import argparse
import json
import re
import subprocess
import sys

DOCS_REPO = "openshift/openshift-docs"
CVE_RE = re.compile(r"\bCVE-\d{4}-\d{4,7}\b")
LOG_RE = re.compile(r"\bLOG-\d+\b")


def die(msg, code=2):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def docs_text_from_pr(number):
    try:
        body = subprocess.run(
            ["gh", "pr", "view", str(number), "--repo", DOCS_REPO, "--json", "body"],
            capture_output=True, text=True, check=True,
        ).stdout
        body_text = json.loads(body).get("body") or ""
    except subprocess.CalledProcessError as e:
        die(f"gh pr view {number} failed: {e.stderr.strip()}")
    try:
        diff_text = subprocess.run(
            ["gh", "pr", "diff", str(number), "--repo", DOCS_REPO],
            capture_output=True, text=True, check=True,
        ).stdout
    except subprocess.CalledProcessError as e:
        die(f"gh pr diff {number} failed: {e.stderr.strip()}")
    # only count ADDED lines: removed/context lines describe old content and
    # would otherwise surface as CVEs or issues falsely "in docs"
    added_lines = [
        ln[1:] for ln in diff_text.splitlines()
        if ln.startswith("+") and not ln.startswith("+++")
    ]
    return body_text + "\n" + "\n".join(added_lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--advisory", required=True, help="advisory JSON from fetch_shipment_mr.py")
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--pr", type=int, help="openshift/openshift-docs PR number")
    src.add_argument("--docs-content", help="local file with the docs-side text")
    args = ap.parse_args()

    try:
        adv = json.load(open(args.advisory))
    except (OSError, json.JSONDecodeError) as e:
        die(f"cannot read advisory JSON {args.advisory}: {e}")

    if args.pr:
        docs_text = docs_text_from_pr(args.pr)
    else:
        try:
            docs_text = open(args.docs_content).read()
        except OSError as e:
            die(f"cannot read docs content {args.docs_content}: {e}")

    adv_cves = set(adv.get("unique_cves") or [])
    adv_issues = adv.get("fixed_issues") or []
    adv_log = {i["id"] for i in adv_issues if i["id"].startswith("LOG-")}
    adv_bz = sorted(i["id"] for i in adv_issues if not i["id"].startswith("LOG-"))

    docs_cves = set(CVE_RE.findall(docs_text))
    docs_log = set(LOG_RE.findall(docs_text))

    cves_missing_in_docs = sorted(adv_cves - docs_cves)
    cves_extra_in_docs = sorted(docs_cves - adv_cves)
    log_missing_in_docs = sorted(adv_log - docs_log)
    log_extra_in_docs = sorted(docs_log - adv_log)

    print(f"advisory: {len(adv_cves)} unique CVEs, {len(adv_log)} LOG issues")
    print(f"docs:     {len(docs_cves)} unique CVEs, {len(docs_log)} LOG issues")
    if adv_bz:
        print(f"informational — Bugzilla ids in advisory (not checked against docs): {', '.join(adv_bz)}")
    print()

    ok = True
    if cves_missing_in_docs:
        ok = False
        print(f"CVEs in advisory but MISSING from docs ({len(cves_missing_in_docs)}):")
        for c in cves_missing_in_docs:
            print(f"  - {c}")
    if cves_extra_in_docs:
        ok = False
        print(f"CVEs in docs but NOT in advisory ({len(cves_extra_in_docs)}):")
        for c in cves_extra_in_docs:
            print(f"  - {c}")
    if log_missing_in_docs:
        print(f"informational — LOG issues in advisory without a docs note "
              f"({len(log_missing_in_docs)}; docs curates which issues get note text): "
              f"{', '.join(log_missing_in_docs)}")
    if log_extra_in_docs:
        ok = False
        print(f"LOG issues in docs but NOT in advisory ({len(log_extra_in_docs)}):")
        for i in log_extra_in_docs:
            print(f"  - {i}")

    if ok:
        print("MATCH: CVE sets agree (CVE keys compared deduplicated; per-component attribution is not checked).")
        sys.exit(0)
    print("MISMATCH: see differences above.")
    sys.exit(1)


if __name__ == "__main__":
    main()
