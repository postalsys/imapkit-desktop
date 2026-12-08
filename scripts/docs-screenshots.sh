#!/usr/bin/env bash
# Copies the pictures of the ImapKit Desktop page of imapkit.com (docs/cross-platform-plan.md, Phase 3 item 5) from
# the screenshots of the three UI tests, so the page shows what each platform's test saw:
#
#   scripts/docs-screenshots.sh [output folder, default ../imapkit/docs/static/img/desktop]
#
# For each platform p (win, mac, linux): p-overview.png, p-messages.png (the wide Messages window), p-structure-outline.png,
# p-structure-wire.png and p-dark.png (the reading pane in dark). The screenshots come from build/ui-e2e-win,
# build/ui-e2e-mac and build/ui-e2e-linux, or from WIN_SHOTS, MAC_SHOTS and LINUX_SHOTS. Windows takes the wide
# Messages window only on a screen of 1460 by 920 or more, so its run has to be from the build machine, not from CI.
# A picture wider than 1600 pixels (the Mac's Retina pictures) is scaled down to that with sips, so this runs on the
# Mac; nothing is ever scaled up. Copies nothing when any picture is missing.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:-../imapkit/docs/static/img/desktop}
MAX_WIDTH=1600
# <name on the page>:<view of the UI test>
PICTURES='overview:light-overview messages:light-messages-wide structure-outline:light-structure-outline structure-wire:light-structure-wire dark:dark-messages-reading'

# folder <platform>: where the screenshots of the platform's UI test are
folder() {
    case $1 in
    win) echo "${WIN_SHOTS:-build/ui-e2e-win}" ;;
    mac) echo "${MAC_SHOTS:-build/ui-e2e-mac}" ;;
    linux) echo "${LINUX_SHOTS:-build/ui-e2e-linux}" ;;
    esac
}

# shot_of <platform> <picture>: the UI test's screenshot of a picture
shot_of() { echo "$(folder "$1")/$1-${2#*:}.png"; }

missing=''
for platform in win mac linux; do
    for picture in $PICTURES; do
        [ -f "$(shot_of $platform "$picture")" ] || missing="$missing\n  $(shot_of $platform "$picture")"
    done
done
if [ -n "$missing" ]; then
    printf 'Missing screenshots, run the UI tests first:%b\n' "$missing" >&2
    exit 1
fi
command -v sips >/dev/null || {
    echo "sips is missing, it scales the pictures down (run this on a Mac)" >&2
    exit 1
}

mkdir -p "$OUT"
for platform in win mac linux; do
    for picture in $PICTURES; do
        from=$(shot_of $platform "$picture")
        target="$OUT/$platform-${picture%%:*}.png"
        if [ "$(sips -g pixelWidth "$from" | awk '/pixelWidth/ { print $2 }')" -gt "$MAX_WIDTH" ]; then
            sips --resampleWidth "$MAX_WIDTH" "$from" --out "$target" >/dev/null
        else
            cp "$from" "$target"
        fi
        echo "$target"
    done
done
