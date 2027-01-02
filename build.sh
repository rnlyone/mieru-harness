#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP="${APP:-Mieru.app}"
EXE="Mieru"

# Trial apps in build/coba* stay: one may be running.
rm -rf "$APP"; [ -d build ] && find build -mindepth 1 -maxdepth 1 ! -name "coba*" -exec rm -rf {} +
mkdir -p build/module-cache build/tmp
export TMPDIR="$PWD/build/tmp"
export CLANG_MODULE_CACHE_PATH="$PWD/build/module-cache"

SDK="$(xcrun --show-sdk-path)"
COMMON=(-O -j8 -swift-version 5 -sdk "$SDK" -module-cache-path "$PWD/build/module-cache"
        -framework AppKit -framework WebKit -framework PDFKit -framework QuickLookThumbnailing -framework Security)

echo "== compiling arm64 =="
swiftc src/*.swift "${COMMON[@]}" -target arm64-apple-macos11.0 -o build/dsh-native-arm64

# Intel Macs back to macOS 10.15 Catalina (Apple silicon starts at macOS 11).
if swiftc src/*.swift "${COMMON[@]}" -target x86_64-apple-macos10.15 -o build/dsh-native-x64 2>build/x64.err; then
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
cp assets/mieru-mark.png "$APP/Contents/Resources/"
cp assets/thread.js "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/deck" && cp assets/deck/deck.html "$APP/Contents/Resources/deck/"
mkdir -p "$APP/Contents/Resources/board" && cp assets/board/board.html "$APP/Contents/Resources/board/"
mkdir -p "$APP/Contents/Resources/doc" && cp assets/doc/doc.html "$APP/Contents/Resources/doc/"
mkdir -p "$APP/Contents/Resources/sheet" && cp assets/sheet/sheet.html assets/sheet/calc.js "$APP/Contents/Resources/sheet/"
mkdir -p "$APP/Contents/Resources/fonts" && cp assets/fonts/*.ttf assets/fonts/OFL.txt "$APP/Contents/Resources/fonts/"
[ -f icon.icns ] && cp icon.icns "$APP/Contents/Resources/icon.icns"

# The Ante engine: a pinned release, each archive checked against its SHA-256 before use.
ANTE_VER="v0.4.11"
ANTE_SHA_arm64="4afc8f8d891c6e0042e331a027df87bce6cff1546e5a67280333e2e255f3774f"
ANTE_SHA_x86_64="3b178fe3d0ec498d0fea18ce11d4ce9c749894774cb198f4a4fc7a74514b1a1f"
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
cp third_party/ante-LICENSE "$APP/Contents/Resources/ante/LICENSE"   # Apache 2.0 asks for it
echo "  bundled $("$APP/Contents/Resources/ante/ante" --version)"

# mieru-kit (kit/, Rust): spreadsheets and Markdown for the Browser tab. Without cargo the
# app still builds; the Browser tab then falls back to Mieru's own simpler readers.
# rustup puts cargo in ~/.cargo/bin, which a fresh shell may not have on its PATH.
[ -x "$HOME/.cargo/bin/cargo" ] && export PATH="$HOME/.cargo/bin:$PATH"
if command -v cargo >/dev/null 2>&1; then
    echo "== building mieru-kit =="
    export MACOSX_DEPLOYMENT_TARGET=10.15
    KITS=()
    for T in aarch64-apple-darwin x86_64-apple-darwin; do
        if cargo build --manifest-path kit/Cargo.toml --release --target "$T" --target-dir kit/target 2>build/kit-$T.err; then
            KITS+=("kit/target/$T/release/mieru-kit")
        else
            echo "  mieru-kit for $T failed:"; tail -5 "build/kit-$T.err" || true
        fi
    done
    if [ ${#KITS[@]} -gt 0 ]; then
        mkdir -p "$APP/Contents/Resources/kit"
        lipo -create -output "$APP/Contents/Resources/kit/mieru-kit" "${KITS[@]}"
        echo "  bundled mieru-kit ($(lipo -archs "$APP/Contents/Resources/kit/mieru-kit"))"
    fi
else
    echo "== mieru-kit skipped (no cargo) =="
fi

# macOS 10.15 has no SF Symbols: the ones the app names go in as template images.
echo "== symbols for macOS 10.15 =="
swiftc tools/export-symbols.swift -O -sdk "$SDK" -module-cache-path "$PWD/build/module-cache" -target arm64-apple-macos11.0 -o build/export-symbols
build/export-symbols "$APP/Contents/Resources/symbols" src/*.swift

echo "== ad-hoc signing =="
codesign --force --deep --sign - "$APP"

echo "== verifying minos =="
vtool -show-build "$APP/Contents/MacOS/$EXE" | grep -E 'platform|minos|sdk' || true

echo "OK: built $APP"
