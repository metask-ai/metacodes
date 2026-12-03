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
| `packages/runner/src/headless.zig`, `stream_json_backend.zig` | the print-mode run and its NDJSON output |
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

Subcommands such as `login`, `install`, `update` and `mcp` are the CLI's.
Messages that name a command to run next (`metacodes login …`) name
`metacodes`, the CLI that has it.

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

`zig build test:contract -Dupdate-contract` rewrites the snapshots; a change to
either part is a change of the runner's contract.
