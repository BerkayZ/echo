# Makefile — Echo build pipeline
#
# Targets:
#   make build        unsigned dev build (no secrets needed)
#   make sign         signed + notarized build (requires secrets)
#   make dmg          signed DMG release (requires secrets)
#   make verify-arch  run arch verification against the assembled bundle
#   make clean        remove dist/ and .build-cache/
#   make swift-build  swift build only (fast, no bundle assembly)
#   make test         swift test + python tests
#
# Variables (all optional; build detects absence and adjusts):
#   SIGN_ID                   Developer ID Application identity string
#   APPLE_ID                  Apple ID email for notarytool
#   TEAM_ID                   10-char Developer Team ID
#   NOTARYTOOL_APP_PASSWORD   app-specific password for notarytool
#   VERSION                   override semver (default: from Info.plist)
#   BUILD_NUMBER              override build number (default: git short SHA)
#   SKIP_DOWNLOAD             set to 1 to use cached downloads only

REPO_ROOT := $(shell pwd)
BUILD_DIR := $(REPO_ROOT)/build
DIST_DIR  := $(REPO_ROOT)/dist

.PHONY: all build sign dmg verify-arch clean swift-build test evals appcast-local help

all: build

## unsigned dev build — assembles the bundle without signing or notarization
build:
	@bash $(BUILD_DIR)/build.sh

## signed + notarized build (requires SIGN_ID, APPLE_ID, TEAM_ID, NOTARYTOOL_APP_PASSWORD)
sign:
	@if [ -z "$(SIGN_ID)" ] || [ -z "$(APPLE_ID)" ] || [ -z "$(TEAM_ID)" ] || [ -z "$(NOTARYTOOL_APP_PASSWORD)" ]; then \
	    echo "ERROR: Missing signing secrets. Set SIGN_ID, APPLE_ID, TEAM_ID, NOTARYTOOL_APP_PASSWORD."; \
	    echo "       Obtain a Developer ID Application cert from the Apple Developer Portal."; \
	    echo "       See build/SIGNING.md §7 for required human actions."; \
	    exit 1; \
	fi
	@SIGN_ID="$(SIGN_ID)" APPLE_ID="$(APPLE_ID)" TEAM_ID="$(TEAM_ID)" \
	 NOTARYTOOL_APP_PASSWORD="$(NOTARYTOOL_APP_PASSWORD)" \
	 bash $(BUILD_DIR)/build.sh

## full DMG release (alias for sign; build.sh always produces DMG when signed)
dmg: sign

## run arch verification against the most recently assembled bundle
verify-arch:
	@if [ ! -d "$(DIST_DIR)/Echo.app" ]; then \
	    echo "No bundle found at dist/Echo.app — run 'make build' first."; \
	    exit 1; \
	fi
	@bash $(BUILD_DIR)/scripts/verify-arch.sh $(DIST_DIR)/Echo.app

## swift build only (fast feedback loop)
swift-build:
	swift build -c release

## run all tests
test: swift-test python-test

swift-test:
	swift test

python-test:
	@echo "[test] Running Python brain tests..."
	@cd $(REPO_ROOT)/brain && python3 -m pytest -q

## run eval suite only (Phase 1 D10 cases; no real Bedrock or Swift)
evals:
	@echo "[evals] Running Phase 1 eval suite..."
	@cd $(REPO_ROOT)/brain && python3 -m pytest tests/evals/ -v -s

## publish appcast locally (dev test without S3 — requires SPARKLE_EDDSA_PRIVATE_KEY)
## Writes dist/appcast.xml and prints the file:// URL for ECHO_SPARKLE_FEED_URL_OVERRIDE.
appcast-local:
	@if [ -z "$(SPARKLE_EDDSA_PRIVATE_KEY)" ]; then \
	    echo "ERROR: Set SPARKLE_EDDSA_PRIVATE_KEY (base64-encoded, from ~/.sparkle_private_key)"; \
	    exit 1; \
	fi
	@DMG=$$(ls $(DIST_DIR)/Echo-*.dmg 2>/dev/null | head -1); \
	if [ -z "$$DMG" ]; then \
	    echo "ERROR: No DMG found in dist/. Run 'make dmg' first."; exit 1; \
	fi; \
	VER=$$(plutil -extract CFBundleShortVersionString raw $(DIST_DIR)/Echo.app/Contents/Info.plist 2>/dev/null || echo "0.1.0"); \
	BUILD=$$(plutil -extract CFBundleVersion raw $(DIST_DIR)/Echo.app/Contents/Info.plist 2>/dev/null || echo "0"); \
	SPARKLE_EDDSA_PRIVATE_KEY="$(SPARKLE_EDDSA_PRIVATE_KEY)" \
	bash $(BUILD_DIR)/scripts/publish-appcast.sh "$$DMG" "$$VER" "$$BUILD" ""

## remove all build outputs
clean:
	rm -rf $(DIST_DIR) $(REPO_ROOT)/.build-cache
	swift package clean

help:
	@echo "Echo build targets:"
	@echo "  make build           unsigned dev build"
	@echo "  make sign            signed + notarized (requires secrets)"
	@echo "  make dmg             alias for sign"
	@echo "  make verify-arch     check Mach-O arch on assembled bundle"
	@echo "  make swift-build     swift build only"
	@echo "  make test            run all tests"
	@echo "  make appcast-local   publish appcast to dist/ only (dev, no S3)"
	@echo "  make clean           remove dist/ and cache"
