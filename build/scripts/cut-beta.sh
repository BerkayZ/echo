#!/usr/bin/env bash
# build/scripts/cut-beta.sh — cut a signed beta build
#
# Usage:
#   bash build/scripts/cut-beta.sh
#
# What it does:
#   1. Verifies the working tree is clean and on the main branch.
#   2. Reads the current beta counter from beta-versions.txt, increments it.
#   3. Tags v1.0.0-beta.<N> locally and pushes the tag.
#   4. CI picks up the tag and runs the full beta pipeline (see BETA.md §2).
#   5. Prints the expected DMG URL after CI completes.
#
# Requirements:
#   - git installed and origin remote configured.
#   - beta-versions.txt exists in the repo root (created on first run if absent).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
BETA_VERSIONS_FILE="${REPO_ROOT}/beta-versions.txt"

log()  { echo "[cut-beta] $*"; }
fail() { echo "[cut-beta] FAIL: $*" >&2; exit 1; }

# ── Verify working tree is clean ──────────────────────────────────────────────
if ! git -C "${REPO_ROOT}" diff --quiet HEAD; then
    fail "Working tree is not clean. Commit or stash all changes before cutting a beta."
fi
if [[ -n "$(git -C "${REPO_ROOT}" status --porcelain)" ]]; then
    fail "Untracked files present. Clean up before cutting a beta."
fi

# ── Verify current branch is main ─────────────────────────────────────────────
CURRENT_BRANCH="$(git -C "${REPO_ROOT}" rev-parse --abbrev-ref HEAD)"
if [[ "${CURRENT_BRANCH}" != "main" ]]; then
    fail "Must be on 'main' to cut a beta (currently on '${CURRENT_BRANCH}')."
fi

# ── Read + increment beta counter ─────────────────────────────────────────────
if [[ ! -f "${BETA_VERSIONS_FILE}" ]]; then
    log "beta-versions.txt not found — initializing at 0."
    echo "0" > "${BETA_VERSIONS_FILE}"
fi

CURRENT_N="$(cat "${BETA_VERSIONS_FILE}" | tr -d '[:space:]')"
if ! [[ "${CURRENT_N}" =~ ^[0-9]+$ ]]; then
    fail "beta-versions.txt contains non-integer value: '${CURRENT_N}'"
fi

NEXT_N=$(( CURRENT_N + 1 ))
TAG="v1.0.0-beta.${NEXT_N}"

log "Current beta counter: ${CURRENT_N}"
log "New tag:              ${TAG}"

# ── Confirm ───────────────────────────────────────────────────────────────────
echo ""
echo "About to:"
echo "  1. Write ${NEXT_N} to beta-versions.txt"
echo "  2. Commit beta-versions.txt"
echo "  3. Tag ${TAG}"
echo "  4. Push commit + tag to origin"
echo ""
read -r -p "Proceed? [y/N] " CONFIRM
if [[ "${CONFIRM,,}" != "y" ]]; then
    log "Aborted."
    exit 0
fi

# ── Bump counter file + commit ─────────────────────────────────────────────────
echo "${NEXT_N}" > "${BETA_VERSIONS_FILE}"
git -C "${REPO_ROOT}" add "${BETA_VERSIONS_FILE}"
git -C "${REPO_ROOT}" commit -m "chore: bump beta counter to ${NEXT_N} (${TAG})"
log "Committed beta-versions.txt (${NEXT_N})"

# ── Tag + push ────────────────────────────────────────────────────────────────
git -C "${REPO_ROOT}" tag "${TAG}"
log "Tagged ${TAG}"

git -C "${REPO_ROOT}" push origin main
git -C "${REPO_ROOT}" push origin "${TAG}"
log "Pushed main + ${TAG} to origin"

# ── Print expected artifacts ──────────────────────────────────────────────────
VERSION_CLEAN="${TAG#v}"   # strip leading 'v' -> 1.0.0-beta.1
S3_BUCKET="${ECHO_S3_BUCKET:-echo-releases}"

echo ""
echo "Tag pushed. CI pipeline is now running."
echo ""
echo "Expected artifacts after CI completes (~15-30 min):"
echo "  DMG:         https://${S3_BUCKET}.s3.amazonaws.com/beta/Echo-${VERSION_CLEAN}.dmg"
echo ""
echo "To generate a pre-signed invite link (7-day expiry) once the DMG is uploaded:"
echo "  aws s3 presign s3://${S3_BUCKET}/beta/Echo-${VERSION_CLEAN}.dmg --expires-in 604800"
echo ""
echo "Monitor CI at: https://github.com/<org>/echo/actions"
