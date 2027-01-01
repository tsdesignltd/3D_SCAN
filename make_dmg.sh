#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bash build.sh
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
APP="$PWD/dist/Scan Studio.app"
DMG="$PWD/dist/ScanStudio_${VERSION}_macOS_arm64.dmg"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
ditto "$APP" "$stage/Scan Studio.app"
ln -s /Applications "$stage/Applications"
hdiutil create -ov -volname "Scan Studio $VERSION" -srcfolder "$stage" -format UDZO -imagekey zlib-level=9 "$DMG"
hdiutil verify "$DMG"
(cd "$PWD/dist"; shasum -a 256 "$(basename "$DMG")" > "$(basename "$DMG").sha256")
echo "Installer: $DMG"
