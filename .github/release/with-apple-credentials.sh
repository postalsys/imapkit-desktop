#!/bin/bash
# with-apple-credentials.sh <command>...: runs a command that signs and notarizes, with the Developer ID
# certificate in a keychain that exists only for it, and the App Store Connect key for notarytool in
# NOTARY_KEY_FILE, NOTARY_KEY_ID and NOTARY_ISSUER_ID. The same file is in imapkit-desktop and inbox-classic.
set -euo pipefail

# Apple's "Developer ID Certification Authority" G2, which the exported certificate does not include
G2_URL="https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer"
G2_SHA256="f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a"

for name in MAC_APP_P12 MAC_APP_P12_PASSWORD NOTARY_KEY NOTARY_KEY_ID NOTARY_ISSUER_ID; do
    [ -n "${!name:-}" ] || { echo "::error::The secret $name of the release-signing environment is empty"; exit 1; }
done

umask 077
work=$(mktemp -d)
keychain="$work/signing.keychain-db"
trap 'security delete-keychain "$keychain" 2>/dev/null || true; rm -rf "$work"' EXIT

password=$(openssl rand -hex 24)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings "$keychain"
security unlock-keychain -p "$password" "$keychain"
curl -fsS "$G2_URL" -o "$work/g2.cer"
echo "$G2_SHA256  $work/g2.cer" | shasum -a 256 -c - >/dev/null || { echo "::error::Not the G2 certificate: $G2_URL"; exit 1; }
security import "$work/g2.cer" -k "$keychain"
base64 -D <<<"$MAC_APP_P12" >"$work/app.p12"
security import "$work/app.p12" -k "$keychain" -P "$MAC_APP_P12_PASSWORD" -T /usr/bin/codesign
rm "$work/app.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null
# codesign finds identities only in keychains on the search list
security list-keychains -d user -s "$keychain" login.keychain-db

export NOTARY_KEY_FILE="$work/notary.p8" NOTARY_KEY_ID NOTARY_ISSUER_ID
printf '%s\n' "$NOTARY_KEY" >"$NOTARY_KEY_FILE"
# the command gets the use of the credentials, not their text
unset NOTARY_KEY MAC_APP_P12 MAC_APP_P12_PASSWORD
umask 022
"$@"
