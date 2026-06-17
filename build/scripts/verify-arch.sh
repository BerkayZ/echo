#!/usr/bin/env bash
# build/scripts/verify-arch.sh
#
# Arch-verification step (PROJECT-PLAN D3 / Phase-0 risk):
# "Verify every .so is universal in CI; fall back to dual DMGs if forced."
#
# Scans EVERY Mach-O binary under Echo.app/Contents/ and asserts that each
# one is either:
#   (a) a universal binary containing both arm64 and x86_64 slices, OR
#   (b) explicitly listed in the KNOWN_SINGLE_ARCH allowlist below with a
#       documented reason.
#
# Exit 0 = all Mach-O files pass the check.
# Exit 1 = one or more unapproved single-arch binaries found; build blocked.
#
# Usage:
#   verify-arch.sh <path-to-Echo.app>

set -euo pipefail

APP="$1"
CONTENTS="${APP}/Contents"

if [[ ! -d "${CONTENTS}" ]]; then
    echo "[verify-arch] FAIL: ${CONTENTS} not found" >&2
    exit 1
fi

# ── Allowlist: single-arch files that are known and documented ────────────────
# Format: one relative path prefix (from Contents/) per line.
# Any Mach-O file whose path starts with one of these prefixes is allowed
# to be single-arch without failing the build.  Every entry MUST have an
# inline comment explaining why it is acceptable and what the remediation is.
#
# IMPORTANT: keep this list short.  Every addition is a deliberate acceptance
# of an architecture limitation.
declare -a KNOWN_SINGLE_ARCH_PREFIXES=(
    # fd binary: v10.4.2 ships no x86_64-apple-darwin release asset.
    # Consequence: fd tool unavailable on Intel Macs.
    # Remediation: update pin when sharkdp/fd resumes x86_64 Darwin builds.
    # See versions.txt FD_VERSION note.
    "Resources/bin/fd"
)

# ── Scan ──────────────────────────────────────────────────────────────────────
SINGLE_ARCH_BLOCKED=0
SINGLE_ARCH_ALLOWED=0
UNIVERSAL_COUNT=0
TOTAL_MACHO=0

log()  { echo "[verify-arch] $*"; }
warn() { echo "[verify-arch] WARN: $*" >&2; }
fail_item() { echo "[verify-arch] FAIL: $*" >&2; }

is_allowlisted() {
    local rel_path="$1"
    for prefix in "${KNOWN_SINGLE_ARCH_PREFIXES[@]}"; do
        if [[ "${rel_path}" == "${prefix}"* ]]; then
            return 0
        fi
    done
    return 1
}

while IFS= read -r -d '' MACHO_FILE; do
    REL_PATH="${MACHO_FILE#"${CONTENTS}/"}"

    # Confirm it is Mach-O (file(1) can false-positive on scripts)
    FILE_TYPE="$(file -b "${MACHO_FILE}" 2>/dev/null || true)"
    if ! echo "${FILE_TYPE}" | grep -q "Mach-O"; then
        continue
    fi

    TOTAL_MACHO=$((TOTAL_MACHO + 1))

    # lipo -info output examples:
    #   "Non-fat file: /path is architecture: arm64"
    #   "Architectures in the fat file: /path are: x86_64 arm64"
    LIPO_INFO="$(lipo -info "${MACHO_FILE}" 2>/dev/null || true)"

    HAS_ARM64=0
    HAS_X64=0
    echo "${LIPO_INFO}" | grep -q "arm64"  && HAS_ARM64=1
    echo "${LIPO_INFO}" | grep -q "x86_64" && HAS_X64=1

    if [[ "${HAS_ARM64}" -eq 1 && "${HAS_X64}" -eq 1 ]]; then
        UNIVERSAL_COUNT=$((UNIVERSAL_COUNT + 1))
    else
        # Single-arch (or unknown)
        ARCH_LABEL="unknown"
        [[ "${HAS_ARM64}" -eq 1 ]] && ARCH_LABEL="arm64-only"
        [[ "${HAS_X64}"   -eq 1 ]] && ARCH_LABEL="x86_64-only"

        if is_allowlisted "${REL_PATH}"; then
            warn "Single-arch (${ARCH_LABEL}) [ALLOWED by allowlist]: ${REL_PATH}"
            SINGLE_ARCH_ALLOWED=$((SINGLE_ARCH_ALLOWED + 1))
        else
            fail_item "Single-arch (${ARCH_LABEL}) [BLOCKED]: ${REL_PATH}"
            SINGLE_ARCH_BLOCKED=$((SINGLE_ARCH_BLOCKED + 1))
        fi
    fi
done < <(find "${CONTENTS}" -type f -print0)

# ── Result ────────────────────────────────────────────────────────────────────
log "Arch verification summary:"
log "  Total Mach-O files scanned: ${TOTAL_MACHO}"
log "  Universal (arm64+x86_64):   ${UNIVERSAL_COUNT}"
log "  Single-arch (allowed):      ${SINGLE_ARCH_ALLOWED}"
log "  Single-arch (BLOCKED):      ${SINGLE_ARCH_BLOCKED}"

if [[ "${SINGLE_ARCH_BLOCKED}" -gt 0 ]]; then
    echo "[verify-arch] FAIL: ${SINGLE_ARCH_BLOCKED} unapproved single-arch binary/binaries." >&2
    echo "[verify-arch]       Either merge arm64+x86_64 slices with lipo," >&2
    echo "[verify-arch]       add to the KNOWN_SINGLE_ARCH_PREFIXES allowlist with justification," >&2
    echo "[verify-arch]       or gate this build as arch-specific (dual-DMG fallback per D3)." >&2
    exit 1
fi

log "OK: all Mach-O files are universal or explicitly allowlisted."
exit 0
