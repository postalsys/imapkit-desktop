#!/usr/bin/env bash
# Which platform jobs of CI (.github/workflows/ci.yml) a change needs. The changed files, one a line, come on standard
# input; with --all (a push to next or master, a run started by hand) every platform runs. Prints name=value lines for
# $GITHUB_OUTPUT: windows, mac and linux, each true or false. The sidecar tests always run, they are quick.
#
# A file of one platform (host-win/, installer/ and the Windows scripts; mac/ and the Mac scripts; linux/ and the Linux
# scripts) runs that platform; docs/, Markdown, Prettier's settings and the root lockfile (the format check runs for
# every change) and the scripts that gather screenshots (they run on a developer's machine, never in CI) run none;
# anything else (sidecar/, shell/, the generated tables' source, scripts/node-version, the shared scripts, .github/)
# runs all three.
# FULL_CI=true (the pull request's full-ci label) runs all three, as --all does.
#
#   git diff --name-only HEAD^1 HEAD | scripts/ci-changes.sh
set -euo pipefail
windows=false mac=false linux=false
everything() { windows=true mac=true linux=true; }
if [ "${1:-}" = --all ] || [ "${FULL_CI:-}" = true ]; then
    everything
else
    while IFS= read -r file; do
        case "$file" in
        '' | docs/* | *.md | .prettierrc.json | .prettierignore | package-lock.json | scripts/review-shots.sh | scripts/docs-screenshots.sh) ;;
        host-win/* | installer/* | scripts/win-* | scripts/ui-* | scripts/fetch-node.ps1 | scripts/build-installer.sh | \
            scripts/sign-win.sh)
            windows=true
            ;;
        mac/* | scripts/mac-*) mac=true ;;
        linux/* | scripts/linux-*) linux=true ;;
        *) everything ;;
        esac
    done
fi
echo "windows=$windows"
echo "mac=$mac"
echo "linux=$linux"
