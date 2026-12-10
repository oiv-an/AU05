#!/bin/zsh
# Public release of AU05 (same flow as HideUtil / IVOL Bar):
# Developer ID + Hardened Runtime + Apple Notarization + Stapling + GitHub Releases ZIP.
# Does NOT install anything and does NOT restart the running app.
#
#   scripts/release.sh          build -> sign -> notarize (waits up to ~4.5 min) -> staple -> zip
#   scripts/release.sh finish   after a slow notarization: staple dist/AU05.app and make zip
#
# Output: dist/AU05-<ver>-macOS-arm64.zip — asset for the in-app Updater (GitHub Releases).
# Publish:
#   gh release create v<ver> dist/AU05-<ver>-macOS-arm64.zip dist/AU05-<ver>-macOS-arm64.zip.sha256 --repo oiv-an/AU05 --notes "..."
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

NOTARY_PROFILE="${NOTARY_PROFILE:-ivol-notary}"
DIST="$ROOT/dist"
APP="$DIST/AU05.app"

T() { /usr/bin/timeout -k 5 "$@"; }

version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist"; }

make_zip() {
    local ver zip
    ver="$(version)"
    zip="$DIST/AU05-${ver}-macOS-arm64.zip"
    rm -f "$zip" "$zip.sha256"
    ditto -c -k --keepParent "$APP" "$zip"
    shasum -a 256 "$zip" | sed "s|$DIST/||" > "$zip.sha256"
    echo "Release archive: $zip"
}

if [[ "${1:-}" == "finish" ]]; then
    T 60 xcrun stapler staple "$APP"
    make_zip
    T 30 spctl -a -vvv "$APP" || true
    exit 0
fi

TIMESTAMP=1 /bin/zsh "$ROOT/build.sh"

SIGNING="$(codesign -dv "$APP" 2>&1)"
[[ "$SIGNING" == *'flags=0x10000(runtime)'* ]] || { print -u2 "Error: Hardened Runtime missing"; exit 1; }
[[ "$SIGNING" == *'TeamIdentifier=DS7F734RRM'* ]] || { print -u2 "Error: expected TeamIdentifier=DS7F734RRM"; exit 1; }

echo "==> Submitting to Apple Notarization (profile: $NOTARY_PROFILE)..."
SUBMIT="$DIST/notarize-$(version).zip"
rm -f "$SUBMIT"
ditto -c -k --keepParent "$APP" "$SUBMIT"

if T 280 xcrun notarytool submit "$SUBMIT" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 270s; then
    rm -f "$SUBMIT"
    T 60 xcrun stapler staple "$APP"
    make_zip
    T 30 spctl -a -vvv "$APP" || true
else
    echo "Notarization still in progress. Check: xcrun notarytool history --keychain-profile $NOTARY_PROFILE"
    echo "Once status is Accepted, run: scripts/release.sh finish"
    exit 4
fi
