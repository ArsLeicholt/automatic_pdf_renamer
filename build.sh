#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Automatic PDF Renamer"
APP_DIR="${APP_NAME}.app"
ENTITLEMENTS="${APP_NAME}.entitlements"
BUILD_DIR=".build"

CONTENTS="${BUILD_DIR}/${APP_DIR}/Contents"
MACOS="${CONTENTS}/MacOS"
RESOURCES="${CONTENTS}/Resources"

rm -rf "${BUILD_DIR}"
mkdir -p "${MACOS}" "${RESOURCES}"

# Universal binary (Apple Silicon + Intel)
for ARCH in arm64 x86_64; do
    swiftc -O \
        -target "${ARCH}-apple-macos13.0" \
        -framework AppKit -framework PDFKit \
        -o "${MACOS}/${APP_NAME}.${ARCH}" \
        Sources/*.swift
done

lipo -create \
    "${MACOS}/${APP_NAME}.arm64" \
    "${MACOS}/${APP_NAME}.x86_64" \
    -output "${MACOS}/${APP_NAME}"
rm "${MACOS}/${APP_NAME}.arm64" "${MACOS}/${APP_NAME}.x86_64"

cp Scripts/Info.plist "${CONTENTS}/Info.plist"
cp AppIcon.icns "${RESOURCES}/AppIcon.icns"

# Ad-hoc sign so the sandbox entitlements actually apply.
# (No --options runtime: hardened runtime is incompatible with ad-hoc signing
#  for sandboxed apps on recent macOS — AMFI rejects the binary.)
codesign --force --deep --sign - \
    --entitlements "${ENTITLEMENTS}" \
    "${BUILD_DIR}/${APP_DIR}"

# Swap in.
rm -rf "${APP_DIR}"
mv "${BUILD_DIR}/${APP_DIR}" "${APP_DIR}"
rm -rf "${BUILD_DIR}"

echo "Built ${APP_DIR}"
codesign -d --entitlements - "${APP_DIR}" 2>&1 | grep -E "(sandbox|bookmarks|user-selected|downloads)" || true
