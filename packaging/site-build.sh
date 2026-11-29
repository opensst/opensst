#!/usr/bin/env bash
# Build one family's subdirectory of the gh-pages package-repository site
# from that release's package artifacts. Run once per family per release.
#
# usage: site-build.sh <deb|rpm|arch> <version> <dist-dir> <site-dir>
#
# Exit codes: 0 success, 2 validation error, 127 missing tool.
set -euo pipefail

usage() {
  printf 'usage: site-build.sh <deb|rpm|arch> <version> <dist-dir> <site-dir>\n' >&2
}

if [[ $# -ne 4 ]]; then
  printf 'site-build: expected 4 arguments, got %d\n' "$#" >&2
  usage
  exit 2
fi

family=$1
version=$2
dist=$3
site=$4

case $family in
  deb | rpm | arch) ;;
  *)
    printf 'site-build: unknown family %s (expected deb, rpm, or arch)\n' "$family" >&2
    usage
    exit 2
    ;;
esac

if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  printf 'site-build: version must be MAJOR.MINOR.PATCH\n' >&2
  exit 2
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
embedded=$(sed -n "s/^SST_VERSION='\([0-9.]*\)'$/\1/p" "$root/bin/sst" | head -n1) || embedded=''
if [[ $embedded != "$version" ]]; then
  printf 'site-build: version %s does not match bin/sst SST_VERSION %s\n' \
    "$version" "${embedded:-unknown}" >&2
  exit 2
fi

if [[ ! -d $dist ]]; then
  printf 'site-build: dist directory %s does not exist\n' "$dist" >&2
  exit 2
fi
dist=$(cd -- "$dist" && pwd)

case $family in
  deb) pkg="opensst_${version}_all.deb" ;;
  rpm) pkg="opensst-${version}-1.noarch.rpm" ;;
  arch) pkg="opensst-${version}-1-any.pkg.tar.zst" ;;
esac
if [[ ! -f $dist/$pkg ]]; then
  printf 'site-build: missing %s in %s\n' "$pkg" "$dist" >&2
  exit 2
fi

# Probe the raw source asset when it is staged alongside the packages (the
# release pipeline stages it); local test runs may only have the packages.
if [[ -f $dist/sst ]]; then
  reported=$(bash "$dist/sst" --version 2>/dev/null) || reported=''
  if [[ $reported != "sst $version" ]]; then
    printf 'site-build: sst reports %q, expected %q\n' "$reported" "sst $version" >&2
    exit 2
  fi
fi

# Optional signing: SST_SIGNING_KEY points at an armored private key. It
# is validated before any filesystem write so a bad key mid-release never
# leaves a half-built site. Unset means unsigned dev mode.
if [[ -n ${SST_SIGNING_KEY:-} ]]; then
  SST_SIGNING_KEY=$(cd -- "$(dirname -- "$SST_SIGNING_KEY")" 2>/dev/null && pwd)/"$(basename -- "$SST_SIGNING_KEY")" || true
  if [[ ! -f $SST_SIGNING_KEY ]]; then
    printf 'site-build: signing key %s is not a regular file (SST_SIGNING_KEY)\n' "${SST_SIGNING_KEY:-}" >&2
    exit 2
  fi
  if ! command -v gpg >/dev/null 2>&1; then
    printf 'site-build: gpg not found; install gnupg to sign\n' >&2
    exit 127
  fi
  # The key must import and carry a secret key: probed here, before any
  # family subdirectory is rebuilt, so a corrupt or public-only key can
  # never wipe a previously published section and fail halfway.
  sgn_probe=$(mktemp -d)
  chmod 700 "$sgn_probe"
  if ! gpg --batch --homedir "$sgn_probe" --import "$SST_SIGNING_KEY" >/dev/null 2>&1; then
    rm -rf "$sgn_probe"
    printf 'site-build: signing key import failed\n' >&2
    exit 2
  fi
  if [[ -z $(gpg --batch --homedir "$sgn_probe" --list-secret-keys 2>/dev/null) ]]; then
    rm -rf "$sgn_probe"
    printf 'site-build: signing key contains no secret key\n' >&2
    exit 2
  fi
  rm -rf "$sgn_probe"
fi

mkdir -p "$site"
site=$(cd -- "$site" && pwd)

# sgn_run: run gpg with the signing key in an isolated, throwaway
# GNUPGHOME. Every signing operation goes through this wrapper so the
# user's keyring is never touched and no key material persists — the
# keyring is removed even when gpg fails.
sgn_run() {
  local home status=0
  home=$(mktemp -d)
  chmod 700 "$home"
  if ! gpg --batch --homedir "$home" --import "$SST_SIGNING_KEY" >/dev/null 2>&1; then
    rm -rf "$home"
    printf 'site-build: signing key import failed\n' >&2
    exit 2
  fi
  gpg --batch --pinentry-mode loopback --passphrase '' \
    --homedir "$home" "$@" || status=$?
  rm -rf "$home"
  return "$status"
}

# sgn_export_public: write the public half of the signing key, armored,
# to the given file (atomic rename into place).
sgn_export_public() {
  local out=$1 home fpr
  home=$(mktemp -d)
  chmod 700 "$home"
  if ! gpg --batch --homedir "$home" --import "$SST_SIGNING_KEY" >/dev/null 2>&1; then
    rm -rf "$home"
    printf 'site-build: signing key import failed\n' >&2
    exit 2
  fi
  fpr=$(gpg --batch --homedir "$home" --list-keys --with-colons 2>/dev/null \
    | awk -F: '$1 == "fpr" { print $10; exit }')
  if [[ -z $fpr ]]; then
    rm -rf "$home"
    printf 'site-build: signing key contains no primary key\n' >&2
    exit 2
  fi
  if ! gpg --batch --homedir "$home" --armor --export "$fpr" >"$out.tmp" 2>/dev/null; then
    rm -rf "$home" "$out.tmp"
    printf 'site-build: signing key public export failed\n' >&2
    exit 2
  fi
  rm -rf "$home"
  mv "$out.tmp" "$out"
}

case $family in
  deb)
    if ! command -v dpkg-scanpackages >/dev/null 2>&1 \
      || ! command -v apt-ftparchive >/dev/null 2>&1; then
      printf 'site-build: dpkg-scanpackages/apt-ftparchive not found; install dpkg-dev and apt-utils\n' >&2
      exit 127
    fi
    # Flat apt repository: no pool/ layout and Filename: is relative to this
    # directory (spec non-goal: no dists/ hierarchy for one package). The
    # family subdirectory is rebuilt from scratch, like every family.
    rm -rf "$site/deb"
    mkdir -p "$site/deb"
    cp "$dist/$pkg" "$site/deb/.pkg.tmp"
    mv "$site/deb/.pkg.tmp" "$site/deb/$pkg"
    (
      cd "$site/deb"
      dpkg-scanpackages . >Packages
      gzip -9 -c Packages >Packages.gz
      apt-ftparchive \
        -o APT::FTPArchive::Release::Origin=opensst \
        -o APT::FTPArchive::Release::Label=opensst \
        -o APT::FTPArchive::Release::Suite=stable \
        release . >Release
      if [[ -n ${SST_SIGNING_KEY:-} ]]; then
        sgn_run --detach-sign --armor --output Release.gpg Release
        sgn_run --clearsign --output InRelease Release
      fi
    )
    ;;
  rpm)
    if ! command -v createrepo_c >/dev/null 2>&1; then
      printf 'site-build: createrepo_c not found; install createrepo-c\n' >&2
      exit 127
    fi
    if [[ -n ${SST_SIGNING_KEY:-} ]]; then
      # The release pipeline signs the rpm embedded (rpmsign) before it
      # reaches the site. Verify the embedded signature against the
      # signing key's public half in an isolated rpm database. rpm's
      # --checksig exit code alone cannot distinguish an unsigned package
      # (digests-only verifies OK), and file queries cannot see the
      # signature header tags — so the verification result is parsed from
      # the checksig output: the word "signatures" appears only when a
      # signature tag exists, and "NOT OK" only when verification fails.
      # LC_ALL=C pins the output language. The gate runs before any
      # filesystem write, so a failed check never destroys the published
      # section; the documented configuration is gpgcheck=1, and an
      # unsigned or wrong-key rpm would break every verifying consumer.
      if ! command -v rpm >/dev/null 2>&1; then
        printf 'site-build: rpm not found; install rpm to verify signatures\n' >&2
        exit 127
      fi
      sgn_vhome=$(mktemp -d)
      sgn_vdb=$(mktemp -d)
      chmod 700 "$sgn_vhome"
      if ! gpg --batch --homedir "$sgn_vhome" --import "$SST_SIGNING_KEY" >/dev/null 2>&1; then
        rm -rf "$sgn_vhome" "$sgn_vdb"
        printf 'site-build: signing key import failed\n' >&2
        exit 2
      fi
      gpg --batch --homedir "$sgn_vhome" --armor --export \
        >"$sgn_vhome/pub.asc" 2>/dev/null
      if ! rpm --dbpath "$sgn_vdb" --import "$sgn_vhome/pub.asc" >/dev/null 2>&1; then
        rm -rf "$sgn_vhome" "$sgn_vdb"
        printf 'site-build: could not import the signing public key into rpm\n' >&2
        exit 2
      fi
      checksig_out=$(LC_ALL=C rpm --dbpath "$sgn_vdb" --checksig "$dist/$pkg" 2>&1) || true
      rm -rf "$sgn_vhome" "$sgn_vdb"
      if [[ $checksig_out != *signatures* ]]; then
        printf 'site-build: rpm is not signed but SST_SIGNING_KEY is set (checksig: %q)\n' "$checksig_out" >&2
        exit 2
      fi
      if [[ $checksig_out == *'NOT OK'* ]]; then
        printf 'site-build: rpm signature does not verify against SST_SIGNING_KEY (wrong key)\n' >&2
        exit 2
      fi
    fi
    # gzip repodata is pinned: zstd-compressed metadata is unreadable by
    # older dnf4 clients (support floor). --general-compress-type governs
    # primary, filelists, and other too; the plain --compress-type only
    # covers additional metadata (comps, updateinfo) and leaves those
    # three zstd-compressed. The family subdirectory is rebuilt from
    # scratch, like every family.
    rm -rf "$site/rpm"
    mkdir -p "$site/rpm"
    cp "$dist/$pkg" "$site/rpm/.pkg.tmp"
    mv "$site/rpm/.pkg.tmp" "$site/rpm/$pkg"
    createrepo_c --general-compress-type=gz "$site/rpm"
    ;;
  arch)
    if ! command -v repo-add >/dev/null 2>&1; then
      printf 'site-build: repo-add not found; install pacman\n' >&2
      exit 127
    fi
    # The family subdirectory is rebuilt from scratch: stale files from an
    # earlier run are removed and other families are never touched.
    rm -rf "$site/arch"
    mkdir -p "$site/arch"
    build=$(mktemp -d)
    trap 'rm -rf "$build"' EXIT
    cp "$dist/$pkg" "$site/arch/.pkg.tmp"
    mv "$site/arch/.pkg.tmp" "$site/arch/$pkg"
    cp "$dist/$pkg" "$build/$pkg"
    if [[ -n ${SST_SIGNING_KEY:-} ]]; then
      # The package signature is created first, in binary form (repo-add
      # refuses armored package signatures), so repo-add --include-sigs
      # embeds it base64-encoded in the db's %PGPSIG% field — pacman
      # reads package signatures from the db, exactly like a native
      # signed repository. Package bytes are never modified (they are
      # byte-identical to the release assets).
      sgn_run --detach-sign --output "$build/$pkg.sig" "$dist/$pkg"
    fi
    # repo-add writes opensst.db.tar.gz plus an opensst.db symlink and
    # files databases; only the materialized opensst.db is published
    # (pacman requests exactly that name and git cannot store the symlink).
    repo-add --include-sigs "$build/opensst.db.tar.gz" "$build/$pkg" >/dev/null
    rm -f "$build/opensst.db"
    mv "$build/opensst.db.tar.gz" "$build/opensst.db"
    cp "$build/opensst.db" "$site/arch/.db.tmp"
    mv "$site/arch/.db.tmp" "$site/arch/opensst.db"
    if [[ -n ${SST_SIGNING_KEY:-} ]]; then
      # Detached binary signatures beside the artifacts, matching repo-add's
      # own signer: armored .sig files cannot be key-id-extracted by pacman
      # (it reports "signature format error" on them).
      cp "$build/$pkg.sig" "$site/arch/.pkg.sig.tmp"
      mv "$site/arch/.pkg.sig.tmp" "$site/arch/$pkg.sig"
      sgn_run --detach-sign --output "$site/arch/.db.sig.tmp" "$site/arch/opensst.db"
      mv "$site/arch/.db.sig.tmp" "$site/arch/opensst.db.sig"
    fi
    ;;
esac

# Shared epilogue: every successful family build publishes the site root.
# GitHub Pages would otherwise run Jekyll over the tree; .nojekyll opts out.
printf '' >"$site/.nojekyll"
sed "s/{{VERSION}}/$version/g" "$root/packaging/site-index.html" >"$site/index.html"
# Signing on: publish the public key at the site root. Signing off: remove
# any stale key so the site never advertises a key its artifacts lack.
if [[ -n ${SST_SIGNING_KEY:-} ]]; then
  sgn_export_public "$site/opensst.asc"
else
  rm -f "$site/opensst.asc"
fi
