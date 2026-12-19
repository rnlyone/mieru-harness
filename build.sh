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

# Optional: the Ante engine preview (Mieru > Try Ante Engine). WITH_ANTE=1 ./build.sh
# A pinned release; each archive is checked against its SHA-256 before use.
ANTE_VER="v0.4.11"
ANTE_SHA_arm64="4afc8f8d891c6e0042e331a027df87bce6cff1546e5a67280333e2e255f3774f"
ANTE_SHA_x86_64="3b178fe3d0ec498d0fea18ce11d4ce9c749894774cb198f4a4fc7a74514b1a1f"
if [ "${WITH_ANTE:-0}" = "1" ]; then
    echo "== bundling Ante $ANTE_VER (arm64 + x86_64) =="
    for ARCH in arm64 x86_64; do
        TGZ="build/ante-$ARCH.tgz"
        curl -fsSL "https://github.com/AntigmaLabs/ante/releases/download/$ANTE_VER/ante-$ANTE_VER-darwin-$ARCH.tar.gz" -o "$TGZ"
        WANT="ANTE_SHA_$ARCH"
        GOT=$(shasum -a 256 "$TGZ" | cut -d' ' -f1)
        [ "$GOT" = "${!WANT}" ] || { echo "Ante $ARCH archive does not match its SHA-256 ($GOT)"; exit 1; }
        mkdir -p "build/ante-$ARCH" && tar -xzf "$TGZ" -C "build/ante-$ARCH"
    done
    mkdir -p "$APP/Contents/Resources/ante"
    lipo -create -output "$APP/Contents/Resources/ante/ante" build/ante-arm64/ante build/ante-x86_64/ante
    echo "  bundled $("$APP/Contents/Resources/ante/ante" --version)"
fi

echo "== ad-hoc signing =="
codesign --force --deep --sign - "$APP"

echo "== verifying minos =="
vtool -show-build "$APP/Contents/MacOS/$EXE" | grep -E 'platform|minos|sdk' || true

echo "OK: built $APP"
