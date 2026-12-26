#!/bin/bash
# Builds "Raw Picker - Rock Studio.app" (Apple Silicon, macOS 13+) and zips it.
# Runs on a Mac (locally or a GitHub Actions macOS runner). No Xcode project needed.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Raw Picker - Rock Studio.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling…"
swiftc -O -parse-as-library -target arm64-apple-macos13.0 RAWPicker.swift -o "$APP/Contents/MacOS/RAWPicker"

cp Info.plist "$APP/Contents/Info.plist"

# App icon from the bundled PNG (stored base64 so it can live in git as text).
if [ -f icon.png.b64 ]; then
  echo "Building icon…"
  base64 -D -i icon.png.b64 -o build/icon-1024.png
  ICONSET="build/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for size in 16 32 64 128 256 512; do
    sips -z "$size" "$size" build/icon-1024.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" build/icon-1024.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Ad-hoc signature so macOS treats the bundle as intact.
codesign --force --deep --sign - "$APP"

echo "Packaging…"
ditto -c -k --keepParent "$APP" "RAW-Picker-v0.1.0-macOS.zip"
ls -lh "RAW-Picker-v0.1.0-macOS.zip"
echo "Done: RAW-Picker-v0.1.0-macOS.zip"
