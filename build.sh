#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="Mieru.app"
EXE="Mieru"
NODE_VER="v22.24.0"
NODE_BASE="https://nodejs.org/dist/$NODE_VER"

rm -rf "$APP" build
mkdir -p build/module-cache build/tmp
export TMPDIR="$PWD/build/tmp"
export CLANG_MODULE_CACHE_PATH="$PWD/build/module-cache"

SDK="$(xcrun --show-sdk-path)"
COMMON=(-O -swift-version 5 -sdk "$SDK" -module-cache-path "$PWD/build/module-cache"
        -framework AppKit -framework WebKit)

echo "== compiling arm64 =="
swiftc src/*.swift "${COMMON[@]}" -target arm64-apple-macos11.0 -o build/dsh-native-arm64

if swiftc src/*.swift "${COMMON[@]}" -target x86_64-apple-macos11.0 -o build/dsh-native-x64 2>build/x64.err; then
    lipo -create -output build/dsh-native build/dsh-native-arm64 build/dsh-native-x64
    echo "== universal (arm64 + x86_64) =="
else
    cp build/dsh-native-arm64 build/dsh-native
    echo "== arm64 only (x86_64 cross-compile failed) =="
    cat build/x64.err || true
fi

echo "== bundling app =="
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/dsh-native "$APP/Contents/MacOS/$EXE"
cp Info.plist "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp src/node-internals.cjs "$APP/Contents/Resources/"
cp assets/mieru-mark.png "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/fonts" && cp assets/fonts/*.ttf assets/fonts/OFL.txt "$APP/Contents/Resources/fonts/"
[ -f icon.icns ] && cp icon.icns "$APP/Contents/Resources/icon.icns"

echo "== bundling Node.js $NODE_VER (arm64 + x64) =="
for ARCH in arm64 x64; do
    DEST="$APP/Contents/Resources/node/$ARCH"
    mkdir -p "$DEST"
    TGZ="build/node-$ARCH.tgz"
    URL="$NODE_BASE/node-$NODE_VER-darwin-$ARCH.tar.gz"
    if curl -fsSL "$URL" -o "$TGZ"; then
        tar -xzf "$TGZ" -C "$DEST" --strip-components=1
        rm -f "$TGZ"
        # drop headers/docs we do not need
        rm -rf "$DEST/include" "$DEST/share"
        echo "  bundled $ARCH ($("$DEST/bin/node" --version 2>/dev/null || echo '?'))"
    else
        echo "  WARN: could not download $ARCH Node; app will auto-download at runtime"
        rm -rf "$DEST" "$TGZ"
    fi
done

echo "== ad-hoc signing =="
codesign --force --deep --sign - "$APP"

echo "== verifying minos =="
vtool -show-build "$APP/Contents/MacOS/$EXE" | grep -E 'platform|minos|sdk' || true

echo "OK: built $APP"
