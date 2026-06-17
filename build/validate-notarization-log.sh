#!/usr/bin/env bash
# validate-notarization-log.sh
# Validates a notarytool JSON log file.
# Usage:  bash build/validate-notarization-log.sh <log-file.json>
# Exit 0 = build may proceed.  Exit 1 = build-blocking failure.
#
# The com.apple.security.cs.disable-library-validation warning (PROJECT-PLAN C2)
# is expected and explicitly classified as non-blocking.

set -euo pipefail

LOG_FILE="${1:?Usage: $0 <notarytool-log.json>}"

if [ ! -f "${LOG_FILE}" ]; then
    echo "FAIL: log file not found: ${LOG_FILE}" >&2
    exit 1
fi

# ── Status check ──────────────────────────────────────────────────────────────
STATUS=$(jq -r '.status // empty' "${LOG_FILE}")

if [ "${STATUS}" != "Accepted" ]; then
    echo "FAIL: notarization status is '${STATUS}', expected 'Accepted'" >&2
    jq '.' "${LOG_FILE}" >&2
    exit 1
fi

# ── Error-severity issues (build-blocking) ────────────────────────────────────
ERROR_COUNT=$(jq '[.issues[]? | select(.severity == "error")] | length' "${LOG_FILE}")

if [ "${ERROR_COUNT}" -gt "0" ]; then
    echo "FAIL: ${ERROR_COUNT} error-severity issue(s) found in notarization log:" >&2
    jq '[.issues[]? | select(.severity == "error")]' "${LOG_FILE}" >&2
    exit 1
fi

# ── Warning-severity issues (non-blocking; surface for visibility) ────────────
WARNING_COUNT=$(jq '[.issues[]? | select(.severity == "warning")] | length' "${LOG_FILE}")

if [ "${WARNING_COUNT}" -gt "0" ]; then
    echo "INFO: ${WARNING_COUNT} warning(s) present (non-blocking):"
    jq '[.issues[]? | select(.severity == "warning") | {path: .path, message: .message}]' \
        "${LOG_FILE}"

    # Confirm expected disable-library-validation warning is present.
    # Its absence on a future notarytool version would indicate Apple changed
    # behaviour; surface as a notice so the script can be updated.
    DLV_COUNT=$(jq '[.issues[]? | select(.message | test("disable-library-validation"; "i"))] | length' \
        "${LOG_FILE}")
    if [ "${DLV_COUNT}" -eq "0" ]; then
        echo "NOTICE: expected disable-library-validation warning not found in log."
        echo "        Either the entitlements changed or notarytool behaviour changed."
        echo "        Review before promoting this build."
    fi
fi

echo "OK: notarization accepted (status=Accepted, errors=0, warnings=${WARNING_COUNT})."
exit 0
