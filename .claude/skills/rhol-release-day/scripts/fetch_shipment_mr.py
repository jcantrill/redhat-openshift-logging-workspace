#!/usr/bin/env python3
"""Fetch a shipment MR from ocp-shipment-data and print its advisory data as JSON.

Read-only. Uses the anonymous GitLab API v4 (no auth needed for public reads
on gitlab.cee.redhat.com). Never writes to GitLab.

Usage:
    fetch_shipment_mr.py <mr-ref> [--project hybrid-platforms/art/ocp-shipment-data]

    <mr-ref> accepts a bare number (1218), a bang-prefixed number (!1218),
    or a full MR URL.

Output (stdout, JSON):
    mr_url, state, head_sha, labels, assembly, group,
    fixed_issues: [{id, source}],
    cves: [{key, component}],
    unique_cves: sorted list of CVE keys,
    stage_advisory_url,
    files: changed file paths

Exit codes: 0 success, 1 HTTP/API error (message on stderr), 2 usage error.
"""

import argparse
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

GITLAB_BASE = "https://gitlab.cee.redhat.com"
DEFAULT_PROJECT = "hybrid-platforms/art/ocp-shipment-data"


def die(msg, code=1):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def api_get(path):
    url = f"{GITLAB_BASE}/api/v4{path}"
    req = urllib.request.Request(url, headers={"User-Agent": "rhol-release-day/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        die(f"HTTP {e.code} fetching {url}: {e.reason}")
    except urllib.error.URLError as e:
        die(f"cannot reach {url}: {e.reason}")


def api_get_raw(path):
    url = f"{GITLAB_BASE}/api/v4{path}"
    req = urllib.request.Request(url, headers={"User-Agent": "rhol-release-day/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        die(f"HTTP {e.code} fetching {url}: {e.reason}")
    except urllib.error.URLError as e:
        die(f"cannot reach {url}: {e.reason}")


def normalize_mr_ref(mr_ref):
    """Return the MR numeric id from 1218, !1218, or a full URL."""
    m = re.search(r"merge_requests/(\d+)", mr_ref)
    if m:
        return int(m.group(1))
    m = re.fullmatch(r"!?(\d+)", mr_ref.strip())
    if m:
        return int(m.group(1))
    die(f"cannot parse MR reference: {mr_ref!r}", 2)


def fetch_mr_files(project_enc, mr_id):
    """Return the list of changed file paths, following pagination."""
    files = []
    page = 1
    while True:
        diffs = api_get(
            f"/projects/{project_enc}/merge_requests/{mr_id}/diffs"
            f"?page={page}&per_page=100"
        )
        if not isinstance(diffs, list):
            die(f"unexpected diffs response for MR !{mr_id}")
        for d in diffs:
            files.append(d["new_path"])
        if len(diffs) < 100:
            return files
        page += 1


def parse_advisory(text):
    """Parse the advisory sections out of a shipment image YAML.

    Prefers PyYAML when importable; falls back to regex extraction
    (the files are flat enough for that).
    """
    try:
        import yaml  # type: ignore

        doc = yaml.safe_load(text)
        meta = doc["shipment"]["metadata"]
        data = doc["shipment"]["data"]["releaseNotes"]
        fixed = [
            {"id": str(i["id"]), "source": i["source"]} for i in data["issues"]["fixed"]
        ]
        cves = [{"key": c["key"], "component": c["component"]} for c in data["cves"]]
        # the stage advisory section is optional — it is removed from the
        # shipment YAML after stage validation, before the prod release
        stage = (
            doc.get("shipment", {})
            .get("environments", {})
            .get("stage", {})
            .get("advisory", {})
        )
        # the prod advisory section appears after the production release runs
        prod = (
            doc.get("shipment", {})
            .get("environments", {})
            .get("prod", {})
            .get("advisory", {})
        )
        return {
            "group": meta["group"],
            "assembly": str(meta["assembly"]),
            "fixed_issues": fixed,
            "cves": cves,
            "stage_advisory_url": stage.get("url"),
            "prod_advisory_url": prod.get("url"),
        }
    except ImportError:
        pass

    m = re.search(r"^\s*assembly:\s*(\S+)", text, re.M)
    assembly = m.group(1) if m else None
    m = re.search(r"^\s*group:\s*(\S+)", text, re.M)
    group = m.group(1) if m else None
    fixed = [
        {"id": i, "source": s}
        for i, s in re.findall(r"^\s+- id: '?([^'\n]+)'?\n\s+source: (\S+)", text, re.M)
    ]
    cves = [
        {"key": k, "component": c}
        for k, c in re.findall(r"^\s+- key: (\S+)\n\s+component: (\S+)", text, re.M)
    ]
    # the stage advisory `url:` line immediately follows internal_url
    stage_url = None
    m = re.search(r"internal_url: \S+\n\s+url: (\S+)", text)
    if m:
        stage_url = m.group(1)
    # the prod advisory url points at access.redhat.com (stage is access.stage)
    prod_url = None
    m = re.search(r"url: (https://access\.redhat\.com/\S+)", text)
    if m:
        prod_url = m.group(1)
    return {
        "group": group,
        "assembly": assembly,
        "fixed_issues": fixed,
        "cves": cves,
        "stage_advisory_url": stage_url,
        "prod_advisory_url": prod_url,
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("mr_ref", help="MR number, !number, or full MR URL")
    ap.add_argument("--project", default=DEFAULT_PROJECT, help="GitLab project path")
    args = ap.parse_args()

    mr_id = normalize_mr_ref(args.mr_ref)
    project_enc = urllib.parse.quote(args.project, safe="")

    mr = api_get(f"/projects/{project_enc}/merge_requests/{mr_id}")
    head_sha = (mr.get("diff_refs") or {}).get("head_sha")
    if not head_sha:
        die(f"MR !{mr_id} has no head SHA (MR may be closed or empty)")

    files = fetch_mr_files(project_enc, mr_id)
    # The advisory file is the non-FBC one: shipment/<product>/<group>/<app>/prod/<assembly>.image.*.yaml
    advisory_files = [f for f in files if "/fbc-" not in f]
    if len(advisory_files) != 1:
        die(
            f"expected exactly one non-FBC (image/advisory) file in MR !{mr_id}, "
            f"found {len(advisory_files)}: {advisory_files}"
        )
    advisory_path = advisory_files[0]
    file_enc = urllib.parse.quote(advisory_path, safe="")
    raw = api_get_raw(
        f"/projects/{project_enc}/repository/files/{file_enc}/raw?ref={head_sha}"
    )
    advisory = parse_advisory(raw)
    if not advisory["group"] or not advisory["assembly"]:
        die(
            f"could not parse group/assembly from the advisory file {advisory_path} "
            f"(group={advisory['group']!r}, assembly={advisory['assembly']!r}) — "
            "the shipment YAML layout may have changed"
        )

    # best-effort per-file product-label check (the pipeline re-validates these)
    file_products = {}
    for f in files:
        f_enc = urllib.parse.quote(f, safe="")
        try:
            content = api_get_raw(
                f"/projects/{project_enc}/repository/files/{f_enc}/raw?ref={head_sha}"
            )
            m = re.search(r"^\s*product:\s*(\S+)", content, re.M)
            file_products[f] = m.group(1) if m else None
        except SystemExit:  # die() from api_get_raw on HTTP error
            file_products[f] = None
    files_missing = [f for f, p in file_products.items() if p is None]

    unique_cves = sorted({c["key"] for c in advisory["cves"]})
    out = {
        "mr_url": mr["web_url"],
        "state": mr["state"],
        "head_sha": head_sha,
        "labels": mr.get("labels") or [],
        "assembly": advisory["assembly"],
        "group": advisory["group"],
        "fixed_issues": advisory["fixed_issues"],
        "cves": advisory["cves"],
        "unique_cves": unique_cves,
        "stage_advisory_url": advisory["stage_advisory_url"],
        "prod_advisory_url": advisory["prod_advisory_url"],
        "files": files,
        "file_products": file_products,
        "files_missing_product_label": files_missing,
        "product_labels_ok": not files_missing,
    }
    json.dump(out, sys.stdout, indent=2)
    print()


if __name__ == "__main__":
    main()
