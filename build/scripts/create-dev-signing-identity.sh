#!/usr/bin/env bash
# build/scripts/create-dev-signing-identity.sh
#
# Generates a self-signed code-signing identity ("Echo Dev Sign") in the
# user's login keychain and imports it so `codesign --sign "Echo Dev Sign"`
# can use it for every subsequent dev build.
#
# Why this exists
# ===============
# macOS TCC (Screen Recording, Accessibility, AppleEvents, …) tracks
# ad-hoc-signed apps by `CFBundleIdentifier + cdhash`. Every Swift rebuild
# changes the executable bytes → new cdhash → TCC treats the new build as
# a different app and the user has to re-grant every permission. That's
# unworkable during iterative development.
#
# When the bundle is signed with a real certificate (self-signed is fine —
# it does not need to be Apple-issued for TCC matching), macOS tracks the
# grant by the certificate's SHA1 fingerprint + CFBundleIdentifier. The
# fingerprint stays stable as long as the certificate stays stable, so
# subsequent rebuilds re-sign with the SAME identity and TCC permissions
# carry over. One-time setup, persistent grants thereafter.
#
# Usage
# =====
#   bash build/scripts/create-dev-signing-identity.sh
#
# Idempotent: detects an existing "Echo Dev Sign" identity and exits 0
# without prompting. Safe to run from CI / re-run by a developer.
#
# After this script succeeds, build.sh will auto-detect the identity and
# use it instead of the ad-hoc signature. To revert, delete it via
# Keychain Access (search for "Echo Dev Sign") or:
#
#   security delete-identity -c "Echo Dev Sign" ~/Library/Keychains/login.keychain-db

set -euo pipefail

IDENTITY_NAME="Echo Dev Sign"
LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

log() { echo "[dev-cert] $*"; }
fail() { echo "[dev-cert] FAIL: $*" >&2; exit 1; }

# ── Already installed? ───────────────────────────────────────────────────────
if security find-identity -p codesigning -v 2>/dev/null | grep -q "${IDENTITY_NAME}"; then
    log "Identity '${IDENTITY_NAME}' already exists — nothing to do."
    log "build.sh will pick it up automatically on the next unsigned-dev build."
    exit 0
fi

# ── Prerequisite: openssl ────────────────────────────────────────────────────
command -v openssl >/dev/null 2>&1 || fail "openssl not found in PATH"

# ── Workspace ────────────────────────────────────────────────────────────────
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/echo-devcert.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

KEY_PEM="${WORK_DIR}/key.pem"
CERT_PEM="${WORK_DIR}/cert.pem"
P12="${WORK_DIR}/identity.p12"
CONFIG="${WORK_DIR}/openssl.cnf"

# ── X.509 extensions for a *codeSigning* certificate ─────────────────────────
# Apple's Security framework checks for:
#   - extendedKeyUsage = codeSigning (required for codesign)
#   - basicConstraints CA:FALSE (leaf, not a CA)
# Without these, codesign reports
# "errSecCSCantCheckOSReqOnError" / "no identity found".
cat > "${CONFIG}" <<'EOF'
[req]
distinguished_name = req_dn
req_extensions     = v3_req
prompt             = no

[req_dn]
CN = Echo Dev Sign
O  = Echo (local dev)
C  = US

[v3_req]
basicConstraints       = critical, CA:FALSE
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
subjectKeyIdentifier   = hash
EOF

log "Generating RSA-2048 key pair..."
openssl genrsa -out "${KEY_PEM}" 2048 2>/dev/null

log "Generating self-signed certificate (valid for 10 years)..."
openssl req \
    -new -x509 \
    -key "${KEY_PEM}" \
    -out "${CERT_PEM}" \
    -days 3650 \
    -config "${CONFIG}" \
    -extensions v3_req \
    2>/dev/null

log "Packaging key + cert into PKCS#12 for keychain import..."
openssl pkcs12 \
    -export \
    -inkey "${KEY_PEM}" \
    -in "${CERT_PEM}" \
    -out "${P12}" \
    -name "${IDENTITY_NAME}" \
    -passout pass:devcert \
    -legacy \
    2>/dev/null || \
    openssl pkcs12 \
        -export \
        -inkey "${KEY_PEM}" \
        -in "${CERT_PEM}" \
        -out "${P12}" \
        -name "${IDENTITY_NAME}" \
        -passout pass:devcert \
        2>/dev/null

# ── Import into login keychain ───────────────────────────────────────────────
# -T /usr/bin/codesign  → pre-authorise codesign to use the private key
#                         without an "always allow" prompt each invocation.
# -P devcert            → matches the export passphrase set above.
# -A                    → also allow ALL access (broader; we use -T for the
#                         specific binary so we don't actually need -A, but
#                         it makes the cert work with `xcrun stapler` etc.
#                         if anyone copies this pattern). Removed for safety.
log "Importing identity into login keychain..."
security import "${P12}" \
    -k "${LOGIN_KEYCHAIN}" \
    -P devcert \
    -T /usr/bin/codesign \
    -T /usr/bin/security \
    2>&1 | grep -v '^1 identity imported' || true

# ── Verify the identity is visible to codesign ───────────────────────────────
if ! security find-identity -p codesigning -v 2>/dev/null | grep -q "${IDENTITY_NAME}"; then
    fail "Import appeared to succeed but '${IDENTITY_NAME}' is not visible to codesign. \
Inspect the login keychain via Keychain Access and verify the certificate has \
Extended Key Usage = Code Signing."
fi

# ── Mark the private key as accessible to codesign without prompting ─────────
# `security set-key-partition-list` configures which apps can use the key
# without the user typing the keychain password each time. Apple changed
# the default in macOS 10.12+ so newly imported keys prompt every time.
# This makes future codesign invocations silent.
log "Configuring key partition list so codesign never prompts for your password..."
security set-key-partition-list \
    -S apple-tool:,apple: \
    -s \
    -k "" \
    "${LOGIN_KEYCHAIN}" \
    2>/dev/null \
    || log "  (set-key-partition-list failed — may prompt for password on first sign)"

log ""
log "DONE. Self-signed code-signing identity '${IDENTITY_NAME}' is installed."
log "Next time you run build/build.sh, it will sign Echo.app with this identity"
log "and macOS TCC permissions (Screen Recording, Accessibility, …) will persist"
log "across rebuilds. No more re-granting after every change."
log ""
log "Verify with:"
log "  security find-identity -p codesigning -v"
