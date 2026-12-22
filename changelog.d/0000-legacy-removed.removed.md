- **The built-in terminal interface can no longer be reached: every
  interactive session runs in `metacodes-tui`, the Rust terminal interface
  that release builds link into `metacodes` itself.** `metacodes-tui` already
  handles a pipe on stdin, `TERM=dumb` and a Windows console without VT
  processing in its line mode; `-p`, `-`, `serve` and the subcommands are
  unchanged ([doc/API.md](doc/API.md#cli-surface)).
  - `--zig-tui` (in any mode) and, for an interactive start,
    `METACODES_TUI=zig` exit 2 with an `error:` line and a `Fix:` line that
    names the flag to drop or the variable to unset.
  - A build without a terminal interface (`-Dtui=off`) exits 2 on an
    interactive start with an `error:` line and a `Fix:` line that names
    `-p/--print`, instead of falling back to another interface. A source
    build that keeps the interface as a separate `metacodes-tui` (built
    without `-Dtui-lib`, for development tests) exits 2 the same way when
    that file is missing beside `metacodes` or cannot start.
  - The flags that used to switch an interactive session to the built-in
    interface now stop an interactive start with exit 2 and `error: <flag>
    is not taken by an interactive session; pass -p/--print to run
    headless`: `--prompt-cache-key`, `--parallel-tool-calls`,
    `--response-format`, `--plugin-dir`, `--session`, `--record`,
    `--agent-teams`, `--teammate-mode` and the evaluation and harness gates
    (`--harnessmm`, `--rsi`, `--rsi-policy`, `--delivery-cadence*`,
    `--no-progress-updates`, `--progress-updates-observe`, `--host-check`,
    `--check-gate*`, `--learning-turn*`, `--verifier*`,
    `--test-integrity*`). They work as before with `-p`, `serve`,
    `--dump-prompt` and in teammate processes. `--openai-protocol` and
    `--auth-precedence` are taken by `metacodes-tui` itself (above).
  - `METACODES_API_KEY_FD`, `METACODES_RECORD_DIR` and
    `METACODES_LONG_HORIZON_ARM` no longer switch interfaces: an interactive
    start with one of them set (even to an empty value) exits 2 with
    `error: an interactive session does not read <name>; unset it, or pass
    -p/--print to run headless`. `metacodes -p` reads them as before.
  - `--team-name`, `--parent-session-id`, `--teammate-lease-id` and
    `--teammate-cwd` without `--agent-name` exit 2 in every mode instead of
    being ignored.
  - In such a source build, `metacodes-tui` started on its own exits 2 on
    an argument it does not take, or one that is not UTF-8, instead of
    starting the `metacodes` beside it. Releases ship no separate
    `metacodes-tui` file.
  - `scripts/install.sh --dev` needs `cargo`: without it the script stops
    before it builds anything, and a Rust build that fails stops the
    install, where both used to install without `metacodes-tui`. A stable
    release unit without the terminal interface linked in
    (`build.tui = "embedded"`) is refused when its manifest is written
    ([release/LAYOUT.md](release/LAYOUT.md)).
  - The built-in interface itself (`apps/cli/src/repl/`, about 48,000 lines
    of Zig) is deleted, so `metacodes` no longer carries it. For
    contributors: `zig build test:picker` and `zig build test:scrollback`
    are gone with it, `zig build test:terminal-io` now checks only the
    permission prompt (`packages/guard/src/permission/prompt.zig`), and
    `doc/TUI_STATE_ARCHITECTURE.md` and `doc/TUI_VIEWPORT_OWNERSHIP.md` moved
    to `doc/history/`.
- **The bundled browser UI is gone:** `GET /` no longer serves the
  single-page browser interface. Drive a session over the same HTTP routes
  (`/events`, `/message`, `/respond`, `/command`) or the UDS transport of
  `serve`, or use the terminal UI; the trace view at `GET /trace` stays.
- **`--web [port]` is gone, and `Config.web_port` with it from the Zig source
  API:** `metacodes --web` and `metacodes runner --web` (and `--web` given to
  the standalone `metacodes-runner` of the AgentCore SDK bundle) exit 2, and the error
  says to use `metacodes serve [port]`, which serves the same HTTP routes. `metacodes serve [port]` runs one
  session on the same routes, admission and token rules. `--web-bind`,
  `--web-token`, `--web-allow-unauth`, `METACODES_WEB_BIND` and
  `METACODES_WEB_TOKEN` stay and now shape `serve` only; without `serve` they
  are an argument error, as before without `--web` or `serve`
  ([doc/API.md](doc/API.md#web-and-daemon-http-surface)).
- **`config.json` has no `permission_mode` any more, and `FileConfig.permission_mode`
  is gone from the Zig source API:** the field was read and never applied. A
  `config.json` that still holds it at the top level is ignored with one startup
  warning that names the file; set the start mode with `--permission` or
  `permissions.defaultMode` in `.claude/settings.json`
  ([#1618](https://github.com/metask-ai/metacodes/issues/1618)).
- **`metacodes-tui` has no `/theme` command, and a saved `theme` is ignored:**
  the colors follow the terminal background, dark or light, as an `auto`
  theme did. A `theme` key at the top level of `config.json` is ignored with
  one startup notice that names the file; when it held `mono`, the notice
  says to start with `--no-theme` or set `NO_COLOR=1`, which still turn the
  colors off. A typed `/theme` goes to the model as typed, with the note for
  a line that names no command. `serve` sends it to the model the same way
  and saves nothing
  ([doc/API.md](doc/API.md#cli-surface)).
- **`metacodes-tui` has no `/kg` command:** a typed `/kg` goes to the model
  as typed, with the same note. The KG tools the model uses and
  `metacodes kg` are unchanged.
- **`metacodes-tui` has no `/cost` command:** a typed `/cost` goes to the
  model as typed, with the same note. The cost budget stop names the input
  and output tokens of the session instead of a price the interface worked
  out on its own; the runtime counts the budget.
- **`metacodes-tui` has no `/edit` command:** a typed `/edit` goes to the
  model as typed, with the same note. `/retry` still runs the last message
  again.
