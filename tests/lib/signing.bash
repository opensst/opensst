#!/usr/bin/env bash
# Signing helpers for the repository tests: generate a throwaway
# OpenPGP signing key in an isolated GNUPGHOME and export its public
# half. Production keys are generated once by the maintainer flow; CI
# and tests use these ephemeral keys so no secret material is needed.

# make_ephemeral_key <gnupghome-dir>
# Prints the primary fingerprint of the generated key.
make_ephemeral_key() {
  local home=$1
  if ! command -v gpg >/dev/null 2>&1; then
    printf 'signing: gpg is not available\n' >&2
    return 127
  fi
  rm -rf "$home"
  mkdir -p "$home"
  chmod 700 "$home"
  gpg --batch --pinentry-mode loopback --passphrase '' \
    --homedir "$home" \
    --quick-generate-key 'ephemeral <ci@invalid>' ed25519 sign never \
    >/dev/null 2>&1 || return $?
  gpg --batch --homedir "$home" --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }'
}

# export_ephemeral_public <gnupghome-dir> <output-file>
# Writes the armored public key of the keyring's primary key.
export_ephemeral_public() {
  local home=$1 out=$2
  if ! command -v gpg >/dev/null 2>&1; then
    printf 'signing: gpg is not available\n' >&2
    return 127
  fi
  local fpr
  fpr=$(gpg --batch --homedir "$home" --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')
  [[ -n $fpr ]] || return 1
  gpg --batch --homedir "$home" --armor --export "$fpr" >"$out"
}
