#!/usr/bin/env bash
set -euo pipefail

# Full build orchestration: download deps -> build -> package DMG
# Usage: scripts/build.sh [--no-deps] [--no-dmg] [--debug]

# "${0:A:h}" is a zsh modifier for the script directory, and it reads as an
# unbound variable under bash. Resolving the directory from BASH_SOURCE works on
# both the macOS developer machine and the ubuntu audit runner, so the same
# script is genuinely the single entry point for both.
SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
PROJECT_DIR="$(dirname -- "$SCRIPT_DIR")"

CONFIGURATION="Release"
SKIP_DEPS=0
SKIP_DMG=0

for arg in "$@"; do
  case "$arg" in
    --no-deps)  SKIP_DEPS=1 ;;
    --no-dmg)   SKIP_DMG=1 ;;
    --debug)    CONFIGURATION="Debug" ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

DERIVED_DATA_DIR="${PROJECT_DIR}/build/xcode/derivedData"
# The bundle name is read from the project rather than repeated here, so the day the
# product is renamed this script cannot keep building the old name and packaging it
# into a DMG under the new one.
APP_NAME="$(zsh "${SCRIPT_DIR}/product-name.sh" 2>/dev/null || bash "${SCRIPT_DIR}/product-name.sh")"
APP_PATH="${DERIVED_DATA_DIR}/Build/Products/${CONFIGURATION}/${APP_NAME}.app"

# Step 1: Download frameworks if needed
if [[ "$SKIP_DEPS" -eq 0 ]]; then
  echo "=== Step 1: Ensure binary frameworks ==="
  zsh "${SCRIPT_DIR}/download-frameworks.sh"
else
  echo "=== Step 1: Skipping dependency download ==="
fi

# Step 2: Build
echo "=== Step 2: Build (${CONFIGURATION}) ==="

# The bundle version is `git rev-list --count HEAD`, and the only channel proven to
# reach a command-line xcodebuild is a setting on its own command line: scheme
# PreActions do not run there, and the #include? in Version.xcconfig cannot resolve
# $(DERIVED_FILE_DIR) at parse time. CI resolves the number and injects it; without
# the same step here, a local build of a commit stamped 1810 shipped the stale
# baseline in Version.xcconfig and announced itself as build 1720 in the About pane.
# build-number.sh --print refuses a shallow clone, so the fallback below is the
# intended degrade for a source tarball, not a swallowed error.
BUILD_NUMBER_ARGS=()
RESOLVED_BUILD_NUMBER="$(sh "${PROJECT_DIR}/Limelight/build-number.sh" --print 2>/dev/null || true)"
if [[ "$RESOLVED_BUILD_NUMBER" =~ ^[0-9]+$ ]]; then
  echo "resolved BUILD_NUMBER=${RESOLVED_BUILD_NUMBER}"
  BUILD_NUMBER_ARGS=("BUILD_NUMBER=${RESOLVED_BUILD_NUMBER}")
else
  echo "warning: BUILD_NUMBER unresolved (no complete git history); using the Version.xcconfig baseline" >&2
fi

# The commit that produced the binary rides the same injection, because the number
# alone cannot pin an acceptance claim to a build: 2050 says "the 2050th commit of
# whatever branch this checkout happened to be", not which source. --print-sha works
# even in a shallow clone (it reads HEAD, not a history count), so the fallback below
# only covers a tree with no readable HEAD at all -- a source tarball -- where the
# honest value is the word the plist baseline already carries.
SHA_ARGS=()
RESOLVED_GIT_SHA="$(sh "${PROJECT_DIR}/Limelight/build-number.sh" --print-sha 2>/dev/null || true)"
if [[ "$RESOLVED_GIT_SHA" =~ ^[0-9a-f]{40}$ ]]; then
  echo "resolved ML_GIT_SHA=${RESOLVED_GIT_SHA}"
  SHA_ARGS=("ML_GIT_SHA=${RESOLVED_GIT_SHA}")
else
  echo "warning: ML_GIT_SHA unresolved (no readable HEAD); the bundle will report unknown" >&2
  SHA_ARGS=("ML_GIT_SHA=unknown")
fi

xcodebuild \
  -project "${PROJECT_DIR}/Moonlight.xcodeproj" \
  -scheme "Moonlight for macOS" \
  -configuration "$CONFIGURATION" \
  -derivedDataPath "$DERIVED_DATA_DIR" \
  ${BUILD_NUMBER_ARGS[@]+"${BUILD_NUMBER_ARGS[@]}"} \
  ${SHA_ARGS[@]+"${SHA_ARGS[@]}"} \
  build

if [[ ! -d "$APP_PATH" ]]; then
  echo "error: Build succeeded but app not found at $APP_PATH" >&2
  exit 1
fi

# Xcode never writes the Info.plist language tables for this project, so without this a local
# build would show a different permission prompt than a downloaded one, and the difference
# would only ever be visible on someone else's machine. The install lives in the signing
# script because that is the last moment the shipped bytes can still change; asking that
# script for just this part needs no signing identity and no full release.
"${SCRIPT_DIR}/codesign-bundle.sh" "$APP_PATH" --install-localizations-only
# Installing those tables rewrites files the build-time signature already sealed, so the
# bundle needs a fresh full signature or every later `codesign --verify --deep` fails with
# "file added". CI re-signs its dist copy the same way; doing it here means the locally
# built app that gets deployed is the same verified artifact the gates audited.
"${SCRIPT_DIR}/codesign-bundle.sh" "$APP_PATH"

echo "Build output: $APP_PATH"

# Step 3: Package DMG
if [[ "$SKIP_DMG" -eq 0 && "$CONFIGURATION" == "Release" ]]; then
  echo "=== Step 3: Package DMG ==="
  bash "${SCRIPT_DIR}/package-dmg.sh" "$APP_PATH"
else
  echo "=== Step 3: Skipping DMG (debug or --no-dmg) ==="
fi

echo "=== Done ==="
