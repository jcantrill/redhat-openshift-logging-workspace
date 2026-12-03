#!/usr/bin/env bash
# Watch a PipelineRun in art-logging-tenant until it reaches a terminal state.
#
# Usage: watch_pipelinerun.sh <run-name> [--timeout 3600] [--interval 30] [--logs]
#
# Polls the run's status every --interval seconds. Terminal states:
#   exit 0  run Succeeded
#   exit 1  run Failed
#   exit 2  timeout reached before a terminal state
#
# --logs (requires tkn) streams live logs with `tkn pipelinerun logs -f`
# while polling; without it only one status line is printed per poll, which
# keeps output small when run by an agent.

set -euo pipefail

REQUIRED_NS="art-logging-tenant"

RUN_NAME=""
TIMEOUT=3600
INTERVAL=30
LOGS=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --timeout)   TIMEOUT="$2"; shift 2 ;;
        --interval)  INTERVAL="$2"; shift 2 ;;
        --logs)      LOGS=1; shift ;;
        -h|--help)   grep '^#' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)
            if [[ -z "$RUN_NAME" ]]; then RUN_NAME="$1"; shift
            else echo "usage error: unexpected argument $1" >&2; exit 2; fi ;;
    esac
done

if [[ -z "$RUN_NAME" ]]; then
    echo "usage: $0 <run-name> [--timeout 3600] [--interval 30] [--logs]" >&2
    exit 2
fi

LOGS_PID=""
cleanup() {
    [[ -n "$LOGS_PID" ]] && kill "$LOGS_PID" 2>/dev/null || true
}
trap cleanup EXIT

if [[ "$LOGS" -eq 1 ]]; then
    if command -v tkn >/dev/null 2>&1; then
        tkn pipelinerun logs "$RUN_NAME" -f -n "$REQUIRED_NS" >&2 &
        LOGS_PID=$!
    else
        echo "note: tkn not found, --logs ignored (polling status only)" >&2
    fi
fi

START="$(date +%s)"
LAST_STATUS="no-status-yet"
while true; do
    STATUS="$(oc get pipelinerun "$RUN_NAME" -n "$REQUIRED_NS" \
        -o 'jsonpath={.status.conditions[0].type}/{.status.conditions[0].status}' 2>/dev/null || true)"
    if [[ -n "$STATUS" && "$STATUS" != "/" ]]; then
        LAST_STATUS="$STATUS"
        echo "[$(date +%H:%M:%S)] $RUN_NAME: $STATUS"
        COND_TYPE="${STATUS%%/*}"
        COND_STATUS="${STATUS##*/}"
        if [[ "$COND_STATUS" != "Unknown" ]]; then
            # terminal: Succeeded/True or Failed/True
            if [[ "$COND_TYPE" == "Succeeded" && "$COND_STATUS" == "True" ]]; then
                exit 0
            fi
            exit 1
        fi
    else
        echo "[$(date +%H:%M:%S)] $RUN_NAME: no status yet"
    fi
    NOW="$(date +%s)"
    if (( NOW - START >= TIMEOUT )); then
        echo "error: timed out after ${TIMEOUT}s, last status: $LAST_STATUS" >&2
        exit 2
    fi
    sleep "$INTERVAL"
done
