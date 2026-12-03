#!/usr/bin/env bash
# Find the release-notes PR for a RHOL z-stream release in openshift/openshift-docs.
#
# Usage: find_rn_pr.sh <version>     (e.g. 6.0.17 or v6.0.17)
#
# Output on success (exit 0): "URL<TAB>number<TAB>state" of the best (most
# recent) match, in either open or merged state.
# Output when absent (exit 1): "NOT FOUND: no release-notes PR for <version>"
# on stdout — no gh error text.
# Search failures (gh/network) print "SEARCH FAILED: ..." to stderr, exit 4.
# Usage errors exit 2.

set -euo pipefail

if [[ $# -ne 1 ]]; then
    echo "usage: $0 <version>   (e.g. 6.0.17)" >&2
    exit 2
fi

VERSION="${1#v}"   # strip a leading v

REPO="openshift/openshift-docs"

search() {
    # $1 = query text; prints matched PRs as TSV lines "url<TAB>number<TAB>state".
    # A gh failure must be loud and distinct from NOT FOUND (exit 4, stderr).
    local raw
    if ! raw="$(gh search prs --repo "$REPO" --match title "$1" \
            --json number,url,state,createdAt --limit 20 2>&1)"; then
        echo "SEARCH FAILED: gh search for '$1' in $REPO failed:" >&2
        echo "$raw" >&2
        exit 4
    fi
    python3 -c '
import json, sys
try:
    rows = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
rows.sort(key=lambda r: r.get("createdAt") or "", reverse=True)
for r in rows:
    print("{}\t{}\t{}".format(r["url"], r["number"], r["state"].upper()))
' "$raw"
}

RESULTS="$(search "Add Logging ${VERSION} z-stream release notes")"
if [[ -z "$RESULTS" ]]; then
    RESULTS="$(search "Logging ${VERSION} release notes")"
fi

if [[ -z "$RESULTS" ]]; then
    echo "NOT FOUND: no release-notes PR for ${VERSION}"
    exit 1
fi

head -1 <<<"$RESULTS"
