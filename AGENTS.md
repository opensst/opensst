# OpenSST Maintainer Guide

OpenSST is a portable Bash CLI that manages reconnectable remote tmux sessions
over SSH. The project is `opensst`; the installed command is `sst`.

## Project layout

```text
bin/sst                  Runtime implementation; the complete CLI
install.sh               Self-contained installer for the latest or a pinned release
tests/run.bash           Dependency-light Bash test suite
tests/fixtures/bin/ssh   Fake SSH used by tests; never contacts a host
tests/fixtures/bin/      Fake package tools, downloaders, and sudo for update tests
packaging/build-deb.sh   Builds opensst_<version>_all.deb
packaging/build-rpm.sh   Builds opensst-<version>-1.noarch.rpm
packaging/build-arch.sh  Builds opensst-<version>-1-any.pkg.tar.zst
packaging/site-build.sh  Builds one family (deb|rpm|arch) of the gh-pages
                          repository site from release packages
packaging/site-index.html Template for the site's index page
packaging/release-assets.sh Creates stable aliases and SHA256SUMS
.github/workflows/ci.yml Continuous integration and package smoke tests
.github/workflows/release.yml Manually triggered verified release
docs/specs/               Design specifications
docs/plans/               Implementation plans
Makefile                 Test, check, install, uninstall, package targets
```

## Commands

```sh
make check                              # syntax checks + tests
make install PREFIX=/usr/local          # source install
make uninstall PREFIX=/usr/local        # source uninstall
make package-deb VERSION=0.3.3          # build dist/opensst_0.3.3_all.deb
make package-rpm VERSION=0.3.3          # build dist/opensst-0.3.3-1.noarch.rpm
make package-arch VERSION=0.3.3         # build dist/opensst-0.3.3-1-any.pkg.tar.zst
bash tests/run.bash                     # tests only
```

Tests must run without root, without network access, and without a real remote
host. The fake SSH fixture is the only SSH executable tests may reach.

## Safety invariants

- Never replay `kill` or arbitrary remote commands.
- Only an idempotent `open` may reconnect: only after SSH status 255 and a
  session lasting at least 30 seconds; retries wait 2 seconds; a fast initial
  255 is returned without retry.
- Never weaken project-name validation. Names must match
  `[A-Za-z0-9][A-Za-z0-9_-]*`.
- Never accept positional arguments after the SSH destination, because SSH
  would execute them remotely.
- The operation owns terminal allocation: reject user-supplied `-t`/`-T` so
  `open` always uses a PTY and `list`/`kill` never do.
- Never bypass effective `RemoteCommand` validation. It must resolve to
  `none`; an unresolvable configuration fails closed.
- Keep `kill` targeted with `=<project>` and never support wildcards or batch
  deletion.
- Do not use `eval` for SSH argument handling.
- Keep the runtime independent of Omarchy, Ghostty, Python, Mosh, autossh,
  systemd, and local tmux.
- `open` passes the local TERM through its PTY. Before `exec tmux`, probe the
  remote entry with `infocmp` and fall back to the first available of
  `xterm-256color`, `xterm`, `screen`, `vt100`, announcing the change on
  stderr. Never change TERM without a successful probe: no `infocmp` or no
  usable candidate preserves the original behavior. `list`/`kill` never probe.
- `open` must chain `set-option detach-on-destroy on` onto the project's
  `new-session` command. Without it, tmux's default `detach-on-destroy off`
  keeps the SSH client attached to an unrelated surviving session after the
  project session exits. The option is session-scoped only; never set it
  globally and never change the host's other sessions. tmux older than 3.2
  degrades gracefully to the default behavior.
- Keep the remote command on one line; connection logs and tests assume one
  line per SSH invocation.
- Keep tests independent of real hosts and of Omarchy shell functions.

## Update safety invariants

- `sst update` is explicit only. No other command checks for updates, and
  nothing updates in the background or without confirmation/`--yes`.
- `SST_VERSION` in `bin/sst` is the single embedded version. It must equal the
  Release workflow input; a mismatch must fail before tests or packaging.
- Detect the installation method by package ownership, never by host
  distribution. Refuse a foreign package owner, multiple owners, an unowned
  `/usr/bin/sst`, and Git-tracked source files.
- Never overwrite a package-owned `/usr/bin/sst` directly. DEB, RPM, and
  pacman updates must go through their package managers.
- Never weaken checksum verification: download `SHA256SUMS` and the asset from
  the same hard-coded `releases/latest/download` base, require exactly one
  matching entry, and verify `sha256sum` before installing or executing.
- Source replacement must be atomic, preserve mode `0755`, keep a backup, and
  restore it if `<target> --version` fails.
- No implicit privilege escalation beyond invoking `sudo` after confirmation
  for a system path. A declined confirmation exits 0 without writing.
- Never claim signatures or publisher authentication. The checksums are
  integrity only; the trust root is the GitHub release channel.
- Updates must never downgrade; a latest release older than the installed
  version exits 0 without changing files.
- All update tests stay offline: fake `curl`/`wget`, fake package tools, fake
  `sudo`, and temporary directories only.

## Installer safety invariants

- `install.sh` is self-contained and safe to pipe into `bash`; it must not read
  adjacent files or require a checkout.
- Detect the method by available tools in this order: pacman, apt-get/dpkg,
  dnf/yum/rpm, then the raw source fallback.
- Default to `releases/latest/download`; a pinned `--version` uses
  `releases/download/v<version>`. Never query the GitHub API.
- Download only over HTTPS, verify exactly one `SHA256SUMS` entry, and refuse
  to install on mismatch or a missing checksum tool.
- Package installs go through `pacman -U`, `apt-get`/`dpkg`, or
  `dnf`/`yum`/`rpm`. Never write `/usr/bin/sst` directly.
- The source fallback installs atomically under `<prefix>/bin/sst`, keeps a
  backup, and restores it if the post-install `--version` check fails.
- Invoke `sudo` only for the install step; never for downloads or checksum
  verification. A writable `--prefix` must not use sudo.
- `--prefix` applies only to the source fallback; combining it with a detected
  package manager is a usage error.
- Installer tests stay offline and use fake downloaders, package managers, and
  sudo.

## Packaging rules

- Package name: `opensst`.
- Packaged command: `/usr/bin/sst` for DEB, RPM, and pacman.
- Source installation: `$(PREFIX)/bin/sst`, default `/usr/local/bin/sst`.
- DEB: `Architecture: all`; dependencies `bash`, `openssh-client`, `curl`.
- RPM: `BuildArch: noarch`; dependencies `bash`, `openssh-clients`, `curl`.
- pacman: `arch=('any')`; dependencies `bash`, `openssh`, `curl`.
- tmux is intentionally not a local package dependency; it belongs on the
  remote host.
- Do not host any package repository outside GitHub. The only hosting
  surfaces are GitHub Release assets (with `SHA256SUMS`) and the static
  `gh-pages` branch of this repository (the signed apt/dnf/pacman
  repositories — the recommended install and upgrade channel;
  `install.sh` and the release assets are the fallback for systems
  without those package managers). No external hosts, no
  mirrors. The `gh-pages` site is latest-only, published as a single orphan
  commit per release, and its package files are byte-identical to that
  release's assets. All three repositories are signed with the project
  release key: the public half is committed at `packaging/opensst.asc` and
  published at the site root as `opensst.asc`; the private half exists only
  in the `RELEASE_SIGNING_KEY` Actions secret. CI never reads the secret —
  its smoke tests sign with ephemeral keys and consume with verification
  enabled (apt `signed-by`, dnf `gpgcheck=1` with `gpgkey`, pacman
  `SigLevel = Required`), asserting consumption is warning-free. The rpm
  family build fails closed when `SST_SIGNING_KEY` is set but the rpm is
  unsigned. The key never expires; rotation is a deliberate manual event.
- `packaging/site-build.sh` rebuilds one family's site section from
  that release's package artifacts. The pacman database is a regular
  file named `opensst.db` with exactly one entry (repo-add cannot
  accumulate versions); pacman signatures are binary detached `.sig`
  files, never armored (repo-add refuses armored package signatures and
  pacman's key-id extraction cannot parse them), and the package
  signature is embedded base64 in the db's `%PGPSIG%` via
  `repo-add --include-sigs`; RPM repodata compression is pinned to
  gzip.
  `install.sh` never modifies system package-manager configuration.
- Do not add automatic privilege escalation to Makefile targets.
- Keep DEB, RPM, and pacman paths aligned at `/usr/bin/sst`.
- Every release publishes stable aliases (`sst`, `install.sh`, `opensst.deb`,
  `opensst.rpm`, `opensst.pkg.tar.zst`, `SHA256SUMS`) next to the versioned
  assets. Stable aliases are the update and install contract; do not rename
  them.
- `install.sh` is archived in `SHA256SUMS` alongside the package assets.
- Release versions must be stable `MAJOR.MINOR.PATCH`; package builders reject
  an argument that differs from `SST_VERSION`.

## Continuous integration

`.github/workflows/ci.yml` runs on pushes and pull requests with read-only
repository permissions. It runs `make check`, builds a DEB and installs it on
Ubuntu, builds an RPM and installs it in a clean Fedora container, builds an
Arch package in an `archlinux:latest` container as a non-root user and installs
it with `pacman -U`, verifies `sst --help` and `sst --version`, and uploads
package artifacts for inspection. Each package job also generates an
ephemeral signing key, builds its family's signed repository site section,
and consumes it for real with verification enabled (apt with a `file://`
source and `signed-by`, dnf with `--repofrompath`, `gpgcheck=1`, and
`gpgkey`, pacman with a temporary config, `pacman-key` import, and
`SigLevel = Required`), asserting the repositories are usable and
warning-free.

## Release process

Release versions are stable `MAJOR.MINOR.PATCH` identifiers. Tags are
`v<version>`, for example `v0.2.1`. The initial version is `0.1.0`.

Releases are deliberately manual. Ordinary pushes and pull requests never
create tags or GitHub Releases.

1. Start from a clean, synchronized `main` branch.
2. Choose the exact semantic version. Bump `SST_VERSION` in `bin/sst` and keep
   it equal to the version passed to the Release workflow. Update the Version
   History table below, version-specific README examples, and version
   expectations in `tests/run.bash`.
3. Run `make check` locally; it must pass with no skips other than explicitly
   reported missing local packaging tools. Build and smoke-test the Arch
   package locally when `makepkg` is available.
4. Commit and push the release-preparation changes with **explicit**
   authorization.
5. Manually run the **Release** workflow (`workflow_dispatch`) with the exact
   version. Never invent, reuse, or move a published version.
6. Wait for validation, test, DEB smoke-test, RPM smoke-test, and Arch
   smoke-test jobs to pass, and for the `publish-site` job to rebuild the
   `gh-pages` repository site.
7. Verify the annotated `v<version>` tag, the GitHub Release notes, and the
   uploaded `sst`, `install.sh`, `opensst.deb`, `opensst.rpm`,
   `opensst.pkg.tar.zst`, versioned package assets, and `SHA256SUMS`. Verify
   the stable aliases match the versioned files, that
   `releases/latest/download/install.sh` is reachable, and that `sst --version`
   reports the release version. Verify the gh-pages site serves the new
   version's repositories (after the Pages deploy settles).
8. When appropriate, verify installation and a real `sst update` from the
   published assets.

The workflow is idempotent: an existing tag is reused only when it points to
the selected commit, and an existing Release is left unchanged. A tag at a
different commit is a hard failure. Never delete or replace a published
Release to bypass a failure; investigate and release a new patch version.
The `publish-site` job runs after `release` and force-pushes the `gh-pages`
branch as one orphan commit per release (latest-only, no history growth) —
the site never advertises a version whose Release failed to publish. It
downloads the published Release assets with `gh release download` (verifying
them against `SHA256SUMS` first) instead of build artifacts, so a repair
re-dispatch rebuilds from the exact published bytes. A failed
site publish is repaired by re-dispatching the same version: the workflow
rebuilds and force-pushes; no published Release is touched. Pages activation
(a one-time manual maintainer step: Settings → Pages → deploy from branch
`gh-pages`, root, performed before the first site release) is never done by
the workflow; it never changes repository settings.
Versioning, commits, tags, pushes, package publication, GitHub Release
creation, and repository metadata changes each require explicit maintainer
authorization.

### Release key maintenance

The signing key is generated once by the maintainer: a signing-only,
passphrase-less Ed25519 key that never expires (rotation is a deliberate
manual event — a silently expired key would break all three repositories).
The private key is uploaded as the `RELEASE_SIGNING_KEY` Actions secret and
exists nowhere else; the public key is committed at
`packaging/opensst.asc` and published at the site root. Every release
package job starts with a guard step that fails closed when the secret's
fingerprint does not match `packaging/opensst.asc`. Rotation is: revoke the
old key (the revocation certificate is generated at key creation and stored
offline by the maintainer, never committed), generate a new key, update
`packaging/opensst.asc` and the fingerprint in this file, set the new
secret, and release a new version. The full fingerprint:
`EDE873CBCA824BF5EBB947F56B65567AE1D2B46E`.

## Version History

| Version | Date | Changes |
|---------|------|---------|
| 0.3.3 | 2026-12-08 | `open` sets the session-scoped `detach-on-destroy on` on the project session: exiting the session (for example with `exit` or Ctrl+D in the last window) now detaches the client and ends the SSH connection instead of switching to another surviving session on the host. The host's global tmux configuration and other sessions are untouched; tmux older than 3.2 keeps its previous behavior. |
| 0.3.2 | 2026-11-29 | Copy-pasteable install instructions everywhere: the concrete release-key fingerprint in the pacman `lsign-key` command (the `<fingerprint>` placeholder broke pasted shells), and tee/heredoc-based repository configuration for apt, dnf, and pacman on both the README and the repository site. |
| 0.3.1 | 2026-11-29 | Fixed `sst update` failing to read the pacman asset version in non-English locales (pacman localizes `pacman -Qip` field labels; the call now pins `LC_ALL=C`), and the README now recommends the signed package repositories as the primary installation method with `install.sh` as the fallback. |
| 0.3.0 | 2026-11-28 | Added the gh-pages package-repository site (latest-only, single orphan commit per release) serving apt/dnf/pacman upgrade repositories, with per-family consumption smoke tests in CI and `packaging/site-build.sh`, and signed repositories with a project release key (apt `InRelease`, dnf embedded rpm signature and `gpgkey`, pacman `SigLevel = Required`). |
| 0.2.1 | 2026-11-25 | `open` probes remote terminfo with `infocmp` and falls back to a supported TERM when the local one is missing remotely (for example `xterm-ghostty`), with offline tests and README terminal-compatibility notes. |
| 0.2.0 | 2026-11-25 | Add `install.sh` as a release asset with latest/pinned installs, package-manager detection, SHA-256 verification, and a source fallback. README now documents install.sh as the only installation method. |
| 0.1.0 | 2026-11-25 | Initial CLI: open/list/kill, reconnect, explicit `sst update` for source/DEB/RPM/pacman installs, source install, DEB/RPM/Arch packages, CI and manual release workflow. |

## Documentation rules

Update README.md, this file, and tests when CLI behavior, installation,
packaging, or project structure changes. Keep `/usr/local/bin` (source) and
`/usr/bin/sst` (packages) documented consistently, and keep the command-name
conflict with Serverless SST visible to users.
