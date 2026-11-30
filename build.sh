#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP="$PWD/dist/FinderPlus.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/FinderPlus "$APP/Contents/MacOS/FinderPlus"
cp Resources/Info.plist "$APP/Contents/Info.plist"
swift scripts/MakeIcon.swift "$APP/Contents/Resources/AppIcon.icns"
# Ad-hoc signatures change every build, which silently voids privacy grants such as Full Disk Access; Developer ID keeps them.
SIGN_ID=${SIGN_ID:-$(security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $2; exit}')}
if [ -n "$SIGN_ID" ]; then codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
else codesign --force --sign - "$APP"; fi
codesign --verify --strict "$APP"
printf '\nBuilt %s\n' "$APP"
# Bonjour must let mDNSResponder inspect the signed bundle; a private home directory prevents that.
CHECK_DIR=$(mktemp -d /tmp/FinderPlus-check.XXXXXX)
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# Unregister the deleted copy too: stale records can make Bonjour read an outdated NSBonjourServices list.
trap '"$LSREGISTER" -u "$CHECK_DIR/FinderPlus.app" 2>/dev/null || true; rm -rf "$CHECK_DIR"' EXIT
chmod 755 "$CHECK_DIR"
ditto "$APP" "$CHECK_DIR/FinderPlus.app"
"$CHECK_DIR/FinderPlus.app/Contents/MacOS/FinderPlus" --self-check
