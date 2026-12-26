#!/bin/bash
# with-gpg-key.sh <command>...: runs a command that signs with the release GPG key, in a GNUPGHOME that exists only for
# it and whose agent already has the passphrase. The same file is in imapkit-desktop and inbox-classic.
set -euo pipefail

for name in GPG_PRIVATE_KEY GPG_PASSPHRASE; do
    [ -n "${!name:-}" ] || { echo "::error::The secret $name of the release-signing environment is empty"; exit 1; }
done

GNUPGHOME=$(mktemp -d)
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT
printf 'allow-preset-passphrase\nmax-cache-ttl 7200\n' >"$GNUPGHOME/gpg-agent.conf"
gpg --batch --quiet --import <<<"$GPG_PRIVATE_KEY"
preset="$(gpgconf --list-dirs libexecdir)/gpg-preset-passphrase"
# the keygrips of the key and its subkeys
for grip in $(gpg --batch --list-secret-keys --with-colons --with-keygrip | awk -F: '$1 == "grp" { print $10 }'); do
    printf '%s' "$GPG_PASSPHRASE" | "$preset" --preset "$grip"
done
unset GPG_PRIVATE_KEY GPG_PASSPHRASE
"$@"
