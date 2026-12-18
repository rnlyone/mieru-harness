#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="Mieru.app"
if [ ! -d "$APP" ]; then
    echo "run ./build.sh first"
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
DMG="Mieru-${VERSION}-macos.dmg"

rm -f "$DMG"
rm -rf dmgroot
mkdir -p dmgroot
cp -R "$APP" dmgroot/
ln -s /Applications dmgroot/Applications

echo "== creating $DMG =="
hdiutil create -volname "Mieru" -srcfolder dmgroot -ov -format UDZO "$DMG"

rm -rf dmgroot
echo "OK: created $DMG"
