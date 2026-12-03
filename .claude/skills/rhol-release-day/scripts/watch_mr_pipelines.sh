#!/usr/bin/env bash
# Wait for a shipment MR's pipelines to settle and its validation label to return.
#
# Usage: watch_mr_pipelines.sh <mr-ref> [--since <iso-datetime>] \
#            [--label stage-release-success] [--timeout 7200] [--interval 60]
#
#   <mr-ref>    MR number, !number, or full MR URL (as in fetch_shipment_mr.py)
#   --since     only consider pipelines created at/after this ISO datetime
#               (default: 6 hours ago — shipment-update rounds same day)
#   --label     MR label to require before declaring ready (default
#               stage-release-success; pass an empty string to skip the check)
#
# Shipment MRs get updated on release day; each push wipes the validation
# label and starts new pipelines (~30 min per round; ART retries failures
# automatically, so a failed pipeline is only final if it is the NEWEST one
# and nothing newer is active). A pipeline parked at 'manual' has finished
# its stage work — prod-job waits there on purpose — and counts as settled.
#
# Exit codes: 0 ready (settled + label present), 1 newest pipeline failed
# with no retry active, 2 settled but label never returned (15 min grace),
# 3 timeout, 4 usage error.

set -u

GITLAB_BASE="https://gitlab.cee.redhat.com"
PROJECT="hybrid-platforms/art/ocp-shipment-data"

MR_REF=""
SINCE="$(date -u -d '6 hours ago' +%Y-%m-%dT%H:%M 2>/dev/null || date -u -v-6H +%Y-%m-%dT%H:%M)"
LABEL="stage-release-success"
TIMEOUT=7200
INTERVAL=60

while [[ $# -gt 0 ]]; do
    case "$1" in
        --since)    SINCE="$2"; shift 2 ;;
        --label)    LABEL="$2"; shift 2 ;;
        --timeout)  TIMEOUT="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        -h|--help)  grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)
            if [[ -z "$MR_REF" ]]; then MR_REF="$1"; shift
            else echo "usage error: unexpected argument $1" >&2; exit 4; fi ;;
    esac
done

if [[ -z "$MR_REF" ]]; then
    echo "usage: $0 <mr-ref> [--since <iso>] [--label <label>] [--timeout N] [--interval N]" >&2
    exit 4
fi

MR_ID="$(python3 -c "
import re, sys
m = re.search(r'merge_requests/(\d+)', sys.argv[1]) or re.fullmatch(r'!?(\d+)', sys.argv[1].strip())
print(m.group(1) if m else '')
" "$MR_REF")"
if [[ -z "$MR_ID" ]]; then
    echo "usage error: cannot parse MR reference: $MR_REF" >&2
    exit 4
fi

API="$GITLAB_BASE/api/v4/projects/$(python3 -c "import urllib.parse;print(urllib.parse.quote('$PROJECT', safe=''))")"
START=$(date +%s)
LABEL_WAIT_START=""

while true; do
    STATE=$(curl -s "$API/merge_requests/$MR_ID/pipelines?per_page=20" 2>/dev/null | python3 -c "
import json, sys
since = sys.argv[1]
try:
    rows = [p for p in json.loads(sys.stdin.read() or '[]') if p['created_at'] >= since]
except Exception:
    rows = []
rows.sort(key=lambda p: p['created_at'])
active = [p for p in rows if p['status'] in ('created','waiting_for_resource','preparing','pending','running','scheduled')]
newest = rows[-1]['status'] if rows else 'none'
print(len(rows), len(active), newest)
" "$SINCE" 2>/dev/null || echo "0 0 none")
    read -r TOTAL ACTIVE NEWEST <<<"$STATE"

    if [[ -n "$LABEL" ]]; then
        HAVE_LABEL=$(curl -s "$API/merge_requests/$MR_ID" 2>/dev/null | python3 -c "
import json, sys
try:
    print('yes' if sys.argv[1] in json.load(sys.stdin).get('labels', []) else 'no')
except Exception:
    print('no')
" "$LABEL" 2>/dev/null || echo "no")
    else
        HAVE_LABEL="yes"
    fi

    echo "[$(date +%H:%M:%S)] pipelines since $SINCE: $TOTAL, active: $ACTIVE, newest: $NEWEST, label '$LABEL': $HAVE_LABEL"

    if [[ "$ACTIVE" == "0" && "$TOTAL" != "0" ]]; then
        if [[ "$HAVE_LABEL" == "yes" ]]; then
            echo "READY: pipelines settled${LABEL:+ and label '$LABEL' present}"
            exit 0
        fi
        if [[ "$NEWEST" == "failed" ]]; then
            echo "FAILED: newest pipeline failed and no retry is active"
            exit 1
        fi
        if [[ -z "$LABEL_WAIT_START" ]]; then LABEL_WAIT_START=$(date +%s); fi
        if [[ $(( $(date +%s) - LABEL_WAIT_START )) -gt 900 ]]; then
            echo "SETTLED-BUT-NO-LABEL: newest pipeline status: $NEWEST"
            exit 2
        fi
    fi

    if [[ $(( $(date +%s) - START )) -gt "$TIMEOUT" ]]; then
        echo "TIMEOUT after ${TIMEOUT}s (newest: $NEWEST)"
        exit 3
    fi
    sleep "$INTERVAL"
done
