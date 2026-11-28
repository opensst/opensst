# Signed Repository Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Sign all three package repositories (apt, dnf, pacman) with one OpenPGP release key so consumption is warning-free with signature checking enabled.

**Architecture:** `site-build.sh` grows an `SST_SIGNING_KEY` env interface (path to armored private key): set → sign/verify that family's artifacts and publish the site root key; unset → today's unsigned behavior. CI tests the complete signed path with ephemeral keys (secrets unreadable on `pull_request`); the release workflow uses `RELEASE_SIGNING_KEY` with a fingerprint guard and signs the rpm before upload; `publish-site` consumes published Release assets via `gh release download`.

**Tech Stack:** Bash, GnuPG (`gpg --batch`), `rpmsign`, `repo-add`, `dpkg-scanpackages`/`apt-ftparchive`/`createrepo_c`, GitHub Actions.

**Spec:** `docs/specs/2026-11-28-signed-repositories-design.md`

## Global Constraints

- Exit codes stay 0/2/127 (2 validation, 127 missing tool); `gpg`/`rpmsign` tool gates exit 127 with a naming message, signature verification failure exits 2.
- `SST_SIGNING_KEY` is a path; unset (or empty) means unsigned dev mode — current behavior, unchanged.
- All gpg operations run in a temporary `GNUPGHOME` (import the key, sign, destroy); never the user's keyring, never a fixed path.
- The public key lives at `packaging/opensst.asc` (committed) and is published to the site root as `opensst.asc` by every successful family build when signing is on.
- Key: signing-only, passphrase-less Ed25519, never expires, identity `opensst release signing <duanhongyi@users.noreply.github.com>`; private half only in the GitHub secret `RELEASE_SIGNING_KEY`; revocation certificate handed to the maintainer, never committed.
- CI never reads repository secrets: ephemeral key = `gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key` Ed25519 default (sign capability), identity `ephemeral <ci@invalid>`.
- Signed consumption configs (docs + CI): apt `signed-by=/etc/apt/keyrings/opensst.asc`; dnf `gpgcheck=1` + `gpgkey=`; pacman `SigLevel = Required` (Repository Options). No `trusted=yes`/`gpgcheck=0`/`SigLevel = Never` remain anywhere.
- Tests: offline, non-root, no real hosts; version always extracted from `bin/sst`; deb/rpm-family tests skip-gate on absent tools; `gpg`-dependent tests skip-gate on `gpg`.
- Spec rule (copy): "the asset, the site copy, and `SHA256SUMS` all describe the same signed bytes" — rpm is signed before upload; deb/arch package bytes are never modified by signing.
- Workflow needles (invocation shapes, signing env) are pinned by tests; the fix-pass lesson from the family-first bug (CI-only semantics invisible locally) applies.

## Review Focus

For each line, the owning task's test:

1. `SST_SIGNING_KEY` set to a nonexistent path → fail closed (exit 2) **before any family subdirectory is rebuilt** — a missing key mid-release must not leave a half-built site (Task 2, key-path validation test).
2. Corrupted/wrong signing key (signs fine, doesn't verify against the published public key) → signature placement/verification tests must catch it, never publish a site whose key and signatures disagree (Tasks 3–5 per-family verify assertions).
3. Stale secret after half-done rotation: release workflow guard must fail closed when `RELEASE_SIGNING_KEY`'s public fingerprint ≠ committed `packaging/opensst.asc` (Task 9, workflow needle + guard step present before packaging).
4. `--passphrase ''` and `--pinentry-mode loopback` missing from any `gpg --batch` invocation → CI hangs or dies on pinentry; pinned by needles on the script and workflows (Tasks 2, 8, 10).
4. Re-dispatched `publish-site` re-downloading the published Release instead of this run's non-deterministic artifacts → site bytes stay identical to `SHA256SUMS` (Task 9, `gh release download` + no `actions/download-artifact` needle).
5. An unsigned rpm reaching `SST_SIGNING_KEY`-set site-build → exit 2 (fail-closed verification), repodata never built (Task 5).

---

### Task 1: Ephemeral key helper for tests

**Files:**
- Create: `tests/lib/signing.bash` (sourced by `tests/run.bash`)
- Test: `tests/run.bash` (new `test_signing_helper`, runs wherever `gpg` exists)

**Interfaces:**
- Produces: `make_ephemeral_key <gnupghome-dir>` → prints the primary fingerprint; `export_ephemeral_public <gnupghome-dir> <file>` → armored public key; both fail the test when `gpg` is unusable. Consumed by Tasks 3–5 tests and CI-local signing flows.

- [ ] **Step 1: Write the failing test**

In `tests/run.bash` add `test_signing_helper` (skip-gate: `command -v gpg`): call `make_ephemeral_key "$TMP/eph"`, assert a nonempty 40-hex-char fingerprint; call `export_ephemeral_public`, assert the file exists, contains `BEGIN PGP PUBLIC KEY BLOCK`, and `gpg --homedir "$TMP/eph" --verify`-style import works via a fresh temp GNUPGHOME.

- [ ] **Step 2: Run to verify it fails**

Run: `SST_TESTS_FILTER='^test_signing_helper$' bash tests/run.bash`
Expected: FAIL (helper functions undefined).

- [ ] **Step 3: Implement `tests/lib/signing.bash`**

`make_ephemeral_key`: `mkdir -p`, `chmod 700`, then `gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key 'ephemeral <ci@invalid>' ed25519 sign never` (stdout = fingerprint; `never` = no expiry, matching the production key policy); `export_ephemeral_public`: `gpg --homedir … --armor --export <fpr> >file`. Source it near the top of `tests/run.bash` (`[[ -f $ROOT/tests/lib/signing.bash ]] && source …`).

- [ ] **Step 4: Run to verify it passes**

Run: `SST_TESTS_FILTER='^test_signing_helper$' bash tests/run.bash` → PASS; then `make check` full green.

- [ ] **Step 5: Commit**

```bash
git add tests/lib/signing.bash tests/run.bash
git commit -m "feat: ephemeral signing key helper for tests"
```

### Task 2: `SST_SIGNING_KEY` validation in `site-build.sh`

**Files:**
- Modify: `packaging/site-build.sh` (validation block after the `sst` probe, lines 63-71)
- Test: `tests/run.bash` (extend `test_site_build_validation`)

**Interfaces:**
- Consumes: nothing new.
- Produces: validated env var `SST_SIGNING_KEY` (absolute path of an existing file) for Tasks 3–5; `keyguard` checks: not a directory; 127 gate + message naming the package when `gpg` is absent while the key is set.

- [ ] **Step 1: Write the failing tests**

Extend `test_site_build_validation`: (a) `SST_SIGNING_KEY=/nonexistent` + valid args → exit 2, family subdir absent; (b) `SST_SIGNING_KEY` pointing at a directory → exit 2; (c) with `gpg` present and a real ephemeral key file: unset → success (unsigned mode unchanged); (d) `gpg` missing + key set → exit 127 with `gpg not found` (simulate by PATH-substitution like existing tool-gate tests, or skip if unavoidable locally).

- [ ] (b) may reuse the fake-package trick from the failure path (a file named like the package). (d) is best asserted by needles on the script when local simulation is impractical; CI runs it for real.

- [ ] **Step 2: Run to verify it fails**

Run: `bash tests/run.bash` → the new assertions fail.

- [ ] **Step 3: Implement validation in `site-build.sh`**

After the `sst` probe: if `SST_SIGNING_KEY` is set and nonempty → resolve to absolute; `[[ -f ]]` else exit 2 "not a regular file"; `command -v gpg` else 127 "gpg not found; install gnupg". No filesystem writes before these checks.

- [ ] **Step 4: Run to verify it passes**

Run: `make check` → green.

- [ ] **Step 5: Commit**

```bash
git add packaging/site-build.sh tests/run.bash
git commit -m "feat: site-build.sh validates SST_SIGNING_KEY"
```

### Task 3: deb family signing

**Files:**
- Modify: `packaging/site-build.sh` (deb branch + epilogue key publication)
- Test: `tests/run.bash` (extend `test_site_build_deb`)

**Interfaces:**
- Consumes: `SST_SIGNING_KEY` (Task 2), `make_ephemeral_key`/`export_ephemeral_public` (Task 1).
- Produces: `<site>/deb/InRelease` and `<site>/deb/Release.gpg` when signing on; site root `opensst.asc` (published whenever any family build with signing succeeds — epilogue); `sgn_run` shared gpg wrapper (temp GNUPGHOME around each gpg call, `--batch --pinentry-mode loopback --passphrase ''`), reusable by Tasks 4–5.

- [ ] **Step 1: Write the failing tests**

Extend `test_site_build_deb` (skip-gate adds `gpg`): with an ephemeral key: assert `InRelease` and `Release.gpg` exist; `gpg --homedir <fresh> --import` the published site-root `opensst.asc` then `gpg --verify InRelease` and `gpg --verify Release.gpg Release` succeed; unsigned rerun (key unset) leaves `InRelease`/`Release.gpg` absent (family dir rebuilt from scratch).

- [ ] **Step 2: Run to verify it fails**

Run: `bash tests/run.bash` → new deb assertions fail (locally: skip message unless deb tools exist; CI runs full).

- [ ] **Step 3: Implement deb signing**

In the deb branch after `apt-ftparchive release . >Release`: `sgn_run --clearsign` over `Release` into `InRelease` (`gpg --batch --pinentry-mode loopback --passphrase '' --local-user "$key" --clearsign --output InRelease Release`), and `--detach-sign --armor` → `Release.gpg`. Epilogue: when signing, copy the armored public key to `$site/opensst.asc` (atomic `.tmp` + `mv`).

- [ ] **Step 4: Run to verify it passes**

Run: `make check` → green.

- [ ] **Step 5: Commit**

```bash
git add packaging/site-build.sh tests/run.bash
git commit -m "feat: site-build.sh signs the apt repository"
```

### Task 4: arch family signing

**Files:**
- Modify: `packaging/site-build.sh` (arch branch)
- Test: `tests/run.bash` (extend `test_site_build_arch`)

**Interfaces:**
- Consumes: outputs from Tasks 1–3 (`sgn_run`, key publication).
- Produces: `<site>/arch/opensst.db.sig` and `<site>/arch/<pkg>.sig` when signing on.

- [ ] **Step 1: Write the failing tests**

Extend `test_site_build_arch` (add `gpg` to its skip-gate): with ephemeral key: both `.sig` files exist; `gpg --verify` each against the published site-root `opensst.asc` succeeds (fresh import GNUPGHOME); unsigned rerun removes them (family rebuild); package bytes unchanged after signing run (sha256 before/after compare).

- [ ] **Step 2: Run to verify it fails**

Run: `bash tests/run.bash` → new arch assertions fail.

- [ ] **Step 3: Implement arch signing**

After materializing `opensst.db` and the package: if signing on, `sgn_run --detach-sign --armor` each → `.sig` beside it (atomic temp + mv). Keep the two-entry listing assertion updated to count signatures when signing (exact file set: pkg, opensst.db, pkg.sig, opensst.db.sig).

- [ ] **Step 4: Run to verify it passes**

Run: `bash tests/run.bash` → green.

- [ ] **Step 5: Commit**

```bash
git add packaging/site-build.sh tests/run.bash
git commit -m "feat: site-build.sh signs the pacman repository"
```

### Task 5: rpm family signing + fail-closed verification

**Files:**
- Modify: `packaging/site-build.sh` (rpm branch)
- Test: `tests/run.bash` (extend `test_site_build_rpm`)

**Interfaces:**
- Consumes: `sgn_run` (Task 3), ephemeral key (Task 1).
- Produces: rpm family fail-closed verification: `SST_SIGNING_KEY` set → `rpm --checksig <pkg>` must report signature; else exit 2 before repodata.

- [ ] **Step 1: Write the failing tests**

Extend `test_site_build_rpm` (skip-gate adds `gpg` + `rpmsign` availability where locally absent): with ephemeral key + `rpmsign --define`-signed rpm: build succeeds; `--checksig` verification needle asserted. Unsigned rpm + key set → exit 2, `repodata/` absent.

- [ ] **Step 2: Verify failure**

Run: `bash tests/run.bash` → new rpm assertions fail (locally skip-gated; CI full).

- [ ] **Step 3: Implement**

rpm branch, after copying the package (before `createrepo_c`): if signing on → temp GNUPGHOME import key, `rpm --define '_gpg_name <key fpr>' --define "_gpg_path <gnupghome>"`... — actually use `rpmsign` equivalents via `rpm --addsign` or `rpmsign --addsign` with the imported ephemeral key. Then `rpm --checksig` asserting the signature exists (`SIG OK`/pgp marker); fail → exit 2 message `site-build: rpm is not signed` before any repodata write.

- [ ] **Step 4: Run to verify it passes**

Run: `make check` → green.

- [ ] **Step 5: Commit**

```bash
git add packaging/site-build.sh tests/run.bash
git commit -m "feat: site-build.sh verifies rpm signatures before building repodata"
```

### Task 6: site index template: signed configs

**Files:**
- Modify: `packaging/site-index.html`
- Test: `tests/run.bash` (extend `test_site_index`)

**Interfaces:**
- Consumes: nothing new.
- Produces: user-facing snippet: apt `signed-by=`, dnf `gpgcheck=1` + `gpgkey=`, pacman `SigLevel = Required` + key-import block.

- [ ] **Step 1: Write the failing tests**

Extend `test_site_index` needles: `signed-by=/etc/apt/keyrings/opensst.asc`, `gpgcheck=1`, `gpgkey=https://opensst.github.io/opensst/opensst.asc`, `SigLevel = Required`, `pacman-key --lsign-key`, absence needles `SigLevel = Never` / `trusted=yes` / `gpgcheck=0`.

- [ ] **Step 2: Verify failure**

Run: `bash tests/run.bash` → index needles fail.- [ ] **Step 3: Implement**

Replace the three config blocks in `packaging/site-index.html` with signed-mode configs + key import instructions, one paragraph: key import (`curl … | sudo tee /etc/apt/keyrings/opensst.asc` / `gpgkey=…/opensst.asc` auto-import for dnf / `pacman-key --add/--lsign-key`), trust-model paragraph rewrite (signed by the project release key; private key only in the repo's Actions secret; fingerprint printed; SHA256SUMS still guards release downloads).

- [ ] **Step 4: Run to verify it passes**

Run: `make check` → green.

- [ ] **Step 5: Commit**

```bash
git add packaging/site-index.html tests/run.bash
git commit -m "feat: site index documents signed repository configuration"
```

### Task 6b: key-publication refinement — folded into Task 3 (do not implement as a separate task)

Decision recorded: site root `opensst.asc` is present when the last successful family build ran with signing on, and is removed when a build runs with signing off (family rebuilds are from scratch; a stale key would mislead). This is Task 3's epilogue behavior; the Task 3 tests assert both states.

### Task 7: CI — ephemeral-key signed consumption smokes

**Files:**
- Modify: `.github/workflows/ci.yml` (package-deb, package-rpm, package-arch jobs)
- Test: `tests/run.bash` (extend `test_site_build_invocations` and `test_ci_workflow` needles)

**Interfaces:**
- Consumes: Tasks 1–6 (signed site-build families, index, helper).
- Produces: CI jobs that sign with ephemeral keys and consume with verification enabled.

- [ ] **Step 1: Write the failing needles**

`test_site_build_invocations`/`test_ci_workflow` gain: `--quick-generate-key` in each package job; `SST_SIGNING_KEY=` in the three consume steps; apt step contains `signed-by=`; rpm step contains `gpgkey=file://` + `gpgcheck=1`; arch step contains `SigLevel = Required` + `pacman-key --init`/`--add`/`--lsign-key`; dnf smoke's stderr assertion stays `^[Ww]arning` (zero-warning still enforced — now achievable with signatures).

- [ ] **Step 2: Verify failure**

Run: `bash tests/run.bash` → needles fail.

- [ ] **Step 3: Implement in `ci.yml`**

Each package job, before its site-build call: generate ephemeral key into `$RUNNER_TEMP/eph-gnupghome` (gpg present on runners/arch container after `base-devel`/system packages; on the arch container run as builder), export public key to `$RUNNER_TEMP/opensst.pub` → pass `SST_SIGNING_KEY` to site-build; export the public key to the job's site root is already handled by site-build; then consume: deb — `sudo apt-get` with `sources.list.d` entry `deb [signed-by=…/opensst.pub] file://$PWD/site/deb ./`... apt `signed-by` needs a keyring-format file — the armored asc works since apt ≥ 2.4 accepts ASCII-armored keyrings in `signed-by`? — verify during implementation: if plain `.asc` is rejected, dearmor with `gpg --dearmor` to `.gpg` in the step; rpm — `dnf --repofrompath=opensst,file:///site/rpm --setopt=opensst.gpgcheck=1 --setopt=opensst.gpgkey=file:///site/opensst.asc install -y opensst`; arch — temp `pacman.conf` + `pacman-key --init/--add` of the site root key + `--lsign-key` with the fingerprint, `SigLevel = Required` in `[opensst]`.
  Also: rpm job must sign its own rpm before site-build: import key into temp GNUPGHOME, `rpmsign --define "_gpg_name <fpr>" --define "_gpg_path $GNUPGHOME" --addsign dist/opensst-*.rpm` (on ubuntu `rpm-sign` may be a separate package — add `rpm-sign` to the apt-get install line; on fedora container `dnf install rpm-sign`... but the CI rpm signing happens on the ubuntu host side before docker: install `rpm-sign` alongside `rpm`).
  Keep every no-warning assertion; keep `-u`/`-v` debug safety nets (cat logs on failure path).

- [ ] **Step 4: Run to verify it passes**

Run: `make check` → green (needles local; behavior CI-side).

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/ci.yml tests/run.bash
git commit -m "ci: signed consumption smokes with ephemeral keys"
```

### Task 8: release workflow — real key signing

**Files:**
- Modify: `.github/workflows/release.yml` (package jobs, publish-site)
- Test: `tests/run.bash` (extend `test_release_workflow` needles)

**Interfaces:**
- Consumes: `RELEASE_SIGNING_KEY` secret, Tasks 3–5 signed families.
- Produces: release-signed packages and site; fingerprint guard; `gh release download`-based publish-site.

- [ ] **Step 1: Write the failing needles**

`test_release_workflow` gains: `RELEASE_SIGNING_KEY` env wiring in package jobs + publish-site; fingerprint guard step name `Guard: secret key matches packaging/opensst.asc` (or exact step `name` chosen during implementation — pin the chosen name in the needles); `gh release download` in publish-site; `actions/download-artifact` absent from publish-site; `SST_SIGNING_KEY` set in all family build steps of publish-site; `rpmsign`/`--addsign` in the rpm package job; sites built with signing on; secret never `echo`ed (needle: no `echo "$RELEASE_SIGNING_KEY"` — assert by absence: workflow contains `RELEASE_SIGNING_KEY` only in `env:`/secret references, asserted by a grep -v check or regex needle).

- [ ] **Step 2: Verify failure**

Run: `bash tests/run.bash` → needles fail.

- [ ] **Step 3: Implement in `release.yml`**

Package jobs (deb, rpm, arch): before build, guard step `Guard: release key matches packaging/opensst.asc` compares fingerprints: import `$RELEASE_SIGNING_KEY` into a temp GNUPGHOME, `gpg --list-keys --with-colons` fingerprint line vs the fingerprint of the committed `packaging/opensst.asc` (also imported into a second temp GNUPGHOME); mismatch → fail closed. The rpm job additionally `rpmsign`s the built rpm before upload (with `_gpg_name`/`_gpg_path` defines, temp GNUPGHOME), and every family build step passes `SST_SIGNING_KEY` (the secret written to a temp file with mode 600 for the script, file deleted after). publish-site: replace `actions/download-artifact` with `gh release download "v$VERSION"` into `dist/` (assets layout identical), then the three family builds with `SST_SIGNING_KEY`, orphan push (unchanged).

- [ ] **Step 4: Run to verify it passes**

`make check` → green.

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/release.yml tests/run.bash
git commit -m "ci: release workflow signs with the project release key"
```

### Task 9: docs — README, AGENTS.md, original spec

**Files:**
- Modify: `README.md`, `AGENTS.md`, `docs/specs/2026-11-28-ghpages-repo-design.md` (supersede note)
- Test: `test_documentation` needles

**Interfaces:**
- Consumes: final configs from Tasks 6–8.

- [ ] **Step 1: Write the failing needles**

README needles: `signed-by=/etc/apt/keyrings/opensst.asc`, `gpgkey=https://opensst.github.io/opensst/opensst.asc`, `SigLevel = Required`, `pacman-key --lsign-key`, trust-model rewrite markers (`release key`, `Actions secret`, `fingerprint`), updated support floor `apt ≥ 2.4`; absence: `not signed`, `trusted=yes`, `gpgcheck=0`, `SigLevel = Never`. AGENTS.md needles: `RELEASE_SIGNING_KEY`, `opensst.asc`, `ephemeral` (CI keys), `never expires`, rotation (`revocation certificate`), fail-closed `fails closed`; the packaging-rules hosting paragraph and Version History 0.3.0 row (extend with signing), update CI description paragraph. Absence needles use `assert_not_contains` on the file's text.

- [ ] **Step 2: Verify failure**

Run: `bash tests/run.bash` → doc needles fail.

- [ ] **Step 3: Implement**

README: replace the repository section's snippets (same as index), add key-import preamble for each family, rewrite the trust-model paragraph (signed by release key, secret only in Actions, fingerprint printed, SHA256SUMS still guards downloads; zero-warning is now signature-enforced), update support floor (apt ≥ 2.4, dnf4/dnf5, pacman ≥ 6), keep `sst update` interplay paragraph; update Installation section pointer sentence. AGENTS.md: rewrite the hosting invariant paragraph (signed; one key; private in `RELEASE_SIGNING_KEY`; public committed; CI ephemeral; fail-closed verification; never expires; rotation = revocation + new key + docs + re-release; CI smoke tests verify signed consumption warning-free), CI paragraph (ephemeral-key signed smokes), release process (guard step, publish-site uses `gh release download`, key maintenance in a new short subsection under Release process), Version History 0.3.0 row (append “and signed repositories with a project release key”), original ghpages spec gets a one-line supersede note at Status.

- [ ] **Step 4: Run to verify it passes**

`make check` text needles green.

- [ ] **Step 5: Commit**

```bash
git add README.md AGENTS.md docs/specs/2026-11-28-ghpages-repo-design.md
git commit -m "docs: signed repository trust model"
```

### Task 10: production key generation + maintainer handoff

**Files:**
- Create: `packaging/opensst.asc` (public half), revocation certificate → maintainer (offline storage, never committed)
- Modify: `AGENTS.md` (fingerprint in the key-maintenance subsection; the fingerprint lives **only** here — README/index.html reference AGENTS.md and the release page generically, no placeholder dance)

- [ ] **Step 1: Generate the key**

Locally, temp GNUPGHOME: `gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key 'opensst release signing <duanhongyi@users.noreply.github.com>' ed25519 sign never` → record fingerprint; export public → `packaging/opensst.asc`; generate revocation certificate → hand to maintainer (e.g. `/tmp/opencode/opensst-revocation.asc`, instruct to store offline).

- [ ] **Step 2: Record the fingerprint**

Add the full fingerprint to the AGENTS.md key-maintenance subsection written by Task 9 (the needle from Task 9 asserting the fingerprint in AGENTS.md turns green in this step — it is RED through Tasks 9→10 by design, pinned by the task order).

- [ ] **Step 3: Test**

`assert_file_contains` AGENTS.md `<the 40-hex fingerprint>` — run the suite, needle green.

- [ ] **Step 4: Hand off to maintainer**

Tell the maintainer: store `opensst-revocation.asc` offline; run `gh secret set RELEASE_SIGNING_KEY < /tmp/opencode/opensst-release-private.asc` with the keyring-scoped credential (env -u GITHUB_TOKEN). Do not commit either file. Print the fingerprint for their records.

- [ ] **Step 5: Commit**

```bash
git add packaging/opensst.asc AGENTS.md
git commit -m "chore: add the project release signing public key"
```

### Task 11: final whole-branch review

- [ ] Dispatch a fresh reviewer subagent (whole branch, plan's Review Focus verbatim), triage findings (Critical/Important fixed with RED→GREEN, Minors recorded), then finishing-a-development-branch.

---

## Execution notes

- The first CI run after Task 10 needs the secret to exist: maintainer runs `gh secret set` after Task 10's key generation but before any release dispatch. PR/push CI does not need it (ephemeral keys).
- If `rpmsign` is unavailable on ubuntu-latest runners, install `rpm-sign` (verified in Task 7's first CI run; fallback already listed in the spec's Risks).
- gpg on the arch container: `base-devel` does not include gnupg; add `pacman -Syu --noconfirm base-devel git gnupg` in the arch job's tool install step (Task 7).
- The plan deliberately does not pin exact needle texts beyond representative substrings; wording freedom goes to the implementer with the semantic assertion fixed.
