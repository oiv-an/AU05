#!/bin/zsh
# Build AU05.app (menu-bar companion for Ulanzi Vibe Key AU05), signed with Ivan's Developer ID.
# Usage:
#   ./build.sh            build + sign into dist/AU05.app
#   ./build.sh install    build + install to /Applications/AU05.app and (re)start it
# Env: IDENTITY (signing identity), TIMESTAMP=1 (secure timestamp, required for notarization; release.sh sets it)
set -euo pipefail
cd "$(dirname "$0")"

APP=dist/AU05.app
IDENTITY="${IDENTITY:-Developer ID Application: ivan Olyanskiy (DS7F734RRM)}"
VERSION=$(cat VERSION)
DEST=/Applications/AU05.app

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
/usr/bin/timeout -k 5 240 swiftc -O -target arm64-apple-macos13 Sources/*.swift -o "$APP/Contents/MacOS/AU05"
printf 'APPL????' > "$APP/Contents/PkgInfo"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>pro.ivol.au05</string>
  <key>CFBundleName</key><string>AU05</string>
  <key>CFBundleDisplayName</key><string>AU05</string>
  <key>CFBundleExecutable</key><string>AU05</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSUIElement</key><true/>
  <key>NSHumanReadableCopyright</key><string>© 2026 Ivan Olyanskiy</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>The AU05 vendor SDK can also talk to the device over Bluetooth.</string>
</dict>
</plist>
PLIST

TS="--timestamp=none"
[[ "${TIMESTAMP:-0}" == "1" ]] && TS="--timestamp"
/usr/bin/timeout -k 5 120 codesign --force --options runtime $TS \
  --entitlements AU05.entitlements --identifier pro.ivol.au05 --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier|flags"
echo "Built $APP v$VERSION"

if [[ "${1:-}" == "install" ]]; then
  pkill -x AU05 || true
  sleep 0.5
  rm -rf "$DEST" ~/Applications/AU05.app
  ditto "$APP" "$DEST"
  open "$DEST"
  echo "installed and started $DEST"
fi
