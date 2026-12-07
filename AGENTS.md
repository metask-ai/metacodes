# Contributor instructions

These rules apply to the entire repository.

## Engineering contract

- Use the Zig version declared by `build.zig.zon` and CI. Verify unfamiliar
  standard-library APIs against the installed toolchain instead of relying on
  memory from another Zig release.
- Toolchain compatibility and Zig API compatibility are separate contracts. The
  Zig API snapshot records the Zig version it was generated with, and
  `test:contract` fails when the toolchain differs from it or from
  `build.zig.zon`. Upgrade the toolchain in its own PR and regenerate the
  snapshot there with `-Dupdate-contract`; never combine it with a package
  split or with removing or renaming public exports (`tests/README.md`).
- Develop type first: define the state model and signatures, then let the compiler
  drive the implementation.
- Make illegal states unrepresentable. Prefer tagged unions, distinct ID types,
  explicit error sets, and compile-time validation over optional-field protocols.
- Every allocation has an owner. Name allocators by lifetime (`gpa`, `arena`,
  `scratch`) and place `defer` immediately after successful resource acquisition.
- Path-taking file operations go through `packages/base/src/platform/fs.zig` (`open`,
  `openZ`, `mkdir`, `rmdir`, `chdir`, `chmod`, `fopen`, `unlinkPath`,
  `renameReplace`, `exists`, `realpath`, `finalPath`, `getCwd`) and the
  environment/cwd through `platform.paths`/`util.fs`, never through the
  `std.c.*` spellings: on Windows those are the narrow CRT entry points, which
  decode UTF-8 paths with the ANSI code page and reach a different file than
  the wide-character checks do (POSIX-only code and fixed ASCII device paths
  such as `/dev/null` are the only exceptions). `realpath` is lexical on
  Windows; use `finalPath` when you need the physical path. Read errno through
  `pfs.lastErrnoIs`/`pfs.errnoTag`, not a bare `@enumFromInt` or
  `std.posix.errno`.
- Create every `std.Io.Threaded` through `platform.signal.threadedIo`, never
  `std.Io.Threaded.init`: std's init replaces the ignored SIGPIPE with a
  handler, and a delivered SIGPIPE turns any thread's blocked syscall into
  EINTR (`zig build test:io-threaded` enforces it).
- Spawn production threads through `platform.thread.spawn(stack, ...)`, never
  `std.Thread.spawn`: std's 16 MiB default stack is a 16 MiB commit per thread
  on Windows. Pick the `Stack` class by what the thread runs; outside test
  blocks `zig build test:thread-stack` enforces it.
- The REPL's SIGWINCH handler has no SA_RESTART either. In `apps/cli/src/repl/`, read
  keys through `input.readKey` or check `input.retryInterruptedRead` right
  after a raw read, and write to the terminal through `pfs.writeAll`; a call
  that cannot see EINTR says `// no EINTR: <reason>` on its line
  (`zig build test:terminal-io` enforces it).
- Stop a child process tree through the one shared stop routine in
  `platform.process`, never a new TERM/KILL sequence. It claims the job under
  the registry lock, sends TERM to the whole process group (Job Object on
  Windows), sets the KILL time from when TERM was actually sent, sends KILL to
  the whole group when the grace period ends even if the leader has exited,
  and reaps the leader last. A time limit is enforced by the registry's single
  timer thread, which must exist before the child is spawned; it never depends
  on the model polling for notifications, and expired jobs are stopped in
  parallel, not one grace period after another.
- The TUI's scrollback has no undo: in `apps/cli/src/repl/`, only the Renderer
  (`RenderRegion`) erases the screen or writes past the inline region. Erase
  with ED 0, reset the screen only through `RenderRegion.resetScreen`, climb
  with relative moves instead of saving the cursor, and send scrollback text
  through the Renderer; any other direct terminal write is listed with its
  reason ([doc/TUI_VIEWPORT_OWNERSHIP.md](doc/TUI_VIEWPORT_OWNERSHIP.md);
  `zig build test:scrollback` enforces it).
- Session state leaves the machine for a service only where the user named it.
  No built-in destination that is on by default is a non-loopback `http://`
  URL, and the CLI takes no built-in System-One advisor (`jev.BUILTIN_DEFAULT`
  is for a host that sets `Config.jev_builtin_default`, none here): name a
  service in `config.json` or the environment, or use https
  (`zig build test:builtin-egress` enforces it, #474).
- Receive an HTTP response with `http_connection.receiveHead` and
  read its body with `http_connection.bodyReader`
  (`packages/ai/src/api/http_connection.zig`), never with std's `Request.receiveHead`,
  `Response.reader` or `Reader.bodyReader`: Zig 0.16 reads the body of a
  1xx, 204 or 304 answer, and `Request.deinit` drains it, until the server
  closes the connection (`zig build test:http-answer` enforces it, #579).
- A request that sets `keep_alive = false` calls
  `http_connection.keepServerOpen` before it is sent. Otherwise std writes
  `connection: close` for it, the server closes right after its last byte,
  and behind a transparent proxy that close can overtake the end of the
  answer (`zig build test:keep-server-open` enforces it, #573, #661).
- Agents do not write comments, doc comments or docstrings. Let names, types
  and structure carry the meaning, and put the reasoning behind a change in
  its commit message or PR description. The exceptions are what this file or
  a check requires (`// no EINTR: <reason>`, the stated reason for a listed
  terminal write), tool directives (`# shellcheck disable=...`, `# noqa`,
  `# type: ignore`) and shebangs. Leave existing comments alone unless the
  code they describe changes; then correct or delete them.
- Preserve the kernel boundaries: plugins cannot replace the AgentLoop or bypass
  permission, sandbox, budget, formal verdicts, TinyKG admission, or artifact CAS.
- Packages depend downward only. `layers.zon` declares the packages from the
  lowest (`base`) to the highest (`cli`, then `testing`, `tests` and `cli_tests`) and
  assigns every `.zig` file under `packages/`, `src/`, `apps/` and `tests/` to
  one of them by path. Each lower package (`base`, `lsp`, `ai`, `kernel`,
  `guard`, `jev`, `telemetry`, `coding`, `session`, `teamwork`) is the
  directory `packages/<package>/` and the named module
  `metacodes-<package>`, rooted at
  `packages/<package>/src/root.zig`. A file reaches another package only
  through that module and names the file it uses,
  `@import("metacodes-base").util.log`: the root re-exports its package's
  files by their path (a file beside a directory of the same name is
  `<name>_root`, as `tools_root` and `permission_root`), a new file is added
  to its package's root in the change that adds it, and a relative import
  cannot leave the package's directory. `build.zig` wires each package module
  to the packages below it and nothing else (`packageModules`), so the
  compiler holds the boundary. A package's `allowed_dependencies` lists the
  packages it may import, never the ones that import it, and names only
  packages declared before it. `zig build layer:check` holds every `@import`
  to those lists from the file that writes it, test blocks and named modules
  included, and every `build.zig` module import too, and finds package
  cycles, deep imports into another package's files and module roots wide
  enough to reach packages they may not depend on. `layer_baseline.zon`
  lists the violations the tree still has, which is none: a new one fails
  (`zig build layer:baseline` prints the baseline that matches the tree).
  The kernel's `kernel_budget` (lines and the packages it reaches) only goes
  down, except in a change of its own: `max_lines` may rise together with a
  new `raise_reason` in a PR that does not itself grow the kernel past the
  base's budget, and the code that needs the room follows. CI checks the PR
  against its base (`zig build layer:check -Dlayer-base=<ref>`), and a local
  run without `-Dlayer-base` (not under `CI`) checks against where `HEAD`
  left `origin/main`, skipping the comparison when there is none; both fail
  when the baseline or the budget grows or `allowed_dependencies` widen,
  unless the layering PR of its own carries the `layer-widening` label
  (`doc/CI_DESIGN.md` §2). An exemption in `layer:check`'s base comparison
  names the categories it applies to (upward, deep, wiring, wide roots) and
  never excuses a new upward entry.
  Add it with a failing self-test for each way the same edge can appear (an
  in-place reassignment in `layers.zon`, a file moved by git, a new package);
  these must reach the same verdict. A change to the layering itself goes in
  its own PR. `src/` holds only the `facade` package, between `teamwork` and
  `agentcore`: `src/lib.zig`, the `metacodes-core` module that re-exports the
  lower packages, and `src/internal.zig`. `runner`, between `agentcore` and
  `cli`, holds the startup and headless run code that `cli` and the headless
  runner share. It is the directory `packages/runner/` and the named module
  `metacodes-runner`, rooted at `packages/runner/src/root.zig`; it reaches
  the lower packages only through `metacodes-internal`, and `cli`
  reaches it only through `metacodes-runner`, naming the file it uses.
- `kernel` is the counterpart of pi's `pi-agent-core`: `packages/kernel/src/`
  holds only `conversation`, `message`, `session_id`, `result_budget` and the
  minimal loop (`loop`, `types`, `executor`), and its root is how other
  packages reach it: the loop, the hooks (`prepare_request`, `before_tool`,
  `after_tool`, `finish_turn`, `event`, run in the order the caller lists
  them), the tool interface and the sequential and parallel executor, tested
  only with a fake provider and fake tools. `core/agent_loop`,
  `core/tool_exec` and `core/protocol/` are the loop with every peripheral
  attached, pi's `AgentSession`, and belong to `coding`, except `ui_backend`
  and the three protocol files `PermissionContext` is typed with (`ui_event`,
  `ui_request`, `permission_choice`), which belong to `guard`. `agent_loop`
  and `tool_exec`
  run on `kernel` for provider history projection (`appendHistoryMessage`),
  turn driving (`drive`), assistant message draft assembly (`AssistantDraft`),
  and tool batch dispatch/worker execution (`executor.dispatchBatches`,
  `executor.runWindow`), while `agent_loop.Options` keeps its public shape.
- `cli` uses `base` directly and reaches every other lower package only
  through the `metacodes-internal` module, rooted at `src/internal.zig` (in
  `facade`, and not part of `metacodes-core`). Every module rooted at a `cli`
  file imports `metacodes-base`, `platform` and `metacodes-internal`, and
  `cli` files name the file they use, `@import("metacodes-base").util.log`,
  `@import("platform").fs`, `@import("metacodes-internal").core.agent_loop`.
  `layers.zon` lists `base`, `facade`, `agentcore` and `runner` as `cli`'s
  dependencies, so `layer:check` fails a `cli` file or module wiring that
  names another lower package directly.
  `src/internal.zig` keeps one namespace over the lower packages, laid out as
  the tree was before they were split (`core`, `tools`, `api`, ...), and each
  of its entries names the package file it stands for,
  `@import("metacodes-coding").core.agent_loop`; exporting a file it does not
  have yet is one more such entry. The lower named modules `hl` and
  `code_runtime` are wired to the packages that use them and to
  `metacodes-internal`. The AgentCore ABI is the
  exception the repository split moves `cli` onto: `cli` modules import the
  Zig SDK as `agentcore-sdk` and, until the TUI links a kernel release bundle,
  the ABI itself as `agentcore-abi` over the same package modules
  ([doc/REPO_SPLIT_DESIGN.md](doc/REPO_SPLIT_DESIGN.md) §8.2).
  `subsystem:boundary` reads each use of an entry module, `metacodes-internal`
  or a package's, as an import of the file or module it names, and counts a
  use that names no file (an alias) as a violation. A package's tests run in the test binary rooted at
  its own module: `zig build test:<package>` (part of `test:units`) and, for
  the core suite, `zig build test:lib`, which is one sharded binary per
  package and one for `src/lib.zig`.
- Provider-visible bytes are a cache contract. Runtime generation, plugin paths,
  journals, timestamps, and equivalent configuration churn must not enter prompts.
- TinyKG is a separately built external binary dependency. The repository owns one
  manually reviewed cross-platform binary bundle, selected by target and pinned
  by SHA-256. Never add TinyKG source vendoring, download-on-build, `PATH` search,
  sibling-checkout discovery, or stale build-output fallback.

## Preview features

Preview is for new harness capability: what the agent can do or what reaches
the model or a host (tools, prompts, protocols, run gates, Teamwork). A
user-experience change to the CLI or TUI, such as input, rendering, terminal
integration or copy and paste, is not a preview feature: it ships enabled,
without a switch.

Every preview feature has its own switch; there is no umbrella flag to hide a
new feature behind. Users pick features one by one with
`--preview=<list>` / `--no-preview=<list>` or a root `"preview"` object in
`config.json`, and `--preview` / `--no-preview` / `"preview": true` switch them
all ([doc/API.md](doc/API.md#preview-features)). When you add a preview feature:

- Add its name to `PreviewFeature` and a field of the same name to
  `PreviewFeatures` in `packages/ai/src/types.zig`, shrinking `_unused` by one bit; `all`,
  `has`, `with` and `max_arg_len` derive from the enum, and a field without a
  matching name fails to compile. The name is what users type, so use
  `snake_case`.
- Gate the feature on its own field and nothing else: `opts.preview.<name>`,
  `ctx.preview.<name>`, or `.preview_feature = .<name>` on a tool's registry
  entry. Never gate on another feature's field, on "any feature enabled", or on
  a new `bool`; never require `--preview` in addition to a flag of its own.
  A feature that already has a dedicated selection flag (HarnessMM's
  `--harnessmm`, RSI's `--rsi`) is selected by that flag alone.
- Pass the existing `preview.Features` value through; do not add a parallel
  field. Child agents, Teamwork seats and teammate processes already inherit
  the resolved set.
- Prove independence with an L2 test: `--preview=<name>` enables it,
  `--preview=<another feature>` and `--no-preview=<name>` leave it off, and a
  saved `{"preview": {"<name>": true}}` enables it
  (`apps/cli/tests/component/state_env_test.zig` shows the pattern for the CLI).
- Document it in the same change: the feature table in
  [doc/API.md](doc/API.md#preview-features), the feature list in
  [doc/LOCAL_CONFIG.md](doc/LOCAL_CONFIG.md#preview-features), the `--preview`
  help text in `apps/cli/src/main.zig`, and `CHANGELOG.md`.
- The AgentCore ABI selects features one bit each: `RuntimeConfigV1.preview`
  has a `METASK_AGENTCORE_PREVIEW_<NAME>` bit per `PreviewFeature`, in enum
  order (`packages/agentcore/abi_v1.zig` fails to compile otherwise). Adding a
  feature adds its bit to the header and every SDK, which is an ABI revision.

## Bench workbench

- Bench code reads a task's `task.toml` and compose files only through the
  shared task reader in `bench/harbor/bench/`. Pre-pull, egress, the
  ghcr mirror and container mirrors must agree on which images and services a
  task has, so a new form or field is added there with a test, never as
  another regex or parser beside it.
- Bench workbench state: a setting the user can change after queueing
  (concurrency, auto-rerun) is stored once, on the record that owns it, and
  resolved when a queued item launches. Do not copy it into queued items or
  their launch requests; copy only what must stay fixed once queued (the
  route, the features, the frozen bundle).

## PR review and repair workflow

Submit PRs to **metask-ai/metacodes**, including when `origin` is a fork.
Request independent review after each push. Resolve blocking findings and repeat review and CI after repairs.
A branch that lives for more than a day or that several tasks share, and that
changes platform-specific code (paths, processes, terminals, the ABI), gets a
full CI run before its review and PR: push it to metask-ai/metacodes and run
`gh workflow run CI -R metask-ai/metacodes --ref <branch>`, again after large
merges. Only pull requests trigger CI, so without this the Linux and Windows
failures that a macOS checkout cannot show wait for the PR (#1204: 3h11m of
repair rounds after the first CI run). A dispatch on a branch other than `main`
runs the full scope on hosted runners and saves no caches (`doc/CI_DESIGN.md`
§5, §6).
Merge only the reviewed head once all required checks and upstream reviews
pass. Use the [direct merge commands](doc/CI_DESIGN.md#3-pr-only-validation-and-merge-policy)
to bind the merge to the reviewed commit.

## Definition of done

Declaration = wiring = L2 evidence. A schema/config/API field is not implemented
until a component or integration test proves input X changes the real downstream
request, child process, durable state, or host-visible result Y. Silent no-ops are
not accepted.

Before submitting:

```sh
zig build gate:static
python3 scripts/lint.py
zig build test:lib -Doptimize=ReleaseSafe
zig build test:affected
scripts/test_coverage_audit.sh
python3 scripts/check_doc_links.py
python3 scripts/check_doc_facts.py
git diff --check
```

`zig build gate:static` runs only the guards that read the source:
`zig fmt --check build.zig build src apps packages tests`, the scans of `http-status:gate`,
`subsystem:boundary` and `layer:check` (their self-tests run in `test:units`), the
`scripts/tests/test_*_discipline.py` scans, the `py-scripts-tests` counts of
`tests/test_ids/linux-sources.tsv` (`test-ids:inventory`) and `git diff --check`. It takes seconds, and it comes first because the build
runner has no fail-fast: inside the full gate a failed guard is reported
only when everything else has finished (#587). Every CI gate leg runs it
first too.

`zig build test:affected` runs the part of `zig build test` that CI selects
for the change against `origin/main`, working tree included
(`scripts/ci_scope.py`, `doc/CI_DESIGN.md` §2): all of it for most changes,
less when only tests or packages `layers.zon` trusts changed. The full suite
is left to CI's full runs and main's nightly run. `zig build gate:pr` runs
this list with the full suite in place of `test:affected`: the core suite
always in ReleaseSafe, the full suite at `-Doptimize` (Debug by default). CI
runs the same commands (the full suite in Debug, the core suite in ReleaseSafe;
`scripts/tests/test_gate_manifest.py` asserts every command above has a CI
step), so this block is the single source. CI runs the full suite as its
three parts, `zig build test:units`, `test:integration` and `test:product`, on
separate runners; `zig build test` is exactly those three, so a new check
goes into one of them, and a new CI step names its leg (`doc/CI_DESIGN.md`
§4, "Where a new check goes"). The one exception is a release or
reopen PR that adds only `scripts/release_cut.py`'s generated bump to a base
whose complete CI coverage passed: it takes the CI fast path
(`doc/RELEASE_AUTOMATION_DESIGN.md` §3). A change confined to documentation,
to documentation and the evaluation harness, to tests, or to packages whose
`layer_baseline.zon` entries are gone, skips the CI suites it cannot affect
(`scripts/ci_scope.py`). CI runs once per PR revision, and again when its labels change, on Linux x86_64,
macOS ARM64 and Windows x86_64; main pushes do not repeat it. Linux ARM64,
Intel macOS and Windows ARM64 cross-build checks run in the release workflow
(`doc/CI_DESIGN.md` §3); keep lightweight target-contract fixtures in PR CI.
Document deletions/moves use link and protocol-reference checks;
release-document changes use `release:docs:check`, which shares the release
copy steps without compiling the product.
The local `gate:pr` checklist above remains unchanged. Run the full suite with
`-Doptimize=ReleaseSafe` as well when a change touches unsafe code or an ABI.

The Python steps need Python >= 3.9 and PyYAML (`requirements-dev.txt`).
`gate:pr` checks these before scheduling the checklist. To check the
environment before running the commands individually, run
`python3 scripts/check_eval_python.py` (`python` on Windows) in the same shell.

`scripts/lint.py` needs the linters at the versions `requirements-lint.txt`
pins (ruff for Python, shellcheck for shell scripts, actionlint for
workflows) and fails when one is missing.

The native bundled TinyKG is wired into tests by default. Supply
`-Dtinykg-bin` and `-Dtinykg-sha256` together only to audit an explicit override.
Do not run paid or provider-backed benchmarks without explicit user authorization.

Judge a build by its exit code and `Build Summary`, never by the presence of
`failed command:`. The Zig 0.16 build runner routes every step that wrote to
stderr through the failure printer, so a passing step is tagged ` w` and
followed by `failed command: <cmd> --listen=-` while the build still exits 0
(`master` renames that tag to ` stderr` but keeps the wording). Suites whose
subject logs diagnostics on expected error paths trip this on every run;
`agentcore-abi-contract` does so through its HTTP 529 and connection-drop tests.

## Repository hygiene

- Keep secrets, personal paths, generated evaluation runs, binaries, and local
  TinyKG stores out of Git. The manifest-pinned release assets under
  `vendor/tinykg/bin/`, `vendor/ripgrep/bin/` and `vendor/busybox/bin/` are
  the only binary exceptions; all are manually reviewed upstream artifacts
  pinned by SHA-256 and inventoried by their verify scripts.
- Use `rg`/`rg --files` for discovery and `apply_patch` for source edits.
- Do not overwrite unrelated worktree changes. Destructive Git commands require
  explicit authorization.
- Public API changes must update `doc/API.md`, the normative protocol document,
  SDK fixtures, and an end-to-end consumer test in the same change.
