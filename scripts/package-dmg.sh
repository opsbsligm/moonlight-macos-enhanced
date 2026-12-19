#!/usr/bin/env bash
set -euo pipefail

# Package the built .app into a DMG for distribution
# Usage: scripts/package-dmg.sh [path-to-app] [output-dmg]

# "${0:A:h}" is a zsh modifier for the script directory, and it reads as an
# unbound variable under bash. Resolving the directory from BASH_SOURCE works on
# both the macOS developer machine and the ubuntu audit runner, so the same
# script is genuinely the single entry point for both.
SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
SCRIPT_DIR="$(cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"
PROJECT_DIR="$(dirname -- "$SCRIPT_DIR")"

APP_NAME="$(bash "${SCRIPT_DIR}/product-name.sh")"
APP_PATH="${1:-${PROJECT_DIR}/build/xcode/derivedData/Build/Products/Release/${APP_NAME}.app}"

if [[ ! -d "$APP_PATH" || "$(basename "$APP_PATH")" != "$APP_NAME.app" ]]; then
  echo "error: expected $APP_NAME.app at $APP_PATH" >&2
  exit 1
fi

echo "Packaging $APP_NAME.app into DMG..."

# Single source of truth: version info comes from the built app's Info.plist.
# DMG name is ALWAYS "Moonlight-<version>-build<buildnum>.dmg".
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")
BUILD_NUM=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PATH/Contents/Info.plist")
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$BUILD_NUM" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: missing or invalid bundle version or build number" >&2
  exit 1
fi
DMG_NAME="Moonlight-${VERSION}-build${BUILD_NUM}.dmg"
OUTPUT_DMG="${2:-${PROJECT_DIR}/build/${DMG_NAME}}"

STAGING_DIR=$(mktemp -d -t moonlight-dmg)
trap 'rm -rf "$STAGING_DIR"' EXIT

# Copy app and create Applications symlink
cp -R "$APP_PATH" "$STAGING_DIR/"
ln -s /Applications "$STAGING_DIR/Applications"

# Sign the copy that ships, after installing the Info.plist language tables into it.
# Xcode never writes those tables for this project, so an image built straight out of
# derived data carries `en.lproj`/`zh-Hans.lproj` directories holding nothing, and every
# language reads the one sentence written into Info.plist. The GitLab path used to stop
# here: the mirror ran `codesign-bundle.sh` and the local `build.sh` ran it too, so a
# green pipeline and a green local build both existed while the image a user downloads
# had no translatable permission prompt at all. Doing it to the staged copy rather than
# the argument means the input bundle is not rewritten, and installing before sealing is
# what makes the signature cover the sentences -- so the signing step has to come after.
bash "${SCRIPT_DIR}/codesign-bundle.sh" "$STAGING_DIR/$APP_NAME.app"
codesign --verify --deep --strict "$STAGING_DIR/$APP_NAME.app"

cat > "$STAGING_DIR/安装说明.txt" << README_EOF
Moonlight Enhanced ${VERSION} (build ${BUILD_NUM}) — macOS 27.0+

1. 核对下载来源及同一版本的 SHA-256。校验失败请勿安装。
2. 退出增强版，将 ${APP_NAME}.app 拖入 Applications。保留原版 Moonlight.app。
3. 本包使用临时签名，未经 Apple 公证。按需授权；系统阻止运行时请先核查来源。

1. Verify the source and SHA-256 for this release. Do not install if the check fails.
2. Quit the enhanced client and drag ${APP_NAME}.app to Applications. Keep Moonlight.app.
3. This build is ad-hoc signed, not notarized by Apple. Grant only needed permissions.
README_EOF

# Create the DMG
hdiutil create \
  -volname "Moonlight" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$OUTPUT_DMG"

echo "DMG created: $OUTPUT_DMG"
echo "Size: $(du -h "$OUTPUT_DMG" | cut -f1)"
