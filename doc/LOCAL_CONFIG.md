# Local configuration: `.env` in the state root

You can use metacodes with your own provider key instead of a Metask sign-in.
Put the key in one file of your install, `.env` in its state root, and start
metacodes again. Nothing goes into your shell profile and nothing into a
project directory. This page covers where the file is, what it may contain,
and how metacodes decides which provider to use. [PROVIDERS.md](PROVIDERS.md)
covers every way to give metacodes a model: a Metask account, a vendor's key
pasted with `metacodes login --provider <id>`, and a model API of your own
(`metacodes providers add`).

- [Where the file is](#where-the-file-is)
- [Writing the file](#writing-the-file)
- [Names it accepts](#names-it-accepts)
- [Which provider and model are used](#which-provider-and-model-are-used)
- [Presets](#presets)
- [Model context windows (`models.toml`)](#model-context-windows-modelstoml)
- [Preview features](#preview-features)
- [Session auto-title](#session-auto-title)
- [Lean kernel](#lean-kernel)
- [What the file cannot set](#what-the-file-cannot-set)
- [Checking it](#checking-it)

## Where the file is

The state root is the directory that also holds
`oauth/metask.json` (the Metask sign-in), `auth.json` and `config.json`. The
file is `.env` in it.

| Install | File |
|---|---|
| Standard release, installed or last reinstalled by `scripts/install.sh` with release 0.17.0 or later | `~/.metacodes/.env` |
| Standard Windows release, installed or last reinstalled by `scripts/install.ps1` with release 0.17.0 or later | `%USERPROFILE%\.metacodes\.env` (or `%HOME%\.metacodes\.env` when `HOME` is set) |
| Standard release installed before 0.17.0 and since upgraded only with `metacodes update` | `<prefix>/state/.env` (`~/.local/opt/metacodes/state/.env`, `%LOCALAPPDATA%\Programs\metacodes\state\.env`) |
| Release installed at a separate prefix | `<prefix>/state/.env` |
| Development install, `scripts/install.sh --dev` | `~/.local/opt/metacodes-dev/state/.env` (a linked worktree: `~/.local/opt/metacodes-dev-<worktree directory>/state/.env`) |
| A build run from a checkout, or an install older than install records | `~/.metacodes/.env` |
| `--state-dir <dir>`, or `METACODES_HOME=<dir>` | `<dir>/.env` |

Saved sessions (`projects/<cwd hash>/<session id>/`, including `meta.json`,
`transcript.jsonl`, `session.lock`, `spans.jsonl`, and session `tool-results/`
artifacts) are not kept in the state root by default: they go to
`~/.metask/sessions` (`%USERPROFILE%\.metask\sessions` on Windows), which
every install on the machine shares (see below). The precedence is
`--sessions-dir <dir>` > `METACODES_SESSIONS_DIR=<dir>` > `METASK_HOME`
(`$METASK_HOME/sessions`) > an explicit `--state-dir` or `METACODES_HOME`
(sessions stay under that state root) > `~/.metask/sessions`. Credentials,
`.env`, `config.json`, MCP configuration, `models.toml`, TinyKG (`kg/`), and
`memory/` stay under the state root.

`METACODES_CONFIG_FILE=<file>` moves only the provider and model-selection
part of `config.json` to that file: `providers`, `custom_providers` (what
`metacodes providers` writes), `aliases`, the saved model selection,
`presets`, `directory_presets` and `global_default`. Headless runs (`-p`,
`serve`) and `metacodes providers` read and write those keys there. Everything
else still comes from `<state root>/config.json`: `preview`, `auto_title`,
`lean_kernel`, `mcpServers` (also where `metacodes mcp add` and `mcp remove`
write), and every setting of the interactive terminal interface. The
interactive interface does not follow the variable: it chooses its route from
the `presets`, `directory_presets` and `global_default` in
`<state root>/config.json`, so when the two files differ, an interactive
session and a `-p` run can use different models or accounts. In particular,
`"global_default": false` in the file the variable names does not turn off
steps 4 to 6 of
[Which provider and model are used](#which-provider-and-model-are-used) in the
interactive interface; only the same setting in `<state root>/config.json`
does. As with the other path variables, an empty value
(`METACODES_CONFIG_FILE=`) is the same as not setting it, and
`<state root>/config.json` is used.

Side-by-side installs keep separate state roots, and so separate credentials,
`.env` and `config.json`, but they share saved sessions in
`~/.metask/sessions`: a session started in one install shows up in `/resume`
of another, run in the same directory. To keep an install's sessions apart, start it with
`--sessions-dir <dir>`, or set `METACODES_SESSIONS_DIR=<dir>` or
`METASK_HOME=<dir>` (sessions in `<dir>/sessions`) in its environment; an
explicit `--state-dir` or `METACODES_HOME` also keeps them under that state
root. MetaWork keeps its own state elsewhere. An AgentCore host that sets `METACODES_HOME` before its process first
resolves the state root, and no `RuntimeSettingsV1.state_dir`, keeps its
per-session tool-output files under `METACODES_HOME` (#1291). A host that sets
neither, or sets `METACODES_HOME` only after the first resolution, keeps them
under `<workspace_home>/.metacodes/agentcore/sessions/`, as before.

Up to 0.16 the standard release kept its state in `<prefix>/state`. Since
0.17.0, rerunning `scripts/install.sh` or `scripts/install.ps1` over such an
install (default prefix, and on macOS/Linux the launcher name `metacodes` and
not a `--dev` install, no `--state-dir` / `-StateDir`) moves `<prefix>/state`
into `~/.metacodes` and records
that instead: `config.json`, `auth.json`, `oauth/`, `.env`, sessions, the
TinyKG memory store (`kg/`) and `models.toml` move, and a directory both
sides have (such as `agentcore/`, `cache/` or `logs/`) is merged entry by
entry without replacing anything already there. A `models.toml` in
`~/.metacodes` that is exactly the bundled default is replaced by the moved
one. When `<prefix>/state` holds state and `~/.metacodes` already holds anything
besides those three directories, `.env.example` and that default `models.toml`,
such as an older development build's sign-in, `~/.metacodes` is left alone and
the install stays on `<prefix>/state` (when `<prefix>/state` is empty or holds
only those disposable entries, nothing moves and the install switches to
`~/.metacodes`, noting which existing files it will use). While a metacodes
session runs from the install, nothing
moves this time: close it and run the installer again. A move that fails part
way, for example because a running metacodes holds a file open on Windows, or
that would leave a file behind, such as a `models.toml` that is a link, is
undone and the install stays on `<prefix>/state` as well. A move interrupted
by a crash is finished by the next run of the installer: it lists what it
moves in `~/.metacodes/.metacodes-migration`, and the next run carries on only
when `~/.metacodes` holds nothing else. The installer says
which of these happened.
`metacodes update` keeps the recorded root: an install upgraded only with it
stays on `<prefix>/state` until an install script is rerun. Pass
`--state-dir <prefix>/state` to `install.sh` (`-StateDir <prefix>\state` to
`install.ps1`) at install time to keep the install on the old root;
afterwards, `metacodes --state-dir <prefix>/state` reopens the old root only
when nothing was moved (once state has moved, `<prefix>/state` is removed and
the state now lives in `~/.metacodes`, or `%USERPROFILE%\.metacodes` on
Windows).

The 0.17.0 and 0.18.0 install scripts recorded `~/.metacodes` for such an
install without moving anything, so its sign-in, settings and sessions stayed
in `<prefix>/state`. When the install records `~/.metacodes` and
`<prefix>/state` still holds `auth.json`, `config.json`, `oauth/`, `projects/`
or `history`, the installer (`install.sh`, `install.ps1` and `metacodes
update`) copies into `~/.metacodes` what it lacks: settings (`config.json`,
`context_caps.json`, `models.toml`, `CLAUDE.md`, `AGENTS.md`,
`skills/`, `sealed-skills/`, `agents/`), each session directory under `projects/` it does
not have, `history`, `pastes/`, `kg/` (without the service's `daemon.json` and
log), `ledger/`, `agent-memory/`, `memory.md`, `plans/`, `teams/`, `research/`
and `agentcore/sessions/`. Nothing already in `~/.metacodes` is replaced or
merged, except a `models.toml` that is exactly the bundled default, which the
recovered one replaces as in the move above; when both sides hold a TinyKG
store or a ledger, the line names where the earlier one is. `<prefix>/state` is left in place, links are not followed,
and the copies are owner-only. The sign-in (`auth.json`, `oauth/`,
`mcp-oauth/`, `sealed-credentials.json`) and `.env` are never copied: an
install on this path has been signed out since 0.17 or 0.18, and a sign-out
made then left no trace, so they stay in `<prefix>/state` and the line names
the ones `~/.metacodes` lacks, with the two ways on: sign in again, or copy
them into `~/.metacodes`. The first start of such an install does the same,
says what came back in one line (in `metacodes-tui`, as a notice;
`metacodes update` shows the installer's line too). Whichever runs first
leaves `~/.metacodes/.metacodes-recovery-checked`, and later installer runs
and starts only read that file, so a sign-out, a deleted `CLAUDE.md` or a
deleted session is not undone. When the installer ran first and left a
sign-in behind, the marker says so and the first start names the sign-in
left in `<prefix>/state` once more, since a `metacodes update` from 0.18 or
earlier shows nothing of the installer's output. A copy that fails, or a
folder that cannot be read, is named in that line, nothing is marked done,
and the next installer run or start copies what is still missing.
`metacodes logout` and `/logout` write the marker too, which also ends the
retries of an unfinished recovery, and `metacodes logout` names the copy of
the sign-in and keys left in `<prefix>/state` (`auth.json`, `oauth/`,
`mcp-oauth/`, `sealed-credentials.json`, `keys/`, `.env`); it is never
deleted for you.

To resume an old session that was not moved (still in `<prefix>/state`), run
the following from the session's working directory.

```sh
metacodes --state-dir "$HOME/.local/opt/metacodes/state" --resume "<title>"
```

On Windows, use the original `%LOCALAPPDATA%\Programs\metacodes\state`
path with the same leading flag. Use the flag with an interactive start to find
the session with `/resume`. On macOS/Linux, `install.sh --uninstall` refuses to remove
a prefix that still contains old state after switching to an outside root.
Move the old directory outside the prefix first. An explicit install-time
`--state-dir` is kept on subsequent upgrades, so rerunning the script with
`--state-dir "$HOME/.local/opt/metacodes/state"` (`-StateDir` on Windows)
keeps the install on its old root.

Saved sessions default to `~/.metask/sessions` (`%USERPROFILE%\.metask\sessions`
on Windows) whenever `--sessions-dir`, `METACODES_SESSIONS_DIR`, `METASK_HOME`,
`--state-dir`, and `METACODES_HOME` are not explicitly set; explicit
`--state-dir` or `METACODES_HOME` keeps sessions under that state root, while
`METASK_HOME` selects `$METASK_HOME/sessions` and `--sessions-dir` /
`METACODES_SESSIONS_DIR` select an explicit directory directly. On first startup
under `~/.metask/sessions` (or `$METASK_HOME/sessions` without an explicit state
root), existing sessions from `<state root>/projects/` are copied read-only
without deleting the originals, legacy-only sessions remain visible and migrate
on resume, and an unwritable shared root falls back to `<state root>` with a
warning. A long first migration shows `Moving saved sessions… n/m`, and
sessions that cannot be copied are summed up in one `note:` line. If you
downgrade to an older binary that only reads `~/.metacodes/projects`, sessions
written after migration are not visible there. Turns the older binary adds to a
session are picked up by the next newer start when the shared copy has not
changed since; when both copies changed (including after the older binary
compacted or retried, which rewrites its transcript), the newer binary keeps its
copy and prints where the older copy is. `METASK_HOME` only moves the shared
root: a test or script that sets it without its own `HOME` (`USERPROFILE` on
Windows) migrates the real `~/.metacodes` sessions, so isolate `HOME` as well.

The copy leaves `<state root>/projects/` (`~/.metacodes/projects` for a
standard install) as it was, and metacodes never cleans that directory up.
Keep it, even though it doubles the space the sessions take: 0.18.2 and
earlier read saved sessions only from there, so it is what you resume from if
you go back to an older release. Removing it by hand is not recommended.

`metacodes doctor` shows the state root, the sessions directory and the file. `metacodes install` and
`metacodes update` write a template, `.env.example`, beside it, with one line
for every built-in provider; they rewrite the template on every install and
upgrade and never create or change `.env`.

```sh
cd ~/.metacodes
cp .env.example .env
chmod 600 .env
```

metacodes reads `.env` when it starts, so start it again after an edit.

**Only this file is read.** metacodes never reads a `.env` in the working
directory or a repository, or anywhere else: any repository you clone can ship
a `.env`, and reading it would let that repository choose which provider your
session uses and with which key.

## Preview features

Preview features are set by the root `preview` field in the state root's
`config.json`, rather than a variable in `.env`. `{"preview": true}` enables
every preview feature, `false` (the default) disables them all, and an object
enables only the features set to `true`, for example
`{"preview": {"execute_code": true, "teamwork": true}}`. The features are
`execute_code`, `teamwork`, `comment_guard` (the instruction to avoid adding
code comments and the matching check in the built-in file editors),
`background_watchdog` (background Bash jobs stop at a time limit, 30 minutes
unless `timeout` sets another up to 2 hours, and the model is told once when a
background job seems to wait for interactive input), `monitor_events`
(`Monitor` pushes its stdout lines to the model as events instead of being
polled), `task_evidence` (closing a task requires a conclusion, its basis
and the evidence, and the recorded conclusions are reviewed once before the
final answer) and `task_verification` (a task completes only after its
verification command has run and passed in this session).

Use `--preview` or `--no-preview` to override every feature for one
invocation, or `--preview=<list>` / `--no-preview=<list>` to override only the
listed ones; the last flag naming a feature wins. For example,
`metacodes --no-preview=comment_guard` keeps the saved features but turns the
comment check off.

HarnessMM and RSI have their own switches, `--harnessmm` and
`--rsi --rsi-policy policy.json`, and do not depend on `preview`. See
[HarnessMM](HARNESSMM_PROTOCOL.md) and [RSI](SKILL_RSI_PROTOCOL.md).

## Session auto-title

A persisted session generates a concise session title only when its Host asks
for one: in AgentCore ABI revision 37 the Host sets
`SessionCreateConfigV1.auto_title_code` to `METASK_AGENTCORE_AUTO_TITLE_ON` (1).
`METASK_AGENTCORE_AUTO_TITLE_DEFAULT` (0) and `OFF` (2) leave auto-title off.
When the Host asks with `ON` (1), the title is generated once after the first
completed assistant turn and saved as `auto_title` in `meta.json`. Headless
`-p`, subagents (`agent_depth > 0`), teammates/swarm members, and
`TTY_SKIP_MODEL=1` never generate titles.

Even when the Host asks with `ON` (1), user configuration can turn it off. Set
the top-level `"auto_title": false` boolean in `<state root>/config.json`
(nested `"auto_title"` keys are ignored), or set `METACODES_AUTO_TITLE` to
`0`/`false`. `METACODES_AUTO_TITLE=1`/`true` takes precedence over a
`config.json` `"auto_title": false` for a Host that asked with `ON` (1), but it
cannot turn auto-title on for a Host that left `DEFAULT` (0) or chose `OFF`
(2). Empty or invalid values are treated as unset. For a Host that asked with
`ON` (1), precedence is `TTY_SKIP_MODEL=1`, then `METACODES_AUTO_TITLE`, then
`config.json` `"auto_title"`, then the default `true`.

A title is generated only on a low-cost model whose thinking can be turned
off; otherwise the session keeps the first thing you typed as its title. With
Metask, that is decided from the model list of your Metask gateway: the model
you are using is used when the list says it works on the gateway's Messages
endpoint and its thinking can be turned off or it does not think (the default
DeepSeek model qualifies); otherwise a lightweight model of the same vendor
that qualifies is used; otherwise no title is generated. A model of another
vendor is never used for the title. When the model list is not available
(for example on a first start without network), Metask generates titles only
for Claude 3 and 4 models. Without Metask, titles are generated on Gemini, DeepSeek,
Qwen, MiniMax, Z.ai Coding Plan, Bedrock Claude models and Kimi K2. They are
not generated on OpenAI, ChatGPT Codex, OpenRouter, Kimi Code, other Kimi
models, or a provider you defined yourself. A title response that the model
refuses, that a content filter stops, or that is cut short is discarded too.
See [doc/API.md](API.md#session-auto-title) for the per-provider low-cost
matrix.

## Lean kernel

Configure optional Lean kernel behavior under the top-level `"lean_kernel"`
object in `<state root>/config.json`:

```json
{
  "lean_kernel": {
    "auto_download": true
  }
}
```

- `"auto_download"` defaults to `true` when the file, `"lean_kernel"`, or the
  key is absent (or `"lean_kernel"` is `null`).
- Validation is strict: non-object `"lean_kernel"`, unknown keys inside
  `"lean_kernel"`, and non-boolean `"auto_download"` values are rejected with
  an error.
- `METACODES_LEAN_KERNEL_AUTO_DOWNLOAD` (`1`/`true` or `0`/`false`) overrides
  `config.json` when set; invalid values are rejected.
- `metacodes lean status` and `metacodes doctor` parse, validate, and report
  this setting.
- When a project has active project rules, opening a session starts a silent
  background prefetch without prompting. `project_rule_activation.lookupActiveRules`
  finds them by checking, in order, for `project-rules/active.json` under:
  `<state root>/projects/<hash>/`; the session directory's parent (beside the
  session); the sibling `<sessions root>/projects/<hash>/`; and the old
  sessions root's `projects/<session hash>/` and `projects/<hash>/`. Each
  `<hash>` runs over the canonical hash, then the legacy hashes (the path as
  given and, on Windows, the backslash spelling) of the git repository root
  found from the working directory, the project root and the working
  directory. The first location with an active pointer is enforced, verified
  against whichever of those roots its pointer records (a pointer recorded for
  another project is refused); a later location with a different pointer is
  named in a one-line note and not enforced. A location that cannot be
  checked (permission or IO error) refuses the Run with
  `ProjectRulesLookupUnavailable` and its path; so does a parent of the
  working directory whose `.git` cannot be checked while looking for the
  repository root. `-p` writes the note and the path to stderr; the
  interactive interface, `serve` and AgentCore hosts get the note as a
  `notification` event, once per session for the same pair of locations,
  and the path in the refused Run's error. When
  `require_state_root` is set and `state_root` is unavailable, lookup fails
  closed with `ProjectRulesStateRootUnavailable` and performs zero network
  requests. Headless (`-p`), enforced `agent_session` Runs, `FormalAuditTask`
  (`task_audit`), and the `promoteEnsuringKernel` / `rule_evaluation` ensure
  helpers wait up to 60 seconds (cancellable via `Esc` in the TUI) for Lean to
  become ready, then fail closed with a `metacodes lean install` hint if
  download fails, times out, is cancelled, is disabled via `auto_download: false`,
  or lacks a compile-time archive pin. `self_evolution.loadProvisionalGate`
  checks `collectEnvelopes()` first so an empty KG triggers zero requests and
  degrades gracefully on failure. Projects without active project rules perform
  zero network requests. AgentCore packages carry no archive pin, so an
  AgentCore host downloads nothing and supplies the kernel through the
  `METACODES_LEAN_KERNEL_PATH` / `METACODES_LEAN_KERNEL_SHA256` pair
  ([API.md](API.md)).
- Every Run the TUI starts takes the project rules the same way, whatever
  started it: a typed prompt, a Skill, `/init`, `/commit`, `/review`,
  `/retry`, a `/goal` continuation or a scheduled prompt. Each waits for Lean
  and is refused like a typed prompt; a `/goal` continuation that fails
  stops the loop with the reason and leaves the goal active. Headless (`-p`)
  refuses a Run before any request when the project has active rules and its
  session directory cannot be opened, since the rule checks could not be
  recorded. A `context: fork` Skill the user invokes directly runs its own
  loop outside the gate, so it is checked first: with no active project
  rules it runs; with active rules it is refused
  (`ProjectRulesUnsupportedForIsolatedRun`) and the refusal names the rules
  directory; a location the lookup cannot check refuses it with
  `ProjectRulesLookupUnavailable` and that path. Teamwork (preview) seats
  also run outside the gate, so on a Session that enforces project rules
  Teamwork refuses to prepare, interview or start while the project has
  active rules (`ProjectRulesUnsupportedForTeamwork`, naming the rules
  directory) or while the lookup cannot check a location (the path is in
  the refusal); this covers `/teamwork` in the interactive interface.
  `metacodes teamwork run`, `resume` and `mcp` check the same locations for
  the working directory (the state root, the repository root, the working
  directory, the legacy root, and, as there is no session directory, the
  location beside a session derived from the sessions root and the working
  directory's canonical and legacy hashes; a sessions root that does not
  exist holds no rules) and exit 1 with the same messages; `resume` also
  checks the repository of the saved run, so resuming from another
  directory is refused the same way. They exit
  before any model request; `metacodes teamwork status` keeps working, so a
  run that is already going can still be inspected.
- Headless (`-p`) writes progress and failure hints as single lines to stderr
  only, keeping stdout and `--json` clean. The full-screen TUI shows a transient
  single-line `Preparing the Lean component…` indicator only while a Run is
  actively waiting on Lean installation (never during silent idle prefetch), and
  line mode prints the same words as a line in the transcript.

Offline management commands:

- `metacodes lean status [--json]`: report state (`installed_ok`,
  `not_installed`, `disabled_by_config`, `downloading`, `corrupt`,
  `digest_mismatch`, `env_override`), location, path, digest, provenance, and
  source without making network requests. `--json` also reports
  `active_rules`: whether any project under the state root or the sessions
  root has active project rules (what `update` and `install --upgrade` use to
  decide whether to download the new version's kernel).
- `metacodes lean install [--from <path>]`: download and verify the pinned Lean
  kernel (writing live progress lines to stderr during network downloads), or
  install from a local unpacked directory or archive matching this
  build's pin. Development builds without an archive pin reject network
  downloads and unpinned archives and ask for `--from <dir>` (or the
  `METACODES_LEAN_KERNEL_PATH` / `METACODES_LEAN_KERNEL_SHA256` pair). When a
  build pins only `.tar.xz` (or `.zip` on Windows), pass that pinned archive or
  an unpacked directory; `.tar.gz` is accepted only when the build pins it.
- `metacodes lean remove`: remove installed Lean kernel files and installer
  leftovers while preserving `<state root>/project-rules/`.

The kernel goes into `<prefix>/libexec/metacodes/` when that directory can be
created and written, and into `<state root>/components/lean-kernel/` otherwise
(a read-only install, or only its `libexec` read-only); when neither can be
written, `lean install` names both directories and why. An installed kernel in
either place is used before `auto_download` is looked at: the switch only
decides whether a missing kernel may be downloaded.

A development install (`scripts/install.sh --dev`) carries no Lean kernel, and
the archive its pin names is not published. The script ends with the command
that installs the kernel it built (`<prefix>/bin/metacodes lean install --from
<checkout>/zig-out/dev-unit-lean`), and when such a build cannot download its
archive, the error names the same command.

An installed kernel that no longer matches this build's pin (left by an
upgrade, replaced by hand, or damaged; `lean status` and `doctor` report
`corrupt` or `digest_mismatch`) is reinstalled the next time Lean is needed,
through the same verified download and atomic publish, unless
`auto_download` is false. A damaged kernel in the prefix never hides a valid
one in `<state root>/components/lean-kernel/`: it is removed and the valid one
is used, without a download. A process older than its install (the install's
`manifest.json` pins another kernel) never reinstalls its own kernel; its
checks fail closed until it is restarted.

In `metacodes doctor`, each Lean kernel check reports a `state` field. An
absent Lean kernel (`not_installed`, `disabled_by_config`, or `downloading`) is
not a failure and `metacodes doctor --strict` exits `0`. A missing, corrupt, or
mismatched `METACODES_LEAN_KERNEL_PATH`/`SHA256` override, a corrupt binary or
sidecar, or a digest mismatch still fails and exits `1`.

### Lean download mirror

`metacodes lean install` and the automatic download fetch the Lean archive
this release pins from `https://downloads.metask-ai.com/metacodes/v<version>/<archive>`
first and, when that fails, from the GitHub release,
`https://github.com/metask-ai/metacodes/releases/download/<version>/<archive>`.
Two environment variables replace those bases, for example with a mirror on an
internal network:

- `METACODES_LEAN_KERNEL_BASE` replaces the first base; the archive is fetched
  from `<base>/v<version>/<archive>`.
- `METACODES_LEAN_KERNEL_FALLBACK_BASE` replaces the second; the archive is
  fetched from `<base>/<version>/<archive>`.

Each must be an `https://` URL, or an `http://` URL whose host is a loopback
address (`127.0.0.1` or another `127.x.x.x`, `localhost`, `::1`). A plain
`http://` URL to any other host, a user name or password in the URL, a query
or a fragment is refused with an error that names the rule, and nothing is
downloaded. A trailing `/` is ignored, and an empty variable counts as unset.

To serve the archive from your own mirror, copy the release's Lean archive (the
file of that name on the release page) to the same relative path under your
base, then set the variable in the environment metacodes starts in:

```sh
export METACODES_LEAN_KERNEL_BASE=https://mirror.example.internal/metacodes
```

With that setting the archive is fetched from
`https://mirror.example.internal/metacodes/v<version>/<archive>`. The mirror
has to answer with the file itself, not a redirect (only a loopback
`METACODES_LEAN_KERNEL_FALLBACK_BASE` may redirect, and only within its own
address). Whatever the source, the
archive must match the SHA-256 digest compiled into the release, so a mirror
cannot change what is installed. Without network access at all, use
`metacodes lean install --from <archive or directory>` instead.

## Writing the file

One `NAME=value` per line:

```sh
# My DeepSeek key, for metacodes
DEEPSEEK_API_KEY=sk-...
METACODES_PROVIDER=deepseek
METACODES_MODEL=deepseek-v4-pro
```

- Blank lines and lines starting with `#` are skipped. An unquoted value ends
  at a `#` that follows a space: `KEY=value # note`.
- `export NAME=value` is accepted, so the file can also be sourced by a shell.
- Spaces around the name and the `=` are ignored.
- `'single quotes'` keep the value exactly as written. In `"double quotes"`
  only `\"`, `\\` and `\n` are escapes. `$NAME` is never expanded.
- Windows line ends (CRLF) are fine.
- An empty value (`NAME=`) is the same as not setting the name.
- If a name appears twice, the later line wins.
- A line that is none of the above is skipped and reported by its line
  number (never its content).

The file holds secrets: keep it readable by you only (`chmod 600`).
`metacodes doctor` warns when other users can open it.

## Names it accepts

**Provider keys.** Each built-in provider reads its key from these names (the
first one is the one to use; the others are accepted too):

| Provider (`METACODES_PROVIDER`) | Key |
|---|---|
| DeepSeek (`deepseek`) | `DEEPSEEK_API_KEY` |
| Kimi Code subscription (`kimi-code`) | `KIMI_CODE_API_KEY`, `KIMI_API_KEY` |
| Moonshot Kimi open platform (`kimi`) | `MOONSHOT_API_KEY` |
| Z.AI GLM Coding Plan (`zai-coding-plan`) | `ZAI_API_KEY`, `GLM_API_KEY`, `Z_AI_API_KEY` |
| OpenAI (`openai`) | `OPENAI_API_KEY` |
| Google Gemini (`gemini`) | `GEMINI_API_KEY`, `GOOGLE_API_KEY` |
| Alibaba Qwen (`qwen`) | `DASHSCOPE_API_KEY` |
| MiniMax (`minimax`) | `MINIMAX_API_KEY` |
| Amazon Bedrock (`bedrock`) | `AWS_BEARER_TOKEN_BEDROCK` (a Bedrock API key) |
| OpenRouter (`openrouter`) | `OPENROUTER_API_KEY` (`/login openrouter` signs in on OpenRouter instead and stores the key it creates) |
| Metask (`metask`) | `METASK_API_KEY` (see [the order below](#which-provider-and-model-are-used): it counts as a Metask sign-in unless the file chooses something else, another provider or a preset that is not on Metask) |

A provider you define in `config.json` (`custom_providers`: written by
`metacodes providers add`, see [PROVIDERS.md](PROVIDERS.md#a-model-api-of-your-own),
or by hand, see [User-defined providers](PROVIDER_OFFER_ARCHITECTURE.md#user-defined-providers))
adds the names in its `env_aliases` — `providers add --key-env <NAME>` writes
one — and the variables `config.json` names
elsewhere are accepted too: `providers.<id>.credentials[].env` (a
[credential pool](PROVIDER_OFFER_ARCHITECTURE.md#credential-pools)) and
`provider_catalogs.<id>.credential_env`. These two are read where that pool or
catalog is used; they never choose a provider by themselves, so a file holding
only a pool variable still needs `METACODES_PROVIDER` or a provider key.

**Choosing.** `METACODES_PROVIDER` names the provider, by its id or one of its
aliases as `--provider` takes it. `METACODES_MODEL` names that provider's model,
as `--model` does; without it the provider's default model is used; for
Metask, the first model of the gateway's list (or the copy kept on this
machine), and with neither the session starts without a model.
`METACODES_PRESET` names one of your [presets](#presets) instead, and comes
before `METACODES_PROVIDER` in the same file. In a session, `/model` changes
the model and the reasoning effort; the context length follows the model
chosen. The level the session runs with, `none` included, starts selected;
with none set, a DeepSeek model starts at `high`, the level DeepSeek uses
when a request names none, and a pick sends it by name.

One file holds the keys of as many providers as you use: each key is read
when its provider is chosen, by `--provider`, by `/model`, or by a default
you stored there. Without `METACODES_PROVIDER` the file chooses none of
them; [what a start does then](#which-provider-and-model-are-used).

Any other name is ignored, with one warning that lists the ignored names and
never their values. Only names written like variable names (capital letters,
digits and `_`) are listed: any other ignored line is reported by its line
number alone, since it may be part of a secret (a base64 line of a pasted PEM
key can end in `=` and look like `NAME=`). While the terminal UI is running the
warning goes to the log only; `metacodes doctor` always shows it.

Examples, one provider each:

```sh
# Kimi Code subscription (the key from the Kimi Code console)
KIMI_CODE_API_KEY=sk-kimi-...
METACODES_MODEL=k3.1-pro

# Z.AI GLM Coding Plan (a Coding Plan key, not a standard API key)
ZAI_API_KEY=...
METACODES_MODEL=glm-5.3

# OpenAI
OPENAI_API_KEY=sk-...
METACODES_MODEL=gpt-6.1-sol

# Google Gemini
GEMINI_API_KEY=...

# Moonshot open platform
MOONSHOT_API_KEY=sk-...

# Alibaba Qwen (DashScope / Bailian)
DASHSCOPE_API_KEY=sk-...

# MiniMax
MINIMAX_API_KEY=...

# Amazon Bedrock
AWS_BEARER_TOKEN_BEDROCK=...
```

## Which provider and model are used

At start, metacodes takes the first of these that applies:

1. **Flags and the shell environment**: `--provider`, `--offer`, or
   `METACODES_PROVIDER` set in the shell. `--model` (or `METACODES_MODEL` in
   the shell; `--model` wins) picks the model for this run on whichever
   provider, channel, and account the startup order below selects, without
   changing `config.json`. A provider named this way and without a key
   is not replaced by another: the terminal UI opens without a model and
   names the variable it needs; `-p` stops with the same.
2. **A preset named at start**: `--preset <name>`, or `METACODES_PRESET` set
   in the shell (see [Presets](#presets)).
3. **The preset this directory remembers** (`directory_presets` in
   `config.json`).
4. **The default you chose in `/model`** (Tab, "use from now on"), kept in
   `config.json`. When its provider has no key (anymore), it is passed over
   for the steps below, and the start says so once. When you pass `--model X`
   (or set `METACODES_MODEL=X` in the shell) without `--provider`, `--offer`,
   or a higher-priority preset, the stored default still supplies the provider,
   channel, and account, and metacodes resolves `X` strictly within that
   route—recomputing endpoint, protocol, and request settings without editing
   `config.json` and without inheriting the stored model's reasoning effort. If
   `X` is not available on that provider or channel, or if the stored default
   is unavailable so its account cannot be determined, metacodes does not
   switch accounts or fall back to the stored model: the terminal UI opens
   without a model and explains why so you can pick with `/model`, and `-p` and
   `serve` stop with exit code 2. A default on a model only a model list names
   (one the Metask gateway serves, or OpenRouter's) is looked up there: in the
   list the gateway serves, or in the copy kept on this machine when that
   cannot be fetched, then in OpenRouter's. When no list has it and no model
   was named, the terminal UI passes it over too and says why in red under its
   banner; `-p` and `serve` stop and say what to do. When the gateway no longer
   offers a Metask default and `--model` or `METACODES_MODEL` names a model on
   that account, the named model runs directly without replacing or refusing
   because the stored default was retired; when neither names a model, `-p` and
   `serve` continue on the newer batch of the same model, or on the stored
   model when there is none, with a warning.
5. **A Metask sign-in**: `--api-key`, `METASK_API_KEY` in the shell, a key in
   `auth.json`, or the Metask session `metacodes login` (or `/login`) stored
   in `oauth/metask.json`; a key comes before the session. `METASK_API_KEY` in this
   file counts too, unless the file chooses something else: its
   `METACODES_PRESET` (a preset whose route is not Metask, or one
   `config.json` does not define), or a `METACODES_PROVIDER` naming another
   provider. What the file chooses is its choice, and a Metask key beside it
   does not overrule that: it is kept for when Metask is chosen.
6. **What this file chooses**: its `METACODES_PRESET`, else its
   `METACODES_PROVIDER`, or, when it names neither, the one provider whose
   key the file holds.
7. **Nothing**: the terminal UI opens without a model. Its banner reads
   `not set — /login, or configure .env`, and a message you send is not sent:
   a red note says how to sign in or set up this file, and ↑ brings the
   message back once a model is set up. `-p` and `serve` stop
   instead, with the same advice.

`"global_default": false` in `config.json` turns steps 4 to 6 off for every
directory: see [Presets](#presets).

So `METACODES_PRESET`, `METACODES_PROVIDER` and `METACODES_MODEL` in the file
apply only when nothing above them decides: once you sign in to Metask (`/login`, or
`metacodes login`), the file's provider no longer takes over. Its keys still
work: a provider you choose with `--provider` or in `/model` reads its key
from the file. `/model` lists a provider only once its key is here (or in
the environment, or stored by `/login <provider>`); until then it is not
listed. When no provider is, `/model` says so and points to `/login` and to
this file, by its path. While the terminal UI starts on Metask instead of this
file's choice, it says so once under its banner (`.env configures DeepSeek;
the default is Metask. To use DeepSeek: /model, or /logout`; for the file's
preset, `.env configures the preset fast (DeepSeek · deepseek-v4-pro); the
default is Metask. To use it: /model, or /logout`). `/logout` signs you out of
Metask and switches the session to what this file chooses, as step 6 does: its
preset (`Switched to the preset fast (from .env): DeepSeek ·
deepseek-v4-pro`), else its provider (`Switched to DeepSeek (from .env)`);
later starts use it too. A preset whose provider has no key leaves the
session without a model, and the line says which key it needs and where it
goes.

`metacodes login status` shows this decision without starting anything: the
provider a plain start in the current directory uses, the step that decided,
and what each step holds (a variable's name, a file's path, a sign-in's
expiry; never a key or a token). It takes no flags: step 2 is what the shell
sets. It also names the providers' keys that are only in the shell, which
choose nothing:

```text
This start uses DeepSeek from /Users/you/.metacodes/.env.
Level 6 of 7 decided; the first that applies wins:
  1 named at start: nothing (METACODES_PROVIDER is not set)
  2 preset named at start: nothing (METACODES_PRESET is not set)
  3 this directory (/Users/you/src/scratch): remembers no preset
  4 stored default: none
  5 Metask sign-in: no session
      /Users/you/.metacodes/auth.json: not stored
      METASK_API_KEY: not set
> 6 /Users/you/.metacodes/.env: read; DEEPSEEK_API_KEY; configures DeepSeek (the one provider whose key it holds)
  7 nothing: the TUI opens without a model; -p and the rest stop
Keys in the shell choose no provider: OPENAI_API_KEY (OpenAI). To use one: --provider <id>, or put it in /Users/you/.metacodes/.env.
No secret was printed.
```

A file with keys of several providers and neither `METACODES_PRESET` nor
`METACODES_PROVIDER` chooses none, and metacodes does not guess. The terminal UI opens without a model,
as in step 7, and says once under its banner which providers the file has
keys for (`.env has keys for DeepSeek and OpenAI. Choose one with /model;
press Tab there for "from now on" to keep it.`); a message you send gets
the red note, which points to `/model` with the same names. A route you
choose there is this session's; press Tab first, to "from now on", and it
is stored as the default of step 4, so later starts use it without
asking, with its key still read from this file. `-p` and `serve`
stop instead, listing the providers by id; add
`METACODES_PROVIDER=<id>` (or `METACODES_PRESET=<name>`) to the file, or
store a default in `/model` once. A `METASK_API_KEY` among them is the
exception: with no name in the file it is a Metask sign-in (step 5), so
that file starts on Metask.

An endpoint you set in the shell (`--base-url`, `METACODES_BASE_URL`) applies
to whichever provider is selected, the one this file configures included, as
it does with `--provider`: that provider's key goes to the address the shell
gives. Unset it when you use the file's provider directly.

`METASK_API_BASE_URL` is separate from request destination: it only tells
metacodes which already-selected address should be recognized for Metask
request formatting (dialect recognition). Setting `METASK_API_BASE_URL` alone
never redirects model listing or chat requests and never changes where
credentials are sent; to route requests to another address, pass `--base-url`
or set `METACODES_BASE_URL`. When `METASK_API_BASE_URL` is set without
`--base-url` or `METACODES_BASE_URL`, startup emits a one-time notice without
printing credentials or the URL.

A key that is only in your shell environment never selects a provider by
itself (`OPENAI_API_KEY` exported for another tool does not make metacodes
use OpenAI). Keys in this file were put there for metacodes, so they do.

**The shell wins over the file.** When a name is set in both, the shell's
value is used. For a provider with several key names, a key in the shell under
any of them means the file's keys for that provider are not read at all, so
the shell's `KIMI_API_KEY` and the file's `KIMI_CODE_API_KEY` are never seen
as a conflict. Two names of one provider holding different values in the
same place are refused as conflicting.

## Presets

A preset is a named setup kept in `config.json` in the state root, beside this
file: a route (provider, model, account) and its controls (the reasoning
effort). Keep several and switch with one flag; a directory can remember
which one it uses. Secrets stay where they are (this file, the shell, `/login`):
a preset names a route, never a key.

```json
{
  "presets": {
    "kimi": {
      "target": {"kind": "auto_route", "selector": "k3.1-pro"},
      "controls": {"reasoning_effort": {"text": "high"}}
    },
    "client-a": {
      "target": {"kind": "pinned_offer", "offer_id": "offer-0123456789abcdef0123456789abcdef"}
    }
  },
  "directory_presets": {
    "/Users/you/work/client-a": "client-a"
  }
}
```

Each preset has the shape `global_selection` (the `/model` default) has: a
`target`, either `auto_route` with a `selector` (a model id, as `--model`
takes it; it is resolved against every provider) or `pinned_offer` with an
`offer_id` (one exact route, its account included; `metacodes
--check-providers` lists every offer), and optional `controls`, each value
tagged (`{"text": "high"}`). A preset name is letters, digits, `.`, `_` and
`-`, starting with a letter or a digit.

**Choosing one.** `--preset <name>`, or `METACODES_PRESET=<name>` in the shell
(the flag wins), is step 2 above; `METACODES_PRESET` in this file is step 6,
like the file's other choices. A flag changes one field for that start only and
never edits the preset: `--model`, `--channel` and `--reasoning-effort`
replace the preset's model, channel and reasoning effort; `--provider` and
`--offer` name a route of their own (step 1), and the preset is not used. A
preset names its route as `--provider` would: when that provider has no key,
no other provider is used in its place. A `pinned_offer` on a model only a
model list names is looked up as the `/model` default is (step 4); when no
list has it, the terminal UI opens without a model and says why in red, and
`-p` and `serve` stop with exit code 2. A resumed session
(`--resume`) that chose a route for itself in `/model` continues on that
route, as before.

**Remembering one for a directory.** `directory_presets` maps a directory to a
preset by name, so editing the preset changes what every directory that names
it uses from the next start on. The directory is the git worktree root when you
start inside a repository (the nearest directory above holding `.git`), else
the directory itself, as `pwd -P` prints it; an entry written with a trailing
`/` or through a symlink matches too. Nothing is ever written into the
directory. For now you write these entries by hand; `metacodes login status`,
run in the directory, shows which one applies.

**No global default.** With `"global_default": false` at the top level of
`config.json`, nothing outside a directory chooses for it: steps 4 to 6 above
(the `/model` default, a Metask sign-in, what this file chooses) apply in no
directory. A start uses what it names (`--provider`, `--offer`, `--preset`,
`--api-key`, or `METACODES_PROVIDER` or `METACODES_PRESET` set in the shell)
or the preset its directory remembers. In a directory that remembers none, the
terminal UI opens without a model, and a message you send gets a red note
instead of a request:

```text
No model is chosen for this directory: it remembers no preset, and global_default is off.
  Choose one for this session:  /model
  Or start with a preset:       metacodes --preset <name> (presets: kimi, client-a)
  Or remember one here:         "/Users/you/src/scratch": "<name>" under directory_presets in /Users/you/.metacodes/config.json
  How to: https://github.com/metask-ai/metacodes/blob/main/doc/LOCAL_CONFIG.md#presets
```

`-p` and `serve` stop there with exit code 2 and send nothing. So an
unfamiliar repository uses no account until you choose one for it. Keys and
sign-ins stay where they are and still serve the route you choose: a preset
whose provider's key is in this file reads it there, and a Metask preset uses
your Metask sign-in. Without the setting, or with `true`, nothing changes.
While it is `false`:

- `/model`'s "from now on" (and the picker `/login` opens) stores the default
  of step 4, which no directory uses then: the choice serves the session you
  make it in. Remember a preset for the directory instead.
- `/logout` leaves the session without a model, rather than switching to what
  this file chooses.
- `METACODES_PROVIDER` or `METACODES_PRESET` exported in your shell profile
  still name a route at every start (steps 1 and 2).
- `metacodes login status` says so and marks steps 4 to 6 as not consulted.
- The setting is read even when another entry of `config.json` is malformed:
  every directory then opens without a model, and the note says why. When the
  setting itself is neither `true` nor `false` (`InvalidGlobalDefault`, which
  makes `config.json` unreadable), or `config.json` is not JSON at all, it is
  not read, and the start goes on as if it were absent.

**A name that is not there.** A preset named at start, remembered by the
directory, or named in this file that `config.json` does not define makes
`-p` and `serve` stop with exit code 2, listing the presets that are
defined. The terminal UI says so under its banner and starts as if the preset
had not been named. A preset whose entry is malformed makes `config.json`
unreadable (`InvalidPreset`, `InvalidPresetName`, `InvalidDirectoryPreset`),
which `metacodes --check-providers` reports.

## What the file cannot set

Request addresses are never read from it: `METACODES_BASE_URL`,
`METASK_GATEWAY_URL`, `METASK_SITE_URL`, `METACODES_KEY_CHECK_URL`,
`METACODES_KG_URL`, and any other name ending in `_URL`, even one that a
provider definition names. A file that could redirect requests could send
your key somewhere else. To use your own relay or endpoint, define it in
`config.json` as a [user-defined provider](PROVIDER_OFFER_ARCHITECTURE.md#user-defined-providers)
— `metacodes providers add <id> --base-url <url> --protocol <wire> --model <id>`
writes one ([PROVIDERS.md](PROVIDERS.md#a-model-api-of-your-own)) — where the
endpoint rules and `metacodes --check-providers` apply; its key can then live
in this file (`--key-env <NAME>`), or in its own key file
(`metacodes login --provider <id>`).

The file sets nothing else either: it is not loaded into the environment, so
tools and commands that metacodes runs do not see its values.

## Permission mode at startup

`.claude/settings.json` is not this file, and it is read for permissions only.
Its `permissions.defaultMode` names the mode a start runs in when `--permission`
is not given (`full_access` and `full-access` name `bypassPermissions` there
and in `--permission`), and a `permissions.disableBypassPermissionsMode: true`
in any of its layers keeps the start and `/mode` out of `bypassPermissions` and
out of `auto`, which runs what `bypassPermissions` runs. Without either, a
start runs in `bypassPermissions`. `config.json` does not set the mode: a
`permission_mode` key in it is ignored with a one-line warning at startup. The Rust TUI shows
`bypassPermissions` as full access and `dontAsk` as allow rules only. A managed file
(`/Library/Application Support/ClaudeCode/managed-settings.json` on macOS,
`/etc/claude-code/managed-settings.json` on Linux) is the highest layer; Windows
has no managed layer yet. A settings file that cannot be parsed starts in
`default` with bypass and auto off; an empty file, a file with a byte-order mark, or one
with comments counts the same way, so write plain JSON. The order, and the rules
that still apply in every mode, are in [doc/API.md](API.md#permission-modes-at-startup).

## Colors

The Rust TUI picks dark or light colors from the terminal background.
`--no-theme` draws without colors and with ASCII rules, and `NO_COLOR=1` draws
without colors. A `theme` key at the top level of `config.json` is ignored
without a notice, except `mono` and `monochrome`, which print one startup
notice naming the file, `--no-theme`, and `NO_COLOR=1`.

## `permission_rules` in `config.json`

`permission_rules` is an older rule format. `metacodes -p` enforces it, but the
interactive interface, full-screen or line by line, does not: when the array
holds a `deny` or `ask` rule, the start says so in one warning, and
`/permissions` marks every rule in it, `allow` included, `not enforced here`.
`--web` and `serve` widen an old `deny` or `ask` rule to its whole tool.

Rules under `permissions` in a settings file work everywhere. `config.json`
applies to every project, so its rules belong in `~/.claude/settings.json`. This:

```json
{"permission_rules": [
  {"match": {"tool": "Bash", "command_prefix": "rm "}, "decision": "deny"},
  {"match": {"tool": "Write", "path_glob": "/etc/**"}, "decision": "deny"},
  {"match": {"tool": "Write", "path_glob": "secrets/**"}, "decision": "ask"},
  {"match": {"tool": "WebFetch"}, "decision": "ask"}
]}
```

becomes:

```json
{"permissions": {
  "deny": ["Bash(rm *)", "Write(//etc/**)", "Edit(//etc/**)"],
  "ask": ["Write(secrets/**)", "Edit(secrets/**)", "WebFetch"]
}}
```

Then delete `permission_rules` from `config.json`. Check each rule instead of
copying it, because the two formats differ:

- **Order.** The first old rule in the array that matches decides. The order of
  the new rules does not matter: `deny` comes before `ask`, and `ask` before
  `allow`. An old `allow` for `git push origin docs` ahead of a `deny` for
  `git push` was an exception; as new rules, the `deny` wins and the exception is
  lost, so write a narrower `deny`. (`metacodes -p` still looks at `allow` before
  `ask`.)
- **Commands.** `Bash(rm *)` matches `rm` alone or followed by a space, and
  `Bash(git push*)` anything that starts with `git push`. A new rule is compared
  with each command of a compound line, so an old prefix that spans `|`, `&&` or
  `;` needs one rule per command. A new `allow` is wider: `Bash(git *)` also
  allows `timeout 5 git status`, `nice git status` and `nohup git status`, which
  an old `allow` for `git ` did not.
- **Paths.** An old `path_glob` is compared with the path as the call wrote it:
  `secrets/**` misses the same file written as an absolute path, and `./src/**`
  never matches. A new path has a base: `//etc/**` is `/etc` on the disk,
  `/src/**` is `src` in the project, `src/**` is `src` in the working directory,
  and `~/notes/**` is in the home directory. On Windows, write
  `Write(//C:/secrets/**)`. `?` is a wildcard in the old form only.
  A new `allow` is wider here too. It matches a file however the call spells it,
  relative, absolute or with `~/`, where the old rule matched one spelling. And a
  pattern without `/` matches at any depth: `Write(*.md)` covers every
  subdirectory of the working directory, where the old `*.md` matched only a call
  that wrote a bare file name.
- **Tools.** A rule for `Write` does not cover `Edit`, so the example names both.
  Only `Read`, `Write` and `Edit` take a path in the new form.

## Model context windows (`models.toml`)

Fresh installs read the built-in context window table directly in memory and do
not write `<state root>/models.toml` to disk. If an existing `models.toml` is
byte-for-byte identical to any previously shipped default table, metacodes uses
the current built-in table in memory without modifying the file on disk. If
reading `models.toml` fails due to a permissions or I/O error, metacodes falls
back to the built-in table in memory without modifying or truncating the file.

To add or override specific model windows while still receiving built-in table
updates across upgrades, put `extends = "builtin"` above `[models]`:

```toml
extends = "builtin"

[models]
"my-local-model" = 65536
"claude-opus-4-8" = 500000
```

Entries in `[models]` are checked first (exact match, then longest substring);
anything not matched there falls back to the current built-in table.

A legacy `models.toml` without `extends = "builtin"` (including a hand-edited,
empty, or unrecognized file) keeps its replace-all behavior so existing custom
tables do not silently change meaning, and emits a one-time notice explaining
how to switch to `extends = "builtin"`. To keep a standalone replace-all table
without the notice, add `extends = "none"` above `[models]`.

## Checking it

`metacodes doctor` reports the file's path, whether it was read, which names
are read from it and which are ignored, the line numbers it skipped, and
whether other users can open it. It never prints a value. `--json` puts the
same in a `local_config` object.

```text
Local configuration (.env)
  ✓ ~/.metacodes/.env  read
    reads    DEEPSEEK_API_KEY, METACODES_PROVIDER
```

When no provider has a key, the terminal UI's note (and the error of `-p`
and `serve`) names this install's file and the template beside it, and
links this page. Keys that are only in your shell are listed by name there,
never used: choose one of those providers in `/model` to use its key. When the
provider rejects the key (HTTP 401 or 403), the failed request ends by naming
the variable and this file: `DeepSeek rejected the API key. Check
DEEPSEEK_API_KEY in ~/.metacodes/.env or your shell, then
restart.`
