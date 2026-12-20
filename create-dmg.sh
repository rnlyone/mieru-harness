#!/usr/bin/env bash
# Makes the DMGs from a built Mieru.app (APP=… for another path):
#   Mieru-<version>-macos.dmg          universal (Apple silicon and Intel)
#   Mieru-<version>-macos-arm64.dmg    Apple silicon only, smaller
#   Mieru-<version>-macos-x64.dmg      Intel only, smaller
# The single-chip apps are the universal one thinned by ditto --arch, then re-signed.
set -euo pipefail
cd "$(dirname "$0")"

APP="${APP:-Mieru.app}"
if [ ! -d "$APP" ]; then
    echo "run ./build.sh first"
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"

make_dmg() {   # make_dmg <app> <dmg>
    local app="$1" dmg="$2"
    rm -f "$dmg"
    rm -rf dmgroot
    mkdir -p dmgroot
    ditto "$app" dmgroot/Mieru.app
    ln -s /Applications dmgroot/Applications
    echo "== creating $dmg =="
    hdiutil create -volname "Mieru" -srcfolder dmgroot -ov -format UDZO "$dmg" >/dev/null
    rm -rf dmgroot
}

make_dmg "$APP" "Mieru-${VERSION}-macos.dmg"

if [ "${UNIVERSAL_ONLY:-}" != 1 ]; then
    for ARCH in arm64 x86_64; do
        NAME=$([ "$ARCH" = arm64 ] && echo arm64 || echo x64)
        THIN="build/thin-$NAME/Mieru.app"
        rm -rf "build/thin-$NAME" && mkdir -p "build/thin-$NAME"
        ditto --arch "$ARCH" "$APP" "$THIN"
        # Every Mach-O in the bundle must now hold only this chip.
        if find "$THIN" -type f -perm +111 -exec sh -c 'file "$1" | grep -q "Mach-O universal"' _ {} \; -print | grep -q .; then
            echo "  $NAME: some binaries are still universal"; exit 1
        fi
        codesign --force --deep --sign - "$THIN"
        make_dmg "$THIN" "Mieru-${VERSION}-macos-$NAME.dmg"
    done
fi

echo "OK: created the DMGs for $VERSION"
ls -la Mieru-"${VERSION}"-macos*.dmg
