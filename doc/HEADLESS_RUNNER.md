# Headless runner

`metacodes-runner` runs one prompt without a terminal UI and exits. It is the
kernel's own executable: Bench, `scripts/eval` and other automation drive it
instead of the `metacodes` CLI, so they do not depend on the TUI. Its command
line and its stdout are a contract, held by `zig build test:contract`.

## Where it lives

The runner is the `runner` package (`packages/runner/`, [layers.zon](../layers.zon)),
between `agentcore` and `cli`; nothing in it imports `cli`. It holds the
startup both executables share:

| File | What it is |
|---|---|
| `packages/runner/src/startup.zig` | argument parsing, provider and credential resolution, `App` initialization and the dispatch of a run (`-p`, `--resume-response`, `teamwork run`, a teammate process, `--dump-prompt`) |
| `packages/runner/src/app.zig`, `app/` | the `App`: configuration, provider routing, MCP and TinyKG startup, session state |
| `packages/runner/src/model_picker.zig` | the `/model` picker's state, which the `App` holds and the TUI draws: the models and routes on offer and the choice the host applies through the kernel |
| `packages/runner/src/next_step.zig` | what to do when a request failed because the sign-in or key was rejected or the balance ran out: the last line of the failure, naming slash commands in the TUI and command lines under `-p` |
| `packages/runner/src/teamwork_host.zig` | the `App` as Teamwork's host (`teamwork.command.AppHost`), for `teamwork run` and the TUI's `/teamwork` |
| `packages/runner/src/web_surface.zig` | how `--web` and `serve` expose their HTTP server (`Surface`): the bind address, the `--web-token` check, `--web-allow-unauth` and the default `--max-sessions` |
| `packages/runner/src/headless.zig`, `stream_json_backend.zig` | the print-mode run and its NDJSON output |
| `packages/runner/src/kernel_commands.zig`, `sealed_cli.zig` | the kernel's own subcommands: `doctor`, `kg`, `kgd`, `ledger` and `sealed` |
| `packages/runner/src/root.zig` | the `metacodes-runner` module, which re-exports the files above and is how `cli` reaches them |
| `packages/runner/src/runner_main.zig` | the `metacodes-runner` executable |

`metacodes` (`apps/cli/src/main.zig`) calls the same `startup.start` and adds
what belongs to the terminal UI through `startup.Frontend`: the help text, the
update offer, the theme and splash, `--web`, `serve` and the interactive
session. `metacodes -p …` and `metacodes-runner -p …` therefore run the same
code.

`zig build` installs it as `bin/metacodes-runner` beside `bin/metacodes`
(`zig build runner` builds only the runner), and every release unit ships it
([release/LAYOUT.md](../release/LAYOUT.md)); `release:verify` checks that its
`--version --json` is byte-identical to the CLI's.

Bench selects it per job: `--ak executable=metacodes-runner` on the Harbor
agent, or `METACODES_HARBOR_EXECUTABLE=metacodes-runner`; the default is
still `metacodes`. The adapter smoke takes the same choice,
`python3 -m bench.harbor.smoke --bundle <prefix> --executable metacodes-runner`.

## Command line

```text
metacodes-runner [--state-dir <dir>] [options] -p <prompt>
metacodes-runner [--state-dir <dir>] [options] - < <prompt-file>
metacodes-runner [--state-dir <dir>] [options] --resume-response <json>
metacodes-runner [--state-dir <dir>] --preview=teamwork teamwork run --request-file <file> --approve [...]
metacodes-runner [--state-dir <dir>] teamwork status <id> [--json] | teamwork resume <id> --approve
metacodes-runner [--state-dir <dir>] doctor [--json | --plain] [--strict]
metacodes-runner [--state-dir <dir>] kg install [--config <path>] [--store <path>] [--port <port>]
metacodes-runner [--state-dir <dir>] kgd [--config <path>] [--store <path>]
metacodes-runner [--state-dir <dir>] ledger metask
metacodes-runner [--state-dir <dir>] sealed <install|list|bind|unbind|ledger|serve> [...]
metacodes-runner --version [--json]
```

The options are the print-mode options of `metacodes`
([API.md](API.md#cli-surface)), parsed by the same parser: among them
`--provider`, `--model`, `--permission`, `--preview=<feature>`, `--no-theme`,
`--json` and `--stream-json`. `--check-providers` and `--dump-prompt` work as
they do in `metacodes`. A process-mode teammate (`--teammate …`), which a session started with
`--teammate-mode process` spawns from its own executable, is supported too.

What belongs to the terminal UI is refused with exit code 2 before any
provider, MCP server or session starts:

| Invocation | Error |
|---|---|
| no prompt, no `--resume-response` | `no prompt: pass -p <prompt>, \`-\` to read it from stdin, or --resume-response <json> …` |
| `--web <port>` | `--web belongs to \`metacodes\`; …` |
| `serve <port>` | `serve belongs to \`metacodes\`; …` |

`login`, `logout`, `install`, `update`, `mcp`, `providers` and
`terminal-setup` are the CLI's. Messages that name a command to run next
(`metacodes login …`) name `metacodes`, the CLI that has it.

## Kernel subcommands

`doctor`, `kg`, `kgd`, `ledger`, `sealed` and `teamwork` (`run`, `status`,
`resume` and the teamwork MCP server) only read and write kernel state and
print text or JSON, so they belong to the runner. `metacodes <subcommand>`
takes the same arguments, reads the same stdin and prints the same stdout,
stderr and exit code, because both executables call the same entry,
`kernel_commands.run` (`teamwork` goes through `startup.start`). The only
thing each executable adds is how it starts the kernel first: `metacodes`
creates its AgentCore Runtime, the runner sets the state root directly.

Usage lines keep naming `metacodes` (`usage: metacodes kg install …`), as
the other messages do.

Once the TUI is built against a kernel release bundle instead of this
package, it cannot call `kernel_commands.run`. `metacodes <subcommand>` then
starts the `bin/metacodes-runner` that ships beside it with its whole argv
unchanged, a leading `--state-dir <dir>` included, inherits stdin, stdout and
stderr, and exits with the runner's exit code. The contract test below already holds both
executables to the same output, so that switch changes nothing users see.

Exit codes are those of `metacodes -p`: 0 when the run ended its turn (or hit
its turn, budget, tool-loop or stall limit), 2 when it suspended waiting for
`--resume-response`, or for a usage error, and 1 for any other failure.

## Output

With `--json --stream-json`, stdout carries one NDJSON event per line, the
same events `metacodes` prints, ending with the single `result` event;
diagnostics go to stderr. With `--json` alone, stdout is the one result
object.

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
