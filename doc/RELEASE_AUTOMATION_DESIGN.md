# Release automation design: version bumping, cutting, tagging, publishing

Status: implemented 2026-09-22 (§8 lists the files). Builds on the mechanism that already exists
(`release:stage` → `release:manifest` → `release:check` / `release:verify` →
`release:archive` → `release:sums`, `.github/workflows/release.yml`,
`release/LAYOUT.md`, `doc/RELEASE_RUNNER.md`). Nothing here replaces those
steps; the design adds the missing front half (deciding the version and cutting
the release) and closes the gaps listed in §9.

## 1. Goals and non-goals

Goals:

- The version number is never typed by hand. It is derived from the commits
  merged since the last release and written to every place that carries it in
  one atomic change.
- A release is a reviewable pull request first and a tag second: the ruleset
  gates it exactly like any other change, and the tag is created only from the
  merge commit of that PR.
- Every artifact that leaves CI is traceable to one tag, one manifest and one
  `SHA256SUMS`, and the draft release is still published by a human.
- Pre-releases stay possible on demand without tags and without touching the
  version files.

Non-goals: signing/attestation beyond what §7 schedules as a follow-up and
a release cadence policy (when to cut is a human decision, the mechanism
only makes it cheap). The CLI unit ships its existing runtime set as defined
by `release/LAYOUT.md`; AgentCore's runtime set is described in §2b.

## 2. Version model

- SemVer `MAJOR.MINOR.PATCH`. `build.zig.zon` `.version` is the repository
  authority; `packages/base/src/version.zig` `semver` is the single in-source mirror and
  `scripts/eval/runtime_arm_smoke.py --expected-version` already fails
  `zig build test` when the two disagree. The design keeps both files and has
  the cut script edit them together.
- Between releases `main` carries the **next** version with the `-dev`
  pre-release part (`0.2.0-dev`); `--version` and the manifest append
  `+<commit12>` (and `.dirty`). A release commit drops `-dev`; the tag is the
  bare `X.Y.Z`. This is the existing #47 §6 / Q1 rule and stays.
- Bump level is computed from the Conventional-Commit **types** of the first
  line of every commit reachable from `main` since the last tag (`git log
  <tag>..main --no-merges`). `main` takes merge commits (the repository
  convention), so PR-internal commit types are visible; a squash or rebase
  merge leaves a single non-merge commit on the first-parent line whose subject
  is still classified, and the cut lists such commits in the PR body because
  their inner types are lost (the history before the convention has several,
  e.g. `subagent: … (#111)`). Normalization: the type is
  the text before the first `(` or `:` on the first line, lowercased,
  trailing `!` noted; anything that does not parse (`merge main`, free text,
  non-Latin subjects) or is not in the table is **unknown** and contributes
  nothing. The cut PR body lists every unknown-typed commit so the reviewer can
  raise the level by hand; the script never guesses.

  | commits contain | bump | pre-1.0 (current) |
  |---|---|---|
  | `!` after the type or a `BREAKING CHANGE:` footer | major | minor |
  | `feat` | minor | minor |
  | `fix`, `perf` | patch | patch |
  | only `ci`, `test`, `tests`, `docs`, `chore`, `eval`, `review`, `scripts`, `core`, `build`, `cli`, `transport`, `picker`, `vendor`, `gate`, `merge`, unknown | none | none |

  "none" means the cut is refused unless `--force-level` is given: a release
  with no user-visible change is a human decision, not a scheduled accident.
  Pre-1.0, a breaking change bumps MINOR (SemVer §4 leaves 0.x free; the table
  is one line in the script and flips to MAJOR at 1.0.0).
- Two candidates, the larger wins: `bump(last tag)` and the `-dev` version on
  `main` with `-dev` dropped. `main` at `0.2.0-dev` with only fixes since
  `0.1.0` still cuts `0.2.0`, because the `-dev` number is a floor a
  maintainer set on purpose (stage D, or by hand when a minor is planned).
  The result is always strictly greater than the last tag (`bump(tag)` is,
  for every level, and the floor cannot pull it below); the script asserts it
  anyway. The mid-flight state (`main` carrying the bare released version
  before the reopen PR) is caught earlier by the `-dev` check in stage A.
  Between a release and the next cut, `--version` on `main` therefore shows
  the floor (`0.2.1-dev+…`), not the version the commits will eventually
  imply; that is a display of intent, not a prediction.

## 2a. AgentCore: released on its own, under its own version and tag

AgentCore is the C ABI library (`libmetask_agentcore`, `metask/agentcore.h`, the
Zig and Rust bindings, the Python wheel and the Node package), not the minimal
`kernel` package. It keeps its own SemVer and is released on its own: an
AgentCore release PR is titled `release(agentcore): X.Y.Z`, stage B tags its
merge commit `agentcore-vX.Y.Z`, and `release.yml` on that tag builds and drafts
AgentCore's deliverables and nothing else. A main-project release (`X.Y.Z`)
carries the CLI units and none of AgentCore's deliverables; the units are built
from the same tree and state the ABI revision of that tree. Either product can
be cut while the other stays at `-dev`. The rules, each enforced by the code
named here and tested in `scripts/tests/test_agentcore_release.py`:

| Rule | Enforced by |
|---|---|
| `sdk/VERSION` is the authority: `X.Y.Z-dev` between releases, `X.Y.Z` on a release commit, nothing else | `agentcore_contract.parse`; `packageVersion` in `scripts/agentcore_manifest.zig` |
| Every package follows it (`0.13.0` everywhere; `0.13.0.dev0` and `0.13.0-dev.0` between releases) | `set_sdk_version`, `package_version_findings` in the version state gate |
| A bare `sdk/VERSION` is legal only at its `agentcore-vX.Y.Z` tag or on its release PR, apart from the main project's version | `check_version_state.check` (one `Product` per version file) |
| A formal deliverable has no development version or commit hash | `enforce_channel` (a `-dev` bundle on an `agentcore-v` tag), `verify_package_inputs` (`--release`), `verify_dist` (asset names, manifests, metadata) |
| A stable AgentCore archive is built only at the tag the ledger names for its version | `enforce_channel` (`agentcore_tag` from `collect_git_facts`) |
| Library, header, bindings, manifest and package metadata are one release | `check_bundle_contents` at the archive; `verify_package_inputs` for the wheel and `sdk/node/scripts/verify_bundle.js` for the Node package; `verify_dist` reads them all back |
| An AgentCore release carries only AgentCore; a main-project release carries none of it | `verify_dist` and `verify_main_dist` (`verify-dist --product`) |
| An ABI revision is mapped explicitly to release versions | the ledger; `abi_revision` compares the five mirrors; `validated` (a revision never falls, and moving it needs at least a minor) |
| The same version is the same bytes | input digest per version (`apply_cut`, `validated`); `check_published` against every published `SHA256SUMS` |
| Unchanged AgentCore is not released again | `plan_cut` and `apply_cut` refuse a cut whose input digest is the latest release's |
| Release notes name it, its changes and its migration | `release_notes.agentcore_notes`, and `apply_cut` refuses a moved revision with no `### Migration` |

**The ledger.** `sdk/agentcore-releases.json` is generated by the AgentCore cut and
only grows (`is_prefix_of` compares it with the ledger at the last tag of each
product). One entry per AgentCore release:

```json
{"version": "0.19.0", "abi_version": 1, "abi_revision": 29,
 "input_digest": "<sha256>", "tag": "agentcore-v0.19.0"}
```

`tag` is the tag that built the release. AgentCore 0.13.0 to 0.18.0 were released
with the main project before AgentCore had tags of its own; their entries name
that main-project tag (`0.10.0` … `0.15.0`), and every later entry names its own
`agentcore-vX.Y.Z`. The ledger at a tag older than this layout
(`metacodes.agentcore-releases/v1`, a one-element `main_releases`) reads as the
same entries, so the append-only check spans the change. This is the explicit
mapping from the ABI revision, which identifies the binary contract, to release
versions. A revision may span several versions; a version has one revision.

**A later ABI bump needs nothing here.** The revision is read from
`sdk/zig/types.zig` when it is needed and never pinned in these scripts. On `main`
a bump only has to reach all five mirrors (`sdk/zig/types.zig`,
`sdk/metask/agentcore.h`, `sdk/rust/src/raw.rs`, `sdk/python/src/metacodes/_native.py`,
`sdk/node/index.js`), or the state gate fails. At the next AgentCore cut the level
is raised to at least minor, a `### Migration` entry is required, and the ledger
records the new mapping. It cannot be missed: `types.zig` is an input, so its
digest changes, and a later hand edit of the ledger fails `release_state_findings`.

**Selecting the version** (`plan_cut`). The first release is the `-dev` floor.
After that the input digest decides. Unchanged: nothing to release, and the cut
refuses. Changed: `max(bump(latest, level), floor)`, where the level comes from the
Conventional-Commit types of the commits touching the inputs since the tag that
built the latest release, as in §2. Pre-1.0, breaking changes and features bump
the minor and fixes the patch. New bytes may never reuse a version, so a change no
commit type explains is still a patch, and a moved ABI revision is at least a
minor. `release_cut.py --agentcore --level` raises the level.

**The input digest** (`input_digest`) covers the tracked files AgentCore is built
from: `src/`, `lib/`, `sdk/`, `vendor/ripgrep/`, `deps/`, `build.zig`,
`build.zig.zon` and the bundle and archive tools. It leaves out version lines,
`packages/base/src/version.zig`, `sdk/CHANGELOG.md`, the ledger, `sdk/README.md` and the package
tests. All of `src/` counts because the library's module root reaches nearly every
file and Zig's lazy analysis decides what is compiled only during a build. A false
"changed" costs a patch version; a false "unchanged" would keep a version over
changed code. In practice a release that touches `src/` releases AgentCore too.

**Tags.** AgentCore's tags carry a prefix, `agentcore-vX.Y.Z`, because the bare
`X.Y.Z` tags name main-project releases and overlap AgentCore's version numbers
(`0.13.0` is both). `release.yml` on a tag builds one product: `agentcore-v*`
builds and drafts AgentCore (`RELEASE_PRODUCT=agentcore`), a bare tag the CLI
(`metacodes`), and any other ref, a dry run, builds both. `install.sh` and
`metacodes update` follow GitHub's `releases/latest` to a CLI release, so an
AgentCore draft is created with `--latest=false`, and `release-latest.yml`, on
every published `agentcore-v*` release, marks the newest published bare `X.Y.Z`
release latest again: publishing AgentCore with "Set as the latest release"
left checked cannot leave installs and updates pointing at it.

**The door.** Before anything is drafted, the `publish` job runs `verify-dist
--product`. For AgentCore it reads every archive, wheel and Node package back,
compares them with each other and with the ledger, refuses anything that is not
an AgentCore deliverable, requires the wheel's `rg` and `metacodes-fs-helper` to be
executable, and compares every asset with the `SHA256SUMS` of every
published release. The job then removes the Node packages: they are the input of
the npm packages (stage C′), and neither the release nor its `SHA256SUMS` carries
them. For the main project it requires the units, each stating the
tree's ABI revision, and refuses any AgentCore deliverable.

**The runner archive.** An AgentCore release also carries, for each platform,
`agentcore-runner-X.Y.Z-<target>.tar.gz` (`.zip` on Windows): a `ReleaseSafe`
`metacodes-runner`, the build mode of the library it is released with, and its
licenses. `agentcore:runner-archive` builds it in the job that builds the
AgentCore archive, because the runner pins the digest of that job's Lean
kernel. Its `runner-manifest.json` (`metacodes.agentcore-runner/v1`) names the
version, target, source commit and ABI revision, and the bundle itself by
`agentcore.manifest_sha256`, the SHA-256 of the bundle's `manifest.json`, which
pins every file of the bundle. The door requires one archive per AgentCore
target, built from the tag's commit in a clean tree, whose `manifest_sha256` is
that of the AgentCore archive drafted beside it and whose members are exactly
the pinned ones. It is a GitHub release asset only: npm carries none of it, and
the bundle keeps the runner it ships.

**The rehearsal.** `SDK bindings` runs `agentcore_release.py rehearse` on every PR:
in a scratch worktree it finalizes AgentCore, tags it `agentcore-vX.Y.Z` locally, builds the stable archive
with the real `agentcore:archive` and `agentcore:runner-archive`, packages the wheel and
the Node package, and passes the door. It then runs `doctor --strict` twice on the
unpacked archive: with the runner the bundle ships, and through `check-runner`, which
copies the bundle, removes that runner from the copy, installs the one from the runner
archive and requires it to report the commit, build mode and ABI revision its manifest
states. Nothing is pushed. Between real releases this is the only run of the formal
path on real binaries.

## 2b. AgentCore development bundles, locks and compatibility

A consumer of AgentCore (MetaWork today, the TUI after the repository split)
builds against one AgentCore bundle that it names in a lock file. A formal
release can be locked by its version. Every other commit of `main` or of a
`release/X.Y` maintenance branch can be locked by its commit, because
`.github/workflows/agentcore-dev.yml` publishes a development bundle for it.

**What is published.** On every push to `main` or to a `release/X.Y`
maintenance branch (not the `release/X.Y.Z` branch of a release PR), one job per
PR CI platform runs `zig build agentcore:archive -Doptimize=ReleaseSafe` for
`x86_64-linux-gnu` (`ubuntu-latest`), `aarch64-macos` (`macos-latest`) and
`x86_64-windows-msvc` (`windows-latest`; the Windows ABI the SDK release ships). The
archive is the one a release builds, with the development version
`X.Y.Z-dev+<commit12>` and `source.commit` set to the full commit:
`metask-agentcore-0.18.1-dev+4e673974a1b2-x86_64-linux-gnu.tar.gz` and its
`.sha256` sidecar. The job uploads both as the workflow artifact
`metask-agentcore-dev-<commit>-<target>`. A commit whose `sdk/VERSION` is final
is a release commit: its jobs build nothing, and it is locked by its version.

The same archive now carries `bin/metacodes-runner[.exe]`, built by the
existing runner builder from that commit with the release layout. It also
stages the existing validated TinyKG client and daemon plus provenance
receipts under `vendor/tinykg/`, and their license under `licenses/`.
Linux and Windows carry the pinned BusyBox and license from the CLI release's
existing source. Ripgrep and the filesystem helper retain their existing
locations. These files join the manifest, source-free consumer's file
contract and immutable archive. Development bundles have no separate runner
archive; `zig build agentcore:runner` stages one locally, and only a release
publishes it (§2a). The Lean governance checkers remain separate optional
executables for AgentCore hosts. Native runner behavior must be verified
with the bundle outside the source tree as part of the producing change.
The input digest includes `vendor/tinykg/`, `vendor/busybox/` and their
staging scripts, so changing a shipped runtime cannot silently reuse the
previous AgentCore version and archive.

**Where, and for how long.** Workflow artifacts of this public repository: no
new secret, package registry or organization setting. An artifact cannot be
changed after upload, and the lock's SHA-256 pins the archive, so a rerun that
produced other bytes is never taken for the locked one. Artifacts are kept 90
days (`retention-days: 90`, the repository's maximum). A consumer that needs
the same AgentCore for longer moves its lock to a formal version.

**Credentials.** Anyone can list a public repository's artifacts, but GitHub
serves an artifact's archive only to an authenticated request; any GitHub token
is enough, and no extra permission on `metask-ai/metacodes` is needed. A
developer's `gh auth login` works, and so does the default `GITHUB_TOKEN` of
another repository's workflow, passed as `GH_TOKEN`, with no secret to create.
Verified from `metask-ai/metawork` on 2026-12-02: its `GITHUB_TOKEN` received
the archive (HTTP 302 to the file), and `lock --commit` and `fetch-bundle` for
`x86_64-linux-gnu` passed there; an unauthenticated request gets HTTP 401.

```yaml
- env:
    GH_TOKEN: ${{ github.token }}
  run: python3 metacodes/scripts/agentcore_release.py --repo-root metacodes fetch-bundle --lock agentcore.lock.json --out "$RUNNER_TEMP/agentcore"
```

A formal version is a release asset and downloads the same way.

**The lock entry.** One JSON object per platform, the shape `parse_lock` in
`scripts/agentcore_release.py` accepts and nothing else:

```json
{
  "schema": "metacodes.agentcore-lock/v1",
  "repository": "metask-ai/metacodes",
  "commit": "<40-hex commit>",
  "target": "x86_64-linux-gnu",
  "abi_revision": 29,
  "sha256": "<SHA-256 of the archive>"
}
```

A formal release has `"version": "X.Y.Z"` in place of `commit`.

**Commands.** From a checkout of this repository's `main` (a consumer's CI can
check out `scripts/` and `sdk/agentcore-releases.json` sparsely; Python 3.9,
stdlib and `gh`). The commands work for any commit, so the newest `main` is
the one to run:

```sh
# the entry for a published commit or version (downloads and verifies it)
python3 scripts/agentcore_release.py lock --commit <commit> --target x86_64-linux-gnu
python3 scripts/agentcore_release.py lock --version 0.18.0 --target aarch64-macos
# download the locked bundle, verify it, unpack it; optionally link the consumer fixture
python3 scripts/agentcore_release.py fetch-bundle --lock agentcore.lock.json --out <dir> [--link-consumer]
```

`fetch-bundle` finds the `agentcore-dev.yml` runs of the commit (or the
release that built the version, from the ledger), downloads the archive and
accepts it only when its SHA-256 is the locked one. It then refuses the bundle
unless its manifest names the locked target, ABI revision and commit (or
version) and a clean tree, its library, header, bindings and documents agree
(`check_bundle_contents`), it holds no member the manifest does not list, and
every unpacked file has the digest the manifest pins (`release_archive.load_bundle`).
It prints the unpacked bundle root, `<dir>/metask-agentcore-<version>-<target>`.
`--link-consumer` then builds `tests/agentcore_artifact_consumer`'s `link` step
(the source-free Zig, C and C++ link probes) against that root with the
manifest's target, optimize mode and strip setting.

**Proved on every push.** After the upload, each job checks out `main`'s
`scripts/` (so a maintenance branch cut from an old tag runs the current
commands) and with them writes the lock entry of the archive it built
(`lock --archive`, also shown in the job summary) and runs
`fetch-bundle --link-consumer` against the pushed commit's own consumer fixture: the published artifact is fetched over
the same path a consumer uses, verified against the bytes built a step earlier,
and linked. GitHub lists a just-finalized artifact a few seconds late, so this
step passes `--wait-published 60`: while nothing is listed, or a listed artifact
will not download yet, it asks again with backoff (2, 4, 8, 16, 30 s); other
bytes than the locked ones still fail at once. Consumers keep the default of no
waiting. Tests: `LockedBundleTest` and `DevelopmentWorkflowTest` in
`scripts/tests/test_agentcore_release.py`.

**CI usage.** Three jobs per push, no PR CI job added. Each restores the Zig
cache main's nightly run saved for the job that already builds this bundle
(`sdk-run` on Linux and macOS from `SDK bindings`, `agentcore-gate-run` on
Windows from `AgentCore Windows`), saves none, and runs no test suite. Measured
on run 46824072519 (2026-12-02, commit `18a54a77`):

| Job | Job time | `agentcore:archive` | Fetch back and link |
|---|---|---|---|
| Linux x86_64 | 2 min 38 s | 2 min 13 s | 7 s |
| macOS ARM64 | 3 min 43 s | 2 min 58 s | 4 s |
| Windows x86_64 | 9 min 53 s | 9 min 3 s | 8 s |

About 16 runner minutes per push. At about 27 merges a day that is 81 jobs and
about 7 runner hours a day on GitHub-hosted runners, which are free for a public
repository. A merge holds at most three of the organization's 60 concurrent
jobs, for under ten minutes, and one of the five hosted macOS jobs an
organization runs at once. The artifacts add about 32 MB per push (12 MB Linux,
9.5 MB macOS, 10.4 MB Windows), about 77 GB held at any time over 90 days.

**Why the PR's own build is not reused.** A bundle records its source commit in
its version and manifest, and the squash commit a PR becomes does not exist
while the PR's CI runs; PR CI builds a bundle only on Linux and macOS and only
when the change can affect the SDK. What is reused is the Zig cache.

**Compatibility rules**, and what enforces each:

| Rule | Enforced by |
|---|---|
| A patch version keeps the ABI revision, so a consumer upgrades by changing only its lock | `contract.validated` refuses a ledger in which the revision moves without at least a minor (`LedgerTest.test_refusals`, `AbiBumpTest.test_the_cut_records_the_new_mapping_and_needs_migration`); `plan_cut` raises a moved revision to at least a minor |
| A minor version may move the ABI revision and then carries migration notes | `apply_cut` refuses a moved revision without a `sdk/changelog.d/*.migration.md` fragment, folds it into `### Migration` in `sdk/CHANGELOG.md`, and the release notes print it (`AbiBumpTest.test_the_cut_records_the_new_mapping_and_needs_migration`, `NotesTest`) |
| While ABI v1 is experimental a consumer matches exactly: the bundle by SHA-256, the revision by equality | `fetch-bundle` (`LockedBundleTest`); at load time the Zig, Rust, Python and Node bindings refuse a library whose revision differs from theirs. A C or C++ consumer must call `metask_agentcore_api_v1_is_compatible` itself: nothing enforces that it does |
| Every commit of `main` and of `release/X.Y` has a lockable bundle | `agentcore-dev.yml` (`DevelopmentWorkflowTest`) |
| A `release/X.Y` branch takes fixes and publishes their bundles | `release_cut.py --maintenance X.Y` reopens it at the next patch `-dev` with `agentcore-dev.yml` (`MaintenanceLineTest`) |
| A patch on `release/X.Y` keeps that line's ABI revision | Not enforced before the split: the version state gate checks that the five mirrors agree, not that they equal the line's. A consumer's own revision check (MetaWork's `supportedAbiRevision`) catches a moved one when it updates its lock, and the cut that releases the patch refuses it (`validated`) |
| When to open or end a maintenance line, and its formal patch release (§4) | Not automated: a maintainer follows §4 |
| AgentCore's own tags | `release-tag.yml` tags a merged `release(agentcore): X.Y.Z` PR `agentcore-vX.Y.Z`; the ledger names each release's tag (§2a) |

**Tags after the split.** The kernel repository keeps this repository's history
and its `agentcore-vX.Y.Z` tags (§2a). Its maintenance branches are `release/X.Y`
with AgentCore's `X.Y`.

## 3. Pipeline: four stages, two of them already exist

```
A cut ──▶ release PR ──(human merges)──▶ B tag ──▶ C build+draft ──(human publishes)──▶ D reopen dev
   release_cut.py (maintainer)   release-tag.yml      release.yml (dispatched by B,     release_cut.py --reopen
                                 (push to main)        or a hand-pushed tag)            (maintainer)
```

### Stage A — cut (`scripts/release_cut.py`, run by a maintainer)

A maintainer runs `python3 scripts/release_cut.py [--level auto|patch|minor|
major] [--dry-run]` on an up-to-date `main` checkout; the script ends by
running `gh pr create` under the maintainer's own `gh` login. It is **not** a
workflow on purpose: a pull request created (or a branch pushed) with the
repository's `GITHUB_TOKEN` does not trigger `pull_request` workflows (GitHub's
recursion guard), so a bot-opened release PR would sit at "required checks
missing" forever. A GitHub App installation token would lift that limit; it is
not worth a stored credential for a command a maintainer runs a few times a
month. The script (Python 3.9, stdlib only, tested under `scripts/tests/`):

1. Refuses unless `build.zig.zon` on `main` carries `-dev` (otherwise a
   release is mid-flight: "reopen first"). `git describe --tags --abbrev=0` →
   last tag; `git log <tag>..HEAD --format=%s%n%b --no-merges` → bump level per
   §2; version = the larger of bump(last tag) and the `-dev` floor, and
   strictly greater than the last tag.
2. Rewrites, in one commit on branch `release/<version>`:
   - `build.zig.zon` `.version = "<version>"`, `packages/base/src/version.zig`
     `pub const semver = "<version>";`
   - `CHANGELOG.md`: collects `changelog.d/*.md` fragments (skipping
     `README.md`), orders categories `Security`, `Added`, `Changed`,
     `Deprecated`, `Removed`, `Fixed` (sorted by filename within each
     category), writes `## <version> — <UTC date>` below an empty
     `## Unreleased`, and removes the consumed fragments. The parser fails
     closed: exactly one `## Unreleased` heading and it must be empty, at
     least one valid fragment, no existing `## <version>` heading, valid
     lowercase fragment filenames with allowed category suffixes, UTF-8 LF
     bodies starting with `- ` and no heading lines, no symlinks or
     subdirectories; anything else refuses the cut.
   - `evals/plugin-v1/protocol.json` implementation fingerprint via
     `python3 scripts/eval/plugin_release_gate.py
     --refresh-implementation-fingerprint` (last, as always).
3. Pushes branch `release/<version>` (`--force-with-lease`: the branch is
   generated, re-running the cut after more merges simply regenerates it) and
   opens the PR with title `release: <version>` and label `release`. The body
   is the new changelog section plus the bump derivation (which commits drove
   the level, which are unknown-typed, which have no changelog line) so a
   reviewer can dispute the level, not just the diff. GitHub refuses a body
   over 65,536 characters (0.2.0's section alone was 90,841), so a longer body
   shows a pointer to the section's `CHANGELOG.md` diff instead, and if the
   derivation lists are still too long, each keeps its first entries and says
   how many it left out. The size is checked in UTF-8 bytes, which never
   undercount GitHub's characters, before anything is pushed. Every external command
   is an argv list (`subprocess.run([...])`, no shell), the body goes through
   `--body-file`, and repository, base and head are fixed arguments, so commit
   subjects and changelog text can never become flags or commands.

AgentCore is cut the same way and on its own (§2a): `python3
scripts/release_cut.py --agentcore [--level ...] [--dry-run]` refuses unless
`sdk/VERSION` carries `-dev` and AgentCore's inputs changed since its latest
release, then rewrites `sdk/VERSION`, `sdk/python/pyproject.toml`,
`sdk/python/src/metacodes/__init__.py`, `sdk/node/package.json`,
`sdk/agentcore-releases.json`, `sdk/CHANGELOG.md` (deleting consumed
`sdk/changelog.d/*.md` fragments) and the fingerprint on
branch `release/agentcore-<version>`, and opens `release(agentcore): <version>`
with the `release` label. The main project's version files are left alone, as the
main-project cut leaves AgentCore's alone. One release PR is in flight at a time.

The PR is gated by the ordinary ruleset (five required checks; the branch
need not be up to date). Its merge commit carries the bare version before any tag exists, which
the existing chain refuses (`release:manifest` stable channel needs `git
describe --exact-match`); CI therefore runs `check_version_state.py
--rehearse` first, which on a `release/<version>` head (and on main's own run
of the release merge commit) tags HEAD **locally, never pushed**, so
`release:verify` / `release:archive` exercise the candidate exactly as the
tag build will. Re-running the cut updates the open release PR in place; a
second, different release PR is refused (one cut in flight), and a branch that
already went through a merged PR is refused (a version is released once). The
script also requires `main` to equal freshly fetched `origin/main`. Merging
the PR is the human decision that a release happens. A release PR that adds
nothing but the generated bump to a base whose full CI passed takes the CI
fast path below instead of the suites.

### Stage B — tag (`release-tag.yml`)

`on: push: branches: [main]`. The workflow first ran on
`pull_request_target: closed`; since 2026-12-02 GitHub blocks that event on
public repositories unless an Actions event policy allows it, and every run
ended in `startup_failure` (META-374). A push run executes the workflow file
at the pushed commit, which is `main` itself, so a PR that edits
`release-tag.yml` still cannot run its own edit with the write token below
before it is reviewed and merged — the same guarantee `pull_request_target`
gave, without a repository policy exception. The job reads the PR and the
version through the API and checks out only the merge commit of an AgentCore
release (below). It has `permissions: contents: write, actions: write,
pull-requests: write` (tag creation, `workflow_dispatch`, the commit-to-PR
lookup and the comment on a stale AgentCore release; nothing else) and `GH_TOKEN: ${{ github.token }}` in
`env`. Every push to `main` starts the job: no commit message is a reliable
filter, because a release PR rebase-merged after a review fix ends on that
fix's commit (`docs: correct release notes`). The job lists
`repos/{owner}/{repo}/commits/<pushed sha>/pulls` and keeps the PRs merged
with `merge_commit_sha` equal to the pushed commit (for a rebase merge,
GitHub's last rebased commit). Only while there is none, which is how the
index lagging the push looks, it asks again, three tries ten seconds apart;
an ordinary merge finds its own PR at once and ends there. It continues only
for a merged PR that also has base `main`, the `release`
label, `head.repo.full_name == github.repository`, and the title
`release: <version>` where `<version>` equals `.version` in `build.zig.zon`
fetched with `gh api
repos/{owner}/{repo}/contents/build.zig.zon?ref=<merge commit>` and carries no
`-dev` (tag `<version>`), or `release(agentcore): <version>` where `<version>`
equals `sdk/VERSION` at the merge commit (tag `agentcore-v<version>`). Anything else ends the job green with "nothing to tag". The tag is
created through the git-data API at that merge commit. If the tag already
exists it must peel to that same SHA (a hand-made tag at the right commit is
fine); a tag at another commit **fails the job** with both SHAs in the log, it
is never silently accepted. A merge made with a workflow's own `GITHUB_TOKEN`
fires no push run (recursion guard); release PRs are merged by a maintainer.

**A stale AgentCore release is tagged but not built.** The release PR's CI
takes about 30 minutes, and nothing makes the PR catch up with `main` before
it merges, so a merge in between can change the AgentCore inputs: 0.19.0
merged with #1169 inside, was tagged, and its build was cancelled by hand.
After tagging `agentcore-vX.Y.Z` the job checks out the merge commit and runs
`agentcore_release.py release-check --version X.Y.Z`, which recomputes the
input digest and compares it, the version and the ABI revision with the
ledger entry. On a mismatch it comments on the PR and fails before starting
`release.yml`. The tag stays, because the AgentCore reopen
(`release_cut.py --agentcore --reopen`) requires the released version's tag;
the version is not released and the next cut takes the following one.

**`agentcore-release-base.yml` says so before the merge.** On every push to
`main` it lists the open PRs from this repository with the `release` label and
a `release(agentcore): X.Y.Z` title, merges each head into the pushed commit
in a scratch worktree (a blobless full clone, so the merge base is present),
and runs the same `release-check` against the merge with the scripts of
`main`, never the PR's. It sets the commit status `agentcore-release-base` on
the PR head, `success` or `failure`, and on the first failure for that head
comments with the findings: close the PR and cut again from the new `main`
without waiting for CI. A conflict with `main` is a failure too. The status is
not a required check; it does not change the branch rules.

A tag created with `GITHUB_TOKEN` does not fire `release.yml`'s `push: tags`
trigger (recursion guard), so the job then starts stage C explicitly:
`gh workflow run release.yml --ref <tag> -f tag=<tag> -f dry_run=false`.
`workflow_dispatch` is the documented exception to the guard, the run uses the
workflow file **at the tag** (the file must also exist on the default branch),
and the dispatch path of `release.yml` already accepts a bare tag. Tags are
never moved; a mistaken release is followed by a new patch release, not a
re-tag.

### Stage C — build and draft (`release.yml`, extended)

Add `on: push: tags: ["[0-9]+.[0-9]+.[0-9]+", "agentcore-v[0-9]+.[0-9]+.[0-9]+"]` (the TODO in
`doc/RELEASE_RUNNER.md` "Enabling the tag trigger") for tags a maintainer
pushes by hand; stage B reaches the same workflow through `workflow_dispatch`.
The matrix, the seven-point `release:verify`, the double-archive comparison and
the `publish` job stay. `share/doc/CHANGELOG-<version>.md` is the
`## <version> — <date>` section of `CHANGELOG.md` (`## Unreleased` for an
`X.Y.Z-dev` build), cut at stage time (`build.zig` release extras, selected by
`"section": "version"` in `release/documents.json`), the same heading
`scripts/release_notes.py` reads. Two changes to `publish`:

- one event-aware pair of values replaces every `inputs.tag` use (today it
  appears in the concurrency group, both checkouts and the publish job, and is
  empty on a `push` event): `RELEASE_REF = inputs.tag || github.ref_name`,
  and `publish` runs on a tag push or on `dry_run=false`, but its first step
  refuses any ref that is not a bare `X.Y.Z` or `agentcore-vX.Y.Z` tag at HEAD (and runs
  `check_version_state.py`), so a branch or SHA ref always stops at artifacts
  (fixes gap §9.3: `release_sums.py` and `gh release create` never see a
  branch name). Tag pushes and `dry_run=false` dispatches group on
  `release-<RELEASE_REF>` with `cancel-in-progress: false`; `schedule` runs and
  `dry_run=true` rehearsals share a single `release-rehearsal` concurrency
  group with `cancel-in-progress: true`.
- reruns are safe: `gh release view <tag>` decides between `create --draft` and
  `upload --clobber` onto the existing draft, and a release a human already
  published (`isDraft == false`) is immutable to the job, which stops instead;
  because build artifacts expire after seven days, a rerun always rebuilds
  from the immutable tag rather than reusing artifacts.
- release notes come from the CHANGELOG section for that version
  (`scripts/release_notes.py <version>` prints it) instead of the fixed
  sentence; the draft is still published by a human. A section over GitHub's
  125,000-character release body stops after the last whole entry that fits
  and points to `CHANGELOG.md` at the tag and `share/doc/CHANGELOG-<version>.md`
  in every archive.

`workflow_dispatch` remains for pre-releases: `dry_run` builds a
`X.Y.Z-dev+<commit12>` bundle and uploads artifacts only. `--verify-tag` is
skipped on that path because there is no tag (today it is unconditional and
would fail).

### Stage C′ — npm packages (`release.yml` jobs `npm-stage` and `npm`)

AgentCore and the CLI also go to npm, each under its own version and under the
`@metask-labs` scope. `scripts/npm_publish.py` turns the release archives into
thirteen packages, platform packages first:

| Package | Contents | Version |
|---|---|---|
| `@metask-labs/agentcore-<os>-<cpu>` (darwin-arm64, darwin-x64, linux-x64, linux-arm64, win32-x64, win32-arm64) | the prebuilt Node addon and the matching AgentCore SDK archive under `bundle/`, with one shared library for both | AgentCore (`sdk/VERSION`) |
| `@metask-labs/agentcore` | the Node API and `resolve()` for native hosts, with exact-version platform packages in `optionalDependencies` | AgentCore |
| `@metask-labs/metacodes-<os>-<cpu>` (the same without win32-arm64) | the whole release unit under `unit/`, so the executable finds its layout as an installed archive would | main project (`build.zig.zon`) |
| `@metask-labs/metacodes` | `bin/metacodes.js`, which runs the platform package's `unit/bin/metacodes` and passes its exit status through | main project |

The AgentCore packages use the existing names and publish in the same order.
Staging matches the Node and SDK archives by release and target, verifies the
SDK payload hashes and compares the shared libraries before packing. npm
selects the platform by `os` and `cpu`, plus `libc` for glibc Linux.
The Windows release jobs build the Node packages with
the Node-API headers of the pinned `node-api-headers` package, because Node on
Windows ships none.

`npm-stage` runs on every release run, dry runs and the nightly schedule
included: it stages and packs the packages from the `archives-*` artifacts and
runs `npm publish --dry-run` on each. `npm` runs only where `publish` does,
needs both, and holds the only `id-token: write` in the workflow. It runs in
the GitHub environment `npm`, which takes no approval and admits only the
release tags (`X.Y.Z` and `agentcore-vX.Y.Z`),
and publishes with npm trusted publishing (`--provenance`, no stored token;
npm 11.5.1 or newer). It refuses any version that is not a bare `X.Y.Z` and
skips each package the registry already has at that version, so a rerun
finishes what a failed run left. `npm_publish.py stage --product` stages only
the product the tag releases: the `@metask-labs/agentcore*` packages on an
`agentcore-vX.Y.Z` tag, the `@metask-labs/metacodes*` packages on a bare tag,
and all thirteen on a dry run. The packed files are the run's `npm-packages`
artifact, kept for 7 days.

Trusted publishing is configured per package and only for a package that
exists. `python3 scripts/npm_publish.py bootstrap`, run once by a maintainer
after `npm login`, publishes and deprecates a `0.0.0-placeholder` for each name
not yet on the registry (`python3 scripts/npm_publish.py names` lists them).
Each package's Trusted Publisher is then GitHub Actions with organization
`metask-ai`, repository `metacodes`, workflow `release.yml` and environment
`npm`.

A maintainer can publish a release's packages from their own machine when the
workflow cannot, for example a release cut before its npm step worked.
`publish --manual` publishes with the maintainer's `npm login` (npm asks for its
two-factor confirmation on each package). A manual publish carries no provenance
and, like the workflow, skips what the registry already has.

AgentCore is published from the `npm-packages` artifact of the tag's
`release.yml` run, which already holds the packed files. Once it has expired, a
dry run of `release.yml` on the tag builds it again:

```sh
gh run list -R metask-ai/metacodes --workflow release.yml --branch agentcore-vX.Y.Z
gh run download <run id> -R metask-ai/metacodes --name npm-packages --dir /tmp/npm-out
python3 scripts/npm_publish.py publish --packages /tmp/npm-out --manual
```

For AgentCore 0.21.0 to 0.23.0, whose releases carry the Node packages, run
`fetch`, `stage` and `publish` of the publisher at the matching release tag.

For the CLI, `npm_publish.py fetch` downloads the release's archives with `gh`
and checks each against its `.sha256`, and `stage` packs them:

```sh
python3 scripts/npm_publish.py fetch --tag X.Y.Z --dist /tmp/npm-dist
python3 scripts/npm_publish.py stage --product metacodes --dist /tmp/npm-dist --work /tmp/npm-work --out /tmp/npm-out
python3 scripts/npm_publish.py publish --packages /tmp/npm-out --manual
```

### Stage C″ — CDN publish (`scripts/cdn_publish.py`, run by the owner)

`release.yml` stages the CloudBase bundle in the `publish` job, after `verify-dist` and `release_sums.py` and before the draft is created. `cdn_publish.py stage` checks the nine CLI archives (a `.tar.gz` and a `.tar.xz` for each macOS and Linux target, the Windows `.zip`), their `.sha256` sidecars and `SHA256SUMS`, copies `scripts/install.sh` and `scripts/install.ps1` at the tag (LF only), writes `v<version>/` (exactly 21 files) and `metacodes/latest.txt`, and uploads both as the workflow artifact `metacodes-cdn-<version>` (90 days). On every nightly `schedule` run and every `workflow_dispatch` dry run whose `product != 'agentcore'` (including pre-tag branches, `main`, commit SHAs and bare release tags), the read-only `cdn-rehearsal` job (placed after `publish` and uploading no artifact) runs `cdn_publish.py rehearse`: it copies only the nine CLI archives and sidecars into a scratch directory, runs `fetch-published-sums` and `verify-dist --product metacodes` first when the built version is a release coordinate (or normalizes `-dev+<sha12>` archive names and sidecars in scratch only), then runs `release_sums.py` and `cdn_publish.py stage` against the bare `X.Y.Z` base version. GitHub holds no cloud credential; the upload happens only on the owner's Mac.

The release job's summary prints the owner's one-line command. The owner publishes the GitHub draft first, then runs, from a metacodes checkout:

```sh
python3 scripts/cdn_publish.py publish 0.18.2 --site-repo <checkout of metacode-site>
```

Options: `--site-repo <checkout of metacode-site>` (required; there is no default path), `--dry-run` (checks and prints the plan, runs nothing), `--allow-rollback`, `--bootstrap` (accepted only when the live `latest.txt` is missing (404) or an HTML fallback page; any other fetch error still stops), `--from-release` (rebuild the bundle from the published assets when the CI artifact has expired), `--allow-site-drift` (deploy even though the live site differs from the checkout outside the markers and `data-release-notes` block). Each step fails closed:

1. **GitHub**: the Release for the tag exists, is neither a draft nor a prerelease, its tag is the version, and the tag peels to a commit.
2. **Live CDN**: `metacode.metask-ai.com/metacodes/latest.txt` is `format=1`. A version older than the live one is refused (`OlderThanLiveCdn`) unless `--allow-rollback`; the same version is an idempotent rerun.
3. **Bundle**: the artifact of a `release.yml` run on that commit (or `--from-release`). Every archive, `SHA256SUMS`, sidecar and installer must match the published Release's assets and the tag's `scripts/install.{sh,ps1}`. `latest.txt` takes the Release's UTC publish date. Its rows keep the order and keys installed versions know (`installer-sh`, `installer-ps1`, then one `.tar.gz` or `.zip` row per target) and add a `<target>-xz` row per `.tar.xz` after them; every row's URL is under the same `v<version>/` root, which is all an installed `metacodes update` reads from it.
4. **Site checkout**, before anything is uploaded: a clean git checkout with `.release/` git-ignored, whose HEAD after a read-only `git fetch origin` either equals `origin/main` or is the tip of `cdn-publish/<version>` one commit on top of `origin/main` changing only `metacodes/latest.txt` and `index.html` with the exact content this run would write (otherwise it refuses and says how to update). The `cloudbaserc.json` of the site must be the metacode app with `app.root` `.release/staging`, `outputDir` `.`, and empty `installCommand` and `buildCommand`. Only the five metacodes-owned files (`index.html`, `favicon.svg`, `metacodes/install.sh`, `metacodes/install.ps1`, `metacodes/latest.txt`) are checked and staged; legacy MetaCode files and the root `install.sh` / `install.ps1` are never compared or deployed, so their live copies stay untouched (`tcb app deploy` overwrites staged paths without deleting unstaged remote files). The four non-`latest.txt` metacodes-owned files must equal the live site, file by file, with the three `data-release` markers and the `data-release-notes` element (and its contents) of `index.html` masked; any other difference refuses unless `--allow-site-drift`. When a change is needed, no `cdn-publish/<version>` branch may already exist.
5. **Phase 1, CDN downloads**: `npx -y -p @cloudbase/cli@3.8.3 tcb hosting deploy` uploads `v<version>/` to `downloads/metacodes/v<version>`. Every file is then read back from `downloads.metask-ai.com` and must match the bundle's SHA-256, whatever its first byte (`install.ps1` starts with `<#`). A file that does not is fetched again, up to three tries five seconds apart while the CDN cache refreshes; a mismatch that remains stops here, before `latest.txt` is touched, and the error calls the body an HTML page when it starts with `<`.
6. **Phase 2, `latest.txt` last**: `metacodes/latest.txt` and the `data-release` version, date and link markers of `index.html` are committed on a new local branch `cdn-publish/<version>` (`data-release-notes` is left alone; the Chinese 本次更新 text is written by a person). The five metacodes-owned files are staged under `.release/staging` and deployed with `tcb --config-file <site>/cloudbaserc.json app deploy --cwd . --force --yes`. The live `latest.txt`, homepage and installers are then checked, three tries five seconds apart, each request with a `?t=` cache-busting parameter; each live installer must match the site checkout's `metacodes/` copy byte for byte, and one that does not is called an HTML page in the error when it starts with `<`.

The script never pushes the site repository. It prints the next steps: push `cdn-publish/<version>`, open the PR to `shuzuan-org/metacode-site`, write the 本次更新 text, and after the site PR merges pull `main` and run `publish <version>` again to put the summary live. A rerun after any failure is safe with the same command: if a previous run already committed `cdn-publish/<version>` on top of `origin/main` before failing to deploy, the rerun accepts that exact commit without making a second commit and overwrites the uploads with the same bytes.

**Release checklist (owner):**

- [ ] `release.yml` finished for the tag, and its summary shows the publish command.
- [ ] A person published the GitHub draft release `<version>`.
- [ ] `python3 scripts/cdn_publish.py publish <version> --site-repo <checkout of metacode-site> --dry-run` printed the expected plan.
- [ ] `python3 scripts/cdn_publish.py publish <version> --site-repo <checkout of metacode-site>` finished and printed the verified line.
- [ ] The printed `cdn-publish/<version>` branch is pushed and its PR to `shuzuan-org/metacode-site` is open, with the 本次更新 text.
- [ ] After the site PR merges, pull `main` and run `python3 scripts/cdn_publish.py publish <version> --site-repo <checkout of metacode-site>` again to put the summary live.
- [ ] A release is **not out for users** until the publish command has finished: `metacodes update`, the startup notice and `install.sh` read the CloudBase CDN, which names the previous release until then.

### Stage D — reopen development (`scripts/release_cut.py --reopen`)

For the same recursion-guard reason as stage A, the reopen PR is opened by the
maintainer: `python3 scripts/release_cut.py --reopen` (run right after merging
the release PR; the cut script prints the reminder) sets `build.zig.zon` /
`packages/base/src/version.zig` to `X.Y.(Z+1)-dev`, re-adds the
empty `## Unreleased` block if the cut left none, repins the fingerprint and opens `chore: reopen
<next>-dev`. After an AgentCore release, `python3 scripts/release_cut.py --agentcore
--reopen` does the same for `sdk/VERSION` and its packages (the next `-dev` above
the release) and `sdk/CHANGELOG.md`, and opens `chore: reopen agentcore <next>-dev`. PATCH is the default floor; a maintainer who knows the next
release is a minor passes `--reopen-level minor`. Until that PR merges, `main`
carries the released version without `-dev`. Any other change merged in that
window would carry an untagged bare version (`release:manifest` fails for it,
`--version` looks stable). The window is closed by a gate, not by discipline:
a new step in `doc:check` (`scripts/check_version_state.py`, so it runs in
`gate:pr` and on every PR's CI) fails when the version has no `-dev` unless
HEAD is exactly the tag of that version or the PR head branch is
`release/<version>`; for `sdk/VERSION` the tag is `agentcore-v<version>` and the
branch `release/agentcore-<version>`. Each version is gated on its own. A PR that tries to merge during the window therefore goes
red until the reopen PR lands; the cut itself (stage A) also refuses without
`-dev`, see step 1.

### CI fast path for release and reopen PRs

The cut and the reopen PR carry no code: they change the two version files,
the changelog heading, AgentCore's generated files (§2a) and the fingerprint
pin. A successful full PR CI run can prove the exact tree of the base they
branch from; main pushes no longer repeat that run. Running the suites again (about 25
minutes, and the reopen PR after every release) proves nothing new, so
`ci.yml` starts with a `Release fast path` job that decides per PR, with
`scripts/release_fast_path.py`, whether the required jobs may skip them.
Two facts must both hold:

1. **Content.** The paths that differ between the merge commit's base
   (`HEAD^1`) and the merge commit are among `build.zig.zon`,
   `packages/base/src/version.zig`, `CHANGELOG.md`, `evals/plugin-v1/protocol.json`,
   AgentCore's generated files (`agentcore_contract.GENERATED`), and (for a cut
   only) deletions of consumed fragments in `changelog.d/` (main cut) or
   `sdk/changelog.d/` (AgentCore cut). Regenerating those files from the base
   in a scratch worktree with `release_cut.py`'s own functions reproduces
   them byte for byte, and both fragment directories match the regenerated
   file sets and contents exactly: a bare
   version over a `-dev` base is checked as a cut (with the date in its
   heading), a `-dev` version over a bare base as a reopen, and the
   fingerprint and the ledger's input digest are recomputed, not trusted.
   Exactly one of `build.zig.zon` and `sdk/VERSION` moves: the first is the
   main project's bump, regenerated with AgentCore's files left as they were;
   the second is AgentCore's, whose version is read from the candidate and
   passes the same `apply_cut` / `apply_reopen` refusals as a real cut; the level is not
   re-derived, so a raised version stays the reviewer's call. A reworded
   changelog line, a hand-edited pin, ledger or package version, or any other
   file is the full path.
2. **Base.** A merged PR's successful `CI` run has a `pr-ci-evidence`
   artifact for the exact Git tree of this base. Evidence records the tested
   synthetic merge, head/base, repository, run ID and attempt. It is emitted
   only after all CI suites pass on the full scope without the fast path.
   The reader checks the merged commit identity, run identity, head and tree;
   docs-only, evaluation-only and fast-path runs do not qualify. Missing,
   expired or mismatched proof takes the full path immediately. The optional
   wait is bounded and defaults to zero; no main push run is awaited.

On the fast path the required `Gates (Linux|macOS|Windows)` checks and
`CLI PTY (Linux)` still run and report: every step of their legs checks
`FAST_PATH`, except the checkouts and the version state gate in the POSIX
`checks` legs, which runs without `--rehearse`. `TUI (Rust, Linux)`, `TUI (Rust,
macOS)` and `TUI (Rust, Windows)` also report from `ubuntu-latest` with
every step skipped (their steps check `FAST_PATH` as well), so the bump
does not wait for the Rust TUI's Cargo checks. The script never fails its job (an error decides the full
path), and the required jobs run in full when the decision job itself fails,
so a doubt costs time, never coverage. Ordinary pushes to main do not run
CI. The workflows retain the legacy merge-group handler only to let the
policy migration land under the old rules; normal delivery requires current
main on the PR branch, fresh CI and an exact-head merge
([CI_DESIGN.md](CI_DESIGN.md) §3).

What the fast path gives up is the pre-tag rehearsal of the stable-channel
release layout on the candidate (`check_version_state.py --rehearse` followed
by `release:verify` / `release:archive`). Stage C builds and verifies the
same layout from the tag on every release target, and the draft is published
only after that passes; when a change touches the release path, rehearse it
first with `release.yml` `dry_run` on `main`.

## 4. Hotfixes and maintenance lines

A fix normally lands on `main` and ships with the next cut, `level=patch` when
nothing else is waiting. A consumer that cannot move to the current minor yet
(the TUI or MetaWork locked on an older AgentCore `X.Y`) gets its fix on a
maintenance line instead.

**Which lines exist.** A `release/X.Y` branch, where `X.Y` is AgentCore's minor,
exists only while a consumer's lock is on `X.Y` and needs a fix there. The main
project opens no maintenance line of its own.

**Opening one.** On an up-to-date `main`, a maintainer runs

```sh
python3 scripts/release_cut.py --maintenance 0.18
git push origin release/0.18
```

It creates `release/0.18` from the tag that built the newest AgentCore `0.18.Z`
(its `tag` in `sdk/agentcore-releases.json`: `0.15.0` for `0.18.0`, released with
the main project, and `agentcore-vX.Y.Z` for every later release) and commits one
change on it: AgentCore reopened at `0.18.(Z+1)-dev` with an empty
`## Unreleased`, the implementation fingerprint repinned, and `main`'s
`agentcore-dev.yml`, which the old tag does not have. From a main-project tag the
main project is reopened at its next patch too (`0.15.1-dev`); an `agentcore-v`
tag leaves the main project's version as it was. A branch
left at the tag's final versions would fail the version state gate on its first
fix, and `agentcore-dev.yml` builds nothing for a final version.

**Delivering a patch.** The fix lands on `main` first, then a PR into
`release/X.Y` carries it (`git cherry-pick -x`). PR CI runs on it as on any PR.
The patch must not change the ABI revision (§2b). As soon as it merges,
`agentcore-dev.yml` publishes the branch commit's development bundle, and the
consumer locks that commit (`agentcore_release.py lock --commit`). The formal
patch release from the line is not automated: `release_cut.py --agentcore` opens
its release PR against `main`. A consumer stays on the commit lock (90 days, §2b)
or moves to the next formal release on `main`.

**Ending one.** When no consumer's lock is on `X.Y` any more, the line takes no
further PRs. The branch is kept, not deleted, so its commits stay reachable.

## 5. Integrity chain (unchanged, made explicit)

| link | mechanism |
|---|---|
| version ↔ code | `build.zig.zon` + `packages/base/src/version.zig` mirror, enforced by `runtime_arm_smoke.py` in `zig build test` |
| AgentCore ↔ everything it ships | §2a: the ledger, the version state gate, `check_bundle_contents`, `verify_package_inputs`, `verify_dist` |
| version ↔ tag | stage B refuses `-dev` and existing tags; `release_manifest.zig` stable channel requires `git describe --exact-match` == version and a clean tree |
| bundle ↔ manifest | `scripts/verify_release_bundle.py` (file set, digests, no symlinks, licences) |
| vendored deps | TinyKG bundle table double digest in `build.zig`, `vendor/ripgrep/manifest.json`, `verify_*_binary.py` before every build |
| runtime | `metacodes doctor --json --strict` inside `release:verify` and `verify_install_prefix.py --doctor` |
| reproducibility | archive twice, `cmp` |
| archives ↔ release | `.sha256` sidecars re-verified by `release_sums.py`, one `SHA256SUMS` per release |

## 6. Failure modes the design must handle

- **Two cuts in flight**: the second `release/<version>` branch name collides
  or the level differs; the script refuses when an open PR with the `release`
  label exists.
- **Commits after the cut PR was opened**: the ruleset's "branch up to date"
  rule blocks the merge; re-running the cut on the same branch recomputes the
  level and rewrites the changelog section (idempotent by construction: it
  always regenerates from `<last tag>..HEAD`).
- **CHANGELOG drift**: PR authors forget to add a `changelog.d/` fragment. The
  cut script's body lists every commit without a changelog line so the reviewer
  can add them before cutting; the doc gate does not need a new rule.
- **Tag exists but build failed**: re-run `release.yml` for the tag; nothing
  is republished automatically because the draft is human-published.
- **Fingerprint race**: the cut PR repins last; if `main` moves after, the
  merge is blocked by the ruleset and the re-cut repins again.
- **Hand-made tag**: at the merge commit it is accepted; anywhere else stage B
  fails loudly (§3 B). A maintainer who pushes a bare tag by hand still gets a
  build through the `push: tags` trigger and the same publish rules.
- **Draft exists / artifacts expired**: rerun rebuilds from the tag and updates
  the existing draft (§3 C).
- **Malformed changelog**: the cut refuses malformed fragments or a non-empty
  `## Unreleased` block; nothing is pushed.
- **The `opened` event lacks the release label** (0.2.1): `gh pr create
  --label` labels the PR after creating it, so the event payload can predate
  the label and the version state gate would refuse the release PR. `ci.yml`
  reads the PR's labels when the gate runs instead of taking them from the
  payload.
- **A step after the push fails** (0.2.0: `gh pr create` refused the body):
  the checkout still ends on `main`, and the error says the branch is already
  pushed; re-running the same command regenerates it, pushes it with a lease
  and opens or updates the PR.
- **Fast path on a bad base**: the release PR's base needs successful full
  PR CI evidence for its exact tree. Missing, failed, expired or mismatched
  evidence takes the full path. A merge that moves main makes the PR behind,
  so updating its branch triggers a fresh decision against the new base.
- **Stale clone**: the cut and the reopen refuse unless `main` equals freshly
  fetched `origin/main`; the reopen also requires the tag to exist on origin
  and to point at a commit `main` contains.

## 7. Follow-ups scheduled, not designed here

- Provenance attestation (`actions/attest-build-provenance`) on the archives
  and `SHA256SUMS`; SBOM (`OPEN_SOURCE_READINESS.md` launch-gate items).

## 8. Change list

| file | change |
|---|---|
| `scripts/release_cut.py` (new) | bump computation, version/changelog rewrite, PR body, `--reopen`; `--dry-run` prints the plan; run by a maintainer, not by CI |
| `scripts/release_notes.py` (new) | print one CHANGELOG section, led by the included AgentCore |
| `scripts/agentcore_contract.py`, `scripts/agentcore_release.py`, `scripts/release_common.py` (new, §2a) | the ledger and bundle checks, version selection, packaging, `verify-dist --product`, `rehearse`; the helpers the cut shares |
| `sdk/agentcore-releases.json`, `sdk/CHANGELOG.md` (new, §2a) | the ledger; AgentCore's own release notes |
| `scripts/check_version_state.py` (new, wired into `doc:check`) | a bare version is legal only on the tagged commit or a `release/<version>` head; closes the reopen window |
| `scripts/tests/test_release_cut.py` (new) | level table, floor rule, changelog rewrite idempotence, refusal cases |
| `.github/workflows/release-tag.yml` (new) | stage B: `push` to `main` (was `pull_request_target: closed` until GitHub blocked it by default), API PR lookup, tag at the merge commit, `release-check` of an AgentCore merge, dispatch `release.yml` |
| `.github/workflows/agentcore-release-base.yml` (new, stage B) | on every `main` push, merge each open AgentCore release PR with `main`, `release-check` it, set the `agentcore-release-base` status and comment once when it went stale |
| `.github/workflows/release.yml` | tag trigger, event-aware `RELEASE_REF`/`DRY_RUN` replacing every `inputs.tag`, publish only for bare tags, rerun-safe draft handling, notes from changelog |
| `release/LAYOUT.md` | fix "ReleaseSafe" (the executable is `ReleaseSmall`, `build.zig`), publish flow with stages A–D |
| `README.md` | Lean kernels are not in the release unit (matches `release/LAYOUT.md`) |
| `doc/RELEASE_RUNNER.md` | replace "Enabling the tag trigger" TODO with the stage C description |
| `CHANGELOG.md`, `changelog.d/`, `sdk/changelog.d/` | keep `## Unreleased` empty between cuts; per-PR fragments live under `changelog.d/` and `sdk/changelog.d/` and are folded and deleted by `release_cut.py` |
| `.github/workflows/agentcore-dev.yml` (new, §2b) | a development bundle for every `main` and `release/X.Y` commit, fetched back by its lock and linked |
| `scripts/release_cut.py --maintenance` (§4) | open a `release/X.Y` maintenance line, reopened and carrying `agentcore-dev.yml` |
| `scripts/agentcore_release.py` `lock`, `fetch-bundle` (§2b) | the lock entry; download, verify and unpack a locked bundle, then optionally link the consumer fixture |
| `scripts/cdn_publish.py` (new, Stage C″) | `stage` (in `release.yml`: the CloudBase bundle and its artifact), `rehearse` (dry-run and nightly CDN rehearsal on scratch archives) and `publish` (the owner's command: GitHub and live checks, two upload phases, the site commit) |
| `scripts/tests/test_cdn_publish.py` (new) | stage determinism and refusals; `rehearse` for `-dev` and release coordinates plus workflow gating; `publish` against a loopback CDN and a temporary site repository, with fake `npx` and `gh` on PATH (refusals, hash mismatches, phase-1 failure, idempotent rerun); `test:cdn-publish` in `test:units` |
| `.github/workflows/release.yml` | `publish` stages and uploads `metacodes-cdn-<version>` and summarises the owner's command; `cdn-rehearsal` runs `cdn_publish.py rehearse` on nightly schedules and non-AgentCore dry runs without uploading |
| `build/checks.zig` | `test:cdn-publish` step, a dependency of `test:units` |

## 9. Gaps in the current mechanism this design closes

1. `bin/metacodes` is built `ReleaseSmall` regardless of `-Doptimize`
   (`build.zig` fixed executables); `release/LAYOUT.md` says ReleaseSafe.
   Documentation fix; the CI flag stays for the test binaries.
2. `README.md` says the Lean kernels ship under `libexec/metacodes/`;
   `release/LAYOUT.md` and `verify_install_prefix.py` exclude them. The layout
   is right; README follows.
3. `release.yml` `publish` passes `inputs.tag` (a branch name or SHA on the pre
   channel) to `release_sums.py` and `gh release create --verify-tag`: wrong
   file name, `SAFE_VERSION` rejects `/`, `--verify-tag` cannot pass without a
   tag. Stage C fixes the version source and skips `--verify-tag` off-tag.
4. No tag trigger: stage C adds it.
5. No version bump path at all: stages A, B, D.
6. First tag `0.1.0` exists while `main` is `0.2.0-dev`, so the first cut
   under this design is `0.2.0` with the CHANGELOG `## Unreleased` block as its
   notes.

## 10. Decisions to confirm

- Pre-1.0 breaking changes bump MINOR (table in §2).
- `main` keeps merge-commit merges (PR-internal commit types feed the bump);
  squash-merged history is classified by its squash subject and listed.
- Stage D reopens at PATCH `-dev`; a minor is a one-number edit in that PR.
- The cut refuses a release whose commits carry no `feat`/`fix`/`perf` unless
  forced.
- Attestation and SBOM stay follow-ups (§7).
- Publishing a pre-release (the `OPEN_SOURCE_READINESS.md` launch-gate item
  "immutable pre-release with checksums") needs a tag, and the pre channel's
  version `X.Y.Z-dev+<commit12>` has none by design (`release_manifest.zig`
  sets `tag = null`). Two options, not chosen here: (a) `release.yml` on
  `dry_run=false` for a non-tag ref creates a lightweight tag
  `pre/<version-without-build-metadata>.<yyyymmdd>` on the built commit and a
  GitHub *pre-release* under it — needs the manifest's channel logic to accept
  that tag shape; (b) keep pre builds as artifacts only and satisfy the launch
  gate with the first stable `0.2.0`. (b) is the smaller change.

## 11. Review log

- Round 1 (self): GITHUB_TOKEN recursion guard (stages A/D moved to the
  maintainer, stage B dispatches C), fork guard, floor rule, CHANGELOG staging
  is a whole-file copy, pre-release publication left open.
- Round 2 (Codex, read-only, session `01a0c778`): stage B moved to
  `pull_request_target` with API-only inputs and the tag created at
  `merge_commit_sha` (a `pull_request` run would execute a PR-edited workflow
  with the write token); event-aware `RELEASE_REF`/`DRY_RUN` in `release.yml`;
  bump-type normalization and the merge-commit requirement; strict
  `candidate > last tag`; the reopen window closed by `check_version_state.py`;
  hand-made tags at another commit fail instead of no-op; rerun-safe drafts;
  fail-closed changelog grammar; argv-only subprocesses. Clarified, not
  changed: a `workflow_dispatch` run uses the workflow file at the dispatched
  ref (the file must also exist on the default branch), so the build procedure
  is pinned by the tag.
- Round 3 (Codex on the implementation): `gh workflow run` needs `GH_REPO`
  without a checkout; the release PR could never pass `release:verify` /
  `release:archive` on its untagged merge commit (rehearsal tag, above); the
  real-changelog test demanded a non-empty Unreleased block, which every cut
  empties; reruns could clobber a published release (draft-only now);
  `pull_request_target` gained `branches: [main]` + a base check; shell globs
  accepted `0.2.0-dev` as a bare version (anchored regex); the gate was in
  `doc:check` but `ci.yml` runs scripts individually (explicit step, both
  platforms); cut reruns update the open PR and refuse a second cut; cut and
  reopen verify against a fresh `origin/main` and the remote tag.
- Round 4 (Codex): all nine round-3 items confirmed. Fixed: the rehearsal's
  release-PR exception trusted the branch name alone (a PR from any branch
  named `release/<version>` could pass); in CI it now also needs the trusted
  event metadata `ci.yml` passes (`RELEASE_PR_TITLE == release: <version>`
  and the `release` label), and the merge-subject exception is honoured only
  on push runs; the cut's push lease is taken against the freshly fetched
  remote tip of the release branch; two stale "dispatch-only" / "tag trigger
  is a follow-up" sentences updated.
- Round 5 (Codex): no High or Medium remains; the three round-4 fixes
  confirmed; one strictness nit applied (the merge-subject exception requires
  `GITHUB_EVENT_NAME == push` literally). The rehearsal tag stays a local ref:
  it reaches no staged prefix, bundle check, doctor output, cache or upload.
