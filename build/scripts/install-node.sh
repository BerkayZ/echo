#!/usr/bin/env bash
# build/scripts/install-node.sh
#
# Installs a universal Node.js binary into the bundle's Resources/node/.
#
# Node.js ships as separate arch tarballs (no fat binary from nodejs.org).
# This script:
#   1. Extracts both arm64 and x64 tarballs
#   2. Copies the tree from the arm64 slice (arch-neutral JS/npm files)
#   3. lipo-merges the `node` binary and any other Mach-O files
#
# Usage:
#   install-node.sh <arm64_tarball> <x64_tarball> <dest_dir> <node_version>
#
# dest_dir is populated in-place; existing contents are removed first.

set -euo pipefail

ARM64_TAR="$1"
X64_TAR="$2"
DEST_DIR="$3"
NODE_VERSION="$4"

log()  { echo "[install-node] $*"; }

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

ARM64_EXTRACT="${WORK_DIR}/arm64"
X64_EXTRACT="${WORK_DIR}/x64"
mkdir -p "${ARM64_EXTRACT}" "${X64_EXTRACT}"

log "Extracting arm64 tarball..."
tar -xzf "${ARM64_TAR}" -C "${ARM64_EXTRACT}"

log "Extracting x64 tarball..."
tar -xzf "${X64_TAR}" -C "${X64_EXTRACT}"

# Node tarballs unpack to node-<version>-darwin-<arch>/
ARM64_ROOT="${ARM64_EXTRACT}/node-${NODE_VERSION}-darwin-arm64"
X64_ROOT="${X64_EXTRACT}/node-${NODE_VERSION}-darwin-x64"

[[ -d "${ARM64_ROOT}" ]] || { echo "[install-node] FAIL: expected ${ARM64_ROOT}" >&2; exit 1; }
[[ -d "${X64_ROOT}"   ]] || { echo "[install-node] FAIL: expected ${X64_ROOT}" >&2; exit 1; }

rm -rf "${DEST_DIR}"
mkdir -p "${DEST_DIR}"

log "Copying arm64 tree to dest (arch-neutral files)..."
rsync -a "${ARM64_ROOT}/" "${DEST_DIR}/"

log "Merging Mach-O binaries with x64 slice..."
MERGED=0
while IFS= read -r -d '' ARM64_FILE; do
    REL_PATH="${ARM64_FILE#"${ARM64_ROOT}/"}"
    X64_FILE="${X64_ROOT}/${REL_PATH}"
    DEST_FILE="${DEST_DIR}/${REL_PATH}"

    [[ -L "${ARM64_FILE}" ]] && continue
    [[ ! -f "${ARM64_FILE}" ]] && continue

    FILE_TYPE="$(file -b "${ARM64_FILE}" 2>/dev/null || true)"
    if echo "${FILE_TYPE}" | grep -q "Mach-O"; then
        if [[ -f "${X64_FILE}" ]]; then
            lipo -create "${ARM64_FILE}" "${X64_FILE}" -output "${DEST_FILE}" 2>/dev/null && \
                MERGED=$((MERGED + 1)) || {
                echo "[install-node] WARN: lipo failed for ${REL_PATH}; keeping arm64 slice" >&2
            }
        else
            echo "[install-node] WARN: no x64 counterpart for ${REL_PATH}" >&2
        fi
    fi
done < <(find "${ARM64_ROOT}" -not -type d -print0)

log "Node.js installed: node=$(lipo -info "${DEST_DIR}/bin/node" | grep -o 'x86_64\|arm64' | tr '\n' '+' | sed 's/+$//')"
log "Merged Mach-O files: ${MERGED}"
