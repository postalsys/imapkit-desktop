#!/usr/bin/env bash
# Gathers the screenshots of the three UI tests into one folder for the UX review (.claude/agents/ux-reviewer.md,
# docs/cross-platform-plan.md Phase 0 item 8), named as the reviewer reads them: <platform>-<theme>[-<scale>]-<view>.png.
# With view words, only the views whose names contain one of them, e.g. the views a change touches:
#
#   scripts/review-shots.sh <output folder> [view words...]
#   scripts/review-shots.sh build/review messages structure
#
# The output folder has to be empty or new, so no picture of an earlier run mixes in. The screenshots come from
# build/ui-e2e-win, build/ui-e2e-win-150 (the Windows run at 150%, which becomes win-<theme>-150-<view>.png),
# build/ui-e2e-mac and build/ui-e2e-linux, or from WIN_SHOTS, WIN150_SHOTS, MAC_SHOTS and LINUX_SHOTS. A platform
# without its folder is named at the end and skipped.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:?usage: scripts/review-shots.sh <output folder> [view words...]}
shift
if [ -d "$OUT" ] && [ -n "$(ls -A "$OUT")" ]; then
    echo "$OUT is not empty" >&2
    exit 1
fi
mkdir -p "$OUT"
shopt -s nullglob

total=0 absent=''
WORDS=("$@")
# wanted <view>: whether a view is one of those asked for (every view without words)
wanted() {
    local word
    [ ${#WORDS[@]} -eq 0 ] && return 0
    for word in "${WORDS[@]}"; do
        case "$1" in *"$word"*) return 0 ;; esac
    done
    return 1
}

# gather <folder> <platform> [scale]
gather() {
    local dir=$1 platform=$2 scale=${3:-} count=0 file rest theme view
    if [ ! -d "$dir" ]; then
        absent="$absent${absent:+,} $platform${scale:+ at $scale%} ($dir)"
        return
    fi
    for file in "$dir/$platform"-*.png; do
        rest=${file##*/}
        rest=${rest#"$platform"-}
        theme=${rest%%-*}
        view=${rest#*-}
        view=${view%.png}
        wanted "$view" || continue
        cp "$file" "$OUT/$platform-$theme${scale:+-$scale}-$view.png"
        count=$((count + 1))
    done
    echo "$platform${scale:+ at $scale%}: $count from $dir"
    total=$((total + count))
}

gather "${WIN_SHOTS:-build/ui-e2e-win}" win
gather "${WIN150_SHOTS:-build/ui-e2e-win-150}" win 150
gather "${MAC_SHOTS:-build/ui-e2e-mac}" mac
gather "${LINUX_SHOTS:-build/ui-e2e-linux}" linux
[ -z "$absent" ] || echo "No screenshots of:$absent"
echo "$total screenshots in $OUT"
