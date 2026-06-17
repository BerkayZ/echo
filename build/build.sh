#!/usr/bin/env bash
# build/build.sh — Echo Phase-0 build pipeline
#
# Implements SPEC §10.2 steps 1-11:
#   1.  swift build -c release
#   2.  Download + verify python-build-standalone (arm64 + x86_64)
#   3.  pip install brain deps into Resources/python
#   4.  Copy echo_brain/ source into Resources/echo_brain
#   5.  Assemble Echo.app/Contents/ per SPEC §7.2
#   6.  Download + verify Node.js LTS (arm64 + x86_64)
#   7.  Download + verify ripgrep (arm64 + x86_64, lipo-merged)
#   8.  Download + verify fd (arm64-only per versions.txt note)
#   9.  Deep-sign sequence from build/SIGNING.md §4 (skipped if no SIGN_ID)
#   10. Notarize + staple (skipped if no signing secrets)
#   11. Build DMG, sign, notarize, staple (skipped if no signing secrets)
#   (auto-update system removed; appcast publication no longer performed)
#
# Arch-verification step runs after bundle assembly on every build,
# including unsigned/local builds.
#
# Usage:
#   bash build/build.sh                  # unsigned dev build (local)
#   SIGN_ID="Developer ID Application: ..." \
#   APPLE_ID="..." TEAM_ID="..." \
#   NOTARYTOOL_APP_PASSWORD="..." \
#   bash build/build.sh                  # fully signed + notarized
#
# Environment variables:
#   SIGN_ID                   Developer ID Application identity string
#   APPLE_ID                  Apple ID email for notarytool
#   TEAM_ID                   10-character Apple Developer Team ID
#   NOTARYTOOL_APP_PASSWORD   app-specific password for notarytool
#   VERSION                   override build version (default: from Info.plist)
#   BUILD_NUMBER              override CFBundleVersion (default: git short SHA)
#   SKIP_DOWNLOAD             set to "1" to skip sidecar downloads (use cache)
#   ECHO_REPO_ROOT            override repo root detection

set -euo pipefail

# Raise file-descriptor limit for the deep python-build-standalone tree merge
# (~6000 small files). Default macOS limit (256) causes intermittent
# "Operation not permitted" failures during cp. 4096 is comfortable headroom.
ulimit -n 4096 2>/dev/null || true

# ── Locate repo root ──────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${ECHO_REPO_ROOT:-$(cd "${SCRIPT_DIR}/.." && pwd)}"

# Source version pins
# shellcheck disable=SC1091
source "${REPO_ROOT}/versions.txt"

# ── Constants ─────────────────────────────────────────────────────────────────
DIST_DIR="${REPO_ROOT}/dist"
APP_DIR="${DIST_DIR}/Echo.app"
CONTENTS="${APP_DIR}/Contents"
CACHE_DIR="${REPO_ROOT}/.build-cache"

ENTITLEMENTS="${REPO_ROOT}/config/Echo.entitlements"
INFO_PLIST_SRC="${REPO_ROOT}/config/Info.plist"

# Signing secrets — all optional; signing/notarization steps are gated on these
SIGN_ID="${SIGN_ID:-}"
APPLE_ID="${APPLE_ID:-}"
TEAM_ID="${TEAM_ID:-}"
NOTARYTOOL_APP_PASSWORD="${NOTARYTOOL_APP_PASSWORD:-}"

SIGNING_AVAILABLE=0
if [[ -n "${SIGN_ID}" && -n "${APPLE_ID}" && -n "${TEAM_ID}" && -n "${NOTARYTOOL_APP_PASSWORD}" ]]; then
    SIGNING_AVAILABLE=1
fi

# Version from Info.plist if not overridden
VERSION="${VERSION:-$(plutil -extract CFBundleShortVersionString raw "${INFO_PLIST_SRC}" 2>/dev/null || echo "0.1.0")}"
# Build number: prefer explicit override, then git short SHA, then "0"
if [[ -z "${BUILD_NUMBER:-}" ]]; then
    BUILD_NUMBER="$(git -C "${REPO_ROOT}" rev-parse --short HEAD 2>/dev/null || echo "0")"
fi

# ── Helpers ───────────────────────────────────────────────────────────────────
log()  { echo "[build] $*"; }
step() { echo; echo "[build] ──────────────────────────────────────────"; echo "[build] STEP: $*"; }
warn() { echo "[build] WARN: $*" >&2; }
fail() { echo "[build] FAIL: $*" >&2; exit 1; }

# Download with checksum verification. Idempotent: uses cache if present.
# Usage: fetch_cached <cache_path> <url> <expected_sha256>
fetch_cached() {
    local cache_path="$1" url="$2" expected_sha="$3"
    local filename
    filename="$(basename "${cache_path}")"

    if [[ -f "${cache_path}" ]]; then
        local actual_sha
        actual_sha="$(shasum -a 256 "${cache_path}" | awk '{print $1}')"
        if [[ "${actual_sha}" == "${expected_sha}" ]]; then
            log "Cache hit: ${filename}"
            return 0
        else
            warn "Cache hit but SHA256 mismatch for ${filename}; re-downloading"
            rm -f "${cache_path}"
        fi
    fi

    log "Downloading: ${filename}"
    curl -fSL --progress-bar "${url}" -o "${cache_path}"

    local actual_sha
    actual_sha="$(shasum -a 256 "${cache_path}" | awk '{print $1}')"
    if [[ "${actual_sha}" != "${expected_sha}" ]]; then
        fail "SHA256 mismatch for ${filename}: expected ${expected_sha}, got ${actual_sha}"
    fi
    log "Verified: ${filename}"
}

# ── Step 0: setup ─────────────────────────────────────────────────────────────
step "Setup"

if [[ "${SIGNING_AVAILABLE}" -eq 1 ]]; then
    log "Signing secrets present — full signed build"
else
    log "WARNING: Signing secrets absent — producing UNSIGNED DEV BUILD"
    log "         Set SIGN_ID, APPLE_ID, TEAM_ID, NOTARYTOOL_APP_PASSWORD for a signed build."
fi

log "VERSION=${VERSION}  BUILD_NUMBER=${BUILD_NUMBER}"

mkdir -p "${DIST_DIR}" "${CACHE_DIR}"
# Clean previous app bundle
rm -rf "${APP_DIR}"

# ── Step 1: swift build (universal binary) ────────────────────────────────────
step "1. swift build -c release (universal binary per D3)"

# Build for both architectures and lipo-merge into a fat binary.
# On Apple Silicon hosts, cross-compiling for x86_64 requires the x86_64 SDK
# slice, which ships in standard Xcode. On Intel hosts the reverse applies.
# swift build --arch is the supported SwiftPM flag for per-arch builds.
swift build -c release --arch arm64  --package-path "${REPO_ROOT}"
swift build -c release --arch x86_64 --package-path "${REPO_ROOT}"

SWIFT_ARM64="${REPO_ROOT}/.build/arm64-apple-macosx/release/Echo"
SWIFT_X64="${REPO_ROOT}/.build/x86_64-apple-macosx/release/Echo"

[[ -f "${SWIFT_ARM64}" ]] || fail "Swift arm64 binary not found at ${SWIFT_ARM64}"
[[ -f "${SWIFT_X64}"   ]] || fail "Swift x86_64 binary not found at ${SWIFT_X64}"

SWIFT_BINARY="${REPO_ROOT}/.build/release/Echo-universal"
lipo -create "${SWIFT_ARM64}" "${SWIFT_X64}" -output "${SWIFT_BINARY}"
log "Swift universal binary: $(lipo -info "${SWIFT_BINARY}")"

# ── Step 2: Download python-build-standalone ──────────────────────────────────
step "2. python-build-standalone ${PYTHON_VERSION}"

if [[ "${SKIP_DOWNLOAD:-0}" == "1" ]]; then
    log "SKIP_DOWNLOAD=1 — using cached downloads only"
fi

PBS_CACHE_ARM64="${CACHE_DIR}/${PBS_ARM64_FILE}"
PBS_CACHE_X64="${CACHE_DIR}/${PBS_X64_FILE}"

fetch_cached "${PBS_CACHE_ARM64}" "${PBS_ARM64_URL}" "${PBS_ARM64_SHA256}"
fetch_cached "${PBS_CACHE_X64}"  "${PBS_X64_URL}"  "${PBS_X64_SHA256}"

# Extract both slices
PBS_EXTRACT_ARM64="${CACHE_DIR}/pbs-arm64"
PBS_EXTRACT_X64="${CACHE_DIR}/pbs-x64"
rm -rf "${PBS_EXTRACT_ARM64}" "${PBS_EXTRACT_X64}"
mkdir -p "${PBS_EXTRACT_ARM64}" "${PBS_EXTRACT_X64}"

log "Extracting python-build-standalone arm64..."
tar -xzf "${PBS_CACHE_ARM64}" -C "${PBS_EXTRACT_ARM64}"
log "Extracting python-build-standalone x86_64..."
tar -xzf "${PBS_CACHE_X64}" -C "${PBS_EXTRACT_X64}"

# Locate interpreter roots (archive puts files under python/)
PBS_ROOT_ARM64="${PBS_EXTRACT_ARM64}/python"
PBS_ROOT_X64="${PBS_EXTRACT_X64}/python"
[[ -d "${PBS_ROOT_ARM64}" ]] || fail "Expected ${PBS_ROOT_ARM64} after extraction"
[[ -d "${PBS_ROOT_X64}"  ]] || fail "Expected ${PBS_ROOT_X64} after extraction"

# ── Step 3: pip install brain deps ────────────────────────────────────────────
step "3. pip install brain dependencies"

# Use the arm64 Python to pip-install (will produce arm64-specific extension .so
# files for now; the arch-check step will report any single-arch .so files).
# In CI, this step is expected to produce arm64 .so files for the arm64 slice
# and x86_64 .so files for the x86_64 slice (see note in arch-verification step).
PBS_PIP_ARM64="${PBS_ROOT_ARM64}/bin/pip3"
PBS_PIP_X64="${PBS_ROOT_X64}/bin/pip3"

DEPS_TARGET_ARM64="${PBS_ROOT_ARM64}/lib/python3.12/site-packages"
DEPS_TARGET_X64="${PBS_ROOT_X64}/lib/python3.12/site-packages"

log "pip install (arm64 slice)..."
"${PBS_PIP_ARM64}" install --quiet --target "${DEPS_TARGET_ARM64}" \
    "boto3>=1.35.0" "mistune>=3.0.2" "ruamel.yaml>=0.18.6" \
    "sqlite-vec>=0.1.6" "pydantic>=2.7" "sentry-sdk>=2.0.0"
# NOTE: keep in sync with brain/pyproject.toml [project.dependencies]. A divergence
# here ships a bundle where the brain crashes at import time (ModuleNotFoundError).

log "pip install (x86_64 slice)..."
"${PBS_PIP_X64}" install --quiet --target "${DEPS_TARGET_X64}" \
    "boto3>=1.35.0" "mistune>=3.0.2" "ruamel.yaml>=0.18.6" \
    "sqlite-vec>=0.1.6" "pydantic>=2.7" "sentry-sdk>=2.0.0"
# NOTE: keep in sync with brain/pyproject.toml [project.dependencies]. A divergence
# here ships a bundle where the brain crashes at import time (ModuleNotFoundError).

# ── Step 4: copy echo_brain source ───────────────────────────────────────────
step "4. Copy echo_brain/ source"
# Copied separately from the Python runtime tree (no freezing for Phase 0)
BRAIN_SRC="${REPO_ROOT}/brain/echo_brain"
[[ -d "${BRAIN_SRC}" ]] || fail "Brain source not found at ${BRAIN_SRC}"
# Will be placed at Contents/Resources/echo_brain below

# ── Step 5: Assemble Echo.app/Contents/ ──────────────────────────────────────
step "5. Assemble Echo.app bundle (SPEC §7.2)"

# Directory layout per SPEC §7.2
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"
PYTHON_RESOURCES="${RESOURCES_DIR}/python"
BRAIN_RESOURCES="${RESOURCES_DIR}/echo_brain"
NODE_RESOURCES="${RESOURCES_DIR}/node"
BIN_RESOURCES="${RESOURCES_DIR}/bin"

mkdir -p \
    "${MACOS_DIR}" \
    "${PYTHON_RESOURCES}" \
    "${BRAIN_RESOURCES}" \
    "${NODE_RESOURCES}" \
    "${BIN_RESOURCES}"

# 5a. Copy Info.plist (inject build number)
log "Writing Info.plist with BUILD_NUMBER=${BUILD_NUMBER}"
cp "${INFO_PLIST_SRC}" "${CONTENTS}/Info.plist"
plutil -replace CFBundleVersion -string "${BUILD_NUMBER}" "${CONTENTS}/Info.plist"
plutil -replace CFBundleShortVersionString -string "${VERSION}" "${CONTENTS}/Info.plist"

# Inject Sentry environment tag (S3 cross-cutting).
# CI sets ECHO_SENTRY_ENVIRONMENT="beta" for beta tags, "production" for stable,
# "staging" for main-branch builds.  Default is "production" (safe fallback).
ECHO_SENTRY_ENVIRONMENT="${ECHO_SENTRY_ENVIRONMENT:-production}"
plutil -replace EchoSentryEnvironment -string "${ECHO_SENTRY_ENVIRONMENT}" "${CONTENTS}/Info.plist"
log "EchoSentryEnvironment=${ECHO_SENTRY_ENVIRONMENT} injected into Info.plist"

# 5a-bis. App icon (config/assets/AppIcon.icns).
# Regenerate from the source SVG if missing, then copy into Resources and
# point CFBundleIconFile at it (Info.plist ships the key; we ensure the file).
APPICON_SRC="${REPO_ROOT}/config/assets/AppIcon.icns"
if [[ ! -f "${APPICON_SRC}" ]]; then
    log "AppIcon.icns missing — generating from SVG"
    "${REPO_ROOT}/build/scripts/make-appicon.sh"
fi
cp "${APPICON_SRC}" "${RESOURCES_DIR}/AppIcon.icns"
plutil -replace CFBundleIconFile -string "AppIcon" "${CONTENTS}/Info.plist"
log "Copied AppIcon.icns into Resources and set CFBundleIconFile=AppIcon"

# 5b. Copy Swift binary
log "Copying Swift binary..."
cp "${SWIFT_BINARY}" "${MACOS_DIR}/Echo"

# 5b-bis. Copy SwiftPM-resolved frameworks into Contents/Frameworks/
# and add the standard @executable_path/../Frameworks rpath so the binary resolves
# them at runtime from inside the .app bundle. Without this, the binary built by
# SwiftPM resolves frameworks from .build/release/ via @loader_path — which works
# in `swift run` but not when the binary is relocated to Echo.app/Contents/MacOS/.
FRAMEWORKS_DIR="${CONTENTS}/Frameworks"
mkdir -p "${FRAMEWORKS_DIR}"
# Source frameworks live next to the universal binary's per-arch builds. Use the
# arm64 release dir (frameworks are universal already from SwiftPM resolution).
SWIFT_BUILD_DIR="${REPO_ROOT}/.build/release"
if [[ ! -d "${SWIFT_BUILD_DIR}" ]]; then
    # Fallback to per-arch dirs (the SwiftPM universal merge produced Echo-universal
    # but the framework copies are under arch-specific build dirs).
    SWIFT_BUILD_DIR="${REPO_ROOT}/.build/arm64-apple-macosx/release"
fi
shopt -s nullglob
copied_any_framework=0
for fw in "${SWIFT_BUILD_DIR}"/*.framework; do
    fw_name="$(basename "${fw}")"
    log "Copying framework: ${fw_name}"
    # `cp -R` follows symlinks inside the framework which can corrupt the
    # Versions/Current → A symlink structure. `ditto` preserves the bundle layout
    # correctly on macOS.
    ditto "${fw}" "${FRAMEWORKS_DIR}/${fw_name}"
    copied_any_framework=1
done
shopt -u nullglob
if [[ "${copied_any_framework}" -eq 1 ]]; then
    # Add the standard macOS app-bundle rpath so the binary finds the frameworks
    # at Echo.app/Contents/Frameworks/ relative to the executable.
    if ! otool -l "${MACOS_DIR}/Echo" | grep -q "@executable_path/../Frameworks"; then
        install_name_tool -add_rpath "@executable_path/../Frameworks" "${MACOS_DIR}/Echo" \
            || warn "install_name_tool -add_rpath failed (already present?)"
        log "Added rpath @executable_path/../Frameworks to Echo binary"
    fi
fi

# 5c. Merge and install python-build-standalone
# Strategy per D3 (universal binary): merge all Mach-O pairs with lipo.
# Pure-Python .py files are architecture-neutral; copy from arm64 slice.
# .so/.dylib files: lipo-merge arm64 + x86_64 where both exist.
log "Merging python-build-standalone slices into universal tree..."
bash "${SCRIPT_DIR}/scripts/merge-python-universal.sh" \
    "${PBS_ROOT_ARM64}" "${PBS_ROOT_X64}" "${PYTHON_RESOURCES}"

# 5d. Copy echo_brain source
log "Copying echo_brain/ source..."
rsync -a --delete "${BRAIN_SRC}/" "${BRAIN_RESOURCES}/"

# 5e. Copy sandbox profile template (R16 — Phase 7 hardening)
# echo-node-sandbox.sb.template is read at runtime by JSExecutorTool to produce
# per-call sandbox profiles for the Node child process. Bundle as a named resource
# so Bundle.main.path(forResource:ofType:) finds it.
SANDBOX_TEMPLATE_SRC="${REPO_ROOT}/Sources/Echo/Tools/echo-node-sandbox.sb.template"
if [[ -f "${SANDBOX_TEMPLATE_SRC}" ]]; then
    cp "${SANDBOX_TEMPLATE_SRC}" "${RESOURCES_DIR}/echo-node-sandbox.sb.template"
    log "Copied echo-node-sandbox.sb.template to Resources/"
else
    fail "R16: sandbox profile template not found at ${SANDBOX_TEMPLATE_SRC}"
fi

# ── Step 6: Node.js sidecar ───────────────────────────────────────────────────
step "6. Node.js ${NODE_VERSION} sidecar"

NODE_CACHE_ARM64="${CACHE_DIR}/${NODE_ARM64_FILE}"
NODE_CACHE_X64="${CACHE_DIR}/${NODE_X64_FILE}"

fetch_cached "${NODE_CACHE_ARM64}" "${NODE_ARM64_URL}" "${NODE_ARM64_SHA256}"
fetch_cached "${NODE_CACHE_X64}"  "${NODE_X64_URL}"  "${NODE_X64_SHA256}"

log "Assembling universal Node binary..."
bash "${SCRIPT_DIR}/scripts/install-node.sh" \
    "${NODE_CACHE_ARM64}" "${NODE_CACHE_X64}" "${NODE_RESOURCES}" "${NODE_VERSION}"

# ── Step 7: ripgrep sidecar ───────────────────────────────────────────────────
step "7. ripgrep ${RG_VERSION} sidecar"

RG_CACHE_ARM64="${CACHE_DIR}/${RG_ARM64_FILE}"
RG_CACHE_X64="${CACHE_DIR}/${RG_X64_FILE}"

fetch_cached "${RG_CACHE_ARM64}" "${RG_ARM64_URL}" "${RG_ARM64_SHA256}"
fetch_cached "${RG_CACHE_X64}"  "${RG_X64_URL}"  "${RG_X64_SHA256}"

log "Building universal rg binary via lipo..."
RG_EXTRACT_ARM64="${CACHE_DIR}/rg-arm64"
RG_EXTRACT_X64="${CACHE_DIR}/rg-x64"
rm -rf "${RG_EXTRACT_ARM64}" "${RG_EXTRACT_X64}"
mkdir -p "${RG_EXTRACT_ARM64}" "${RG_EXTRACT_X64}"
tar -xzf "${RG_CACHE_ARM64}" -C "${RG_EXTRACT_ARM64}"
tar -xzf "${RG_CACHE_X64}"   -C "${RG_EXTRACT_X64}"

RG_BIN_ARM64=$(find "${RG_EXTRACT_ARM64}" -name "rg" -type f | head -1)
RG_BIN_X64=$(find  "${RG_EXTRACT_X64}"   -name "rg" -type f | head -1)
[[ -f "${RG_BIN_ARM64}" ]] || fail "rg arm64 binary not found after extraction"
[[ -f "${RG_BIN_X64}"   ]] || fail "rg x86_64 binary not found after extraction"

lipo -create "${RG_BIN_ARM64}" "${RG_BIN_X64}" -output "${BIN_RESOURCES}/rg"
chmod +x "${BIN_RESOURCES}/rg"
log "rg: $(lipo -info "${BIN_RESOURCES}/rg")"

# ── Step 8: fd sidecar ────────────────────────────────────────────────────────
step "8. fd ${FD_VERSION} sidecar"
# NOTE: fd v10.4.2 ships no x86_64-apple-darwin binary.
# Shipped as arm64-only. See versions.txt for the blocker note.
# On Intel machines the tool will be missing at runtime (non-fatal in Phase 0).

FD_CACHE_ARM64="${CACHE_DIR}/${FD_ARM64_FILE}"
fetch_cached "${FD_CACHE_ARM64}" "${FD_ARM64_URL}" "${FD_ARM64_SHA256}"

FD_EXTRACT_ARM64="${CACHE_DIR}/fd-arm64"
rm -rf "${FD_EXTRACT_ARM64}"
mkdir -p "${FD_EXTRACT_ARM64}"
tar -xzf "${FD_CACHE_ARM64}" -C "${FD_EXTRACT_ARM64}"

FD_BIN_ARM64=$(find "${FD_EXTRACT_ARM64}" -name "fd" -type f | head -1)
[[ -f "${FD_BIN_ARM64}" ]] || fail "fd arm64 binary not found after extraction"

cp "${FD_BIN_ARM64}" "${BIN_RESOURCES}/fd"
chmod +x "${BIN_RESOURCES}/fd"
warn "fd is arm64-only (no x86_64 Darwin release for ${FD_VERSION}). See versions.txt."
log "fd: $(lipo -info "${BIN_RESOURCES}/fd")"

# ── Arch verification (every build, before signing) ───────────────────────────
step "Arch verification (PROJECT-PLAN D3 / Phase-0 risk)"
# F8 fix: under set -euo pipefail a bare `cmd; EXIT=$?` is unreachable on
# failure because the shell aborts before the assignment.  Use || to capture
# the exit code while suppressing the automatic abort, then re-raise.
ARCH_EXIT=0
bash "${SCRIPT_DIR}/scripts/verify-arch.sh" "${APP_DIR}" || ARCH_EXIT=$?
if [[ "${ARCH_EXIT}" -ne 0 ]]; then
    fail "Arch verification failed (exit ${ARCH_EXIT}) — see output above. Build blocked."
fi

# ── Step 9: Deep-sign sequence (SIGNING.md §4) ────────────────────────────────
step "9. Code signing"

if [[ "${SIGNING_AVAILABLE}" -eq 0 ]]; then
    # ── Step 9.dev: pick the best dev signing identity available ──────────────
    # macOS TCC keys ad-hoc-signed apps by (CFBundleIdentifier + cdhash). Every
    # rebuild changes the Swift binary → new cdhash → TCC discards the grant
    # and Screen Recording / Accessibility / AppleEvents permissions vanish.
    # If the user has ANY real code-signing identity in their keychain (Apple
    # Dev, Developer ID, or the self-signed "Echo Dev Sign" from
    # build/scripts/create-dev-signing-identity.sh), TCC instead tracks by
    # certificate fingerprint + bundle id — both stable across rebuilds.
    #
    # Preference order (best persistence first):
    #   1. ECHO_DEV_SIGN_IDENTITY env override   (explicit)
    #   2. "Echo Dev Sign"                       (this repo's setup script)
    #   3. Any "Developer ID Application: …"     (notarization-class cert)
    #   4. Any "Apple Development: …"            (Apple Dev programme cert)
    #   5. Ad-hoc ("-")                          (TCC resets every rebuild)
    DEV_SIGN_ID=""
    if [[ -n "${ECHO_DEV_SIGN_IDENTITY:-}" ]]; then
        DEV_SIGN_ID="${ECHO_DEV_SIGN_IDENTITY}"
    else
        AVAILABLE=$(security find-identity -p codesigning -v 2>/dev/null || true)
        # Try each preferred identity prefix in order. `grep -oE` extracts the
        # quoted CN; `tr -d '"'` strips the surrounding quotes; `head -1` keeps
        # only the first match. The pipeline returns "" when there's no match,
        # so the [[ -n ]] guard picks the next branch.
        DEV_SELFSIGNED=$(echo "${AVAILABLE}" | grep -oE '"Echo Dev Sign"' | head -1 | tr -d '"' || true)
        DEV_DEVELOPER=$( echo "${AVAILABLE}" | grep -oE '"Developer ID Application:[^"]+"' | head -1 | tr -d '"' || true)
        DEV_APPLE=$(     echo "${AVAILABLE}" | grep -oE '"Apple Development:[^"]+"' | head -1 | tr -d '"' || true)
        if   [[ -n "${DEV_SELFSIGNED}" ]]; then DEV_SIGN_ID="${DEV_SELFSIGNED}"
        elif [[ -n "${DEV_DEVELOPER}"  ]]; then DEV_SIGN_ID="${DEV_DEVELOPER}"
        elif [[ -n "${DEV_APPLE}"      ]]; then DEV_SIGN_ID="${DEV_APPLE}"
        fi
    fi

    if [[ -n "${DEV_SIGN_ID}" ]]; then
        log "UNSIGNED DEV BUILD: signing with local identity '${DEV_SIGN_ID}'."
        log "  → TCC permissions (Screen Recording, Accessibility, …) will persist across rebuilds."
        log "  → Override with ECHO_DEV_SIGN_IDENTITY=… if you want a different one."
    else
        log "UNSIGNED DEV BUILD: no usable signing identity found; falling back to ad-hoc."
        log "  → TCC permissions will be discarded every rebuild."
        log "  → Run 'bash build/scripts/create-dev-signing-identity.sh' to fix this once."
        DEV_SIGN_ID="-"
    fi
    # Why this exists: without a proper bundle-level signature, macOS only sees
    # the auto-generated linker-signed identifier (`Identifier=Echo`) on the
    # main executable and the Info.plist is "not bound". TCC permission grants
    # (Screen Recording, Accessibility, Apple Events, …) are keyed by the
    # *signed* identifier; with the mismatch above the user can grant Screen
    # Recording in System Settings but the next launch still preflights as
    # "not authorized" because the running app's identity does not match the
    # identity TCC recorded the grant against.
    #
    # Ad-hoc signing (`--sign -`) re-signs the bundle, binds the Info.plist,
    # and makes the bundle's CFBundleIdentifier (e.g. ``app.echo.Echo``) the
    # signed identifier. That bundle id stays stable across rebuilds, so TCC
    # grants persist between local iterations and `CGPreflightScreenCaptureAccess`
    # returns true after the user enables the toggle.
    #
    # We use the same nested-first → outermost order as the real signing path
    # below so any nested Mach-O (Python dylibs/.so, node, rg/fd) inherits the
    # ad-hoc signature instead of being treated as unsigned at runtime.

    log "Ad-hoc signing Python .dylib files..."
    while IFS= read -r f; do
        codesign --force --sign "${DEV_SIGN_ID}" "${f}" >/dev/null 2>&1 || true
    done < <(find "${CONTENTS}/Resources/python" -name "*.dylib")

    log "Ad-hoc signing Python .so extension modules..."
    while IFS= read -r f; do
        codesign --force --sign "${DEV_SIGN_ID}" "${f}" >/dev/null 2>&1 || true
    done < <(find "${CONTENTS}/Resources/python" -name "*.so")

    log "Ad-hoc signing Python interpreter and bin/ Mach-O files..."
    while IFS= read -r f; do
        if file "${f}" | grep -q "Mach-O"; then
            codesign --force --sign "${DEV_SIGN_ID}" "${f}" >/dev/null 2>&1 || true
        fi
    done < <(find "${CONTENTS}/Resources/python/bin" -type f)

    if [[ -f "${CONTENTS}/Resources/node/bin/node" ]]; then
        log "Signing Node.js binary..."
        codesign --force --sign "${DEV_SIGN_ID}" "${CONTENTS}/Resources/node/bin/node" >/dev/null 2>&1 || true
    fi
    while IFS= read -r f; do
        codesign --force --sign "${DEV_SIGN_ID}" "${f}" >/dev/null 2>&1 || true
    done < <(find "${CONTENTS}/Resources/node" \( -name "*.dylib" -o -name "*.so" \) 2>/dev/null)

    log "Signing rg and fd..."
    [[ -f "${BIN_RESOURCES}/rg" ]] && codesign --force --sign "${DEV_SIGN_ID}" "${BIN_RESOURCES}/rg" >/dev/null 2>&1 || true
    [[ -f "${BIN_RESOURCES}/fd" ]] && codesign --force --sign "${DEV_SIGN_ID}" "${BIN_RESOURCES}/fd" >/dev/null 2>&1 || true

    log "Signing Echo.app bundle (binds Info.plist → CFBundleIdentifier)..."
    # `--deep` was deprecated in 12.3 but still works; for dev builds the
    # explicit nested pass above plus the bundle pass is the canonical
    # combination. Entitlements are intentionally omitted in the unsigned
    # path: when DEV_SIGN_ID is an Apple Dev cert, applying the full
    # Hardened-Runtime entitlement set would require provisioning, which we
    # don't want for local iteration. TCC needs only the bundle identifier
    # + certificate identity to track grants.
    codesign --force --deep --sign "${DEV_SIGN_ID}" "${APP_DIR}" \
        || warn "Bundle signing produced a non-zero exit; TCC may still misbehave."

    # Sanity-check the resulting identifier so we surface the misconfiguration
    # immediately if it happens again.
    SIGNED_ID=$(codesign -dv "${APP_DIR}" 2>&1 | awk -F= '/^Identifier=/{print $2}')
    BUNDLE_ID=$(plutil -extract CFBundleIdentifier raw "${CONTENTS}/Info.plist" 2>/dev/null || echo "")
    if [[ -n "${BUNDLE_ID}" && "${SIGNED_ID}" != "${BUNDLE_ID}" ]]; then
        warn "Signed identifier (${SIGNED_ID}) != CFBundleIdentifier (${BUNDLE_ID}); TCC grants may not persist."
    else
        log "Signed identifier matches CFBundleIdentifier: ${SIGNED_ID}"
    fi

    # Surface what TCC will use to track this bundle. For a real cert
    # (Developer ID, Apple Dev, or self-signed) macOS uses the cert
    # fingerprint + bundle id. For ad-hoc it falls back to cdhash.
    # The leaf Authority is the first one printed by `codesign -dvv`.
    SIGN_AUTH=$(codesign -dvv "${APP_DIR}" 2>&1 | awk -F= '/^Authority=/{print $2; exit}' || true)
    SIGN_TEAM=$(codesign -dvv "${APP_DIR}" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}' || true)
    if [[ -n "${SIGN_AUTH}" ]]; then
        log "TCC authority: ${SIGN_AUTH} (team=${SIGN_TEAM:-none}; stable across rebuilds)"
    else
        log "TCC authority: ad-hoc (cdhash-based; resets every rebuild)"
    fi

    log "Bundle assembled at: ${APP_DIR}"
    log "To produce a notarized release, set SIGN_ID / APPLE_ID / TEAM_ID / NOTARYTOOL_APP_PASSWORD."
    log "Done (dev build). No DMG produced for unsigned builds."
    exit 0
fi

log "Using identity: ${SIGN_ID}"

# Step 9-1: Sign Python dylibs
# F9 fix: process substitution keeps the loop in the current shell so set -e
# propagates; pipe-to-while silently swallows codesign failures.
log "Signing Python .dylib files..."
while IFS= read -r f; do
    codesign --force --options runtime --sign "${SIGN_ID}" "${f}" \
        || fail "codesign failed: ${f}"
done < <(find "${CONTENTS}/Resources/python" -name "*.dylib")

# Step 9-2: Sign Python .so extension modules
log "Signing Python .so extension modules..."
while IFS= read -r f; do
    codesign --force --options runtime --sign "${SIGN_ID}" "${f}" \
        || fail "codesign failed: ${f}"
done < <(find "${CONTENTS}/Resources/python" -name "*.so")

# Step 9-3: Sign Python interpreter and other Mach-O binaries
log "Signing Python interpreter and bin/ Mach-O files..."
while IFS= read -r f; do
    if file "${f}" | grep -q "Mach-O"; then
        codesign --force --options runtime --sign "${SIGN_ID}" "${f}" \
            || fail "codesign failed: ${f}"
    fi
done < <(find "${CONTENTS}/Resources/python/bin" -type f)

# Step 9-4: Sign Node.js
log "Signing Node.js binary..."
NODE_BIN="${CONTENTS}/Resources/node/bin/node"
[[ -f "${NODE_BIN}" ]] && codesign --force --options runtime --sign "${SIGN_ID}" "${NODE_BIN}"
# Any additional Node dylibs
while IFS= read -r f; do
    codesign --force --options runtime --sign "${SIGN_ID}" "${f}" \
        || fail "codesign failed: ${f}"
done < <(find "${CONTENTS}/Resources/node" \( -name "*.dylib" -o -name "*.so" \))

# Step 9-5: Sign ripgrep and fd
log "Signing rg and fd..."
codesign --force --options runtime --sign "${SIGN_ID}" "${BIN_RESOURCES}/rg"
[[ -f "${BIN_RESOURCES}/fd" ]] && \
    codesign --force --options runtime --sign "${SIGN_ID}" "${BIN_RESOURCES}/fd"

# Step 9-6: Sign the .app bundle (outermost, with entitlements)
log "Signing Echo.app bundle..."
codesign \
    --force \
    --options runtime \
    --entitlements "${ENTITLEMENTS}" \
    --sign "${SIGN_ID}" \
    --timestamp \
    "${APP_DIR}"

# Verify deep codesign (SIGNING.md §6.1)
log "Verifying deep codesign..."
codesign --verify --deep --strict --verbose=2 "${APP_DIR}"

# Verify entitlements (SIGNING.md §6.3)
log "Verifying entitlements..."
ENTITLEMENTS_DUMP=$(codesign -d --entitlements :- "${APP_DIR}" 2>/dev/null)
for KEY in \
    "com.apple.security.cs.allow-jit" \
    "com.apple.security.cs.allow-unsigned-executable-memory" \
    "com.apple.security.cs.disable-library-validation" \
    "com.apple.security.automation.apple-events"; do
    if ! echo "${ENTITLEMENTS_DUMP}" | grep -q "${KEY}"; then
        fail "Entitlement '${KEY}' missing from signed bundle"
    fi
done
if echo "${ENTITLEMENTS_DUMP}" | grep -q "com.apple.security.app-sandbox"; then
    fail "com.apple.security.app-sandbox must NOT be present in signed bundle"
fi
log "Entitlements OK."

# ── Step 10: Notarize + staple the .app ───────────────────────────────────────
step "10. Notarize + staple Echo.app"

log "Creating zip for notarytool submission..."
rm -f "${DIST_DIR}/Echo.zip"
ditto -c -k --keepParent "${APP_DIR}" "${DIST_DIR}/Echo.zip"

log "Submitting to Apple notarization service..."
xcrun notarytool submit "${DIST_DIR}/Echo.zip" \
    --apple-id "${APPLE_ID}" \
    --team-id "${TEAM_ID}" \
    --password "${NOTARYTOOL_APP_PASSWORD}" \
    --wait \
    --output-format json \
    | tee "${DIST_DIR}/notarytool-result.json"

# F1 fix: emit a sanitized copy with only safe fields for CI artifact upload.
# The raw result may contain Apple-side metadata; defence-in-depth.
jq '{id, status, message, createdDate}' \
    "${DIST_DIR}/notarytool-result.json" \
    > "${DIST_DIR}/notarytool-result-sanitized.json"

SUBMISSION_ID=$(jq -r '.id' "${DIST_DIR}/notarytool-result.json")
log "Submission ID: ${SUBMISSION_ID}"

log "Fetching notarization log..."
xcrun notarytool log "${SUBMISSION_ID}" \
    --apple-id "${APPLE_ID}" \
    --team-id "${TEAM_ID}" \
    --password "${NOTARYTOOL_APP_PASSWORD}" \
    "${DIST_DIR}/notarytool-log.json"

log "Validating notarization log..."
bash "${SCRIPT_DIR}/validate-notarization-log.sh" "${DIST_DIR}/notarytool-log.json"

log "Stapling Echo.app..."
xcrun stapler staple "${APP_DIR}"
xcrun stapler validate "${APP_DIR}"

# Post-staple Gatekeeper check (SIGNING.md §6.2)
log "Gatekeeper assessment..."
spctl --assess --type execute --verbose "${APP_DIR}" || \
    warn "spctl assessment failed — expected on non-release builds if staple not yet reflected"

# ── Step 11: Build DMG, sign, notarize, staple ───────────────────────────────
step "11. Build DMG"

DMG_NAME="Echo-${VERSION}.dmg"
DMG_PATH="${DIST_DIR}/${DMG_NAME}"
rm -f "${DMG_PATH}"

log "Building DMG: ${DMG_NAME}"
bash "${SCRIPT_DIR}/scripts/build-dmg.sh" \
    "${APP_DIR}" "${DMG_PATH}" "${VERSION}"

log "Signing DMG..."
codesign \
    --force \
    --sign "${SIGN_ID}" \
    --timestamp \
    "${DMG_PATH}"

log "Notarizing DMG..."
xcrun notarytool submit "${DMG_PATH}" \
    --apple-id "${APPLE_ID}" \
    --team-id "${TEAM_ID}" \
    --password "${NOTARYTOOL_APP_PASSWORD}" \
    --wait \
    --output-format json \
    | tee "${DIST_DIR}/notarytool-dmg-result.json"

# F1 fix: sanitized copy for CI artifact upload.
jq '{id, status, message, createdDate}' \
    "${DIST_DIR}/notarytool-dmg-result.json" \
    > "${DIST_DIR}/notarytool-dmg-result-sanitized.json"

DMG_SUBMISSION_ID=$(jq -r '.id' "${DIST_DIR}/notarytool-dmg-result.json")
xcrun notarytool log "${DMG_SUBMISSION_ID}" \
    --apple-id "${APPLE_ID}" \
    --team-id "${TEAM_ID}" \
    --password "${NOTARYTOOL_APP_PASSWORD}" \
    "${DIST_DIR}/notarytool-dmg-log.json"

bash "${SCRIPT_DIR}/validate-notarization-log.sh" "${DIST_DIR}/notarytool-dmg-log.json"

log "Stapling DMG..."
xcrun stapler staple "${DMG_PATH}"

# ── Summary ───────────────────────────────────────────────────────────────────
echo
log "BUILD COMPLETE"
log "  App:  ${APP_DIR}"
log "  DMG:  ${DMG_PATH}"
log "  Size: $(du -sh "${DMG_PATH}" | awk '{print $1}')"
log "  Version: ${VERSION} (build ${BUILD_NUMBER})"
