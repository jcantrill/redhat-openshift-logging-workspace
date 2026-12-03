#!/usr/bin/env bash
# Start (or preview) the trigger-prod-release pipeline for a shipment MR.
#
# Usage: start_prod_release.sh <mr-url> [--dry-run-value true|false] [--apply]
#
#   without --apply      validate context and print what would be started
#                        (tkn pipeline start --dry-run preview, or the
#                        equivalent PipelineRun manifest if tkn is missing);
#                        creates nothing. Exit 0.
#   with --apply         start the run for real and print its name. Exit 0.
#   wrong oc context/ns  exit 3, nothing started.
#
# The pipeline's own dry-run param controls whether the release actually
# happens: dry-run=true validates only, dry-run=false performs the production
# release. Default here is true — the caller (the skill) is responsible for
# getting explicit user approval before ever passing --dry-run-value false.

set -euo pipefail

REQUIRED_CLUSTER="artc2023.pc3z.p1.openshiftapps.com"
REQUIRED_NS="art-logging-tenant"
PIPELINE="trigger-prod-release"

MR_URL=""
DRY_RUN_VALUE="true"
APPLY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run-value)
            DRY_RUN_VALUE="$2"; shift 2 ;;
        --apply)
            APPLY=1; shift ;;
        -h|--help)
            grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)
            if [[ -z "$MR_URL" ]]; then MR_URL="$1"; shift
            else echo "usage error: unexpected argument $1" >&2; exit 2; fi ;;
    esac
done

if [[ -z "$MR_URL" ]]; then
    echo "usage: $0 <mr-url> [--dry-run-value true|false] [--apply]" >&2
    exit 2
fi
if [[ "$DRY_RUN_VALUE" != "true" && "$DRY_RUN_VALUE" != "false" ]]; then
    echo "usage error: --dry-run-value must be true or false" >&2
    exit 2
fi

# --- context guard: refuse to run anywhere but the ART logging tenant ---
CURRENT_CTX="$(oc config current-context 2>/dev/null || true)"
CURRENT_SERVER="$(oc whoami --show-server 2>/dev/null || true)"
CURRENT_NS="$(oc project -q 2>/dev/null || true)"
if [[ "$CURRENT_SERVER" != *"$REQUIRED_CLUSTER"* ]]; then
    echo "REFUSED: oc context '$CURRENT_CTX' points at server '$CURRENT_SERVER', not $REQUIRED_CLUSTER" >&2
    echo "Switch with: oc config use-context <artc2023-context>" >&2
    exit 3
fi
if [[ "$CURRENT_NS" != "$REQUIRED_NS" ]]; then
    echo "REFUSED: oc namespace is '$CURRENT_NS' but this pipeline must run in $REQUIRED_NS" >&2
    echo "Switch with: oc project $REQUIRED_NS" >&2
    exit 3
fi

recover_run_name() {
    # Newest PipelineRun for this pipeline, via oc — used when tkn's output
    # cannot be parsed (the run may already have started; we must still name it).
    oc get pipelineruns -n "$REQUIRED_NS" \
        --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep "^${PIPELINE}" | tail -1
}

if command -v tkn >/dev/null 2>&1; then
    if [[ "$APPLY" -eq 0 ]]; then
        echo "# preview: pipeline '$PIPELINE' in namespace '$REQUIRED_NS' (nothing is created)"
        echo "# params: mr-url=$MR_URL dry-run=$DRY_RUN_VALUE"
        tkn pipeline start "$PIPELINE" -n "$REQUIRED_NS" \
            -p "mr-url=$MR_URL" -p "dry-run=$DRY_RUN_VALUE" \
            --dry-run
        exit 0
    fi
    OUT="$(tkn pipeline start "$PIPELINE" -n "$REQUIRED_NS" \
        -p "mr-url=$MR_URL" -p "dry-run=$DRY_RUN_VALUE" 2>&1)"
    echo "$OUT"
    RUN_NAME="$(grep -oiE 'pipelinerun started: [^ ]+' <<<"$OUT" | awk '{print $3}')" || true
    if [[ -z "$RUN_NAME" ]]; then
        echo "warning: could not parse PipelineRun name from tkn output; recovering newest '${PIPELINE}' run via oc" >&2
        RUN_NAME="$(recover_run_name)" || true
    fi
    if [[ -z "$RUN_NAME" ]]; then
        echo "error: the pipeline start command ran but the run name could not be determined." >&2
        echo "Check manually: oc get pipelineruns -n $REQUIRED_NS --sort-by=.metadata.creationTimestamp | tail -3" >&2
        exit 1
    fi
    echo "STARTED: $RUN_NAME (namespace $REQUIRED_NS)"
    echo "watch with: $0's sibling watch_pipelinerun.sh $RUN_NAME"
    exit 0
fi

# --- fallback without tkn: manifest generation / oc create ---
MANIFEST="$(cat <<EOF
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: ${PIPELINE}-
  namespace: ${REQUIRED_NS}
spec:
  pipelineRef:
    name: ${PIPELINE}
  params:
    - name: mr-url
      value: ${MR_URL}
    - name: dry-run
      value: "${DRY_RUN_VALUE}"
EOF
)"
if [[ "$APPLY" -eq 0 ]]; then
    echo "# preview: pipeline '$PIPELINE' in namespace '$REQUIRED_NS' (nothing is created)"
    echo "# params: mr-url=$MR_URL dry-run=$DRY_RUN_VALUE"
    echo "$MANIFEST"
    exit 0
fi
CREATE_OUT="$(oc create -f - <<<"$MANIFEST" 2>&1)"
echo "$CREATE_OUT"
RUN_NAME="$(sed -n 's|^pipelinerun.tekton.dev/\([^ ]*\) created$|\1|p' <<<"$CREATE_OUT")" || true
if [[ -z "$RUN_NAME" ]]; then
    RUN_NAME="$(recover_run_name)" || true
fi
if [[ -n "$RUN_NAME" ]]; then
    echo "STARTED: $RUN_NAME (namespace $REQUIRED_NS)"
fi
