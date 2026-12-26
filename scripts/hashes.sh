#!/usr/bin/env bash
# Writes dist/hashes.txt, the SHA-256 of every release asset in dist, signed with the release GPG key. scripts/release.sh
# and .github/workflows/binaries.yml run it when dist has all of them.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/package-env.sh
GPG_KEY="${GPG_KEY:-B6F07B59064F9CCA}"
REPO="postalsys/imapkit-desktop"
read -r -a assets <<<"$(asset_names windows mac deb:amd64 deb:arm64 tar:amd64 tar:arm64)"
commit=$(git rev-parse --short HEAD)

cd dist
for asset in "${assets[@]}"; do [ -f "$asset" ] || fail "dist has no ${asset}"; done
{
    echo "ImapKit Desktop ${VERSION} (https://github.com/${REPO})"
    echo ""
    echo "Signed with ${GPG_KEY}"
    echo "https://api.github.com/users/andris9/gpg_keys"
    echo ""
    echo "Built from ${commit}"
    echo ""
    openssl sha256 "${assets[@]}"
} >hashes.txt
gpg --clearsign --default-key "$GPG_KEY" hashes.txt
mv hashes.txt.asc hashes.txt
# hashes.txt is what users verify, check that it carries a good signature of the release key in particular
gpg --verify --status-fd 1 hashes.txt 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG [0-9A-F]*${GPG_KEY} " || fail "hashes.txt is not signed with ${GPG_KEY}"
