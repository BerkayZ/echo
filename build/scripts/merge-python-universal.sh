#!/usr/bin/env bash
# build/scripts/merge-python-universal.sh
#
# Merges two python-build-standalone extracts (arm64 and x86_64) into a
# single universal tree per PROJECT-PLAN D3.
#
# Strategy (robust + fast — replaces the brittle per-file cp+stat+chmod loop):
#   1. rsync -a the entire arm64 tree into dest (one call, preserves permissions,
#      symlinks, and timestamps — no per-file overhead).
#   2. Walk ONLY the Mach-O files in the dest tree and lipo-merge the matching
#      x86_64 slice in-place, overwriting the arm64-only binary.
#   3. Walk the x86_64 tree to pick up any x86_64-only files not present in arm64.
#
# This eliminates the 5,000+ individual cp+stat+chmod calls that caused
# intermittent fd-exhaustion / "Operation not permitted" failures on macOS with
# the default fd limit.
#
# Usage:
#   merge-python-universal.sh <arm64_root> <x64_root> <dest_root>
#
# The dest_root is wiped and repopulated (safe: build.sh rm -rf's it first too).

set -euo pipefail

ARM64_ROOT="$1"
X64_ROOT="$2"
DEST_ROOT="$3"

log()  { echo "[merge-python] $*"; }
warn() { echo "[merge-python] WARN: $*" >&2; }

if [[ ! -d "${ARM64_ROOT}" ]]; then
    echo "[merge-python] FAIL: arm64 root not found: ${ARM64_ROOT}" >&2; exit 1
fi
if [[ ! -d "${X64_ROOT}" ]]; then
    echo "[merge-python] FAIL: x86_64 root not found: ${X64_ROOT}" >&2; exit 1
fi

rm -rf "${DEST_ROOT}"

# ── Phase 1: bulk-copy the entire arm64 tree ─────────────────────────────────
# rsync -a: archive mode = recursive, preserve symlinks, permissions, timestamps.
# Trailing slash on source = "copy the contents of", not "copy the dir itself".
# This replaces 5,000+ individual cp calls with a single efficient rsync pass.
log "Phase 1: rsync arm64 tree → ${DEST_ROOT}"
rsync -a "${ARM64_ROOT}/" "${DEST_ROOT}/"

# Count tracking
MERGED=0
ARM64_ONLY=0
X64_ONLY=0
PLAIN_COPY=0

# ── Phase 2: lipo-merge Mach-O files in-place ────────────────────────────────
# Walk the dest tree (which is a copy of arm64) and find every Mach-O binary.
# For each one, if the x86_64 slice also has the file, lipo-merge in place.
# `file -b` is called only on files that `find` identifies — dramatically fewer
# than the full 5,300-file tree.
log "Phase 2: lipo-merge Mach-O binaries..."
while IFS= read -r -d '' DEST_FILE; do
    # Skip symlinks (rsync already placed the correct symlink target)
    if [[ -L "${DEST_FILE}" ]]; then
        continue
    fi

    REL_PATH="${DEST_FILE#"${DEST_ROOT}/"}"
    X64_FILE="${X64_ROOT}/${REL_PATH}"
    ARM64_FILE="${ARM64_ROOT}/${REL_PATH}"

    FILE_TYPE="$(file -b "${DEST_FILE}" 2>/dev/null || true)"
    if ! echo "${FILE_TYPE}" | grep -q "Mach-O"; then
        # Not a Mach-O — rsync already handled it with correct permissions.
        PLAIN_COPY=$((PLAIN_COPY + 1))
        continue
    fi

    # It is a Mach-O binary.
    if [[ -f "${X64_FILE}" ]]; then
        lipo -create "${ARM64_FILE}" "${X64_FILE}" -output "${DEST_FILE}" 2>/dev/null || {
            warn "lipo failed for ${REL_PATH}; retaining arm64 slice only"
            ARM64_ONLY=$((ARM64_ONLY + 1))
            continue
        }
        # Restore permissions from the arm64 source (lipo creates with 644 by default)
        chmod "$(stat -f '%A' "${ARM64_FILE}")" "${DEST_FILE}"
        MERGED=$((MERGED + 1))
    else
        # arm64-only Mach-O — already in dest from Phase 1; just warn + count.
        warn "arm64-only Mach-O (no x86_64 counterpart): ${REL_PATH}"
        ARM64_ONLY=$((ARM64_ONLY + 1))
    fi
done < <(find "${DEST_ROOT}" -not -type d -print0)

# ── Phase 3: add any x86_64-only files not present in arm64 ──────────────────
log "Phase 3: picking up x86_64-only files..."
while IFS= read -r -d '' X64_FILE; do
    REL_PATH="${X64_FILE#"${X64_ROOT}/"}"
    ARM64_COUNTERPART="${ARM64_ROOT}/${REL_PATH}"
    DEST_FILE="${DEST_ROOT}/${REL_PATH}"

    if [[ -L "${X64_FILE}" ]]; then
        continue  # symlinks handled via arm64 walk (Phase 1)
    fi
    if [[ ! -f "${X64_FILE}" ]]; then
        continue
    fi
    if [[ -e "${DEST_FILE}" ]]; then
        continue  # already present from Phase 1
    fi

    # x86_64-only file (not present in arm64 slice at all)
    warn "x86_64-only file (no arm64 counterpart): ${REL_PATH}"
    mkdir -p "$(dirname "${DEST_FILE}")"
    cp "${X64_FILE}" "${DEST_FILE}"
    chmod "$(stat -f '%A' "${X64_FILE}")" "${DEST_FILE}"
    X64_ONLY=$((X64_ONLY + 1))
done < <(find "${X64_ROOT}" -not -type d -print0)

log "Merge complete:"
log "  Universal (lipo-merged): ${MERGED}"
log "  arm64-only (warned):     ${ARM64_ONLY}"
log "  x86_64-only (warned):    ${X64_ONLY}"
log "  Plain copy (non-Mach-O): ${PLAIN_COPY}"
