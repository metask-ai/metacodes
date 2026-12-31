# Getting started

Install, configure a model, build from source. The [README](../README.md) is
the overview; this page holds the details it links to.

- [Install a release](#install-a-release)
- [Choose a model provider](#choose-a-model-provider)
- [Metask OAuth](#metask-oauth)
- [Run it](#run-it)
- [Sandbox Bash commands](#sandbox-bash-commands)
- [Build from source](#build-from-source)
- [Auditing a different TinyKG binary](#auditing-a-different-tinykg-binary)

## Install a release

macOS and Linux (aarch64 or x86_64), the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/metask-ai/metacodes/main/scripts/install.sh | sh
```

A release runs on macOS 13 or newer and on Linux with glibc 2.31 or newer
(Ubuntu 20.04, Debian 11, RHEL 9 and later), on any x86-64 CPU, Apple Silicon,
or 64-bit Arm Linux machine (no SVE needed). Releases up to 0.8.0 have no
aarch64 Linux or Intel macOS unit, and releases 0.4.0 to 0.8.0 need more: glibc 2.36 and a CPU with AVX2 on
Linux, AVX2 on Windows, and AVX-512 in the 0.4.0, 0.6.0 and 0.8.0 Windows
builds, which many desktop and laptop CPUs lack.

This installs into `~/.local/opt/metacodes` with a `metacodes` launcher in
`~/.local/bin`; rerunning it upgrades in place and keeps the state. For a
published release, `install.sh` downloads the matching AgentCore SDK when the
release carries one (unless `--no-sdk` is passed); `--dev` builds the SDK only
with `--with-sdk`, and `install.ps1` installs one only with `-Sdk`. Whenever no
SDK is supplied to the installer, an earlier SDK under
`<prefix>/sdk/agentcore/` is removed unless a link or running process still
uses it (see below). `| sh -s -- --version X.Y.Z` picks a release,
`--help` lists
the rest. Nothing needs starting by hand: the first session of an install sets
up and starts its TinyKG service in the background.

A downloaded archive installs the same way:

```sh
sh scripts/install.sh metacodes-<version>-<target>.tar.gz
```

```powershell
powershell -ExecutionPolicy Bypass -File scripts\install.ps1 metacodes-<version>-x86_64-windows-gnu.zip
```

From a checkout, `scripts/install.sh --dev` builds the release unit from source
and installs it beside the released one: the main checkout as `metacodes-dev`
(`~/.local/opt/metacodes-dev`), a linked worktree as
`metacodes-dev-<worktree directory>`, each with a state root of its own. An
install is a copy, so rebuilding or removing the checkout leaves it running;
`--dev --uninstall` removes it again. The build needs `cargo` on `PATH`
for the Rust terminal interface, which is statically linked into
`bin/metacodes` (with its third-party notices at
`share/licenses/metacodes-tui-NOTICES.md`): without `cargo` the script stops
before it builds anything, and a Rust build that fails stops it like any other
failed step, so nothing is installed. Upgrading from `0.18.2` or earlier automatically
removes the legacy `bin/metacodes-tui[.exe]` file. The build prints one line
a step and
writes its output to `zig-out/dev-unit.log` in the checkout; a failed step
prints the last 40 lines of that log, and `--verbose` shows the whole build.

### Update an install

```sh
metacodes update
```

This brings the install up to date from CloudBase
(`https://metacode.metask-ai.com/metacodes`), whatever it was installed from:
the latest published release moves in, and a development install (`install.sh
--dev`) is replaced by that release. The way back to a development build is
printed by the update: `sh <checkout>/scripts/install.sh --dev`. `update
--release-base` names another base for one run (GitHub's releases page, or a
CloudBase `latest.txt` layout) and records nothing. There is no fallback to
GitHub when CloudBase is unreachable or behind; a checkout is rebuilt by its
own `install.sh --dev`.

- **What it keeps.** The prefix, the state root and the launcher stay as they
  are. An AgentCore SDK installed under `<prefix>/sdk/agentcore/` is removed
  when the release carries none, unless a link or running process still uses it
  or you pass `--no-sdk` (see below).
- **Never backwards.** It never moves an install to an older version without
  `--allow-downgrade`.
- **Repairs.** It repairs an install whose files no longer match its
  manifest.
- **Running sessions.** Exit the sessions of the install first, or pass
  `--ignore-running` (not on Windows). Restart them afterwards: until then
  their Lean checks fail closed.
- **Lean component.** When the install had a downloaded Lean kernel or any
  project has active project rules, the update downloads the new version's
  (`--skip-lean` skips it); otherwise it downloads nothing. When that download
  fails, the update still succeeds and says how to repair it: `metacodes lean
  install`, or `metacodes lean install --from <archive>` offline.

`--check` only reports (exit 3 when there is something to do), `--version
X.Y.Z` picks a release, and `--json` prints the result. Downloads go through
curl, as `install.sh`'s do, so a proxy set for one works for the other.
Installs older than the first release with `update` take one more
`install.sh` run.

When a newer release is out, an interactive `metacodes` start of a release
install says so and offers to update right there (`1`), skip this time (`2`)
or skip that version (`3`). It learns about a release from a background check
at most once a day, so the notice shows from the start after the check.
`METACODES_NO_UPDATE_CHECK=1` turns it off.

The release unit is complete on every supported platform: the TUI and TinyKG
(CLI and daemon), each pinned into the executable
([release/LAYOUT.md](../release/LAYOUT.md)). The Lean governance kernel ships
as a separate archive of the same release, pinned into the executable too, and
is downloaded into `libexec/metacodes/` the first time a project activates
project rules (`metacodes lean install [--from <archive>]` installs it
offline; see [LOCAL_CONFIG.md](LOCAL_CONFIG.md#lean-kernel)). Runtime
resolution checks the environment-variable pair first, then the adjacent file
with its compiled-in digest, and `metacodes doctor` reports every runtime asset
and the state root.

### Isolated installs

Standard release installs with `scripts/install.sh` (macOS/Linux) or
`scripts/install.ps1` (Windows) keep their state in the home `.metacodes`
directory. For side-by-side installs, give each its own
`--prefix` and launcher name (`--link-name`). These installs default to
`<prefix>/state`. The installer records the chosen root in
`<prefix>/etc/metacodes/install.json`.

A standard install made before 0.17.0 kept its state in `<prefix>/state`.
Rerunning `scripts/install.sh` or `scripts/install.ps1` over it moves that
state (config, sign-in, `.env`, sessions, the TinyKG memory store,
`models.toml`) into `~/.metacodes` and switches to it. When `<prefix>/state`
holds state and `~/.metacodes` already holds another sign-in, configuration or
sessions, for example an older development build's, the install stays on
`<prefix>/state` and moves nothing; when the move fails part way, it is undone
and the install stays there too. `metacodes update` keeps the recorded root, so
an install upgraded only with it stays on `<prefix>/state`. Pass
`--state-dir <prefix>/state` to `install.sh` (`-StateDir <prefix>\state` to
`install.ps1`) at install time to keep the install on the old root; afterwards,
`metacodes --state-dir <prefix>/state` reopens the old root only when nothing
was moved (once state has moved, `<prefix>/state` is removed and the state now
lives in `~/.metacodes`, or `%USERPROFILE%\.metacodes` on Windows).
The 0.17.0 and 0.18.0 install scripts switched such an install to
`~/.metacodes` without moving anything. The installer (`install.sh`,
`install.ps1` and `metacodes update`), and otherwise the first start, copies
back what `~/.metacodes` lacks from `<prefix>/state`: the sign-in, settings,
sessions it does not have, history and the TinyKG store. Nothing in
`~/.metacodes` is replaced except a `models.toml` that is byte-for-byte the
bundled default; an edited `models.toml` is kept. `<prefix>/state` is left in
place, and one line says what came back.
See [Local configuration](LOCAL_CONFIG.md#where-the-file-is) for the Windows
paths.

`--sdk` adds the
AgentCore SDK under `<prefix>/sdk/agentcore/` (`include/metask/agentcore.h`,
`lib/`, Zig and Rust bindings). `install.sh --dev` builds and installs it only
with `--with-sdk`. An install or `metacodes update` without an SDK removes the
one an earlier install left there, unless a link or a running process still
uses it; `--verbose` says so. A project that only builds against it (a `path`
dependency on its bindings, `-I`/`-L` flags, `METACODES_AGENTCORE_SDK`) does
not count as a use, so if you build against `<prefix>/sdk/agentcore/`,
install it again after an update: `scripts/install.sh --sdk <AgentCore bundle>`
(an `agentcore-vX.Y.Z` release archive or an unpacked bundle), or
`scripts/install.sh --dev --with-sdk` from a checkout, or on Windows
`install.ps1 -Sdk <AgentCore bundle>`, and from then on update with
`metacodes update --no-sdk`, which keeps it. Building against a bundle outside
the install avoids this.

The scripts only unpack (and refuse a downgrade for a release up to 0.5.0,
whose own install does not); the install is `bin/metacodes install` (`--help`
lists its options), which ends with the installed `doctor --strict`. A
release install prints only its version and how to run it (`--verbose` shows
the paths, the update source and the doctor's report; a failed check names the
file that holds the report);
`--upgrade` replaces another version of the same product (the scripts always
pass it) but not a newer one with an older one unless `--allow-downgrade`,
`--force` also foreign files and another launcher. A launcher name held by
another install is refused with that install's prefix and version. A process
picks its state root from `--state-dir`, then `METACODES_HOME`, then the
install record, then `~/.metacodes` ([INSTALL_DESIGN.md](INSTALL_DESIGN.md)).

## Choose a model provider

metacodes is model-agnostic. `--provider` selects a provider profile
(`metask`, `openai`, `gemini`, `zai-coding-plan`, `deepseek`, `kimi`,
`kimi-code`, `qwen`, `minimax`, `bedrock`, or one you define), `--channel` a route within it, and `--offer` pins one exact model route.
`--preset <name>` uses a named setup you keep in `config.json`, and a directory
can remember one ([presets](LOCAL_CONFIG.md#presets)). `metacodes
--check-providers` validates the configuration and lists every route without
touching the network. `--base-url`, `--api-key` and `--model` override the
endpoint, key and model for a single run; `--openai-protocol responses`
switches the OpenAI wire, request format and endpoint, from Chat Completions
to Responses. Profiles,
channels, offers and typed credentials are specified in
[PROVIDER_OFFER_ARCHITECTURE.md](PROVIDER_OFFER_ARCHITECTURE.md).

Each built-in vendor reads its key from its own variable — `DEEPSEEK_API_KEY`,
`MOONSHOT_API_KEY` (the Moonshot open platform, `kimi`), `KIMI_CODE_API_KEY`
or `KIMI_API_KEY` (the Kimi Code subscription, `kimi-code`),
`DASHSCOPE_API_KEY`, `MINIMAX_API_KEY`, `AWS_BEARER_TOKEN_BEDROCK` (a Bedrock
API key) — and its integration notes (endpoints, thinking parameters, known
differences, sources) are the header of `packages/ai/src/api/dialects/<vendor>.zig`.
`KIMI_API_KEY` belongs to Kimi Code: the open-platform profile reads
`MOONSHOT_API_KEY` only.

Instead of exporting a key in your shell, you can put it in the install's own
configuration file, `.env` in its state root (`~/.metacodes/.env`
for a release install), and start metacodes again: a file holding one
provider's key uses that provider, and `METACODES_PROVIDER` and
`METACODES_MODEL` in it choose among several. `metacodes install` writes a
template beside it. A `.env` in a project directory is never read. Which
names it accepts, and how it ranks against a Metask sign-in and a `/model`
default: [LOCAL_CONFIG.md](LOCAL_CONFIG.md). `METACODES_MODEL` in the shell
is `--model`.

## GLM Coding Plan

```sh
metacodes login --provider zai-coding-plan
metacodes --provider zai-coding-plan --model glm-5.3
```

Z.AI has no third-party sign-in, so the login asks which plan the key is for
(China or Global, personal or team), opens that plan's key page, and reads
the pasted key without showing it. The key is checked against the plan's
model list and stored in `$HOME/.metacodes/keys/zai-coding-plan.json` (0600);
a refused key is not stored. Create it on the Coding Plan page, not the
standard API-key page: a standard key bills the account balance. `/login
zai-coding-plan` in the TUI offers the same steps; `/model` lists the plan
once a key is stored or set, and until then says where one goes.
`ZAI_API_KEY` still works and wins over the stored key;
`metacodes logout --provider zai-coding-plan` forgets it.

## Kimi Code

```sh
metacodes login --provider kimi-code
metacodes --provider kimi-code --model k3.1-pro
```

Kimi Code is the coding subscription of a Kimi membership, a different account
from the Moonshot open platform (`kimi`): its key comes from the Kimi Code
Console (https://www.kimi.com/code/console), and a platform key does not work
on it. The login asks which host to check the key on (China or Global), opens
the Console, reads the pasted key without showing it, checks it against the
subscription's model list and stores it in
`$HOME/.metacodes/keys/kimi-code.json` (0600). `/login` lists it as "Kimi Code
· API key"; `KIMI_CODE_API_KEY` or `KIMI_API_KEY` in the environment wins over
the stored key.

Requests go to `https://api.kimi.com/coding/v1` on the Responses wire by
default (`--channel cn-chat` for Chat Completions, which shows the thinking
stream; `global-responses` and `global-chat` use the overseas host
`https://api.kimi.ai/coding/v1`). The models are `k3.1-pro`,
`k3.1-pro-highspeed`, `k3`, `k3-256k`, `kimi-for-coding` and
`kimi-for-coding-highspeed`; which ones a key may call depends on the plan
(legacy Andante plans have `kimi-for-coding` only). `/model` sets the reasoning
effort (low, high or max; unset is the server's default).

## Other vendors' keys

```sh
metacodes login --provider gemini        # or openai, qwen, minimax, kimi, deepseek, bedrock
```

Every built-in vendor takes a pasted key the same way: the login opens the
page the key is created on (Qwen, MiniMax and the Moonshot open platform have
a China and an international one, whose keys do not cross), checks the key
against the vendor's model list without billing anything, and stores it in
`$HOME/.metacodes/keys/<id>.json` (0600). `/login <id>` in the TUI offers the
same steps; `--api-key-stdin` reads the key from a script. A key in the
environment or in `.env` wins over the stored one, and the login says so,
naming the variable, when one is set.

## Metask OAuth

`metacodes login` (and `/login` in the TUI) signs in to Metask in the browser,
at Metask's OAuth server `https://www.metask-ai.com`, as the public client
`metacodes` asking for `read model:invoke`: the browser returns to
`http://localhost:<port>/auth/metask/callback`, and the sign-in is stored with
no model chosen. The first time you open `metacodes` in a terminal after that
sign-in, it lists the `/v1/models` of the gateway the sign-in names and asks
for a model and a reasoning level; once one is chosen it is kept, and later
starts do not ask again. `/login` and `/model` change it later. A model
the gateway can turn thinking off and on for but lists no levels for is offered
`off` and `on`; a model with a single choice is not asked for one. There
is no API key to choose: the session calls that gateway with its own access
token, billed to the account. The access and rotating refresh tokens, with the
gateway and model URLs, are stored as the Metask session in
`<state root>/oauth/metask.json`; the model and reasoning level in
`<state root>/auth.json`. The session switches to Metask at once, and later
starts use it. While the TUI runs on the sign-in, it fetches the gateway's
model list again in the background once the list is 10 minutes old, so a model
Metask adds shows up in `/model` without a restart; the last list the gateway
answered is kept in `<state root>/cache/models/` (without the token), and a
start whose fetch fails uses it. Signing in again (to change the account, the
model or the level, or after the sign-in expired) revokes the session it
replaces at Metask once the new one is stored, so no earlier sign-in from this
machine stays valid there; if Metask cannot be reached, the sign-in still goes
through and says the previous one stays valid until it expires. `/logout` (or
`metacodes logout`) revokes the session at Metask, removes both files, and
switches the session to the provider `.env` configures, if any.

On a machine without a browser, `metacodes login --provider metask` uses
Metask's JSON device authorization flow and stores the same session. It prints
`METASK_VERIFICATION_URI=...` and `METASK_USER_CODE=...` to stderr (use
`--no-browser` on a headless machine). At a terminal it then asks for the
model and reasoning level, as `metacodes login` does, and stores them the same
way; without one (a script that confirms the code elsewhere) it stores only
the session and says so, and a start on it names its model with `--model`.
`/login metask` is the same in the TUI. In an SSH session the browser could
not come back to this machine: `metacodes login` takes the device code by
itself, and `/login` asks which way with the code first (`--no-browser` keeps
the browser sign-in, and then prints the `ssh -L` forward its callback needs).
A browser sign-in finished on another computer ends on a page that does not
load; paste that page's address at the prompt (or into the `/login` pane) and
the sign-in finishes here, for Metask and for `login --provider <id>` sign-ins
alike. `metacodes login` waits for the browser ten minutes
(`METACODES_LOGIN_CALLBACK_TIMEOUT_MS`), then stops and stores nothing. A
plain start signs in with the stored
session unless a key signs Metask in (`--api-key`, `METASK_API_KEY`, or a key
in `auth.json` from `metacodes login --api-key` or a sign-in older than this).
Set `METASK_SITE_URL` for a local control plane (`http://localhost:3000`);
`METASK_GATEWAY_URL` overrides the gateway origin for local development.
`METACODES_OAUTH_DIR` changes the OAuth store.

Gateway requests use both Anthropic Messages and OpenAI Chat routes. On the
Chat route, WebSearch searches through the gateway's Messages endpoint when the
gateway serves the model there too. A sign-in
token within two minutes of its expiry is refreshed before the session's next
request, however long the turn has run, and before each subagent's and
teammate's request too. A request
that receives `401` with `code=token_expired`, `invalid_api_key` or
`invalid_token` is refreshed once and replayed: a sign-in another metacodes
process stored meanwhile (a `/login` there revokes the one it replaces) is
picked up from disk without a token request. Balance errors are never
refresh-looped.
Each request is recorded after completion in
`$HOME/.metacodes/ledger/metask.ndjson` (override the directory with
`METACODES_LEDGER_DIR`), and `metacodes ledger metask` prints those JSON lines.
The ledger uses server-reported token usage only and includes both local and
`X-Metask-Request-Id` request identifiers.
Records are schema version 1 NDJSON with unix-millisecond `ts`; failed or
interrupted responses use zero token counts rather than estimates.

`--api-key` or an explicitly set `METASK_API_KEY` selects the API-key route
instead, at `https://www.metask-ai.com` unless an address is given. A stored
device-flow session supplies its authenticated gateway by default; use
`--base-url` or `METASK_GATEWAY_URL` when deliberately testing a different
gateway.

## Run it

```sh
metacodes                                   # interactive TUI
metacodes --resume [<title>]                # resume a session of this directory (latest or picker if omitted)
metacodes import codex <rollout.jsonl>      # bring a Codex session here (also claude-code, workbuddy, dsh)
metacodes -p "explain src/main.zig" --json  # headless: one prompt, one NDJSON result
metacodes -p --timeout 60 "run checks"      # headless: stop after 60 wall-clock seconds
metacodes - --stream-json < task.txt        # headless, prompt from stdin, streaming every event as NDJSON
metacodes serve --sessions 4                # HTTP daemon with create/destroy session routes
metacodes doctor                            # where every runtime asset resolves from
```

The interactive TUI opens with a short animation of the "Metask Lab" wordmark,
played while metacodes starts up (MCP servers, catalogs); any key skips it.
Set `METACODES_NO_STARTUP_ANIMATION` (to any value, even
`0`), or put
`"startupAnimation": false` in `<state root>/config.json` (`metacodes doctor`
shows where the state root is), to start straight at the prompt. The TUI keeps
the model route's `/v1/models` answer in `<state root>/cache/models/` for a
day, so a start does not wait for it; it is refreshed in the background, and
the directory can be deleted at any time. Without a kept answer a start waits
for the gateway at most 5 s, then opens on the built-in model table and takes
the answer when it comes.

Leaving a session that has run a turn prints the command that reopens it,
`metacodes --resume '<title>'` on macOS/Linux or `metacodes --resume "<title>"`
on Windows (falling back to bare `metacodes --resume` when a title cannot be
safely quoted for all Windows shells); inside the TUI, `/resume` lists this
directory's sessions. A session archived in MetaWork is not listed there and
`--resume` does not find it; metacodes cannot unarchive it, so unarchive it in
MetaWork to continue it here. A session that is open in another terminal or
application opens read-only and follows what happens there; press `c` to
continue it here once the other side is idle, or type `/release` to let go of
the one you have open ([API reference](API.md)). To continue a conversation
started in Claude Code, Codex, WorkBuddy
or DeepSeek Harness, run `metacodes import <claude-code|codex|workbuddy|dsh>
<session-file>` in the project directory and resume the session title it prints;
`metacodes import --help` lists where each agent keeps its sessions.

In the prompt, Enter submits and Shift+Enter starts a new line where the
terminal can tell the two apart. Ctrl+J starts a new line without setup.
When the footer says `ctrl + j for newline` or `\ + ⏎ for newline`, use the
key it names, or end the line with `\` and press Enter, or run
`/terminal-setup` once: in
Apple Terminal and in VS Code (and its forks) it binds Shift+Enter in the
terminal's own settings, after a backup, and `/terminal-setup restore` undoes
it ([Terminal setup](TERMINAL_SETUP.md)).

On Windows, Bash, background jobs and Monitor run through Git Bash when it
is installed: the absolute `bash.exe` path in `METACODES_GIT_BASH_PATH`,
then `C:\Program Files\Git\bin\bash.exe` (or the `Program Files (x86)`
one), then the `bin\bash.exe` of the Git install whose `git.exe` is on
`PATH`. Each command runs with Git's `/mingw64/bin` and `/usr/bin` first on
`PATH`, and read-only commands such as `rg -n foo src` run without a
prompt, as on macOS and Linux. Without Git Bash they run through the
BusyBox `sh` that ships beside `metacodes.exe` (`bin\busybox.exe`), whose
built-in `grep`, `sed`, `find` and other tools take precedence over
Windows programs of the same name; its read-only commands run without a
prompt as in Git Bash. Without either, they run through PowerShell 7,
Windows PowerShell or cmd. In PowerShell, read-only searches such as
`Get-ChildItem -Recurse -Filter *.zig src | Select-String -SimpleMatch -Pattern x`,
`Get-Content`, `rg` and read-only `git` subcommands run without a prompt;
scripts, variables, redirection to a file and every other cmdlet ask. In cmd
every command asks. Pinned check commands
(`--host-check`, Teamwork checks) run in the same shell as Bash, because the
model reruns a failed check there. Hooks run in Git Bash, then the BusyBox
`sh`, then PowerShell, never cmd; a hook can choose with `"shell"` or skip the
shell with `"args"` ([API.md](API.md#hook-shells-and-exec-form)). Skill `!`
lines keep PowerShell or cmd either way. metacodes picks the shells once per
process.

On Linux the same shipped BusyBox (`bin/busybox`) runs Bash, hooks and
checks when the host has no `/bin/sh`, as in distroless images. macOS always
has `/bin/sh` and the macOS units ship no BusyBox.

When capturing Git Bash output through pipes, metacodes uses a Windows Job
Object so cancellation can stop both the shell and its command. A host that
refuses this assignment gets a spawn error before the command runs.

`metacodes --help` lists every flag. Embedding the runtime in your own process
(Zig module or the AgentCore C ABI) starts at [API.md](API.md).

## Sandbox Bash commands

In `metacodes -p` on macOS and Linux, the `sandbox` section of
`.claude/settings.json` (in the project or in `~`) confines the commands Bash,
Monitor and skill `!` lines run.
The interactive interface and `metacodes serve` do not use a sandbox: commands
run without one there, whatever this section says. Both say so once when they
start with a sandbox turned on in the settings, and `/status` shows it. An
AgentCore host chooses a sandboxed shell for a Session itself.

```json
{
  "sandbox": {
    "enabled": true,
    "failIfUnavailable": true,
    "filesystem": { "allowWrite": ["~/.cache/zig"], "denyWrite": [".env"], "denyRead": ["~/.ssh"] },
    "excludedCommands": ["docker"]
  }
}
```

A sandboxed command reads everywhere except `denyRead` and writes only in the
working directory, `--add-dir` directories, the linked worktree's `.git`, the
temp directories and `allowWrite`, minus `denyWrite`. Paths take `~/`,
absolute or working-directory-relative forms.

| Host | Backend |
|---|---|
| macOS | Seatbelt, `/usr/bin/sandbox-exec` with a generated profile |
| Linux | bubblewrap: `/usr/bin/bwrap` or `/bin/bwrap`, or the absolute path in `METACODES_BWRAP`; never `PATH` |
| Windows | none |

On Linux the command runs in fresh mount, pid and IPC namespaces with `/`
mounted read-only and the write roots bound back writable at their physical
paths, so a symlink cannot carry a write out of them. metacodes probes bwrap
once per process; a missing bwrap, or one that is installed and cannot create a
sandbox, counts as no sandbox. The second is common on Ubuntu 23.10 and later,
where the kernel does not let ordinary users create user namespaces until
`sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0` (which lasts
until the next restart), and in containers. With no backend, `-p` says at every
run which of the two it is and what to do. `failIfUnavailable`
refuses every Bash command; without it the command runs unconfined and
`autoAllowBashIfSandboxed` does not apply. Differences from Seatbelt: a
`denyWrite` path that does not exist yet makes its nearest existing ancestor
read-only when that lies in a write root; `/tmp` and `/var/tmp` are the
temp roots; a command killed by a signal shows as exit 128+N; and the
network is open unless `network.allowedDomains` or `deniedDomains` lists a
domain, in which case bwrap removes it entirely, having no per-host filter
(Seatbelt does not restrict the network either way).

## Build from source

The checked-in toolchain contract currently requires Zig 0.16.0 or newer within
the 0.16 development line used by CI.

```sh
git clone https://github.com/metask-ai/metacodes.git
cd metacodes
zig build
./zig-out/bin/metacodes --help
```

The default build does not download or compile TinyKG. It selects one
manifest-pinned CLI from the checked-in cross-platform binary bundle and stages
it beside Metacodes. `highlight-zig` remains the only checked-in source
dependency. See [TinyKG integration](TINYKG_INTEGRATION.md) for the supported
matrix, provenance contract, explicit override, and manual update procedure.

Common gates:

```sh
zig build test
zig build test:lib -Doptimize=ReleaseSafe
```

With a Lean toolchain (elan) on the machine, `zig build test` also builds the
governance kernel from this checkout (`kernels:stage`, cached on the Lean
sources) and runs every kernel-gated test against it; `-Dlean-kernels=on`
turns a missing toolchain into a failure, `off` skips the kernels. On Windows
the kernel scripts run under Git for Windows' bash, never WSL's. A release
unit from source builds the kernel into a prefix of its own, `zig build
kernels:stage --prefix <lean>`, archives it with `python3
scripts/release_archive.py --kind lean-kernel <lean> <dist> ...`, and then runs
`zig build release:verify -Drelease-layout=true --prefix <u> $(python3
scripts/kernel_pins.py <lean> --archive <lean-archive>)`; `<u>/bin/metacodes
install --prefix <dir>` then installs it, without the kernel (`metacodes lean
install --from <lean>` adds it). `scripts/install.sh --dev` does all of that (plus the AgentCore SDK with `--with-sdk`)
and, with `cargo` on `PATH` and a Rust build that works, the statically
linked Rust terminal interface (`release-build.sh --staticlib`, passed as
`-Dtui-lib` and `-Dtui-notices` on `release:verify`).

The AgentCore bundle and its native consumption gates (`agentcore:test`,
`agentcore:bundle`, `agentcore:gate`) are documented once, in
[sdk/README.md](../sdk/README.md).

On Windows the same suite runs natively; keep the job count bounded because
the default is one LLVM codegen per core and the test binaries are large:

```sh
zig build test -j6
```

The Python suites need Python >= 3.9 (the macOS system `python3` suffices) and
PyYAML: `python3 -m pip install -r requirements-dev.txt`. `zig build test` runs
`python3` (`python` on Windows) from PATH, and `scripts/tests/test_python_floor.py`
keeps every script parseable at that floor.

Line endings are pinned to LF by `.gitattributes` (embedded prompt templates
take part in SHA-256 contracts), and a few gates are POSIX-only by design and
skip with a stated reason: the paid budget journal, dir_fd-anchored artifact
publication, and the anonymous-descriptor memory runtime smoke (see
`scripts/eval/tests/posix_only.py`). CI runs this suite in the `units`,
`integration` and `product` legs of the `windows-gates` job.
To exercise the POSIX-only paths from a Windows box, clone the commit into a
WSL ext4 home (not `/mnt/...`, where every file reports as executable) and run
the Python suite there.

## Auditing a different TinyKG binary

Maintainers can audit a candidate binary instead of the bundled one:

```sh
tinykg_bin=/absolute/path/to/tinykg
tinykg_sha=$(shasum -a 256 "$tinykg_bin" | awk '{print $1}')
zig build test \
  -Dtinykg-bin="$tinykg_bin" \
  -Dtinykg-sha256="$tinykg_sha"
```

Normal tests use the native bundled artifact automatically. No build, test, or
release gate searches `PATH`, downloads TinyKG, inspects a sibling checkout, or
uses an old `zig-out` artifact.
