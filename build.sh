#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "Build on an Apple Silicon Mac (native arm64), macOS 14 or later." >&2; exit 1
fi
if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Install Xcode Command Line Tools: xcode-select --install" >&2; exit 1
fi
swift build -c release --arch arm64
BIN="$(swift build -c release --arch arm64 --show-bin-path)/ScanStudio"
APP="$PWD/dist/Scan Studio.app"
mkdir -p "$PWD/dist"
# Create a fresh bundle; never modify an installed copy.
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ScanStudio"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Build all macOS icon sizes from the 1024px master.
icon_dir="$(mktemp -d)"
trap 'rm -rf "$icon_dir"' EXIT
iconset="$icon_dir/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" Resources/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$APP/Contents/Resources/AppIcon.icns"
test -s "$APP/Contents/Resources/AppIcon.icns"
echo "App icon packaged: AppIcon.icns"
chmod +x "$APP/Contents/MacOS/ScanStudio"
plutil -lint "$APP/Contents/Info.plist"
[[ "$(lipo -archs "$APP/Contents/MacOS/ScanStudio")" == "arm64" ]]
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict --verbose=2 "$APP"
echo "Built: $APP"
if [[ "${1:-}" == "--open" ]]; then open "$APP"; fi
