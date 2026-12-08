#!/usr/bin/env bash
# Keeps the three shells in step (docs/cross-platform-plan.md, decision 6): fails when a change touches what all of
# them follow (the tables shell/*.toml, the protocol docs/protocol.md, the feature list shell/features.json) without
# touching each shell (host-win/, mac/, linux/), and says which shells it did not touch. The files that
# scripts/gen-shells.mjs generates into the shells do not count, they change with the tables by themselves.
# SHELLS_PARTIAL=true (the pull request's "shells: partial" label, whose description says what is left) lets it pass.
# The changed files, one a line, come on standard input:
#
#   git diff --name-only HEAD^1 HEAD | scripts/check-shells.sh
set -euo pipefail
shared='' win='' mac='' linux=''
while IFS= read -r file; do
    case "$file" in
    shell/*.toml | shell/features.json | docs/protocol.md) shared="$shared $file" ;;
    host-win/src/generated/* | mac/Sources/ImapKitDesktopKit/Generated/* | linux/src/generated/*) ;;
    host-win/*) win=yes ;;
    mac/*) mac=yes ;;
    linux/*) linux=yes ;;
    esac
done
if [ -z "$shared" ]; then
    echo "No shared table, protocol or feature list changed."
    exit 0
fi
missing=''
[ -n "$win" ] || missing="$missing host-win/"
[ -n "$mac" ] || missing="$missing mac/"
[ -n "$linux" ] || missing="$missing linux/"
if [ -z "$missing" ]; then
    echo "Changed:$shared, with all three shells."
    exit 0
fi
if [ "${SHELLS_PARTIAL:-}" = true ]; then
    echo "Changed:$shared, without$missing (labelled shells: partial)."
    exit 0
fi
echo "Changed:$shared, but not the shells$missing. Change them too, or label the pull request \"shells: partial\" and say what is left." >&2
exit 1
