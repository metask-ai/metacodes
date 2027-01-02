# Headless runner

`metacodes runner` runs one prompt without a terminal UI and exits. In the CLI
release unit it is built directly into `bin/metacodes` rather than shipped as a
separate `bin/metacodes-runner` executable; the AgentCore SDK bundle continues
to carry standalone `bin/metacodes-runner[.exe]` for consumers that do not ship
the CLI. Its command line and its stdout are a contract, held by
`zig build test:contract`.

## Where it lives

The runner is the `runner` package (`packages/runner/`, [layers.zon](../layers.zon)),
between `agentcore` and `cli`; nothing in it imports `cli`. Both executables start with
the base package and pass the selected directories to the product runtime.

| File | What it is |
|---|---|
| `packages/base/src/app/startup.zig` | process setup, leading `--state-dir` and `--sessions-dir`, state and session root resolution |
| `packages/runner/src/arguments.zig` | run options, stdin and image/file inputs |
| `packages/runner/src/configuration.zig` | state-root configuration loading and notices, provider Host construction, preview selection and provider credential resolution, help and sign-in storage/refresh/scoping; shared product services without an `App` dependency |
| `packages/runner/src/routing.zig` | provider routes, stored selections and presets, model-list cache and renewal; shared product services without an `App` dependency |
| `packages/runner/src/startup.zig` | frontend presentation, credential lifetime, `App` initialization and the dispatch of a run (`-p`, `--resume-response`, `teamwork run`, a teammate process, `--dump-prompt`) |
| `packages/runner/src/app.zig`, `app/` | the `App`: configuration, provider routing, MCP and TinyKG startup, session state |
| `packages/runner/src/model_listing.zig` | live session offers, credential readiness, provider notes and the selection submitted to the kernel |
| `packages/runner/src/next_step.zig` | looks up the route behind the failed request, including a provider disabled after selection. The CLI and `-p` classify the failure and format the last line with `packages/base/src/next_step.zig` |
| `packages/runner/src/teamwork_host.zig` | the `App` as Teamwork's host (`teamwork.command.AppHost`), for `teamwork run` and the TUI's `/teamwork` |
| `packages/runner/src/web_surface.zig` | how `serve` exposes its HTTP server (`Surface`): the bind address, the `--web-token` check, `--web-allow-unauth` and the default `--max-sessions` |
| `packages/runner/src/headless.zig`, `stream_json_backend.zig` | the print-mode run and its NDJSON output |
| `packages/runner/src/kernel_commands.zig`, `sealed_cli.zig`, `import_cli.zig` | the kernel's own subcommands: `doctor`, `import`, `kg`, `kgd`, `ledger` and `sealed` |
| `packages/runner/src/root.zig` | the `metacodes-runner` module, used by the product launcher and runner fixtures |
| `packages/runner/src/runner_main.zig` | the `metacodes-runner` executable |

`metacodes` (`apps/metacodes/main.zig`) calls the same `startup.start`.
The CLI module at `apps/cli/src/main.zig` supplies
what belongs to the terminal UI through `base.app.startup.Frontend`: the help text, the
update offer, the theme and splash, `serve` and the interactive
session. `metacodes -p …`, `metacodes runner -p …` and the AgentCore bundle's
`metacodes-runner -p …` therefore run the same code.

`zig build` installs only `bin/metacodes` for the CLI release unit
([release/LAYOUT.md](../release/LAYOUT.md)); `release:verify` checks that
`bin/metacodes runner --version --json` is byte-identical to
`bin/metacodes --version --json`. `zig build runner` still builds the standalone
`bin/metacodes-runner` for the AgentCore SDK bundle and runner fixtures.

Bench defaults to `metacodes-runner` from the AgentCore bundle
and still allows selecting `metacodes` per job via `--ak executable=metacodes`
on the Harbor agent or `METACODES_HARBOR_EXECUTABLE=metacodes`. The adapter
smoke takes the same choice,
`python3 -m bench.harbor.smoke --bundle <prefix> --executable metacodes-runner`.

## The separate runner archive

Each `agentcore-v<version>` GitHub release also has
`agentcore-runner-<version>-<target>.tar.gz` (`.zip` on Windows), a `ReleaseSafe`
build of the same runner for testing and evaluation. The runner inside the
bundle is a `ReleaseSmall` build. The archive holds `bin/metacodes-runner[.exe]`,
two licenses and `runner-manifest.json`, whose `agentcore.manifest_sha256` is the
SHA-256 of the `manifest.json` of the one bundle it was built with. Check it
against the release's `SHA256SUMS`, compare that field with the bundle, and
unpack it over a copy of the bundle, where it replaces the bundled runner:

```sh
cp -R <bundle> <copy>
tar -xzf agentcore-runner-<version>-<target>.tar.gz --strip-components=1 -C <copy>
```

The copy no longer matches its own `manifest.json`, which pins the bundled
runner. Use it only to run the runner: `check-runner` and the archive, wheel and
Node package scripts refuse it, so package from the original bundle.

The runner finds ripgrep, TinyKG and the Lean kernel relative to its own
location, so it works only in the `bin/` of that copy. From a checkout, with the
target and Lean kernel options of `agentcore:bundle`:

| Command | Result |
|---|---|
| `zig build agentcore:runner` | the bundle, and beside it `<prefix>/agentcore-runner/<resolved target>/` |
| `zig build agentcore:runner-archive` | the archive and its `.sha256`, in `-Dagentcore-archive-dir` |
| `python3 scripts/agentcore_release.py check-runner --bundle <bundle> --runner <archive or directory>` | `doctor --strict` of that runner in a copy of the bundle; exit code 1 and the findings when it does not belong to the bundle or fails |

## Command line

```text
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] -p <prompt>
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] - < <prompt-file>
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] --resume-response <json>
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] --preview=teamwork teamwork run --request-file <file> --approve [...]
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] teamwork status <id> [--json] | teamwork resume <id> --approve
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] doctor [--json | --plain] [--strict]
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] feedback reproduce <FB-id | report.zip>
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] feedback send | export [...]
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] import <claude-code|codex|workbuddy|dsh> <session-file>
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] kg install [--config <path>] [--store <path>] [--port <port>]
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] kgd [--config <path>] [--store <path>]
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] ledger metask
metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] sealed <install|list|bind|unbind|ledger|serve> [...]
metacodes runner --version [--verbose | --json]
```

The options are the print-mode options of `metacodes`
([API.md](API.md#cli-surface)), parsed by the same parser: among them
`--provider`, `--model`, `--permission`, `--preview=<feature>`, `--no-theme`,
`--timeout <seconds>`, `--json` and `--stream-json`. The `--timeout` timer
starts after MCP servers finish connecting; MCP server startup uses its own
connection timeout. `--check-providers` and `--dump-prompt` work as
they do in `metacodes`. A process-mode teammate (`--teammate …`), which a session started with
`--teammate-mode process` spawns from its own executable, is supported too.

What belongs to the terminal UI is refused with exit code 2 before any
provider, MCP server or session starts:

| Invocation | Error |
|---|---|
| no prompt, no `--resume-response` | `no prompt: pass -p <prompt>, \`-\` to read it from stdin, or --resume-response <json> …` |
| `serve <port>` | `serve belongs to \`metacodes\`; …` |

`login`, `logout`, `install`, `update`, `mcp`, `providers` and
`terminal-setup` are the CLI's. Messages that name a command to run next
(`metacodes login …`) name `metacodes`, the CLI that has it.

## Kernel subcommands

`doctor`, `import`, `kg`, `kgd`, `ledger`, `sealed` and `teamwork` (`run`,
`status`, `resume` and the teamwork MCP server) only read and write kernel
state and print text or JSON, so they belong to the runner.

`metacodes doctor`, `feedback`, `import`, `kg`, `kgd`, `ledger` and `sealed` run
directly in `apps/metacodes/main.zig` before `cli.prepare(init)`, with
`feedback.build` and `toolchain.layout` set explicitly from `build_info`. For
`feedback reproduce` without `--no-resume` or `--restored-json`, the session is
restored in-process and the launcher replaces itself (`execReplacing`),
internally forwarding `--resume` with the restored session handle (and
`--model` when reported) without exposing session IDs in user-facing hints,
without a child runner process or temporary handoff file. `install` and `update` stay in the CLI. On Windows,
when upgrading from a release that listed `bin/metacodes-runner.exe`, if the
dropped executable cannot be deleted because another process holds it open,
`install` renames it to `bin/metacodes-runner.exe.<pid>.old` and `update`
removes it on a later run. `teamwork` still goes through
`startup.start` in both executables.

`feedback reproduce` is split, since the runner opens no interactive session.
The runner restores the report's session and never resumes it; given
`--restored-json <file>` it also writes one JSON line to that file,
`{"session_id","state_root","model"}`. Without `--no-resume`, `metacodes
feedback reproduce` runs the runner as a child in the same process group,
with stdin, stdout and stderr inherited and `--restored-json` naming a
temporary file, so Ctrl+C stops both; on success it opens the restored session
internally with `metacodes --state-dir <root> --resume <restored-session> [--model <model>]`
(while user-facing hints print `--resume '<title>'` on macOS/Linux or
`--resume "<title>"` on Windows, falling back to bare `--resume` when a title
cannot be safely quoted for all Windows shells). With
`--no-resume`, or for its help and usage errors, it hands the command over
like the others.

With `METACODES_LOG` set, these subcommands no longer print the AgentCore
Runtime's `runtime settings applied` line, since the runner sets the state
root directly instead of creating a Runtime. The contract test below holds
both executables to the same stdout, stderr and exit code.

Usage lines keep naming `metacodes` (`usage: metacodes kg install …`), as
the other messages do.

Exit codes are those of `metacodes -p`: 0 when the run ended its turn (or hit
its turn, budget, tool-loop or stall limit), 2 when it suspended waiting for
`--resume-response`, or for a usage error, and 1 for any other failure.

## Output

With `--json --stream-json`, stdout carries one NDJSON event per line, the
same events `metacodes` prints—including `wait_notice` (`seq`, `active`,
`kind`, `elapsed_ms`, `remaining_delay_ms`, `attempt`, `max`, `reason`,
`leave_recovery_note`, `outage_elapsed_ms`), `retry_notice` (`attempt`, `max`,
`delay_ms`, `next_attempt`, `outage_elapsed_ms`, `retracted_visible_output`,
`reason`), and `retry_attempt` (`attempt`, `max`,
`outage_elapsed_ms`, `reason`; connection retries and same-turn mid-stream
re-issues count their attempts separately from `1`; all three share one
awake-clock `outage_elapsed_ms` origin: connect start for
`connection_failed`/`dns_failed`/`tls_failed`, disconnect detection for
`stream_interrupted`, reset on recovery and `0` for non-outage reasons)—ending
with the single `result` event;
diagnostics go to stderr. With `-p` or `-p --json` (without `--stream-json`),
waiting for response headers (20s, then every 1m) or new body content (60s,
then every 1m) writes plain non-spinning lines (`Still waiting for a response · <elapsed>`
or `No new content for <elapsed>`) to stderr alongside retry lines, leaving
stdout unchanged; with `--json` alone, stdout is still the one result object.
When `METACODES_EVAL_METADATA_FD` enables the lockless `EvaluationBackend`,
`EvaluationBackend` intentionally keeps `supports_async_wait_notice = false`,
so `TeeBackend`'s AND-gate disables asynchronous `wait_notice` emission to
preserve concurrency safety for the lockless evaluation backend.

## The contract tests

`tests/contract/contract_test.zig` holds the runner to two things:

- **The same run as `metacodes`.** Every fixed scenario under
  `tests/contract/scenarios/` (a single turn, tools, permission denials, a
  subagent, MCP, compaction, provider errors and retries, a cut stream,
  interrupts) is run through both executables against the mock provider, and
  both must reproduce the same snapshots: the provider request bytes, the
  stream-json events and the session files.
- **Its own command line.** `tests/contract/runner/` records the help text,
  `teamwork --help`, `--check-providers` and the refusals and errors above,
  with their exit codes.
- **The same kernel subcommands as `metacodes`.** Each case in
  `kernel_command_cases` (help, usage errors, empty state and `doctor` reports
  for `doctor`, `kg`, `kgd`, `ledger`, `sealed` and `teamwork`) runs through
  both executables and must print the same stdout and stderr with the same
  exit code. The Bench invocation, `--preview=teamwork teamwork run
  --request-file … --approve --events`, runs against the mock provider through
  both and must record the same seat and phase changes, exit code and
  `teamwork status`.

`zig build test:contract -Dupdate-contract` rewrites the snapshots; a change to
either part is a change of the runner's contract.
