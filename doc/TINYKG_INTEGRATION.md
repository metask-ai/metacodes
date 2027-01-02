# TinyKG integration

TinyKG is a separately maintained executable. Metacodes does not vendor its
source, build it, download it, search `PATH`, or discover a sibling checkout.
The source repository instead contains one manually reviewed, cross-platform CLI
bundle so a clean checkout has a deterministic TinyKG runtime by default.

## Checked-in contracts

Two files serve different purposes:

- `deps/tinykg.json` freezes TinyKG version 0.3.0 for both roles in the current bundle, upstream repository,
  Apache-2.0 license identifier, storage format 3, and store schema 3.
- `vendor/tinykg/manifest.json` freezes the exact redistributed executable bytes:
  upstream commit, Zig version, ReleaseSafe/strip profile, target ownership,
  executable format, architectures, source-tree path, and SHA-256.

The bundle currently supports:

| Target family | Bundle key | Artifact |
|---|---|---|
| macOS arm64 | `macos-aarch64` | Mach-O |
| macOS x86_64 | `macos-x86_64` | Mach-O |
| Linux x86_64 | `linux-x86_64` | static-musl ELF |
| Linux arm64 | `linux-aarch64` | static-musl ELF |
| Windows x86_64 | `windows-x86_64` | PE32+ console executable |
| Windows arm64 | `windows-aarch64` | PE32+ console executable |

The v2 bundle has a `cli` and `daemon` row for every target family. CLI assets
are named `tinykg-*`; daemon assets are named `tinykgd-*`.

Other targets are not declared. A normal product build for an
undeclared target still builds Metacodes without TinyKG; `tinykg:stage` fails with
an explicit unsupported-target message.

## Default selection and staging

`zig build` selects exactly one artifact from the build target and installs it as
`zig-out/vendor/tinykg/tinykg` or `tinykg.exe`. The installed location also gets a
deterministic `tinykg.provenance.json`; no source-machine path enters the receipt.

Every stage verifies:

1. regular, non-symlink executable input;
2. build-table digest equals the bundle manifest digest;
3. complete SHA-256 of the asset;
4. executable format and declared architectures: static ELF rejects dynamic
   program headers, Mach-O must be a macOS executable for its CPU, and
   Windows requires a PE32+ console executable for its CPU;
5. an embedded exact `tinykg 0.3.0` marker, or `tinykgd 0.3.0` for a daemon artifact;
6. target-family ownership;
7. a second digest over the private staging temporary before atomic replacement,
   so a source-path race cannot replace the last known-good output.

When the selected bundle can execute on the build host, staging additionally runs
`tinykg version`, initializes a fresh temporary store, and checks storage/schema
3/3. Cross staging cannot execute the foreign binary and therefore relies on the
checked-in release attestation plus the byte/format/architecture gates.

Useful commands:

```sh
zig build                    # Metacodes + native bundled TinyKG
zig build tinykg:stage       # validate/stage only TinyKG
zig build dev:full           # Debug Metacodes + bundled TinyKG
zig build -Dtinykg-bundled=false  # intentionally omit TinyKG
```

The fast `zig build dev` path remains app-only. The ordinary install and test
graphs use the bundled native artifact by default.

## Explicit maintainer override

An operator can audit a candidate native binary without changing checked-in
assets:

```sh
tinykg_bin=/absolute/path/to/tinykg
tinykg_sha=$(shasum -a 256 "$tinykg_bin" | awk '{print $1}')

zig build tinykg:stage \
  -Dtinykg-bin="$tinykg_bin" \
  -Dtinykg-sha256="$tinykg_sha"
```

The two options are inseparable, the path must be absolute, and the candidate can
only be staged on a matching native runner. `-Dtinykg=true` remains unsupported;
legacy `-Dtinykg=false` disables the bundle.

## Manual bundle maintenance

Bundle replacement is an explicit release operation, never part of `zig build`.
Run the reproducible builder from the Metacodes checkout:

```sh
python3 scripts/build_tinykg_bundle.py --source /path/to/tinykg \
  --commit <40-lowercase-hex-commit> --version <semver>
```

It verifies the clean pinned work tree and Zig version, exports to a fixed
`/tmp/metacodes-tinykg-release-src-<commit-prefix>` root, builds stripped
ReleaseSafe CLI and daemon binaries for all declared targets, scans every
executable, probes native storage/schema, and
regenerates the v2 manifest and CLI contract before running attestation. Use
`--dry-run` to print the exact commands without building.

It finally rewrites the `tinykg-bundle-table` block in `build.zig`. That table
is the second committed copy of every digest: `tinykg:stage` passes the table
entry to the staging script, which refuses to install a byte unless the bundle
manifest agrees with it. A regenerated bundle therefore lands in one commit
that changes the binaries, the manifest and the table together, and any later
edit to one of them alone fails the next build.

The builder produces unsigned Windows binaries. Before committing a replacement,
[sign the Windows x86_64 CLI and daemon](../vendor/windows-signing.md), update
their two digests in both the manifest and the build table, and rerun attestation.
Keep the upstream source commit and the unsigned digests in the signing record.

### Windows arm64

The builder does not produce the `windows-aarch64` pair; it is built by hand
from the same source commit. With Zig 0.16 a stripped aarch64 COFF image
crashes at startup unless each datum has its own section (ziglang/zig#31865),
so that commit's `build.zig` gets, after `b.installArtifact(daemon_exe);`:

```zig
if (target.result.cpu.arch == .aarch64 and target.result.os.tag == .windows) {
    exe.link_data_sections = true;
    daemon_exe.link_data_sections = true;
}
```

Then run `zig build -Doptimize=ReleaseSafe -Dstrip=true -Dtarget=aarch64-windows-gnu`
from `C:\tmp\metacodes-tinykg-release-src-<commit-prefix>`. Regenerating the
bundle with the builder drops this pair: rebuild it this way and restore its
manifest entries and `build.zig` rows.

The old manual checklist is retained as review guidance:

1. Select and review one immutable commit in
   `https://github.com/metask-ai/tinykg`.
2. In that separate repository, build stripped `ReleaseSafe` executables with the
   Zig version recorded in the new manifest. Build macOS arm64 and x86_64 as
   separate Mach-O executables; build Linux x86_64/arm64 as static musl;
   build Windows x86_64 and arm64 as PE32+. Use a fixed non-personal source root (the current
   v0.2.0 bundle used `/tmp/metacodes-tinykg-release-src-a0544788`) because C
   `__FILE__` strings can otherwise disclose a maintainer's absolute path.
3. Run the native TinyKG release tests in its own repository. Execute version and
   fresh-store probes on native runners for each redistributed platform.
4. Replace only the generated files under `vendor/tinykg/bin/`, then update every
   SHA-256, `source_commit`, and build field in `vendor/tinykg/manifest.json`.
5. Retain the upstream Apache-2.0 text in `vendor/tinykg/LICENSE`; update
   `deps/tinykg.json` if CLI/storage/schema compatibility changed.
6. Scan printable strings in every executable
   for personal paths and secret-shaped data.
7. Run `python3 scripts/verify_tinykg_binary.py`, the bundle unit tests,
   `zig build tinykg:stage`, cross-target staging for all four target families,
   and the full ReleaseSafe/L2 gates.

Never repin a digest merely to silence a failure. A byte change requires a new
reviewed upstream commit/build receipt or a documented reproducibility finding.

## Runtime modes

The normal shared-store mode is an authenticated Metacodes-owned Web transport to
one `tinykgd`/StoreActor. Configure it through `<state root>/kg/daemon.json`
(the install's state root, doc/INSTALL_DESIGN.md §3),
`METACODES_KG_CONFIG`, or the explicit URL/key/build-id environment variables.
Build identity and schema are pinned by the client. Failure degrades KG features
without disabling the rest of the agent; it never falls back to a raw shared store.

An isolated, single-process development or benchmark store may use the staged
bundle explicitly:

```sh
export METACODES_KG_TRANSPORT=cli-exclusive
export METACODES_KG_BIN="$PWD/zig-out/vendor/tinykg/tinykg"
export METACODES_KG_STORE=/fresh/private/store.kg
```

The exclusive CLI mode must not point at the canonical shared store.
Automatic staged lookup is limited to `<prefix>/bin` and
`<prefix>/eval/bin` executable layouts. It never walks arbitrary ancestors in
search of a `vendor/` directory.

`METACODES_KGD_BIN` selects an explicitly staged `tinykgd` for diagnostics and
for the local service described below.

## The local service: `kg install` and `kgd`

A shared deployment runs TinyKG Web in front of one `tinykgd`. A single machine
runs the same contract from the product binary instead, and a session sets it
up by itself (see "Autostart" below). By hand:

```sh
metacodes kg install     # create the store, the key and daemon.json
metacodes kgd            # serve it in the foreground until Ctrl+C
```

`kg install` resolves the staged executables, creates the Store when it is
absent, generates a 256-bit API key, computes the build id from the two TinyKG
executables and the metadata the CLI declares, and writes `daemon.json` (0600)
in a 0700 directory. It starts nothing. Without `--port` a new configuration
takes the port it prefers — derived from its own path, in 20000-32767, below
every platform's ephemeral range — or a free one when that is taken, so two
state roots on one machine do not reach for the same port (it used to be 8799
for all of them). Re-running it keeps the existing key, port and Store, so
reconfiguring never locks out a session that already read them; `--port` and
`--store` change them deliberately.

`kgd` owns one `tinykgd` child and serves `POST /api/run`,
`POST /api/import-markdown` and `GET /api/ready` on loopback, authenticated by
`x-api-key`. It reads its port, key and Store from the same `daemon.json` the
sessions read, so the service and its clients cannot disagree about where it
listens. The envelope it returns names `metacodes-kgd` as its implementation;
clients accept that name and `tinykg-web`, and pin the build id on top of it.

An isolated second world — a scratch store on another port, leaving the default
untouched — is one command plus one variable:

```sh
metacodes kg install --config ~/scratch-kg.json --store /tmp/scratch.kg.v2 --port 8900
METACODES_KG_CONFIG=~/scratch-kg.json metacodes kgd
METACODES_KG_CONFIG=~/scratch-kg.json metacodes        # a session in that world
```

Properties worth knowing:

- The service handles one connection at a time, because `tinykgd` answers one
  request at a time. A whole request must arrive within 30 seconds, and the
  client is authenticated after the head and before the body is read, so an
  unauthenticated peer cannot make it read a large body.
- A `tinykgd` that accepts a request and stops answering desynchronizes the
  pipe. The service reports 503, stops, and says to start it again rather than
  queueing every later request behind a read that will not return.
- The service keeps the store's full-text index current for retrieval. Every
  committed write leaves the engine's index stale, and on a stale index the
  agent-retrieval (`--format json`) form of `search` plans over an in-memory
  scan that refuses any node whose text has no tokens (TinyKG
  `text/in_memory_index.zig`: `doc_len <= 0` → `Unsupported`). One
  punctuation-only node made every KgRecall after a write fail. The service
  reads `text_stale` from `store-info` at start, marks the index stale after
  every committed write or import, and runs `rebuild-text` before serving
  `search`, `context-plan` or `context-packet`.
- SIGTERM and SIGHUP stop it like Ctrl+C: `tinykgd` is taken down with it.
- Markdown import stages the document where the engine can read it back by
  pathname, always at `<state root>/kg/import`. The location is derived from the
  install's state root alone, never from `--config` or `--store`: both can point
  anywhere, and the engine reopens the staged path after the service renames the
  file into place, so an ancestor someone else can rename is an ingestion
  someone else can redirect. Before staging, every directory from that path to
  the filesystem root must be a non-symlink directory with no group or world
  write bits, owned by this user or by root; anything else refuses the import
  rather than proceeding. Stopping the walk at the home directory would not be
  enough — a home inside a directory someone else can write can be renamed out
  from under the path just as well.
- Known limitation on POSIX: that check reads mode bits, which extended or
  NFSv4 ACLs can contradict. A named ACL granting another account write or
  `delete_child` on a component is not visible here, so on ACL-carrying
  filesystems the chain is trusted rather than proven private. Inspecting ACLs
  portably is a platform-specific exercise this has not taken on.
- Known limitation on Windows: only the leaf is checked, and only for being a
  reparse point. MSVCRT cannot open a directory, so there is no descriptor to
  validate and no portable owner or ACL check; the exclusive temporary file
  still applies, but a Windows staging chain is trusted rather than proven
  private.
- On Windows the bridge uses an overlapped named-pipe write endpoint. If
  `tinykgd` stops draining stdin, the pending write is cancelled at the
  response deadline, the bridge marks itself broken, and the daemon returns a
  503 rather than wedging the process. The stream is intentionally not reused
  after cancellation: a late child response could otherwise be mistaken for a
  later request.

The release unit ships `tinykgd` beside `tinykg` (`vendor/tinykg/`, digest pinned
by the executable under the release layout, release/LAYOUT.md), so an installed
`metacodes doctor --strict` resolves both. The development install step
(`zig build --prefix <dir>`) still carries only the CLI; `zig build tinykg:stage`
and the test wiring stage the daemon there, and `doctor` reports `tinykgd` as
unresolved in a development prefix without it. Starting it is a separate,
explicit `metacodes kgd`.

When the runtime is degraded, the diagnosis is retained with a kind and a
fixed repair hint:

| Kind | Hint |
|---|---|
| `unconfigured` | a CLI session provisions and starts it by itself (`METACODES_KG_AUTOSTART=0` turns that off); `metacodes kg install` does it by hand, or set the KG URL/key/build-id variables |
| `config_unsafe` | make the file regular, non-symlink, under 64 KB, and mode 0600 |
| `config_invalid` | fix the URL, API key, and expected build-id JSON |
| `daemon_unreachable` | a CLI session starts it when it begins (`METACODES_KG_AUTOSTART=0` turns that off); `metacodes kgd` starts it now |
| `auth_failed` | match the daemon's `TINYKG_WEB_API_KEY` |
| `pin_mismatch` | a session repins this install's own service when its TinyKG binaries changed (see "A stale pin"); if it still runs an earlier build, stop it so the next session starts the installed one; `metacodes kg install [--config <path>]` repins by hand; a remote service needs its catalog build/schema values |
| `store_contract_mismatch` | migrate storage and schema to 3/3 |
| `server_degraded` | inspect the daemon's degraded-store logs |
| `cli_bin_missing` | set `METACODES_KG_BIN` or install the staged bundle |
| `cli_store_failed` | inspect the reason for disk, permission, or store corruption |

A daemon without `/api/ready` (404/405/501) is treated as ready once `store-info`
succeeded; only an explicit `degraded`/`ready:false` answer yields `server_degraded`.
Degraded sessions re-probe from the KG tools after 5 seconds, doubling to a
5 minute cap; `/kg` probes immediately. A root client whose diagnosis is
`unconfigured`, `config_unsafe` or `config_invalid` re-reads `daemon.json` (or
the environment) on that probe, so a configuration repaired mid-session takes
effect without a restart. Subagent and teammate clones never re-read
configuration: a transport rebuilt inside a clone would carry a private write
fence, and the ambiguous-commit poison must stay shared across the in-process
client family. Clones created after the root re-read inherit its binding. The
state appears in the startup line, `/kg`, and `metacodes doctor`, whose `kg`
object names the configuration source (`METACODES_KG_CONFIG`, `env` for the
`METACODES_KG_*` triple, or the default `daemon.json` path).

The interactive REPL does not wait for TinyKG before its prompt (#667). The
readiness probe, the startup summary and the task mirror run on a worker
thread while the input box is up, and the REPL adopts their outcome at its
first request, together with the MCP join: a message sent earlier waits on the
spinner (`Starting TinyKG`; Esc stops the wait and nothing is sent). The
summary and the system prompt are therefore built from the settled outcome,
never from how quickly the service answered. Until then the startup line
leaves the KG state out and `/kg` says that TinyKG is still starting. Every
other frontend probes in `App.init` as before. A read sent to the service gives
way to the session's abort signal instead of waiting out the 35 s transport
deadline (writes keep the full deadline, so their commit state stays known),
so leaving the REPL, or Esc during the recall before a turn, does not wait on
a service that accepts and never answers.

### Autostart

A CLI session needs no `metacodes kgd`. When its readiness probe finds the
install's service unconfigured or not listening, the host
(`packages/runner/src/app/kg_autostart.zig`, through `KgClient.Autostart`) does, under one
cross-process lock per state root (`<state root>/kg/kgd.autostart.lock`):

1. provision it like `kg install` when the default `<state root>/kg/daemon.json`
   does not exist, on that configuration's preferred port when it is free and
   on a free port otherwise, so installs on one machine do not collide;
2. ask whatever listens on the configured port for `GET /api/ready` with this
   configuration's key. This install's service answers (200, or 503 when
   degraded). A service that refuses the key with 401 — another state root's,
   or one started with an older key — or a listener that is not HTTP is never
   taken for it: the default configuration is rewritten to a free port with a
   new key (the old one has just been presented to that service) and the same
   Store, and a `METACODES_KG_CONFIG` file is left as written and reported in
   the log. A listener that does not answer within 2 s is assumed
   to be this install's service, busy, and is left alone;
3. start `<this executable> --state-dir <state root> kgd` as a background
   service (own session, no terminal, output appended to
   `<state root>/kg/kgd.log`) when nothing listens on the port;
4. wait up to 20 s for the port to accept connections, then probe again.

A service that does not listen within those 20 s (a loaded machine) leaves the
session degraded, and the log says so. Each top-level run of the session
(including the first) checks once before its first request, and again before
the learning turn decision when a passed or failed verdict is ready (both
in-run and end-of-run), whether the port listens now
(`KgClient.reconnectIfListening`). When the port does not listen, the check
returns at once without waiting, starting anything, or advancing backoff. When
it does listen, the session probes it with a 2 s timeout
(`KgClient.RECONNECT_PROBE_TIMEOUT_MS`), honors `abort`, suppresses autostart,
and on failure backs off (5 s doubling to 5 min). Once the probe succeeds, the
session uses the service from that point on, so that run's learning turn can
store a lesson; the log says so too. Earlier runs are not backfilled, and the
check rebuilds neither the system prompt nor the tool list.

Besides a service that is not configured or not listening, a session asks the
host when its readiness probe meets a loopback service that refuses its key,
then reads `daemon.json` again and probes once more. Before this, a test run in
a temporary home that provisioned and bound 8799 while the real install's
service was down left that install with `auth_failed` until the test's
service was killed. A second session that finds the start lock held waits for
the lock to go and judges the port the configuration names by then, since the
first may have moved it.

A host start is attempted at most once per client per 30 s. It does not apply
to an explicit `METACODES_KG_URL`/`_API_KEY`/`_EXPECTED_BUILD_ID` service, a
non-loopback URL, or a `METACODES_KG_CONFIG` file that does not exist (that
fails closed). `METACODES_KG_AUTOSTART=0` (or `false`/`off`) turns it off. The
`unconfigured` and `daemon_unreachable` repair hints (shared by the tools,
`/kg` and `doctor`) say so, and the `auth_failed` hint names the squatting
case. The core never spawns the service itself:
an SDK embedder passes its own hook, or none.

#### A stale pin

`daemon.json` pins `expected_build_id`, a hash over the service contract, the
tinykg and tinykgd executables' digests, the engine version and its
capabilities (`packages/coding/src/kg/kgd/identity.zig`). An update or reinstall that changes
the TinyKG binaries leaves the pin naming the old ones. The next service then
reports another id, and the transport refuses it: `BuildMismatch`, which a
session reports as `pin_mismatch`. That error is separate from
`IncompatibleDaemon`, because everything else (protocol, implementation,
schema mode) matched: it is this install's own service on other binaries.
Before autostart repinned, nothing recovered from it.

A session that meets `BuildMismatch` from a loopback service:

1. reads `daemon.json` again, and probes again if the pin there changed. A
   session that started before another session, or `metacodes update`,
   repinned still holds the old pin in memory;
2. otherwise asks the host with the reason `stale_pin`. Autostart probes the
   port with the configuration's key. When the service holds it, autostart
   compares the pin with the id the installed binaries produce
   (`kgd_install.installedBuildId`):
   - **They differ:** it rewrites the pin to the installed id, as
     `metacodes kg install` does (key, port and store kept), and the session
     reads the file and probes once more.
   - **They are equal:** the running service is on an earlier build than is
     installed, and only restarting it helps. That is logged, and the session
     stays degraded.

Autostart also pins the installed binaries' id right before it starts a
service itself, since that service will run them. A session after an update
and a reboot therefore never meets the stale pin at all.

The rewrite applies only to the default configuration: a `METACODES_KG_CONFIG`
file is left as written, with a hint to repin it with `kg install --config`.
A listener that refuses the key is never repinned; it takes the port-move
path above. A degraded session gets here again on its next re-probe, so it
recovers without restarting. `metacodes update` repins as well when it changes
the TinyKG binaries (doc/UPDATE_DESIGN.md §6.3); both rewrites write the same
value.

The started service has no idle exit. A write that met a service which had
just exited would have to be treated as possibly committed, and the transport
fences every later write of the session after such an outcome. It stays up
until it is stopped, the machine restarts, or what it serves is gone: once a
minute, between two requests and never during one, it checks that its
`daemon.json` and its store still exist and that its own executable and the
TinyKG binaries it runs are still the files it started from. When one was
deleted or replaced (an install directory removed, a reinstall or an update
that replaced a binary), it exits and takes its `tinykgd` with it, and the
next session starts the installed service. `metacodes update`,
`metacodes uninstall` and `install.sh --uninstall` stop it outright.

The CLI starts the service with its own executable only when that executable
is named `metacodes` or `metacodes-runner` (`.exe` on Windows): a test binary
that reaches autostart with the user's real state root starts nothing (an SDK
host's `kg_service_executable` is used as the host names it). The test
harness also runs every test binary with `METACODES_KG_AUTOSTART=0`; a test of
autostart itself unsets it and uses a temporary state root.

Known limitation: only a readiness probe starts the service. If it goes away
under a session that already used it, that session reports it unreachable and
the next session starts it again. A new service instance starts a new
generation sequence, which a transport pinned to the old instance rejects by
design (`IncompatibleDaemon`); reconnecting a live session to a new instance
needs epoch handling in the transaction controller.

## Ownership and prompt-cache boundary

Metacodes owns proposals, policy/Lean admission, re-observation, transactions,
budgets, recovery classification, and final receipts. TinyKG owns storage,
authenticated daemon execution, graph primitives, generation/CAS checks, and its
own release process. High-level operation journals stay in Metacodes; TinyKG stores
durable task/provenance facts rather than every transient effect.

Bundle keys, paths, hashes, staging receipts, runtime versions, and store
bookkeeping never enter provider-visible prompt bytes. A bundle replacement with
equivalent governed memory content therefore does not invalidate prompt cache.

The TinyKG skill used by maintainers for cross-session task control is a third
boundary. It does not configure the embedded runtime and its credentials are never
read by Metacodes.
