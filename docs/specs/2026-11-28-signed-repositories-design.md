# Signed Repository Design

Date: 2026-11-28
Status: Draft for maintainer approval. Key rulings recorded:
never-expiring key (maintainer), revocation certificate handed to
the maintainer, `publish-site` consumes published Release assets
(byte-consistent repair), rpm signature verification fail-closed,
fingerprint-match guard in the release workflow.
Supersedes the "unsigned, no signing keys" trust model of
`2026-11-28-ghpages-repo-design.md`; everything else in that spec
(latest-only site, orphan gh-pages commit, family isolation, per-family
CI consumption smokes) is unchanged.

## Intent

dnf5 emits an inescapable `Warning: skipped OpenPGP checks for 1 package
from repository: opensst` for unsigned repositories
(`libdnf5/base/transaction.cpp:1718`, printed unconditionally on the
success path). The maintainer's acceptance condition — repositories
must consume without warnings — is structurally unachievable unsigned
on dnf5. The maintainer ruled: sign everything ("要不就都签名吧，反正不
难事。都是自动构建"). Signatures also upgrade the trust model from
"HTTPS + GitHub account" to verified package integrity.

## Goals

- All three repositories (apt, dnf, pacman) signed with one project
  OpenPGP release key; consumption is warning-free with signature
  checking **enabled**: apt `[signed-by=]`, dnf `gpgcheck=1`, pacman
  `SigLevel = Required` (no `trusted=yes`/`gpgcheck=0`/`SigLevel = Never`
  opt-outs remain).
- CI proves the signed path end-to-end on every run using ephemeral
  keys — CI never depends on repository secrets.
- Release pipeline signs with the real key from a GitHub secret.
- Package bytes on the site remain byte-identical to release assets
  (rpm is signed before upload; arch and deb add signature files
  without touching package bytes).

## Non-goals

- Signing `sst update` (it verifies `SHA256SUMS`; unchanged, its
  invariants stay scoped to it).
- repo metadata signature for dnf beyond package signatures
  (`repo_gpgcheck` stays off; `gpgcheck=1` covers packages).
- Changing release-asset publication, `install.sh`, or site layout
  beyond adding the key and signature files.
- Key rotation tooling (a rotation is a manual key change + docs edit;
  documented, not automated).

## Constraints

- The private key exists only on the maintainer's machine (during
  generation) and in one GitHub Actions secret (`RELEASE_SIGNING_KEY`,
  armored private key). Never committed, never in artifacts, never in
  CI logs.
- The public key is committed at `packaging/opensst.asc` and published
  at the site root (`/opensst.asc`) by every family build.
- `pull_request` CI runs cannot read secrets — that is what forces the
  ephemeral-key design.
- GitHub Pages settings are never touched by workflows (unchanged).
- Tests stay offline: no network, no root, no real host; local Arch box
  has `gpg` + `repo-add`, so the arch signing path gets true local
  RED→GREEN; deb/rpm signing tests skip-gate on missing tools and run
  in the ubuntu CI test job (as today).

## Approaches

1. **Signed repositories (chosen).** One Ed25519 signing-only key.
   Real key in release workflow only; CI uses ephemeral keys to test
   the identical mechanism. Zero warnings on all families, honest
   trust model, `install.sh`-parity guarantees strengthened.
2. Allow-and-disclose the single dnf5 warning (CI allow-lists exactly
   that line bound to repo id; docs disclose it). Rejected by the
   maintainer in favor of signing.
3. Pin the CI container to dnf4-era Fedora. Tests only the floor,
   not what current users run; real users still see the warning.
   Rejected.

## Decisions

- **Key lifecycle (maintainer rulings):** the key never expires —
  rotation is manual, and an expired key would break signature
  verification for all three families at once, silently. A revocation
  certificate is generated at creation and handed to the maintainer
  (never committed, never in any secret): the leak response is
  revocation + new key + new fingerprint in docs + re-release. This
  is the policy the docs' key-rotation section documents.
- **Repair re-dispatch byte-consistency (builder-check finding,
  fixed):** `publish-site` consumes the **published Release assets**
  (`gh release download`), never this run's build artifacts. It runs
  after `release` succeeds, so the Release always exists, and the
  site's package bytes are byte-identical to the published
  `SHA256SUMS` on first publish *and* on every repair re-dispatch
  (fixes a latent non-determinism mismatch inherited from the parent
  design).
- **rpm family contract for `SST_SIGNING_KEY` (builder-check
  finding, fixed):** when set, `site-build.sh` **verifies** the rpm's
  embedded signature (fail closed, exit 2, unsigned = failure) and
  builds repodata from the verified package; when unset, current
  unsigned behavior. Ephemeral-key CI signs first, then exercises
  this exact path. The release workflow additionally runs a guard
  step before packaging: the public half of `RELEASE_SIGNING_KEY`
  must match the committed `packaging/opensst.asc` fingerprint
  (fail closed) — the fuse against a stale secret after a half-done
  rotation.
- **Key generation (maintainer-approved approach 1):** the agent
  generates a dedicated signing-only, passphrase-less Ed25519 OpenPGP
  key on the maintainer's machine in a temporary GNUPGHOME; the
  maintainer uploads the armored private key with `gh secret set
  RELEASE_SIGNING_KEY < file` (keyring-scoped credential); the private
  key file is deleted afterwards. Identity:
  `opensst release signing <duanhongyi@users.noreply.github.com>`.
  The key never touches the repository.
- **Key interface to `site-build.sh`:** optional environment variable
  `SST_SIGNING_KEY` (path to armored private key). Set → the family's
  artifacts are signed; unset → unsigned (dev/local mode, current
  behavior). Production and CI workflows always set it; test needles
  assert that. A 5th positional argument was rejected: it would break
  every call site and validation tests for no strictness gain the
  needles don't already provide.
- **Signing mechanics per family:**
  - deb: after `apt-ftparchive release`, `gpg --clearsign` →
    `InRelease`, `gpg --detach-sign --armor` → `Release.gpg`.
  - rpm: the package is signed embedded (`rpmsign` with the release
    key) in the release workflow's package job **before** upload, so
    the asset, the site copy, and `SHA256SUMS` all describe the same
    signed bytes; the site builds repodata from the signed rpm.
  - arch: `gpg --detach-sign` on `opensst.db` → `opensst.db.sig` and
    on the site package copy → `<pkg>.sig` (package bytes unchanged;
    signature files are additional).
  - All gpg use goes through a temporary GNUPGHOME importing
    `SST_SIGNING_KEY`, torn down after the run.
- **CI (PR and push) uses ephemeral keys only:** each job that tests
  signed consumption generates a throwaway Ed25519 key with `gpg
  --batch --quick-gen-key`, signs with it, configures the consumer
  with its public half, and asserts zero-warning stderr. CI never
  reads `RELEASE_SIGNING_KEY`; the release workflow does.
  - package-deb job: temp key → signed site → apt smoke with
    `[signed-by=<temp pubkey>]`; assert no `W:`/`E:`.
  - package-rpm job: temp key → `rpmsign` the job's own rpm →
    site-build → dnf smoke with `gpgcheck=1` +
    `gpgkey=file:///...<temp pubkey>`; assert no warnings.  - package-arch job: temp key → signed db/pkg → pacman smoke with a
    temp `GPGDir` keyring: `pacman-key --init/--add/--lsign-key`,
    then `[opensst] SigLevel = Required`; assert no unexpected
    stderr.
  - ubuntu `test` job: offline suite grows signed-mode tests for the
    three families (gpg is present there).
- **User-facing configuration (snippets in README + index.html):**
  - apt: `curl -fsSL https://opensst.github.io/opensst/opensst.asc |
    sudo tee /etc/apt/keyrings/opensst.asc` then
    `deb [signed-by=/etc/apt/keyrings/opensst.asc] https://opensst.github.io/opensst/deb ./`
  - dnf: `[opensst]` + `baseurl=…/rpm` + `gpgcheck=1` +
    `gpgkey=https://opensst.github.io/opensst/opensst.asc`
  - pacman: import + locally sign, then `[opensst] Server = …/arch`
    + `SigLevel = Required`, with the key fingerprint printed in the
    docs.
  - Support floor rises to apt ≥ 2.4 (`/etc/apt/keyrings`), dnf4 and
    dnf5, pacman ≥ 6.
- **Trust-model rewrite (README/index.html/AGENTS.md):** repositories
  are signed by the project release key; the private key lives only
  in this repository's Actions secret; the fingerprint is printed in
  the docs; `SHA256SUMS` still guards release downloads. The old
  "not signed / trusted=yes / gpgcheck=0 / SigLevel = Never" text and
  needles are removed.
- **AGENTS.md invariant revision (maintainer-approved in principle):**
  "no signing keys" becomes: one release signing key, private half
  only in `RELEASE_SIGNING_KEY`, public half committed at
  `packaging/opensst.asc` and published at the site root; CI tests
  signatures with ephemeral keys; the `sst update` "never claim
  signatures" invariant stays, scoped to `sst update`'s checksums.
- **Version:** still 0.3.0 (unreleased); the signing work folds into
  the 0.3.0 release commit and its Version History row.

## Implementation surface (for the plan)

- `packaging/site-build.sh`: `SST_SIGNING_KEY` handling, per-family
  signing, publish `opensst.asc` to the site root.
- `packaging/opensst.asc`: committed public key (+ fingerprint in
  docs).
- `tests/run.bash`: signed-mode tests (arch local, deb/rpm CI),
  snippet/invariant needles rewrite, `gpg` skip-gates.
- `.github/workflows/ci.yml`: ephemeral-key signing in three package
  jobs + consumption configs switched to verifying mode.
- `.github/workflows/release.yml`: `RELEASE_SIGNING_KEY` in package
  jobs (rpm `rpmsign` before upload) and `publish-site`; secret
  never echoed. A pre-packaging guard step asserts the secret's
  public-half fingerprint equals the committed
  `packaging/opensst.asc` fingerprint. `publish-site` downloads
  assets via `gh release download` (byte-consistent repair) instead
  of `actions/download-artifact`.
- `README.md`, `AGENTS.md`, `packaging/site-index.html`: snippet and
  trust-model rewrite; original spec gets a supersede note.
- One-time: key generation + maintainer's `gh secret set`
  (maintainer action, before the first release dispatch).

## Acceptance

- CI: all three consumption smokes run with signature verification
  enabled and assert empty (filtered) stderr — zero warnings, now
  including dnf5, with no per-line allow-lists.
- Local: `make check` green; arch family signing verified end-to-end
  locally; deb/rpm skip-gates honest.
- `gpg --verify` of every published signature against the published
  key succeeds (asserted in tests/CI).
- No secret material in the repository, artifacts, or logs.

## Risks

- rpmsign availability on ubuntu runners (`rpm` vs separate
  `rpm-sign` package) — verified in CI during implementation; plan
  includes the fallback.
- Key loss/leak: rotate manually — revoke (with the stored revocation
  certificate) if leaked, generate a new key, update
  `packaging/opensst.asc` and the fingerprint in docs, re-release;
  documented in AGENTS.md. The key does not expire, so the only
  rotation triggers are leak and deliberate turnover.
- dnf5 `gpgkey=` from a `file://`/remote URL in CI: remote gpgkey
  fetch must work for `https://` in the release-site case; CI tests
  the local-file form, the site form is exercised at release
  verification (step 7 of the release process).
