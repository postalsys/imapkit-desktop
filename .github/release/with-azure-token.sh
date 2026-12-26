#!/bin/bash
# with-azure-token.sh <command>...: runs a command that signs with Azure Artifact Signing, with jsign in PATH and a
# short lived token in AZURE_CODESIGNING_TOKEN. Azure trusts the GitHub identity of the job (a federated credential on
# the app registration), so there is no secret. The same file is in imapkit-desktop and inbox-classic.
set -euo pipefail

JSIGN_URL="https://github.com/ebourg/jsign/releases/download/7.7/jsign-7.7.jar"
JSIGN_SHA256="61045bff112a523422fc0a8aa90b45c3606666608ad07b180809adc25dea4db1"

for name in AZURE_TENANT_ID AZURE_CLIENT_ID SIGN_WIN_ACCOUNT SIGN_WIN_PROFILE SIGN_WIN_ENDPOINT; do
    [ -n "${!name:-}" ] || { echo "::error::The variable $name of the release-signing environment is empty"; exit 1; }
done

bin=$(mktemp -d)
curl -fsSL "$JSIGN_URL" -o "$bin/jsign.jar"
echo "$JSIGN_SHA256  $bin/jsign.jar" | sha256sum -c -
printf '#!/bin/sh\nexec java -jar "%s" "$@"\n' "$bin/jsign.jar" >"$bin/jsign"
chmod +x "$bin/jsign"
export PATH="$bin:$PATH"

assertion=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
    "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=api://AzureADTokenExchange" | jq -er .value)
echo "::add-mask::$assertion"
response=$(printf 'client_id=%s&scope=https%%3A%%2F%%2Fcodesigning.azure.net%%2F.default&grant_type=client_credentials&client_assertion_type=urn%%3Aietf%%3Aparams%%3Aoauth%%3Aclient-assertion-type%%3Ajwt-bearer&client_assertion=%s' \
    "$AZURE_CLIENT_ID" "$assertion" |
    curl -sS --fail-with-body --data @- "https://login.microsoftonline.com/$AZURE_TENANT_ID/oauth2/v2.0/token") || {
    echo "::error::Azure refused the GitHub identity: $(jq -r '.error_description // .' <<<"$response")"
    exit 1
}
AZURE_CODESIGNING_TOKEN=$(jq -er .access_token <<<"$response")
echo "::add-mask::$AZURE_CODESIGNING_TOKEN"
export AZURE_CODESIGNING_TOKEN
"$@"
