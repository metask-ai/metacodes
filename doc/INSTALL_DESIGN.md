# Installation, per-install state, and the on-demand governance kernel

Status: implemented. Owner of the decisions below: the maintainer; this
document records them so the implementation and reviews have one source.

## 1. Principles

1. **Multi-platform and complete by default.** Every supported platform
   (release targets: `x86_64-linux-gnu`, `aarch64-linux-gnu`, `aarch64-macos`,
   `x86_64-macos`, `x86_64-windows-gnu`)
   installs with the TUI and the complete TinyKG (`tinykg` + `tinykgd`). The
   Lean governance kernel is a separate archive of the same release, pinned
   into the executable and downloaded when a project activates project rules
   (or `metacodes lean install [--from <archive>]`). No user-side Lean
   toolchain is required.
2. **The core is an SDK; the TUI is a thin shell.** `metacodes-core`
   (`src/lib.zig`) and the AgentCore binary bundle never decide *where* state
   lives. The host (the CLI/TUI `main`, or an embedding application) resolves
   the state root and passes it in, exactly as AgentCore already receives
   `workspace_home`.
3. **Installs coexist and are isolated.** One machine may carry several
   installs, each with its own store, credentials, sessions and Lean rules. A
   default never couples two installs; a broken install configuration fails
   closed instead of falling back to another install's state.

## 2. Install layout

```
<prefix>/
├── bin/metacodes[.exe], bin/rg[.exe]
├── libexec/metacodes/
│   └── metacodes-lean-kernel[.exe]     + .provenance.json + .build-receipt.json
│                                       (downloaded on demand, not in the archive)
├── vendor/tinykg/tinykg[.exe], tinykgd[.exe]  + .provenance.json each
├── sdk/agentcore/                      the AgentCore bundle as built by
│                                       `agentcore:bundle` (include/metask/agentcore.h,
│                                       lib/, bindings/zig, bindings/rust, manifest)
├── share/licenses/, share/doc/
├── etc/metacodes/install.json          written by the installer only
└── state/                              default state root, created by the installer
```

The release archive is this tree without `etc/`, `state/` and the Lean
kernel. The kernel's binary and archive digests are pinned into
`bin/metacodes` at build time (`-Dlean-kernel-sha256`,
`-Dlean-kernel-archive-{name,sha256,bytes}`), so `doctor --strict` proves every
runtime asset beside the executable is the one this build was made with, and
an installed kernel is verified against the same pin (a kernel that is not
installed yet is not a failure).

## 3. State root

Resolution policy (host layer only, `packages/base/src/util/state_root.zig`, pure
`resolveFrom`), first match wins:

1. `--state-dir <dir>` (argv[1] to also cover subcommands);
2. `METACODES_HOME`;
3. `<prefix>/etc/metacodes/install.json` beside the physical executable:
   `{"schema_version":"metacodes-install-v1","version":"…","state_root":"state"}`,
   a relative root being relative to `<prefix>` so the whole install can move
   (an optional `update_source` member, written only for a development
   install, names its checkout: [UPDATE_DESIGN.md](UPDATE_DESIGN.md) §3);
4. `$HOME/.metacodes` (development builds; installs predating this design).

A present but invalid `install.json`, or a relative override, stops the CLI
(`doctor` still runs and reports it). A root that cannot be created (a
read-only or missing home) only warns: each subsystem degrades as it did
without `$HOME`. The resolved root carries no trailing separator.

The record names one root for everyone who runs that install. A system-wide
install (`--prefix /opt/metacodes` by root) therefore needs `--state-dir` (or
each user's `METACODES_HOME`): its default `<prefix>/state` is created 0700
for the installing user. A process teammate receives the lead's root as its
leading `--state-dir`.

Everything that used to live under `~/.metacodes` lives under the root with
the same relative names (`config.json`, `auth.json`, `oauth/`, `kg/`,
`projects/`, `teams/`, `plans/`, `worktrees/`, `history`, `pastes/`,
`models.toml`, `context_caps.json`, `ledger/`, `agents/`, `CLAUDE.md`,
`AGENTS.md`, `skills/`, `research/`), and the REPL's `/v1/models` copies live in
`cache/models/`. Project-scoped `<project>/.metacodes/` and
the user's `~/.claude/` are unchanged. The more specific overrides
(`METACODES_CONFIG_FILE`, `METACODES_AUTH_FILE`, `METACODES_KG_STORE`, …) still
win over the root.

Core receives the root explicitly: the CLI resolves it once and hands it to
`App`; `App` passes it to `ToolContext.state_root`, the swarm context, the KG
client and every subsystem constructor. No `src/lib.zig` module reads the
process-global resolution.

## 4. Installer

`bin/metacodes install --prefix <dir> [--state-dir <dir>] [--sdk <bundle> | --no-sdk]
[--link <dir> [--link-name <name>]] [--upgrade] [--allow-downgrade] [--force]
[--release-base <url> | --checkout <dir>]` (apps/cli/src/app/install.zig),
run from an extracted release unit or one staged from source (`release:verify`):

1. refuses a prefix that holds anything but this product's install unless
   `--force`, and another version of it unless `--upgrade` (or `--force`);
   `--upgrade` never replaces a newer version with an older one (semantic
   version order, pre-releases before their release, build metadata ignored)
   unless `--allow-downgrade` (or `--force`), so the installer's "latest
   release" path cannot move an install backwards when GitHub's Latest label
   points at an older version. The unit being installed makes this check.
   Releases up to 0.5.0 predate it (their `install --help` does not name
   `--allow-downgrade`, which they reject as unknown); for those,
   `scripts/install.sh` and `scripts/install.ps1` compare the unit's
   `manifest.json` version with the prefix's install record themselves, in
   the same order (one table, `version_order_cases`, holds all three
   implementations), and pass `--allow-downgrade` only to a unit that knows it;
   refuses a bad `--sdk` bundle and a taken launcher name (step 5) before it
   writes anything; writes only under `<prefix>`, the state root and the
   `--link` directory, with the companion `metacode` exception for a standard
   install ([Companion `metacode` command](#companion-metacode-command));
2. writes the chosen state root into `etc/metacodes/install.json` and creates
   the state root (0700), first, so a copy that fails half way can be
   retried without `--force`. A reinstall or upgrade keeps the existing root
   by default. The update source is recorded only for a development unit:
   `--checkout` (the checkout that built it) records the checkout, and a stable
   unit installed over a checkout clears it. `--release-base` is checked and not
   recorded, since every install updates from CloudBase
   ([UPDATE_DESIGN.md](UPDATE_DESIGN.md) §3, §15);
3. copies every file the unit's `manifest.json` lists and re-hashes it at the
   destination (a damaged unit fails on the first mismatch); when it replaces
   another version, removes the files the old manifest listed and the new one
   does not (summarizing the removed count in one line by default, and listing
   each removed path under `--verbose` or a development checkout install). The
   state root is never touched;
4. with `--sdk`, replaces `<prefix>/sdk/agentcore/` with the AgentCore bundle,
   each file verified against that bundle's manifest. With `--no-sdk` it
   removes the `<prefix>/sdk/agentcore/` an earlier install left, but only
   when nothing uses it: the folder must be a real directory holding only the
   files its SDK manifest lists, none of them a symlink or a file with another
   hard link, none open or mapped by another process, and no process may run
   an executable from it (`process_scan.openUnder`, `process_scan.listUnder`).
   On macOS a file counts as open when `proc_listpidspath` names a process
   (shared libraries are asked first, so an SDK in use is found at once); on
   Linux one pass reads every process's `/proc/<pid>/fd` and
   `/proc/<pid>/maps`, which cannot show another user's processes, and a
   read error or a file past 64 MiB keeps the SDK; on Windows
   a file that cannot be opened for reading and writing without sharing is
   held, which also finds a DLL or executable a process has loaded (a file
   that may not be written, such as a read-only one, is opened for reading
   only). A project that only
   builds against the SDK (a `path` dependency on its bindings, `-I`/`-L`
   flags, `METACODES_AGENTCORE_SDK`) is not a use: nothing on disk says so, and
   it fails at its next build. The removal first renames the folder to
   `<prefix>/sdk/.agentcore-removing`, so while files are being removed
   `metacodes update` never sees half an SDK at `<prefix>/sdk/agentcore`; it
   unlinks the listed files that are still regular files with no other hard
   link, shared libraries and executables first, never following a symlink,
   removes the emptied folders from the deepest up, and removes
   `manifest.json` last. A file that appeared after the check stays, and the
   folder is renamed back with only such files in it. A file or folder that
   cannot be removed sends the folder back too, with what is left of the SDK
   in it, and the line names that file and how many went before it: an SDK a
   process has loaded goes back whole, since its libraries go first. Only when
   `<prefix>/sdk/agentcore` is taken again or the rename back fails does the
   SDK stay in the staged folder, which the next install finishes. An install
   that finds `.agentcore-removing` from one that was cut short finishes it
   first; one it cannot finish is reported, naming the file it could not
   remove, and left, and the removal stages under `.agentcore-removing-2` and
   so on. Any error
   other than running out of memory keeps the SDK, and the install goes on. Under `--verbose` one line says what was
   removed and how much space it freed, with how to install the SDK again
   (`scripts/install.sh --sdk <AgentCore bundle>`, `--dev --with-sdk` from a
   checkout, `install.ps1 -Sdk <AgentCore bundle>`), or why the SDK was kept;
   without `--verbose` nothing is printed. Without either option the SDK
   folder is left as it is;
5. with `--link`, writes a launcher script (POSIX `sh`, Windows `.cmd`) that
   `exec`s the installed executable. The name must be free or hold this
   install's own launcher (in any form `metacodes install` wrote); a symlink
   is never written through, and anything else needs `--force`. A name held
   by another metacodes install is refused with that install's prefix and
   version, so the user can update it, pick another `--link-name`, or force.
   The POSIX script first exports its own path as `METACODES_LAUNCHER`: the
   executable starts as `<prefix>/bin/metacodes` whatever the launcher is
   called, so this is how its hints name the command the user ran
   (`metacodes-dev login`, #482). Every process a session starts inherits
   the variable, so the executable believes it only when the file it names
   is a launcher that execs it (`packages/base/src/app/invocation.zig`);
6. runs the installed `bin/metacodes doctor --strict` in an empty environment
   (POSIX) and requires every runtime asset adjacent and the state root to come
   from the install record. For a standard install, the installer then writes
   or updates the companion `metacode` command
   ([Companion `metacode` command](#companion-metacode-command)); errors there
   only warn and never fail the install.

Before it writes anything the installer stops this install's TinyKG service
(`update.stopServices`, as `metacodes update` does): on Windows `tinykgd.exe`
keeps running after the last window closes (#1241) and would hold its file.
A file the installer still cannot replace or remove ends the install with
`ReplaceRefused` and a plain hint instead of a bare `AccessDenied`,
`FileBusy` or `Unexpected`. Each file is copied beside its destination and
then renamed over it through `platform.fs.replaceFile`, which reports a
Windows sharing or lock violation (another handle holds the file without
delete sharing) as `InUse` and a denied access as `AccessDenied`; Zig's own
rename reports the sharing violation only as `Unexpected`. On Windows that
is a metacodes session still running from the install, or a service that
would not stop, and the hint asks to close every metacodes window and run
the installer again.

What it prints depends on who installs. A release install (no `--checkout`
in its record) is for everyday users: it prints `metacodes <version> is
installed.` and `run: <command>`, and nothing else on success; a failed
self-check writes the doctor's report to `metacodes-install-<pid>.log` in the
temporary directory and names that file. An install from a checkout is for
developers and keeps every detail: files verified, state root, `.env`
template, update source, launcher, SDK and `doctor: ok`, and a failing
doctor's whole report in the terminal. `--verbose` prints the details for a
release install too, and the doctor's whole report either way. The line that
says whether an upgrade moved the earlier settings, sign-in and sessions into
the shared state root, or kept them where they were (below), is printed in
every mode, and only when there was something to move.

`scripts/install.sh` (macOS/Linux; default prefix `~/.local/opt/metacodes`,
launcher in `~/.local/bin`) and `scripts/install.ps1` (Windows; default prefix
`%LOCALAPPDATA%\Programs\metacodes`, `<prefix>\bin` added to the user PATH
unless `-NoPath`) obtain a unit, check its digests, unpack it, and call
steps 1–6 with `--upgrade`, so the install logic exists once, in Zig.
With `HOME` unset or empty, `install.sh` has neither default and refuses
to run unless `--prefix` and `--link` (or `--no-link`) name both.
For release installs at the default prefix, both scripts pass
`--shared-state` when the release unit supports it and no state directory
was specified. On macOS/Linux this also requires the standard launcher name.
The installer gives an explicit `--state-dir` first priority, followed by
a recorded absolute root or a custom relative root. With `--shared-state`,
a fresh install or an upgrade from the relative root `state` uses the
home directory's `.metacodes` instead. Other fresh installs use
`<prefix>/state`. On an upgrade from `state` the installer
(`install.zig` `migrateLegacyState`) moves `<prefix>/state` into
`~/.metacodes` with renames: an entry the shared root lacks is moved, a
directory both have is merged the same way, and nothing already in the
shared root is replaced. Only `.env.example`, `agentcore/` (per-session
tool-output artifacts that an AgentCore host writes there), `cache/` and
`logs/` may already be there, and a `models.toml` byte for byte the bundled
default (`model_context.BUNDLED`), which any metacodes run without an install record
writes; the legacy root's own `models.toml` replaces that one. A shared root
holding anything else, such as an older development build's sign-in or an
edited `models.toml`, is left alone and the install keeps `state`. When the
install takes over a shared root that already holds a sign-in or settings
this install did not write (an empty `<prefix>/state` is moved nowhere, so
this is the usual case), the installer says in one line that it uses the
settings and sign-in already in that root; with `--verbose`, or for an
install from a checkout, that line also names the files it will use, how
to start over (move that folder aside and rerun), and the `--state-dir
<prefix>/state` that keeps this install's own state instead.
A failed rename undoes the renames before it, a replaced default
`models.toml` included, and keeps `state` too, and so does an entry that
could not be moved: when the merge leaves anything but disposable entries in
`<prefix>/state` (a `models.toml` that is a link, or another spelling of a
name the shared root already has), every rename is undone. Names compare
without regard to case on macOS and Windows, and a link is never read
through. The installer looks for processes running from the prefix
(`update.classify`) before it moves anything: a session keeps `state` for
this run with one line asking to close it and run the installer again, while
this install's TinyKG service alone is stopped (`update.stopServices`); the
processes are then scanned again, since a session may have started while the
service stopped, and only with none the move goes ahead. The move keeps a
journal, `.metacodes-migration` in the shared root: its first line names the
legacy root, and each top-level entry is appended with its newline in one
write, and synced, before it is renamed. Only lines that end in a newline
count: a last line cut short by a crash lists nothing, and a resumed run
drops it before appending. A run that finds a journal naming the same legacy root finishes the
move, but only when every entry the shared root holds besides the
disposable ones is listed in it; anything unlisted makes the shared root
taken, as without a journal. The journal is removed when the move or its
undo has finished, and by a run that finds nothing left to move; when an
undo itself fails it stays and one line says that each folder holds part of
the state. `install`, `update` and
`uninstall` (and their `--help`) start no kernel Runtime, so they never load
or write `models.toml` in a state root of their own: the installer writes
only `.env.example` into the state root it chose. After a successful move
leaves only disposable entries in `<prefix>/state`, the legacy directory is
removed (`moved`); when there was nothing to move in the first place
(`nothing_to_move`), `<prefix>/state` is left in place.
When there was state to move, the installer prints one line saying whether
it moved or stayed. Rerunning
`scripts/install.sh` (or `scripts/install.ps1`) over a 0.16-style standard
install moves `<prefix>/state` into `~/.metacodes` and switches to it (staying
on `<prefix>/state` when it holds state and `~/.metacodes` already has another
set, such as an older development build's, or when a move cannot complete);
`metacodes update` passes no `--shared-state`
([UPDATE_DESIGN.md](UPDATE_DESIGN.md) §4.2), so it keeps the recorded root.
Pass `--state-dir <prefix>/state` to `install.sh` (or `-StateDir <prefix>\state`
to `install.ps1`) at install time to keep the install on the old root;
afterwards, `metacodes --state-dir <prefix>/state` reopens the old root only
when nothing was moved (after a move, `<prefix>/state` is removed and the
moved state lives in `~/.metacodes`, or `%USERPROFILE%\.metacodes` on
Windows). That split is kept as designed
([#1238](https://github.com/metask-ai/metacodes/issues/1238)); units up to
0.16 have no `--shared-state`, which arrived in 0.17.0 (fe5a8358).

The 0.17.0 and 0.18.0 units switched such an install to `~/.metacodes`
without moving `<prefix>/state` ([#1615](https://github.com/metask-ai/metacodes/issues/1615)),
and the move above never runs for a record that already names the shared
root. The base module `app/state_recovery.zig` copies back what the shared
root lacks. It runs when the root in use is `<home>/.metacodes`, the install
record names that root, and `<prefix>/state` is a directory (not a link)
holding `auth.json`, `config.json`, `oauth/`, `projects/` or `history`. It
copies a fixed list of user entries the shared root does not have at all,
except the sign-in entries (`auth.json`, `oauth/`, `mcp-oauth/`,
`sealed-credentials.json`) and `.env`: those stay in `<prefix>/state`, and
the line names the ones the shared root lacks
(`the earlier sign-in and keys stay in <prefix>/state (auth.json, .env): sign
in again, or copy them into ~/.metacodes if you need them`). A sign-out under
0.17 or 0.18 left nothing that tells it apart from a sign-in the installer
lost, so the recovery never signs anyone back in;
`projects/` is filled per project and per session directory, `pastes/` and
`agentcore/sessions/` per entry, and `kg/` leaves out `daemon.json`, the
service log and its lock, so the next autostart provisions a configuration
for the copied store. An entry the shared root has is never replaced or
merged, with one exception taken from the move above: a `models.toml` byte
for byte the bundled default (the caller passes `model_context.BUNDLED`) gives
way to the legacy root's, an edited one is kept, and a legacy one that is
itself the bundled default is not copied. Every models.toml path ends in one
of three ways: the legacy file is in place, an edited file in the shared root
is kept, or the run records a failure and writes no marker, so the next start
tries again. The replacement first moves the shared root's file aside with
`renameNoReplace` (a filesystem without that rename is a failure) and checks
the moved copy. Only when it is still the default does the legacy file go in,
again without replacing. A file someone writes there meanwhile stays: an
edited one is kept, while a bundled default written again is a failure. A
moved copy that changed goes back; one that cannot be read goes back and is
a failure. When its name is taken by then, it goes to
`models.toml.kept-<staging name>` and that is a failure; when even that fails,
it stays in the staging directory, which the run then keeps and names in the
line. For `kg/` and `ledger/` the line names the earlier one, unless
`.metacodes-recovered` in the shared root shows the copy came from here. Each
entry is copied into a staging directory of its own run,
`.metacodes-recovering-<pid>-<random>/` in the shared root (created only
when the run copies something, never reused, and never removed by another
run), files 0600 and directories 0700, links and other special files
skipped, and moved into place with `platform.fs.renameNoReplace` (`renameat2`
with `RENAME_NOREPLACE` on Linux, `renamex_np` with `RENAME_EXCL` on macOS,
`MoveFileExW` without replace on Windows), so a name another process creates
first is never replaced and an entry moved this way is whole. Where the
filesystem has no such rename, a file is hard-linked into place and a
directory is created with `mkdir` and filled the same way: a name another
process creates inside it meanwhile stays theirs, and an error part way
leaves the part already placed (only an empty directory is removed), which
a later run takes as present unless the entry is filled per child
(`projects/`, `pastes/`, `agentcore/sessions/`). The run removes its staging
directory at the end unless it holds a `models.toml` that could not be put
back. Only a missing name counts as missing: a `stat`
that fails for any other reason, in either root or on the startup marker, is
a failure, never "no data", "already there" or "already checked". `install.zig` calls it after the files are installed, for `install.sh`,
`install.ps1` and `metacodes update` alike, and prints one line
(`recovered sign-in, settings and 23 sessions from <prefix>/state (left in
place)`), the entries under it with `--verbose`; a failure is named in that
line and never fails the install. `metacodes update` without `--verbose`
shows that line with the installer's warnings. The runner calls it once at
startup, before `--resume` is resolved. Both write
`.metacodes-recovery-checked` in the shared root after a run without
failures, and both read only that file once it is there, so an entry the
user removes afterwards (`CLAUDE.md`, a session) is not copied back; an
install whose record names `state` resolves another root and skips it
without any filesystem access. When the installer leaves a sign-in behind,
its marker has a second line, `left-sign-in`: the next start drops that line
and names the sign-in entries `<prefix>/state` holds and the shared root
still lacks, through the same notice, because an update run by 0.18.2 or
earlier shows none of the installer's output. Signing out of Metask
(`sign_out.removeMetaskSignIns`, behind `metacodes logout`, `/logout` and the
AgentCore logout) writes the marker as well when it is missing and the
running executable's record names the shared root, which also ends the
retries of a recovery that has not finished. `metacodes logout`
then names the sign-in and key files `<prefix>/state` still holds and leaves
them there. The line goes to stderr, or, for an
interactive start, directly into the embedded terminal interface as a notice
(in external handoff builds, via `METACODES_RECOVERED_STATE`, which the TUI
removes from its environment). `<prefix>/state` is never changed.

For a 0.16 default install (default prefix, record `state_root` `state`, no
`--state-dir` / `-StateDir`), the two paths end in different places:

- A rerun of `scripts/install.sh` or `install.ps1` passes `--shared-state`
  only at the default prefix (and, on macOS/Linux, with the launcher name
  `metacodes` and not `--dev`), so the unit chooses `~/.metacodes`
  (`chooseStateRoot`). Then:
  - when `<prefix>/state` is empty or holds only disposable entries
    (`.env.example`, `agentcore/`, `cache/`, `logs/`, the migration journal,
    the bundled `models.toml`), nothing is moved (`nothing_to_move`),
    `<prefix>/state` is left in place, and the record names `~/.metacodes`.
    When that folder already holds a sign-in or
    settings this install did not write, the installer prints which files it
    will use, how to start over, and the `--state-dir <prefix>/state` that keeps
    the install's own state. Files an earlier interrupted move recorded in its
    journal are not listed;
  - otherwise the entries are moved into `~/.metacodes` (`migrateLegacyState`)
    when it holds nothing but those disposable entries, and the record then
    names `~/.metacodes`. When it holds anything else, or a session runs from
    the install, nothing is moved and the record keeps `state`. When a move
    fails, the moves before it are undone and the record keeps `state`; if
    that undo fails too, the installer says each folder holds part of the
    state and asks for a rerun (`kept_split`).
- `metacodes update` runs the new unit's `install --upgrade` without
  `--shared-state`. `chooseStateRoot` keeps the recorded `state`, no migration
  runs, and the settings, sign-in and sessions stay in `<prefix>/state`
  until a rerun of the script moves them.

An isolated 0.16 install gets neither `--shared-state` nor a `--state-dir`,
so both paths keep `state`. On macOS/Linux that is an install with another
prefix, a `--dev` install, or the default prefix under another launcher name
(`scripts/install.sh:586-587`). On Windows it is an install with another
prefix: `scripts/install.ps1:203-205` checks only the prefix and the launcher
name does not matter, and the script has no `--dev`.

`metacodes update` has no prefix or launcher-name flag. `install --upgrade`
(`update.zig:423`) receives neither `--shared-state` nor `--state-dir`, so it
always preserves the recorded `state_root`. A leading `--state-dir`
(`metacodes --state-dir <dir> update`, read by `main.zig:665`) only reaches
the TinyKG repin (`update.zig:730`, forwarded to `kg install` at
`update.zig:739`), so it cannot name or record a root, and a `--state-dir`
placed after `update` is an unknown argument (`main.zig:661`). Only the
installer's `--state-dir` (`-StateDir` on Windows) names and records one.

CI runs both scripts on the verified release unit, and
release.yml on the archives it publishes. For an isolated install with no
local config or stored credentials, `install.sh` suggests how to reuse an
existing authenticated home state directory.

`install.sh` obtains the unit one of three ways:

- **a published release** (no argument; `curl -fsSL
  https://raw.githubusercontent.com/metask-ai/metacodes/main/scripts/install.sh | sh`):
  the latest tag (the `/releases/latest` redirect, no API call) or
  `--version`, the host's archive (`aarch64-macos`, `x86_64-linux-gnu`) and,
  when the release carries one, the matching AgentCore SDK archive, each
  checked against the release's `metacodes-<tag>-SHA256SUMS`. The host's
  archive is the `.tar.xz` when the sums list one and the machine can unpack
  it (an `xz` command, or a `tar` built with liblzma, as macOS's is), and the
  `.tar.gz` otherwise; the choice is made before the download. AgentCore is
  released under its own `agentcore-vX.Y.Z` tags, so a release since then has
  no SDK and the install goes without one; `--sdk <archive>` installs one from
  an AgentCore release. An install that gets no SDK, from either script and
  however the unit was obtained, passes `--no-sdk` to a unit whose
  `install --help` names it, so the SDK an earlier install left is removed
  (step 4). `--release-base` names a mirror with the same
  `download/<tag>/<asset>` layout. A unit whose manifest is not schema 2 (a
  release before the installer) is refused rather than executed: its
  executable would read `install` as a prompt;
- **a checkout** (`--dev`, or `--source <dir>` when piped): kernels,
  `kernel_pins.py`, the Rust static library (`release-build.sh --staticlib`)
  and `release:verify`, ReleaseSafe as release.yml builds them, into
  `<checkout>/zig-out/dev-unit`. The AgentCore SDK is built and installed
  with `--dev` only when `--with-sdk` (or `--sdk <archive>`) asks for it.
  `cargo` is required on `PATH` when `apps/cli/tui-rs/scripts/release-build.sh`
  exists: `release-build.sh --staticlib` builds `libmetacodes_tui.a` and
  `metacodes-tui-NOTICES.md` into `<checkout>/zig-out/dev-unit-tui`, and
  `release:verify` links it into the single `bin/metacodes` executable with
  `-Dtui-lib` and `-Dtui-notices` (`build.tui = "embedded"`). Without `cargo`
  the script stops before building anything, and a Rust build that fails stops
  the install like any other failed step. Upgrading from a `0.18.2` or earlier install
  automatically removes the legacy `bin/metacodes-tui[.exe]` file while
  leaving neighboring files untouched (older manifests without `build.tui` are
  still accepted for cleanup). `metacodes update` does not rebuild a checkout
  ([UPDATE_DESIGN.md](UPDATE_DESIGN.md) §15). The script removes the
  `dev-unit` and `dev-unit.log` of an earlier build and builds into
  `<checkout>/zig-out`, so before it deletes or builds anything it checks
  that directory, creating it when it is absent: it must be a plain
  directory of the checkout, not a symlink and not a file, whose physical
  path is the checkout's `zig-out`. Otherwise `--dev` refuses with one line
  that names the path and says to make it a plain directory or remove it,
  exits 1, and has deleted and written nothing, there or where a symlink
  points. The script also checks `zig-out/dev-unit-tui` is a plain directory
  of the checkout before building the Rust static library into it; when it is
  a symlink or a file the script stops without deleting or writing anything
  there. Every other step that fails
  stops the install. The build prints one line a step and writes its
  output to `<checkout>/zig-out/dev-unit.log`; such a step prints the last 40 lines
  of that log and its path, and `install.sh` exits with the step's exit code.
  `--verbose` sends the whole build output to the terminal instead, and
  passes `--verbose` on to a unit whose `install --help` names it
  (`install.ps1 -Verbose` does the same on Windows). For a published
  release, `install.sh` prints only `downloading metacodes <version>...`
  and, when stderr is a terminal, curl's progress bar (`wget
  --show-progress` where wget has it) for the release and SDK archives, not
  for `SHA256SUMS`; the target and release base, a missing SDK, the note about a separate
  state root and other launchers on PATH need `--verbose`. `install.ps1`
  prints only that a new terminal is needed when it added the install to the
  user PATH. The install is
  named after the checkout: the main checkout is `metacodes-dev`, a linked
  git worktree `metacodes-dev-<worktree directory>`, so testing a worktree
  never replaces the main checkout's install. Its default prefix follows the
  checkout (`~/.local/opt/metacodes-dev[-<worktree>]`) whatever the launcher
  is called, so a rerun finds it again; a release's is
  `~/.local/opt/<launcher name>`. Without `--link-name`, a rerun or
  `--uninstall` uses the name of the launcher that already execs the install;
- **an archive or unit directory** named on the command line.

A released install and development installs therefore coexist by default,
with separate prefixes, launchers and state roots. An install is a copy of the
unit, each file replaced atomically, so rebuilding, switching branches or
removing a worktree never disturbs a running install. An upgrade lets a
session that is still running the old executable keep running, but not keep
working fully: the Lean kernel is re-hashed against the old executable's
pin on every use, so its next formal check fails closed until it restarts
([UPDATE_DESIGN.md](UPDATE_DESIGN.md) §6.1). `install.sh --dev` records its
checkout (`--checkout <checkout>`), and `metacodes update` then brings every
install up to date from CloudBase, whatever it was installed from
([UPDATE_DESIGN.md](UPDATE_DESIGN.md) §15).

`metacodes uninstall` removes the install the running executable belongs to.
`install.sh --uninstall` (with the same `--dev`/`--prefix`/`--link-name`
selection) remains available when selecting another install from the checkout:
when `<prefix>/bin/metacodes` is a runnable non-symlink binary whose
`uninstall --help` confirms project-rules protection (`keeps its project-rules
folder`), `install.sh --uninstall` delegates directly to it (passing
`METACODES_LAUNCHER` when the selected launcher file or symlink exists,
unsetting it otherwise) and preserves its output and exit code verbatim. Only
when `<prefix>/bin/metacodes` is missing, broken, symlinked, or predates those
`metacodes uninstall` protections does `install.sh --uninstall` fall back to shell removal:
it identifies the TinyKG service by parentage (`vendor/tinykg/tinykgd` and any
prefix `bin/metacodes` or `bin/metacodes-runner` that is its direct parent),
refuses if the prefix or its inside state root overlaps `~/.metask` /
`$METASK_HOME` or if the prefix contains `project-rules` or session data (or
uninspectable directories), and removes the prefix only when none of those
exist. `metacodes uninstall` removes only what the installer put there: the
files `manifest.json` and an installed SDK manifest list, the install record,
`.update/`, a state root inside the prefix (except `projects/<hash>/project-rules/`)
and the folders that end up empty. Anything else is named and kept, and so is
the prefix folder that holds it. An outside root such as `~/.metacodes` is kept. With an outside
root, uninstall refuses to remove the prefix while its old `state` directory
still has files. Move the old state outside the prefix before uninstalling. On
Windows a running executable cannot be deleted, so `metacodes uninstall`
refuses while its current directory is inside the prefix, removes everything
except its own executable and the install record itself, and only then starts
a windowless PowerShell cleanup outside its Job Object where the job allows
breakaway. The cleanup waits for the CLI to exit, removes those two files,
their now empty folders, the prefix and the launcher, retrying for about 30
seconds. It first tries for about 2 seconds to append `started` to
`%TEMP%\metacodes-uninstall-<pid>.log`, whose path the CLI prints, and continues
removal even if that write fails. It retries a final `removed ...` or
`FAILED: ...` log line for about 10 seconds when the log is temporarily in use;
unexpected cleanup errors also become `FAILED: ...`. A missing final line does
not prove that files remain, so inspect the install and launcher. A file the
CLI cannot remove fails the command before the cleanup is scheduled, with the
install record and executable still in place, so uninstall can run again. Both
`metacodes uninstall` and `install.sh --uninstall` also clean up the companion
`metacode` launcher and restore a renamed legacy binary as described below.

### Companion `metacode` command

For a standard install, the installer also provides a `metacode` command so
typing `metacode` starts MetaCodes:

- **macOS and Linux:** a POSIX `sh` launcher script at `~/.local/bin/metacode`
  that `exec`s `<prefix>/bin/metacodes`.
- **Windows:** `<prefix>\bin\metacode.cmd`, because a standard Windows install
  has no separate launcher script and relies on `<prefix>\bin` on the user
  `PATH`. It follows the npm `.cmd` pattern (ending the batch file and starting
  `metacodes.exe` on the same line) to avoid the `Terminate batch job (Y/N)?`
  prompt after Ctrl+C.

The `metacode` launcher fixes the command name to `metacodes`, so the system
prompt, `mcp`, `doctor` and uninstall hints all name `metacodes`, and
provider-visible prompt bytes stay identical whichever name started the
session.

On Windows, `metacode` is for opening the program by hand: inside a `.cmd`, an
argument with quotes nested in quotes plus `&` or `|` may be split and run by
`cmd` as a command (and unquoted `^` or `&` is parsed an extra time). Scripts,
hooks, MCP entries and other programs must call `metacodes` rather than
`metacode`.

**When it is written.** Only for a standard install: the default prefix
(`~/.local/opt/metacodes` on macOS/Linux, `%LOCALAPPDATA%\Programs\metacodes`
on Windows) and the standard launcher name `metacodes` (skipped for `--dev`, a
custom `--prefix`, or another `--link-name`). It runs at the end of install,
after step 6 (`doctor --strict`) passes; any error only warns and never fails
the install. Because `metacodes update` calls `install --upgrade` without
`--link`, the installer detects a standard install itself (default prefix and,
on macOS/Linux, `~/.local/bin/metacodes` owned by this install) and adds or
updates `metacode`. `install.sh --no-link` passes an explicit opt-out so
neither `metacodes` nor `metacode` is written. `install.ps1 -NoPath` skips
modifying the user `PATH` (neither adding `<prefix>\bin` nor reordering it
ahead of a legacy install's directory).

**When `metacode` is already taken.** To prove that an existing file is the
legacy MetaCode CLI without running it, all four checks must pass:

1. `~/.metacode/install.json` (or under `METACODE_DATA_DIR`) has `source` equal
   to `website-install-script`;
2. its `install_dir` matches the directory containing the file;
3. the target is a regular file, not a symlink;
4. the binary embeds the legacy `metacode` product marker matching the recorded
   version (present in 0.2.28, 0.2.29, 0.2.31 and 0.2.33; earlier versions
   cannot be verified and are treated as something else).

Behavior by what occupies the name:

- **Nothing there:** write `metacode` directly.
- **Already written by this install:** update in place if the content differs,
  with no backup.
- **Proven legacy program (macOS and Linux):** rename it atomically without
  overwriting an existing file to `metacode-legacy` (if `metacode-legacy`
  already exists with identical content, keep it without duplicating; if
  different, rename to `metacode-legacy-<version>`), then write our `metacode`
  launcher. If interrupted between the rename and writing the launcher, the
  legacy binary stays at `metacode-legacy` and the next install writes
  `metacode`. If the legacy program is installed in another directory that
  precedes `~/.local/bin` on `PATH`, leave it untouched and print a message
  that `metacode` still starts the legacy program.
- **Proven legacy program (Windows):** do not rename or modify any legacy file
  (its small `metacode.exe` launcher sits beside `metacode-windows-app.exe` in
  `%LOCALAPPDATA%\metacode`, and renaming risks breaking it). Instead, when
  `-NoPath` is not set, move `<prefix>\bin` ahead of the legacy directory on
  the user `PATH` (leaving other entries untouched and preserving variable
  spellings such as `%USERPROFILE%`), write `<prefix>\bin\metacode.cmd`, and
  write `<prefix>\bin\metacode-legacy.cmd` invoking the legacy executable by
  full path; a new terminal is needed for the `PATH` change to take effect. If
  the legacy directory is in the system `PATH`, the user `PATH` cannot override
  it: leave `PATH` unchanged and print a message explaining why.
- **Anything else, a symlink, or cannot be proven:** leave it untouched and
  print a message.

Takeover notices — that the legacy program is now `metacode-legacy` and, when
the user is not yet signed in to MetaCodes, a reminder to sign in again because
the legacy account cannot be used directly (omitted when already signed in) —
begin with `warning: ` so upgrades driven by 0.19.2 forward them. Re-running
the legacy website install script replaces `metacode` with the legacy program
again; the next `metacodes update` takes it back over.

**`metacode uninstall` always refuses.** The `metacode` launcher inspects its
first argument and refuses `uninstall` every time: it deletes nothing, exits
non-zero, tells the user to remove MetaCodes with `metacodes uninstall`, and
explains how to remove the legacy program (delete `metacode-legacy` directly,
because `metacode-legacy uninstall` removes `<dir>/metacode` — our launcher —
and its own install record while leaving `metacode-legacy` behind).
`metacodes uninstall` is unaffected.

**Uninstall and downgrade.**

- **Uninstall** (`metacodes uninstall` and `install.sh --uninstall`, including
  the shell fallback when the installed binary is broken): remove `metacode`
  only when it can be proven to have been written by this install. On macOS and
  Linux, if the legacy install record is still present, rename
  `metacode-legacy` back to `metacode`; if the record is gone (the user already
  removed the legacy program), do not put it back and tell the user where the
  file is. On Windows, remove `metacode.cmd` and `metacode-legacy.cmd`, which
  restores the untouched legacy program; the user `PATH` order does not need to
  be reverted.
- **Downgrade via `metacodes update --version … --allow-downgrade`:** run by
  the newer binary; after delegating the downgrade to a release without this
  feature, it removes our `metacode` launcher (and `metacode-legacy.cmd` on
  Windows) and restores `metacode-legacy` on macOS and Linux under the same
  rule as uninstall, leaving the install as if this feature had not been
  installed.
- **Downgrade via an older install script:** `metacode` stays and continues
  launching the downgraded MetaCodes. Because a later uninstall by that older
  version does not recognize `metacode` and leaves the script behind, both the
  POSIX `metacode` launcher and Windows `metacode.cmd` check whether the
  MetaCodes executable is missing and fall back to running `metacode-legacy`
  (or `metacode-legacy.cmd` on Windows) if present, or otherwise print that
  MetaCodes has been removed and exit 127 (on Windows, an older uninstaller
  also reports the unrecognized `.cmd` files as not placed by the installer and
  keeps the directory).

## 5. Kernels in release builds

Each release job installs the pinned elan (`scripts/ci/install-elan.sh`, under
Git Bash on Windows), builds the kernel natively into a prefix of its own
(`zig build kernels:stage`: axiom audit, native smoke,
`check_kernel_self_contained.py`, provenance), packs it as the separate
`metacodes-lean-kernel-<version>-<target>` archive, and builds the executable
with the binary and archive digests pinned (`scripts/kernel_pins.py
--archive`). The kernel links the Lean runtime, GMP and libuv statically; their
licence texts ship inside the Lean archive under `share/licenses/`
(vendor/lean-runtime/). After the unit is installed, the job installs the
kernel from that archive and runs the rule vectors against it
(`scripts/verify_lean_install.py`); details in `release/LAYOUT.md`. Every unit is built on a
hosted runner of its own architecture, because the kernels, `release:verify`
and the AgentCore gate all run what they build: aarch64-linux on the arm64
Linux runner, x86_64-macos on the Intel macOS runner (#307). The executable is
built for an explicit target, not the runner's own: the baseline CPU and the
oldest glibc or macOS the platform supports (`doc/RELEASE_RUNNER.md`, "CLI
target"). Built for the runner, the 0.8.0 units needed GLIBC_2.36 and AVX2 on
x86_64 Linux, AVX-512 on Windows and macOS 26.6 on aarch64 macOS. The kernels
were never affected: Lean builds them for the baseline CPU, and they need
GLIBC_2.14 at most. `release/LAYOUT.md`,
`release/manifest.schema.json` and `scripts/verify_install_prefix.py` list
`tinykgd` as a required runtime asset and the kernel as `delivery:
"on_demand"`.

## 6. Tests

`zig build test` builds the kernel from the checkout (`kernels:stage`,
`-Dlean-kernels=auto|on|off`) into the build's own prefix and hands them to
kernel-gated tests through `METACODES_TEST_<KIND>_KERNEL_PATH`; the digest
comes from the provenance sidecar (`packages/guard/src/formal/test_kernel.zig`). CI runs with
`-Dlean-kernels=on` wherever elan is provisioned, so the gate cannot silently
degrade to skips.
