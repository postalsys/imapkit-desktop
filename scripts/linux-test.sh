#!/usr/bin/env bash
# Checks the Linux app in the container of linux/Dockerfile: rustfmt, clippy with warnings as errors (with and
# without the e2e feature) and its unit tests, as CI does; the golden Outline test of the Structure editor gets the
# sidecar's structures of the fixtures first (scripts/structure-json.mjs). The argument is the architecture,
# arm64 (the default) or amd64; extra arguments go to cargo test
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/linux-env.sh
linux_run "
    cargo fmt --check
    cargo clippy --locked --all-targets -- -D warnings
    cargo clippy --locked --all-targets --features e2e -- -D warnings
    # the sidecar's structures of the Structure fixtures, for the golden Outline test: a copy of the sidecar with its
    # dependencies, installed again only when the lockfile changed, and the tables it takes its words from
    stage=\$ROOT/build/structure-sidecar
    if ! cmp -s \$ROOT/sidecar/package-lock.json \$stage/package-lock.json; then
        rm -rf \$stage && mkdir -p \$stage
        cp \$ROOT/sidecar/package.json \$ROOT/sidecar/package-lock.json \$stage/
        (cd \$stage && npm ci --omit=dev --no-audit --no-fund --loglevel=error)
    fi
    rm -rf \$stage/src && cp -R \$ROOT/sidecar/src \$stage/src
    cp \$ROOT/shell/generated/ui.json \$stage/ui.json
    node \$ROOT/scripts/structure-json.mjs --sidecar \$stage \$ROOT/build/structure-json
    STRUCTURE_JSON=\$ROOT/build/structure-json cargo test --locked $*
"
