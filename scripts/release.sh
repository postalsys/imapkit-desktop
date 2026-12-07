#!/usr/bin/env bash
# Builds, signs and publishes a release of ImapKit Desktop for Windows, the Mac and Linux from the release Mac, like
# emailengine-api/upload.sh:
#
#   scripts/release.sh                          the release of the version in package.json, every platform
#   PLATFORMS=mac scripts/release.sh            only these (windows, mac, linux, comma separated): finishes a release
#                                               whose build failed on one platform, the others come from the release
#   BUILD_ONLY=yes scripts/release.sh           builds, signs and checks, uploads nothing (no tag needed)
#
# release-please drafts the release and pushes the tag when its release PR is merged (.github/workflows/release.yaml).
# From that tag this builds:
#
#   windows  ImapKitDesktop-Setup.exe on the Windows build machine (scripts/build-installer.sh), the exe, the
#            uninstaller and the installer signed with Azure Artifact Signing; the signed exe then answers --version
#            on the build machine
#   mac      ImapKitDesktop.dmg (scripts/mac-package.sh): Developer ID, hardened runtime, notarized and stapled; the
#            app answers --version from the mounted image
#   linux    ImapKitDesktop-<amd64|arm64>.deb and ImapKitDesktop-linux-<x86_64|arm64>.tar.gz in Docker here
#            (scripts/linux-package.sh), each installed in clean containers and started with --version
#
# The names are the ones sidecar/src/update.js downloadName() looks for, without a version, so
# https://github.com/<repo>/releases/latest/download/<name> always gets the latest release (imapkit.com links them).
# Then hashes.txt over every asset, signed with the release GPG key, everything uploaded to the draft release, which
# is published only when it has every asset.
#
# Needs: gpg with the release key and gh; for windows SIGN_WIN_ACCOUNT and SIGN_WIN_PROFILE (and the keychain item of
# scripts/sign-win.sh), makensis and the build machine of scripts/win-env.sh; for mac the Developer ID certificate
# and the notarytool profile of scripts/mac-package.sh; for linux Docker
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/win-env.sh

REPO="postalsys/imapkit-desktop"
# "Postalsys Releases <releases@postalsys.com>", the key EmailEngine releases are signed with
# (GPG_KEY overrides it, for a BUILD_ONLY run with a scratch key)
GPG_KEY="${GPG_KEY:-B6F07B59064F9CCA}"
BUILD_ONLY="${BUILD_ONLY:-no}"
PLATFORMS="${PLATFORMS:-windows,mac,linux}"

VERSION=$(node -p 'require("./package.json").version')
TAG="v${VERSION}"

fail() {
    echo "$*" >&2
    exit 1
}

# the assets of a platform, the names of sidecar/src/update.js downloadName()
assets() {
    case $1 in
    windows) echo "ImapKitDesktop-Setup.exe" ;;
    mac) echo "ImapKitDesktop.dmg" ;;
    linux) echo "ImapKitDesktop-amd64.deb ImapKitDesktop-arm64.deb ImapKitDesktop-linux-x86_64.tar.gz ImapKitDesktop-linux-arm64.tar.gz" ;;
    esac
}
ALL_PLATFORMS="windows mac linux"
building() {
    case ",${PLATFORMS}," in *",$1,"*) return 0 ;; *) return 1 ;; esac
}
for platform in ${PLATFORMS//,/ }; do
    case $platform in windows | mac | linux) ;; *) fail "Unknown platform '${platform}' in PLATFORMS, use windows, mac and linux" ;; esac
done

# everything that can stop the release is checked before the builds, which take many minutes
if [ -n "$(git status --porcelain)" ]; then
    fail "The working tree has changes, the release is built from the files on disk and must match the tag"
fi
if building windows; then
    [ -n "${SIGN_WIN_ACCOUNT:-}" ] && [ -n "${SIGN_WIN_PROFILE:-}" ] || fail "SIGN_WIN_ACCOUNT and SIGN_WIN_PROFILE are not set, a release is always signed"
    command -v makensis >/dev/null || fail "No makensis (brew install makensis)"
    win "echo ok" >/dev/null || fail "The Windows build machine ${WIN_HOST} does not answer"
fi
if building mac; then
    security find-identity -v -p codesigning | grep -q '"Developer ID Application: Postal Systems OU (8JM6VJ352Q)"' ||
        fail "No Developer ID Application certificate of Postal Systems OU in the keychain"
    xcrun notarytool history --keychain-profile notarytool >/dev/null 2>&1 || fail "No notarytool credential profile 'notarytool'"
fi
if building linux; then
    docker info >/dev/null 2>&1 || fail "Docker is not running, the Linux packages are built in it"
fi
if [ "$BUILD_ONLY" != "yes" ]; then
    gh release view "$TAG" --repo "$REPO" --json isDraft >/dev/null 2>&1 || fail "No release ${TAG}, merge the release PR of release-please first"
    git fetch --quiet --tags origin
    git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null || fail "No tag ${TAG}"
    [ "$(git rev-parse HEAD)" = "$(git rev-parse "${TAG}^{commit}")" ] || fail "HEAD is not ${TAG}, check out the tag (git checkout ${TAG}) and run again"
    CI=$(gh run list --repo "$REPO" --workflow CI --commit "$(git rev-parse HEAD)" --json conclusion --jq '.[0].conclusion')
    [ "$CI" = "success" ] || fail "CI of ${TAG} is '${CI:-not run}', not success"
fi
# the GPG passphrase is asked now, not after the builds
gpg --clearsign --default-key "$GPG_KEY" --output /dev/null package.json

# what is built now replaces what an earlier run left in dist
mkdir -p dist
rm -f dist/hashes.txt
for platform in ${PLATFORMS//,/ }; do
    for asset in $(assets "$platform"); do rm -f "dist/${asset}"; done
done

if building windows; then
    echo "== Windows"
    ./scripts/build-installer.sh
    # the boot test: the signed exe, as the installer installs it, started on the build machine
    boot="${WIN_DIR}\\release-boot"
    reset_dir "$boot"
    win_copy dist/ImapKitDesktop/ImapKitDesktop.exe "${WIN_DIR_FWD}/release-boot"
    said=$(win "\"${boot}\\ImapKitDesktop.exe\" --version" | tr -d '\r')
    win "rmdir /s /q \"${boot}\"" >/dev/null 2>&1 || true
    [ "$said" = "ImapKit Desktop ${VERSION}" ] || fail "The Windows app says '${said}', not ImapKit Desktop ${VERSION}"
    echo "Windows: ${said}"
fi
if building mac; then
    echo "== Mac"
    ./scripts/mac-package.sh
fi
if building linux; then
    echo "== Linux"
    ./scripts/linux-package.sh
fi

# the assets of the platforms not built now come from the release, so hashes.txt covers what users download
missing=()
for platform in $ALL_PLATFORMS; do
    for asset in $(assets "$platform"); do
        if ! building "$platform" && [ "$BUILD_ONLY" != "yes" ]; then
            gh release download "$TAG" --repo "$REPO" --pattern "$asset" --dir dist --clobber >/dev/null 2>&1 || true
        fi
        [ -f "dist/${asset}" ] || missing+=("$asset")
    done
done
for platform in ${PLATFORMS//,/ }; do
    for asset in $(assets "$platform"); do [ -f "dist/${asset}" ] || fail "The build of ${platform} did not make dist/${asset}"; done
done

if [ ${#missing[@]} -eq 0 ]; then
    (
        cd dist
        {
            echo "ImapKit Desktop ${VERSION} (https://github.com/${REPO})"
            echo ""
            echo "Signed with ${GPG_KEY}"
            echo "https://api.github.com/users/andris9/gpg_keys"
            echo ""
            echo "Built from $(git rev-parse --short HEAD)"
            echo ""
            for platform in $ALL_PLATFORMS; do
                for asset in $(assets "$platform"); do openssl sha256 "$asset"; done
            done
        } >hashes.txt
        gpg --clearsign --default-key "$GPG_KEY" hashes.txt
        mv hashes.txt.asc hashes.txt
        # hashes.txt is what users verify, check that it carries a good signature of the release key in particular
        gpg --verify --status-fd 1 hashes.txt 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG [0-9A-F]*${GPG_KEY} " || fail "hashes.txt is not signed with ${GPG_KEY}"
    )
fi

built=()
for platform in ${PLATFORMS//,/ }; do
    for asset in $(assets "$platform"); do built+=("dist/${asset}"); done
done
if [ "$BUILD_ONLY" = "yes" ]; then
    echo "Built and checked: ${built[*]}"
    if [ ${#missing[@]} -eq 0 ]; then
        echo "dist/hashes.txt covers every asset. Nothing uploaded"
    else
        echo "No hashes.txt, dist has no ${missing[*]}. Nothing uploaded"
    fi
    exit 0
fi

gh release upload "$TAG" "${built[@]}" --repo "$REPO" --clobber
if [ ${#missing[@]} -ne 0 ]; then
    echo "Uploaded ${built[*]} to the draft ${TAG}. It stays a draft: it has no ${missing[*]} yet, build them with PLATFORMS" >&2
    exit 1
fi
gh release upload "$TAG" dist/hashes.txt --repo "$REPO" --clobber
# the draft becomes the latest release now that it has every asset
gh release edit "$TAG" --repo "$REPO" --draft=false --latest
echo "Published ${TAG}: https://github.com/${REPO}/releases/tag/${TAG}"
