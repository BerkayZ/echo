#!/usr/bin/env bash
# build/scripts/make-appicon.sh
#
# Generates Echo's app icon (AppIcon.icns) from config/assets/echo-appicon.svg.
# The source SVG is a black-gradient Big Sur squircle with the white Echo logo.
#
# Output: config/assets/AppIcon.icns  (committed; consumed by build/build.sh)
#
# Requires: rsvg-convert (preferred) or magick, plus iconutil (macOS).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/config/assets"
SRC_SVG="${ASSETS_DIR}/echo-appicon.svg"
ICONSET="${ASSETS_DIR}/AppIcon.iconset"
OUT_ICNS="${ASSETS_DIR}/AppIcon.icns"

log() { printf '\033[1;34m[make-appicon]\033[0m %s\n' "$*"; }

[ -f "${SRC_SVG}" ] || { echo "missing ${SRC_SVG}" >&2; exit 1; }

# Pick a rasterizer.
render() { # render <size> <out>
  local size="$1" out="$2"
  if command -v rsvg-convert >/dev/null 2>&1; then
    rsvg-convert -w "${size}" -h "${size}" "${SRC_SVG}" -o "${out}"
  elif command -v magick >/dev/null 2>&1; then
    magick -background none -density 512 "${SRC_SVG}" -resize "${size}x${size}" "${out}"
  else
    echo "no SVG rasterizer (need rsvg-convert or magick)" >&2; exit 1
  fi
}

rm -rf "${ICONSET}"
mkdir -p "${ICONSET}"

# Standard macOS iconset sizes (1x + 2x).
for spec in \
  "16:icon_16x16" "32:icon_16x16@2x" \
  "32:icon_32x32" "64:icon_32x32@2x" \
  "128:icon_128x128" "256:icon_128x128@2x" \
  "256:icon_256x256" "512:icon_256x256@2x" \
  "512:icon_512x512" "1024:icon_512x512@2x"; do
  size="${spec%%:*}"; name="${spec##*:}"
  render "${size}" "${ICONSET}/${name}.png"
done
log "rendered $(ls "${ICONSET}" | wc -l | tr -d ' ') PNGs"

iconutil -c icns "${ICONSET}" -o "${OUT_ICNS}"
log "wrote ${OUT_ICNS} ($(du -h "${OUT_ICNS}" | cut -f1))"

rm -rf "${ICONSET}"
