#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != "Darwin" ]]; then echo "This app requires macOS 14 or later." >&2; exit 1; fi
if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Install Xcode Command Line Tools: xcode-select --install" >&2; exit 1
fi
swift build -c release
BIN="$(swift build -c release --show-bin-path)/ScanStudio"
APP="$PWD/dist/Scan Studio.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ScanStudio"
cp Resources/export_mesh.py "$APP/Contents/Resources/"
cp Resources/Info.plist "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/ScanStudio"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $APP"
open "$APP"
