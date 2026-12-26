# The signing setup of the Mac release, sourced by scripts/mac-package.sh and scripts/release.sh after
# scripts/package-env.sh (as scripts/win-env.sh is for Windows), so both check for the same certificate: the Developer
# ID Application certificate of Postal Systems OU, in the login keychain, and the notarytool credential profile
# "notarytool" (xcrun notarytool store-credentials notarytool), or in GitHub Actions the App Store Connect key that
# .github/release/with-apple-credentials.sh sets.
TEAM_ID="8JM6VJ352Q"
SIGN_ORG="Postal Systems OU"
NOTARY_PROFILE="notarytool"
# the credential arguments of notarytool
if [ -n "${NOTARY_KEY_FILE:-}" ]; then
    NOTARY=(--key "$NOTARY_KEY_FILE" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
else
    NOTARY=(--keychain-profile "$NOTARY_PROFILE" --team-id "$TEAM_ID")
fi
# only a certificate of Apple's G2 intermediate: the first one expires 2027-02-01
SIGN_SUBCA_OU="G2"

# the SHA-1 of the Developer ID Application certificate of the G2 intermediate that expires last
signing_identity() {
    local certs sha pem end best="" best_end=""
    certs=$(security find-certificate -a -p -Z 2>/dev/null)
    while read -r sha; do
        [ -z "$sha" ] && continue
        pem=$(printf '%s\n' "$certs" | awk -v want="$sha" '
            /^SHA-1 hash: / { hit = ($3 == want); next }
            hit && /^-----BEGIN CERTIFICATE/ { printing = 1 }
            printing { print }
            printing && /^-----END CERTIFICATE/ { exit }')
        printf '%s\n' "$pem" | openssl x509 -noout -issuer 2>/dev/null | grep -qE "OU ?= ?${SIGN_SUBCA_OU}," || continue
        end=$(printf '%s\n' "$pem" | openssl x509 -noout -enddate | sed 's/notAfter=//' | awk '
            BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", M, " "); for (i = 1; i <= 12; i++) m[M[i]] = sprintf("%02d", i) }
            { t = $3; gsub(/:/, "", t); printf "%s%s%02d%s", $4, m[$1], $2, t }')
        if [[ -z "$best_end" || "$end" > "$best_end" ]]; then
            best_end="$end"
            best="$sha"
        fi
    done < <(security find-identity -v -p codesigning | sed -n "s/^ *[0-9]*) *\([0-9A-F]*\) *\"Developer ID Application: ${SIGN_ORG} (${TEAM_ID})\"\$/\1/p")
    printf '%s' "$best"
}

# what a signed Mac build needs, checked before it starts: sets MAC_IDENTITY to the certificate to sign with
mac_preflight() {
    MAC_IDENTITY=$(signing_identity)
    [ -n "$MAC_IDENTITY" ] || fail "No Developer ID Application certificate of ${SIGN_ORG} from the ${SIGN_SUBCA_OU} intermediate in the keychain"
    xcrun notarytool history "${NOTARY[@]}" >/dev/null 2>&1 || fail "notarytool does not accept the credentials (the profile '${NOTARY_PROFILE}', or NOTARY_KEY_FILE)"
}
