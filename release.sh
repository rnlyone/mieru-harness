#!/usr/bin/env bash
# Builds a release and fills website/public, which is what gets uploaded.
#   1. raise CFBundleShortVersionString (and CFBundleVersion) in Info.plist
#   2. ./release.sh "What changed"
#   3. upload website/public, the DMG first and update.json last
set -euo pipefail
cd "$(dirname "$0")"

NOTES="${1:?usage: ./release.sh \"release notes\"}"
SITE="https://dsh-native.ruzman.my.id"
PUBLIC="website/public"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" Info.plist; }
VERSION="$(plist CFBundleShortVersionString)"
DMG="Mieru-${VERSION}-macos.dmg"

# A published version must never change: its checksum is already out there.
if [ -e "$PUBLIC/downloads/$DMG" ] && [ "${FORCE:-}" != 1 ]; then
    echo "$VERSION was already released. Raise the version in Info.plist,"
    echo "or run with FORCE=1 if it has not been uploaded yet."
    exit 1
fi

./build.sh
./create-dmg.sh

mkdir -p "$PUBLIC/downloads"
cp "$DMG" "$PUBLIC/downloads/$DMG"
SHA="$(shasum -a 256 "$PUBLIC/downloads/$DMG" | cut -d' ' -f1)"

python3 - "$PUBLIC/update.json" "$VERSION" "$NOTES" "$(plist LSMinimumSystemVersion)" \
    "$SITE/downloads/$DMG" "$SHA" "$(stat -f %z "$DMG")" <<'PY'
import datetime, json, sys
path, version, notes, min_os, url, sha, size = sys.argv[1:]
feed = {"schemaVersion": 1, "latest": {
    "version": version,
    "notes": notes,
    "releasedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "minMacOS": min_os,
    "downloads": {"macos-universal": url},
    "sha256": {"macos-universal": sha},
    "size": {"macos-universal": int(size)},
}}
with open(path, "w", encoding="utf-8") as f:
    json.dump(feed, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY

echo "OK: $VERSION is ready in $PUBLIC"
cat "$PUBLIC/update.json"
