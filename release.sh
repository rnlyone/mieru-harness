#!/usr/bin/env bash
# Builds a release and fills website/public, which is what gets uploaded.
#   1. raise CFBundleShortVersionString (and CFBundleVersion) in Info.plist
#   2. ./release.sh "What changed"
#   3. upload website/public, the DMGs first and update.json last
# The app is built in build/release, so the Mieru.app in the repo (maybe running) is left alone.
set -euo pipefail
cd "$(dirname "$0")"

NOTES="${1:?usage: ./release.sh \"release notes\"}"
# The feed and DMGs live at update.harness.mieru.or.id; website/public is also uploaded to
# dsh-native.ruzman.my.id, which apps before 1.5.0 Preview 0.4 still ask.
SITE="https://update.harness.mieru.or.id"
PUBLIC="website/public"
plist() { /usr/libexec/PlistBuddy -c "Print :$1" Info.plist; }
VERSION="$(plist CFBundleShortVersionString)"
DMG="Mieru-${VERSION}-macos-arm64.dmg"

# A published version must never change: its checksum is already out there.
if [ -e "$PUBLIC/downloads/$DMG" ] && [ "${FORCE:-}" != 1 ]; then
    echo "$VERSION was already released. Raise the version in Info.plist,"
    echo "or run with FORCE=1 if it has not been uploaded yet."
    exit 1
fi

APP="${APP:-build/release/Mieru.app}" ./build.sh
APP="${APP:-build/release/Mieru.app}" ./create-dmg.sh

mkdir -p "$PUBLIC/downloads"
ARGS=()
# One image per chip. The universal one is built but not published (since 1.5.0 Preview 0.7).
for KEY in arm64 x64; do
    F="Mieru-${VERSION}-macos-$KEY.dmg"
    [ -f "$F" ] || continue
    cp "$F" "$PUBLIC/downloads/$F"
    ARGS+=("macos-$KEY" "$SITE/downloads/$F" "$(shasum -a 256 "$F" | cut -d' ' -f1)" "$(stat -f %z "$F")")
done

python3 - "$PUBLIC/update.json" "$VERSION" "$NOTES" "$(plist LSMinimumSystemVersion)" "${ARGS[@]}" <<'PY'
import datetime, json, sys
path, version, notes, min_os, *rest = sys.argv[1:]
downloads, sha, size = {}, {}, {}
for i in range(0, len(rest), 4):
    key, url, digest, n = rest[i:i + 4]
    downloads[key], sha[key], size[key] = url, digest, int(n)
feed = {"schemaVersion": 1, "latest": {
    "version": version,
    "notes": notes,
    "releasedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "minMacOS": min_os,
    "downloads": downloads,
    "sha256": sha,
    "size": size,
}}
with open(path, "w", encoding="utf-8") as f:
    json.dump(feed, f, indent=2, ensure_ascii=False)
    f.write("\n")
PY

echo "OK: $VERSION is ready in $PUBLIC"
cat "$PUBLIC/update.json"
