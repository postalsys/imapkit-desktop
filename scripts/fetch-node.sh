#!/usr/bin/env bash
# Downloads the node binary of the Node.js release in scripts/node-version for a platform and checks the archive
# against the SHA-256 that nodejs.org publishes, the way scripts/fetch-node.ps1 does for Windows. Cached in
# build/node/<version>-<platform>/node. The release's LICENSE goes beside the output file as node-LICENSE, where
# scripts/notices.mjs reads it.
#
#   scripts/fetch-node.sh darwin-arm64|linux-x64|linux-arm64 <output file>
set -euo pipefail
cd "$(dirname "$0")/.."
PLATFORM=${1:?platform, darwin-arm64, linux-x64 or linux-arm64}
OUT=${2:?output file}
VERSION=$(tr -d '[:space:]' <scripts/node-version)
ARCHIVE="node-$VERSION-$PLATFORM.tar.gz"
CACHE="build/node/$VERSION-$PLATFORM"
if [ ! -x "$CACHE/node" ] || [ ! -f "$CACHE/LICENSE" ]; then
    rm -rf "$CACHE" && mkdir -p "$CACHE"
    expected=$(curl -fsSL "https://nodejs.org/dist/$VERSION/SHASUMS256.txt" | awk -v name="$ARCHIVE" '$2 == name { print $1 }')
    [ -n "$expected" ] || { echo "No checksum for $ARCHIVE" >&2; exit 1; }
    curl -fsSL -o "$CACHE/$ARCHIVE" "https://nodejs.org/dist/$VERSION/$ARCHIVE"
    actual=$( (sha256sum "$CACHE/$ARCHIVE" 2>/dev/null || shasum -a 256 "$CACHE/$ARCHIVE") | awk '{ print $1 }')
    if [ "$actual" != "$expected" ]; then
        rm -rf "$CACHE"
        echo "Checksum mismatch for $ARCHIVE" >&2
        exit 1
    fi
    tar -xzf "$CACHE/$ARCHIVE" -C "$CACHE" --strip-components 2 "node-$VERSION-$PLATFORM/bin/node"
    tar -xzf "$CACHE/$ARCHIVE" -C "$CACHE" --strip-components 1 "node-$VERSION-$PLATFORM/LICENSE"
    rm "$CACHE/$ARCHIVE"
fi
mkdir -p "$(dirname "$OUT")"
cp "$CACHE/node" "$OUT"
cp "$CACHE/LICENSE" "$(dirname "$OUT")/node-LICENSE"
