#!/usr/bin/env bash
# Puts the sidecar and the pinned node into an app's resources: <dir>/sidecar with the sidecar's production
# dependencies (installed from the lockfile in a copy under build/, so sidecar/node_modules is left alone) and the
# node binary of the platform (scripts/fetch-node.sh) at <dir>/node, or at the file given third.
#
#   scripts/stage-sidecar.sh <dir> darwin-arm64|linux-x64|linux-arm64 [node file]
set -euo pipefail
cd "$(dirname "$0")/.."
DIR=${1:?the resources folder}
PLATFORM=${2:?node platform, darwin-arm64, linux-x64 or linux-arm64}
NODE=${3:-$DIR/node}
STAGE=build/sidecar-stage-$PLATFORM
rm -rf "$STAGE" "$DIR/sidecar"
mkdir -p "$STAGE" "$DIR/sidecar"
cp sidecar/package.json sidecar/package-lock.json "$STAGE/"
cp -R sidecar/src "$STAGE/src"
(cd "$STAGE" && npm ci --omit=dev --no-audit --no-fund --loglevel=error)
cp -R "$STAGE/package.json" "$STAGE/src" "$STAGE/node_modules" "$DIR/sidecar/"
scripts/fetch-node.sh "$PLATFORM" "$NODE"
