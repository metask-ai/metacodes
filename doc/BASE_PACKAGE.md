# The base package

`packages/base` is a Zig package of its own: `platform` (files, processes,
signals, terminal, sockets, paths, threads) and `util` (logging, time, JSON,
TOML, the state root, pricing, the toolchain lookup) plus the highlight
adapter. It is the one part of the tree that the TUI keeps using as source
after the repository split, because none of it is the agent runtime and none
of it can go through the C ABI. Everything else the TUI needs from the kernel
goes through the AgentCore ABI ([binary ABI](AGENTCORE_BINARY_ABI.md)).

This document covers how to depend on the package, how its version moves, and
which of its file-level state a host has to hand to the kernel when both carry
their own copy.

## 1. Depending on it

The package is `packages/base/build.zig` and `packages/base/build.zig.zon`. Its
only dependency is `lib/highlight-zig` (`hl`). It exports two modules:

| Module | Root | Imports |
|---|---|---|
| `metacodes-base` | `src/root.zig` | `hl`, `platform` |
| `platform` | `src/platform/platform.zig` | none |

The modules set no target and no optimize mode; they take the importing
root's. A consumer declares the package and imports both modules, as
`tests/base_package_consumer` does:

```zig
const base = b.dependency("metacodes_base", .{});
mod.addImport("metacodes-base", base.module("metacodes-base"));
mod.addImport("platform", base.module("platform"));
```

`metacodes-base` re-exports `platform` as `@import("metacodes-base").platform`,
and both imports are the same module, so their types are the same types.

Web and daemon hosts use `wire_v1.writeHostEvent` for messages, command
results and the end of a run. They use `wire_v1.writeJournalEvent` with
an optional run context for local updates. A session opening or closing
has no run context. Both writers borrow their arguments for the call and
return a caller-owned [wire v1](WIRE_PROTOCOL.md) line. The shared
`api.model_error.View` borrows the display fields of a model error. The
caller supplies already redacted strings and keeps them alive until the
writer returns.

The host can use `metacodes-base.evaluation` to record a scored run. The
interactive CLI passes SDK events directly to `Recorder.record`. The Zig
backend in `packages/coding` uses the same projection for native events and
adds recall evidence when a run starts. Both write schema 3 JSON lines,
including token usage and tool digests. The host checks the remaining budget
against the next request's input and output bounds before sending it.

`evaluation.fromEnvironment(evaluation.RuntimeConfig, allocator)` reads the
inherited `METACODES_EVAL_METADATA_FD` and takes ownership of
`METACODES_EVAL_FD`. Keep the configuration at a stable address while its
recorders borrow the budget, file descriptor and metadata. Keep the model
and permission strings alive too. Serialize recording and budget checks
across overlapping runs. Flush and release each recorder before releasing
the configuration, which closes the output file.

The interactive CLI and the headless runner use `next_step.Advice.fromFailure`
with an SDK model error or a native model error view. An upstream failure code
such as `insufficient_quota` takes priority over the HTTP category. A null
result keeps the caller's usual guidance and needs no provider lookup.
For other results, pass the current route, local environment file path and
Metask site URL to `Advice.render`. It borrows these inputs and returns an
owned line or null. Use `.interactive` for slash commands and `.print` with
the invoked launcher name for command-line examples.

The installer writes the launcher with `app.launcher.launcherBody`.
At startup, `app.invocation.commandName` accepts a launcher name only if the
script points to this executable. Otherwise it uses a valid command from
`argv[0]` or the default command. The result borrows its input or is static.

For `login status`, the product runtime uses the SDK sign-in snapshot and
the same startup order as a normal launch. It returns an
`app.startup_view.Preview` with the winning level, the local model list
outlook and the names of accepted and ignored variables. Render it before
releasing the local configuration and the caller's arena. Credential values
stay out of the preview.

For provider commands, `app.provider_keys.Reader` lists variable names
and their sources without returning their values. A probe can request
a specific variable or the API key for a profile. Shell values borrow the
process environment. Local values are copied into the command arena before
the configuration is wiped. A stored key stays with the SDK. After login,
`Overrides` borrows the active session or the freshly loaded configuration
until the terminal has formatted the notice.

The terminal reads `app.account_catalog.Source` from the active session.
It requests only the visible rows within the count returned by `status`.
Key rows contain a label, group and suffix. Reasoning choices pair each
label with its effort value and identify the model to select. The source
borrows the session and can be queried again after a catalog refresh.
Read the rows again after a refresh because their strings borrow the catalog.

The input loop uses `session_host.Interaction.accounts`. Pass its read-only
`source` to the renderer. Call `ensureKeys()` when the account menu is visible,
including the first frame of a restored draft. Repeated calls share the
pending load. After `selectKey(index)`, poll the session's routes and read
the new models through the same source. Use `Interaction.skills` to rebuild
completions for each prompt and `terminate_requested` when waiting for input
or running a dialog.

The route picker borrows an `app.model_routes.Session` for the current
session. Its `snapshot` method returns an owned `app.model_offers.Snapshot`
that can outlive a refresh. Transfer it to the picker or call `deinit`.
A commit carries its offer ID, revision, scope and control values by value.
The returned model name borrows the active route. Format it before another
switch. The billing name is a copy and the setup variable borrows the
provider registry. A selector uses caller-supplied space for candidate IDs
and reports the total even if only a prefix fits.

For a text selection, resolve the tier once with the current route session.
Try the offer selector first. Only a catalog miss can use the resolved
session command. After either succeeds, call `finish_selection` once with
the account menu's staged choice. It saves an explicit level or reset and
returns the model, display label and output limit to print before the
next route change. A standalone `/effort` reads the active provider and
route levels with `reasoning` and uses the validated session command.
At idle, `adopt` takes completed catalogs and starts a due Metask list
refresh. While the picker is open, `poll` also checks account keys and
reports which rows need redrawing.

Use `model_routes.Session.runAlias` on the current session. Release the
returned `app.model_aliases.Result` with `deinit`. A listing owns its rows
and strings, so it can outlive the configuration document and the session.
Other results borrow command arguments and active route text until the next
change. An ambiguous selection carries up to four examples from the same
lookup, including their provider, channel, protocol and offer ID.

Use `session_host.Interaction.providers` for the live session. The list
visitor borrows each route for the call. Do not change the catalog while
visiting it. The summary gives the count and revision of that same catalog.
Enabling or disabling returns whether the provider serves the current
session. Removal calls the SDK operation supplied by the host. Returning
`null` requests settings-only removal. An error stops the change. Refresh
notifies the host before downloading the built-in OpenRouter listing and
returns both the successful count and the last per-catalog failure.

The terminal reads `session_host.Interaction.auth` to check whether the
active route uses the stored Metask sign-in. The SDK owns logout and
revocation. On success, pass the default-cleared flag to `metask_signed_out`
or the canonical provider ID and both removal flags to `provider_signed_out`.
A Metask session can switch to a preset or provider from the local configuration.
A provider logout unbinds only a route using the removed credential. Render
the change while the SDK reply and session are alive, before the next route
change. The provider ID in a missing-key result is held by value.

For sign-in, use the session's `key_overrides` with the SDK provider's
aliases. After a key grant, `refresh_listing` can start a background download.
It calls `downloading` only for a blocking download, including the fallback
when a background job cannot start. Then `signed_in` applies the new
credential to a matching route. Without an explicit model choice, a Metask
session on the same gateway picks up the new sign-in. A different gateway
returns `other_gateway` and leaves the running route in place.

For an explicit Metask model choice, call `bind_metask` after SDK storage
and roll back storage if binding fails. The choice borrows the dialog's
model list for the call. Only after the SDK finishes successfully should
`finish_metask` apply any default removal and return the active model name,
borrowed until the next route change.

When verifying a stored sign-in, call `platform.fs.regularFileIdentity`
on the descriptor used to read the file. Compare the identity alongside
the path metadata and content digest. An atomic replacement can preserve
both the bytes and timestamps. The identity uses the volume and file ID
on Windows and the device and inode on POSIX. A non-regular file returns
null. A failed identity query returns `error.StatFailed`.

For a one-shot MCP check, the CLI passes an `app.mcp_probe.Request` to the
product runtime. Adding a server selects its name, listing selects all
servers, and `--no-check` skips the call. The runtime waits for the selected
workers and closes their clients without creating server logs. All strings
in the results live in the caller's arena.

The product runtime supplies `app.session_inputs` values to the terminal,
Web and daemon session adapters. Read the current route after refreshing
credentials and get fresh model tiers before each turn. The values borrow
client and configuration data until the next change. The adapter copies
the authentication scheme into the SDK route and owns the resulting
policy JSON and permission lists. Skill discovery uses the session's
original workspace with the current additional directories and plugins.

The launcher passes `app.session_host.Terminal` to the interactive host
after startup and any requested restore. The host borrows the session,
commands, updates, graph access, I/O and notices until it returns. The
launcher retains ownership. Print startup notices once after the banner.

The terminal borrows `app.session_host.Session` while its foreground and
background sessions are open. Read a fresh `Launch` for each new session,
restore or handoff. A new session without a route binding stays ephemeral
until a model is chosen. Keep the permission callback with its own context.
An append-only permission store can supply `Permissions.remembered_count`
to skip rebuilding unchanged rules between turns. Without the callback,
read a new snapshot. Keep the previous rules if a refresh fails.

The terminal binds `app.session_host.Interaction` once. Read its settings
again before starting an input watcher. A worktree or directory change can
affect whether a saved permission will be read on the next launch. Keep
the route picker on the live session and update its selection directory
after switching foreground sessions. Use the active SDK run for input
control when available. During startup waits and compaction, the fallback
cancels the provider currently in use.

Use `Interaction.local_tools.list` on the session thread to show the
available tools without waiting for startup. It applies settled updates,
reports any registration failure, then visits built-in and dynamic tools
in order. Names and descriptions are borrowed during each visit. Before
a side query or skill needs local tools, wait while `pending` is true and
call `prepare` unless interrupted. An existing tool set stays usable during
a reconnect. Track the SDK session’s configured MCP servers separately.

Read `Interaction.model_labels` when preparing feedback. The labels borrow
the current route. When the user opts into attaching a conversation, take
both the ID and directory from the same foreground SDK session. A temporary
stand-in has no files to attach. Ask for confirmation on the masked preview
before uploading any files.

Use `Interaction.next_step` for interactive advice after a model failure.
For a side question or recap, build the prompt from the foreground history
and call `Interaction.answer_side_query` once. The caller owns the returned
text. The request offers no tools and leaves the transcript unchanged.

Resolve each memory file with `Interaction.memory_path` when listing or
editing it. The returned path uses the caller's buffer. Project and local
files follow the current working directory. User instructions come from
the home directory, and the automatic index uses the session's configured
memory directory. Omit unavailable files from the list and report a
missing directory when the user asks to edit one.

Startup and interactive resume both return a `ResumedConversation`. A
restored model name is borrowed until the next route change. For interactive
resume, validate the saved ID and replace the SDK session before passing its
directory to `Interaction.select_directory` with `.restore`. If the directory
or stored route is unavailable, keep the current model. Use `.follow` for
other foreground changes, including startup after it already restored the
route. Replay uses the current workspace and verbosity. Exit hints use the
foreground SDK session ID and only the explicit paths in `resume_options`.

After synchronizing the route, call `Interaction.turn` with the foreground
permission mode, including a pending choice. The result borrows the active
model and policy strings until the next change. Serialize the constraints
and copy the evaluation metadata before handing off a run. A skill or macro
keeps the cost budget and clears prompt-only gates. The SDK supplies the
actual request limits when it checks the evaluation budget.

For `/permissions`, use the same foreground mode as the status bar.
`Interaction.permission_report` uses a scratch arena for the rule lists
and borrows strings from the current settings. A null legacy list means
no rule file was loaded. A loaded file can have an empty list.

At idle, read the current route without refreshing credentials. Before a
turn, use one `refresh_route` result for the active route and model tiers.
Propagate a changed credential to the team and foreground and background
sessions only when `credential_changed` is true.

Web and daemon drivers bind `app.session_inputs.Updates` once per session.
Use `refresh_route` after a selection and before each run. If the credential
refresh fails, report the error and use the returned active route and tiers.
Use `record_mode` only to mirror the mode accepted by the SDK. Check user
requests through the command service before changing either model or mode.
A null `mcp_dirs` result leaves MCP to the product runtime. An empty list
still follows the workspace configuration. Retry `poll_skills` with `true`
when the last changed catalog could not be bound.

Read a fresh borrowed `Launch` through `teammate_launch` before starting
teammates. A null result disables spawning. Use the current route and
permissions, even if the lead changed models or modes after opening.
A separate worktree needs a project root and runs with configured MCP
disabled. The lead uses the result of its own MCP connection attempt.

Use `app.config_reports` for terminal diagnostics. The banner and
`Interaction.doctor_report` read current problem counts without building
a listing. Call `Interaction.config_report` for the requested section
each time the user opens it. Its arrays live in the caller's
scratch arena and its strings borrow the current configuration. Render
it before a catalog refresh, then discard the arena. Only tool events
supply a matcher. A null command denotes an empty entry and a null
timeout leaves the default implicit.

For `/cost`, compute the total from the foreground SDK session's usage
and model. Display the model name from `Interaction.model_labels`. Check
`Interaction.skills.teamwork_enabled` for new team runs. Completion uses
the same setting. Users can still inspect a saved run with
`/teamwork status` when the preview is off.

Read `Interaction.status` when rendering `/status` or `/config`. The
report borrows the active model and provider details until the next
route or catalog change. A missing provider can still mean a bound
session. Only a null binding suppresses the context line. Read context
from the foreground SDK session and use the current permission mode
and MCP connection state. For `/config path`, only read the state root.

Use `model_routes.Session.isBound()` before sending input. The
`write_notice` callback writes the applicable setup instructions for
first start or rejected input. An empty result needs no display.

Bind `app.kg_commands.Session` once and call `run` with the text after
`/kg` and a scratch arena for each command. While the graph is starting,
the result is `starting`. Once ready, the product runtime uses the active
client for status, memory sync and edits. The status lists tasks under
the shared anchor when present, otherwise under the legacy plan and
inbox roots. For `plan`, pass the returned startup directory and root ID
to the SDK plan renderer.

Render each result before the next graph operation. Lists and copied
task text live in the arena. The result can also borrow the input,
session paths and client diagnostics. Keep all of them alive until
rendering finishes.

Web and daemon adapters use `app.session_host.Session` to open an SDK
session. The single-session adapter borrows its product session from the
launcher. A multi-session daemon owns the pool and each session it takes
or opens. The pool owns the startup session until it is taken. For zero
initial sessions the runtime releases it during pool creation.

Keep the session ID in its final slot before opening. Preflight returns
an owned history directory for diagnosing format errors during opening.
Release the product transcript writer just before the SDK takes over.
The driver owns the plugin inventory and borrows the command service,
updates and abort signal. Subscribe only after publishing the first
snapshot. Stop the driver before background work and keep the product
session alive until all readers leave and SDK destruction succeeds.

The CLI passes a borrowed `app.session_commands.Commands` to its session
command handler. Use it on the session driver thread while the product
runtime owns the session. Consume the selected model name before the next
change. A model supplied in a message changes only the active session.
A model command saves the selection. Both use `app.session_models` for
tier names and provider checks against the current catalogue.

The CLI and the product runtime use `app.skill_sources.defaultSources` to
list skill directories and their priorities. The caller supplies absolute
paths and owns the arena. The function does no filesystem discovery. The
host adds plugin sources after the defaults and passes the original
priorities and namespaces to the SDK. The runtime still owns parsing,
conflict resolution and activation.

Use `app.skill_commands.Session` for interactive skill commands. Read
completions for each input and the full catalog when opening `/skills`.
The catalog keeps disabled skills so users can turn them back on. Both
views borrow the active session's strings. Discard each view and its
scratch arena before refreshing the catalog. Save only changed settings
and read the effective states again after a failed write.

Use the same parser for the input echo and command dispatch. A null
result leaves the line as ordinary text. Dispatch a parsed skill once
after built-in commands have had priority. Only the `catalog` result
requests an SDK invocation. A `handled` result can include a forked
skill that already ran.

Both executables use `app.startup.Directories.parse(argv)` with the complete
argument list, including the program name. It borrows the directory values
from that list. `consumed` counts leading directory arguments after the
program name. For example, `metacodes --state-dir a --sessions-dir=b login`
consumes three arguments before `login`. The last value for each directory
in that prefix wins. Parsing stops at the first other argument.

The terminal can forward the original arguments to the runner before
applying the directories. In the process that handles the command,
`Directories.apply` applies the leading values relative to the initial
working directory. After parsing run options, `applyRemaining` sets only
the directories that the prefix left unspecified.

The main build uses the package the same way: the root `build.zig.zon`
declares it as a path dependency, and `build.zig` takes `metacodes-base`,
`platform` and the `hl` module the package wired from it (`basePackage`,
`baseModule`, `hlModule`). There is no second module rooted at
`packages/base/src/root.zig` or `platform.zig` for packages to import. Test
and tool roots that compile one base file on its own (`test:platform`, the
`test:base` root, the toolchain probe, the release contract tool) still name
the file, since a root is not an import.

`packages/base/src/code` is not part of either module. It is the
`code_runtime` module, which compiles QuickJS from `vendor/quickjs`, and the
main build wires it from the tree as before.

`zig build layer:check` sees the package's modules: `layerWiring` maps a
dependency's source path back to its path in the repository, so a module
rooted in `packages/base` is checked against `layers.zon` whichever builder
created it.

## 2. The out-of-repo consumer and publishable archive

`tests/base_package_consumer` is a program outside the repository's build: it
declares `packages/base` as its dependency, sets `METACODES_LOG_FILE` with
`platform.paths.setEnv`, logs one line through `util.log`, reads the file
back through `platform.fs`, and runs `base.highlight.hl_adapter` through `hl`.
`zig build test:base` (part of `test:units`) copies three directories into a
fresh build directory, `packages/base`, `lib/highlight-zig` and the consumer,
and runs `zig build run` there. Nothing else of the repository is present, so a
base file that reaches outside the package, or a dependency the package does not
declare, fails the step.

Because Zig forbids a `.path` dependency that escapes a fetched package root,
in-tree `packages/base/build.zig.zon` cannot be fetched directly by URL while
`.hl` points to `../../lib/highlight-zig`. For out-of-repo consumption,
`scripts/agentcore_release.py package-base` emits a self-contained, reproducible
tarball named `metacodes_base-<agentcore-version>.tar.gz` (plus `.sha256`
sidecar):

- it includes the root `LICENSE` and tracked files from `packages/base/` except
  `packages/base/src/code/` (`code_runtime`);
- it vendors tracked files from `lib/highlight-zig/` (excluding `.gitignore`)
  under `vendor/highlight-zig/`;
- it rewrites `.hl` in the packaged `build.zig.zon` to
  `.{ .path = "vendor/highlight-zig" }`, adds `"LICENSE"` and
  `"vendor/highlight-zig"` to `.paths`, and rejects any remaining
  parent-escaping or absolute `.path` dependency.

Passing `--verify-consumer` runs `zig fetch` on the archive, serves it over
loopback HTTP, and builds and runs `tests/base_package_consumer` from a fresh
Zig global cache with `.url` + `.hash`:

```zig
.dependencies = .{
    .metacodes_base = .{
        .url = "https://github.com/metask-ai/metacodes/releases/download/agentcore-v0.22.0/metacodes_base-0.22.0.tar.gz",
        .hash = "<output of zig fetch>",
    },
},
```

Formal `agentcore-vX.Y.Z` releases publish `metacodes_base-X.Y.Z.tar.gz` alongside
the AgentCore SDK archives and language packages, and `verify-dist` verifies its
presence and byte-for-byte contents against the tagged tree. Every `main` and
maintenance push builds and verifies a development archive under
`agentcore-dev.yml` (`metacodes_base-dev-<sha>`).

## 3. Version

The version is the `.version` of `packages/base/build.zig.zon`, and only
there. It is SemVer and independent of the product version (`build.zig.zon`,
`packages/base/src/version.zig`) and the AgentCore version (`sdk/VERSION`).

The public surface is every `pub` declaration reachable from the two module
roots, the module names, and the environment variables and files the package
reads. A change is breaking when it:

- removes or renames a declaration, or changes the type, parameters, error set
  or ownership rules of one;
- changes documented behavior a caller can observe: the log line format, the
  variables `METACODES_LOG`, `METACODES_LOG_FILE`, `METACODES_HOME`, `RG_BIN`,
  the state root's resolution order, the toolchain's lookup order;
- renames a module, adds a dependency, or raises `minimum_zig_version`;
- adds file-level state that the kernel reads and a host has to set (§4).

Before 1.0 a breaking change raises the minor version and anything else the
patch version, as `sdk/VERSION` does for AgentCore. The pull request that makes
the change makes the bump. Until the TUI builds against a published base,
every consumer is in this tree and the version only records intent; nothing
checks the bump yet.

## 4. File-level state

Once the TUI links the AgentCore library, the process holds two copies of
base: the TUI's and the one compiled into the library. Each has its own
file-level variables. Environment variables are shared, because they belong to
the process; anything a setter puts into memory reaches only the copy it
was called on.

Eleven files hold such state
(`grep -rlE '^(pub )?(threadlocal )?var ' packages/base/src | grep -v _test`
at `4e673974`). They fall into three groups:

- **Host only.** The kernel never reads it, or reads its own copy and gets the
  right answer. Nothing to pass.
- **The kernel reads a host setting.** The host has to pass the value through
  the ABI's runtime configuration (`metask_agentcore_runtime_config_v1` in
  `sdk/metask/agentcore.h`) or Session configuration.
- **A process resource both copies use.** It is not a setting; two copies
  each guard their own half of it.

| File | State | Who sets it, who reads it | Group | ABI today |
|---|---|---|---|---|
| `util/log.zig` | default level, module filters, log file fd, `g_stderr_enabled`, request-id seed and counter, write mutex | Level and file come from `METACODES_LOG` and `METACODES_LOG_FILE` on the first log call in each copy. Startup (`packages/runner/src/startup.zig`) also calls `enableVerbose()` (`--verbose`) and `setStderrEnabled(false)` while the TUI owns the terminal, and the CLI passes both to the library (`apps/cli/src/kernel_runtime.zig`). Kernel packages and `packages/agentcore` log through it. | Kernel reads a host setting | Handled since ABI revision 30: `RuntimeSettingsV1` carries the level and module filters (`log_level_code`, `log_modules`), the log file (`log_file`) and whether stderr may be written (`log_stderr_code`). Without the last, a kernel copy that never sees `setStderrEnabled(false)` writes its log lines to stderr, into the TUI's screen. |
| `util/state_root.zig` | `--state-dir` override, cached resolution | Startup (`packages/runner/src/startup.zig`) calls `setFlagOverride` and `resolve()` and passes the root down; the CLI hands the same root to the library (`apps/cli/src/kernel_runtime.zig`). Core modules never call `resolve()`; they take `state_root` explicitly. In the library, `packages/agentcore` resolves it for the tables that read the user's files (`auth`, `provider`, `models`, `agents`, `mcp`, `transcript`, `kg`). | Kernel reads a host setting | Partial. Since ABI revision 30, `RuntimeSettingsV1.state_dir` sets the library copy's root (`adoptFlagOverride`). Since #1291 a Session's state root is `state_dir` when set, else `METACODES_HOME` when the process root was resolved from it, else `<workspace_home>/.metacodes` (`legacyDefault`). A root from `--state-dir` or an install's `etc/metacodes/install.json` reaches a Session only through `state_dir`. |
| `util/pricing.zig` | the configured model price table | `packages/runner/src/app.zig` installs `model_prices` from the state root's `config.json`; the CLI passes no prices to the library (`apps/cli/src/kernel_runtime.zig`). `effectiveRates` is read by `agent_loop`, `usage`, `isolated_verifier` and `evaluation_backend` in `packages/coding`. | Kernel reads a host setting | Handled since ABI revision 30: `RuntimeSettingsV1.model_prices` (`ModelPriceV1` entries), which the library installs in its copy (`installConfigured`). Without it the kernel's costs use the built-in rates while the TUI shows the configured ones. |
| `util/toolchain.zig` | layout (`development`/`release`), cached ripgrep and kernel-binary paths | The CLI passes its build's layout to the library (`apps/cli/src/kernel_runtime.zig`); `apps/metacodes/main.zig` (for `metacodes runner` and kernel subcommands) and `packages/runner/src/runner_main.zig` (AgentCore's standalone `metacodes-runner`) call `setLayout`. The kernel's grep, glob, code map and find-symbol tools call `ripgrepPath`. | Kernel reads a host setting | Handled since ABI revision 30: `RuntimeSettingsV1.install_layout_code`, which the library adopts for its copy (`adoptLayout`). The layout only orders the ripgrep lookup. Without it the library's copy stays at `development` (`RG_BIN`, beside the library, `PATH`, beside the executable, fixed fallbacks), so where no ripgrep sits beside the library it takes one from `PATH` before the release's pinned one beside the executable. The cached paths are per copy and need nothing. |
| `platform/signal.zig` | `g_keep_broken_pipe_ignored`, `g_io_restores_broken_pipe` | The CLI calls `ignoreBrokenPipe()`; every `threadedIo` in the same copy then keeps SIGPIPE at `SIG_IGN`. The CLI also declares SIGPIPE ignored to the library (`apps/cli/src/kernel_runtime.zig`). The kernel creates `std.Io.Threaded` through `threadedIo` (AI clients, sandbox admission). | Kernel reads a host setting | Handled since ABI revision 30: `RuntimeSettingsV1.signal_policy_code` (`SIGNAL_POLICY_SIGPIPE_IGNORED`), which the library applies to its copy (`ignoreBrokenPipe`). It must come with the first `runtime->create`: once that copy has created I/O without it (`g_io_restores_broken_pipe`), the declaration is `INVALID_ARGUMENT`. Without it, each `threadedIo` the library's copy creates installs std's empty SIGPIPE handler for the whole process: the EINTR on blocked `recv`/`poll`/`waitpid` that the flag exists to prevent. |
| `platform/process.zig` | `g_spawn_serial` (Windows), `g_fork_serial` (POSIX), `g_shared_spawn_lock`, `g_stdio_pipe_nonce`, the last spawn failure (`threadlocal`), `test_refuse_job_assignment` (tests) | Both copies spawn children: the TUI its editor and helpers, the kernel its tools, MCP servers and jobs. | Process resource | Not expressible as configuration. Each copy's lock only covers its own spawns, so a spawn in one copy can inherit pipe ends the other copy has open (POSIX: the gap between `pipe` and `FD_CLOEXEC` on macOS; Windows: inheritable handles). On Windows both copies count stdin pipe names from 0 under the same process id, and a name in use fails `CreateNamedPipeW` (one instance). Handled since ABI revision 30: the host passes the library's `lock_process_spawn`/`unlock_process_spawn` to `shareSpawnLock`, after which every spawn of its copy takes the library's lock, and each copy names its stdin pipes after the address of its own counter ([AgentCore binary ABI](AGENTCORE_BINARY_ABI.md), "Child-process serial lock"). |
| `platform/terminal.zig` | Windows console code pages, console input buffer, win32-input-mode decoder, replay buffer, exit restore | The TUI. Kernel code reads the terminal only when no UI requester is set: `packages/guard/src/permission/prompt.zig` and `packages/coding/src/tools/ask_user.zig` fall back to `isatty(0)` and `readInput(0, …)`. | Host only | Not needed, provided the TUI always sets `on_ui_request`. A kernel copy reading stdin itself would bypass the TUI's replay buffer and decoder. |
| `platform/paths.zig` | per-function UTF-8 buffers (Windows), `test_self_exe_override` (tests) | Every call rereads the environment into its own buffer. | Host only | Not needed. |
| `platform/net.zig` | `wsa_started` | Each copy calls `WSAStartup` once; Windows counts the calls. | Host only | Not needed. |
| `highlight/hl_adapter.zig` | `rule_mutex` around `hl`'s lazily built rule table | Each copy has its own `hl` and its own table. | Host only | Not needed. |
| `tools/test_tmp.zig` | `dir_made` | Test builds only. | Host only | Not needed. |

So the runtime configuration needed five additions before the TUI moves onto
the ABI: log settings, an explicit state root, the model price table, the
install layout and the SIGPIPE declaration. Revision 30 added them as
`RuntimeSettingsV1`; a Session's state root follows `state_dir`, then
`METACODES_HOME` when the process root came from it, and otherwise stays
`<workspace_home>/.metacodes` (the
`util/state_root.zig` row, #1291). `process.zig`
needed a code change, not a field: the shared serial lock above. The same
analysis, with the state outside `base` that travels the same way
(`packages/coding/src/core/context_caps.zig`'s `configureStateRoot`, which
`RuntimeSettingsV1.state_dir` also sets), is in the
[repository split design](REPO_SPLIT_DESIGN.md) §4.3.

## 5. Open items

- `packages/base/src/version.zig`, `version_info.zig` and
  `release_contract.zig` are the product's version and release metadata, not
  base facilities. They move to the product's side when the repositories
  split.
- Nothing checks the version bump yet (§3). A check that compares the public
  declarations of the two roots against the base ref would make the rule
  enforceable.
- The CLI and headless runner import `metacodes-base` directly for launcher
  detection and failure guidance. The runner still reaches other base
  facilities through `metacodes-internal`.
