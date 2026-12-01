#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERSION="${SNOWDESK_VERSION:-1.0.0}"
BUILD_DIR="${ROOT_DIR}/build"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${BUILD_DIR}/SnowDesk.app"
DMG_STAGING="${BUILD_DIR}/dmg_staging"
DMG_PATH="${DIST_DIR}/SnowDesk-v${VERSION}-macOS-Universal.dmg"
ZIP_PATH="${DIST_DIR}/SnowDesk-v${VERSION}-macOS-Universal.zip"

chmod +x "${ROOT_DIR}/build_app.sh"
SNOWDESK_VERSION="${VERSION}" "${ROOT_DIR}/build_app.sh" --universal

mkdir -p "${DIST_DIR}"
rm -rf "${DMG_STAGING}" "${DMG_PATH}" "${ZIP_PATH}"
mkdir -p "${DMG_STAGING}"

echo "Creating drag-to-Applications DMG..."
cp -R "${APP_BUNDLE}" "${DMG_STAGING}/SnowDesk.app"
ln -s /Applications "${DMG_STAGING}/Applications"

hdiutil create \
    -volname "SnowDesk" \
    -srcfolder "${DMG_STAGING}" \
    -ov \
    -format UDZO \
    "${DMG_PATH}"

echo "Creating zipped app archive..."
ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

rm -rf "${DMG_STAGING}"

echo "✅ Packaged:"
ls -lh "${DMG_PATH}" "${ZIP_PATH}"
