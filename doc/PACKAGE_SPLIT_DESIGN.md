# Splitting coding/core and cli/repl: candidate cuts and what they buy

Status: proposal, waiting for a decision (§7). Nothing here is implemented.
The `cli/repl` half no longer applies: `apps/cli/src/repl/`, the built-in Zig
interface, has been removed.

The question was whether splitting the two largest, most edited areas,
`packages/coding/src/core` and `apps/cli/src/repl`, into packages of their
own would let CI run fewer tests per change (`scripts/ci_scope.py`,
[CI design](CI_DESIGN.md) §2). This document finds the cuts the import graph
allows, wires each one into `layers.zon` and `build.zig`, and replays the
last 100 merges to main with each layout to measure the effect.

All numbers are for main at `3bc16966` and its last 100 first-parent merges.

## 1. Summary

- Only 23 of the 87 files in `coding/core` (31,362 lines) import
  `agent_loop.zig` directly or not; they have to stay with it. The other 64
  have closures that never reach the loop, so they can move below `coding`
  together with those closures without changing code. Four of those groups are coherent enough to be
  packages: `rules` (the rule engine, 13 files), `context` (compaction and
  the tool-result data plane, 10 files) and `jobs` (the background job,
  cron and monitor registries, 4 files), all below `coding`, and in the cli
  a `tui` package (43 `repl` files that import nothing else of the cli)
  below `cli`.
- Replayed over the last 100 merges, the four cuts together lower the
  inline tests a `packages`-scope merge selects from 2173 to 2104 on average
  (-3.2%). No merge changes scope. The affected set grows from 4.0 to 5.7
  packages, because there are more packages to count. Moving the 64 movable
  `coding/core` files together with their closures (72 files of `coding`,
  45,460 lines) gives
  2082 (-4.2%) as one package below `coding` plus `tui`, and 2080 with
  `jobs` kept apart from the other 68. Finer layouts of the same files save
  a few tests more; none of them comes near the file-level figure below.
- The suites that set a run's length are not the unit tests. On #931 (a
  `packages`-scope change) `Gates (Linux) / units` took 4.6 minutes, while
  `product` took 18.0 (Linux) and 23.2 (macOS) and the TTY shards 13.6–14.5.
  Those suites run whenever `cli` is affected, and every package is below
  `cli`, so no split changes them.
- Choosing tests by file instead of by package does move the number: for the
  19 merges that changed only `cli`, the inline tests in files that
  transitively import a changed file are 7425, against 21242 for the
  whole package (-65%).

Recommendation: do not split `coding/core` or `cli/repl` to make test
selection finer. Spend that effort on dependency-based selection: the
component, integration and TTY suites first, since they set the run's length,
then inline tests by file. If the boundary is wanted for its own sake
(review, ownership), `rules` is the one cut worth making: it is
self-contained, needs one small preparatory change and has no cycles (§3.1).

## 2. Where changes land

The issue that started this counted 121 file changes in `coding/core` over
the last 100 merges. 103 of them come from two refactors that were
themselves package splits: `c3e2f406` (lower agent packages as independent
modules, 93 files) and `1ec3109b` (lsp, jev and telemetry out of coding,
10 files). Without them, feature work touched `coding/core` 18 times in 9
merges, most
often `agent_loop.zig` (7), `tool_exec.zig` (3) and `tool_catalog.zig` (3).
Those files import the loop or are imported by it in a cycle (§3.5), so no
cut can take them out of `coding`.

`cli/repl` is where feature work lands: 19 of the 35 `packages`-scope merges
changed only `cli`, almost all of them TUI fixes. The 43 files of the `tui`
cut (§3.3) saw 50 file changes in 20 merges, and the other `repl` files 39.
Those changes cut across the boundary: of 25 merges that touched `apps/cli/src`,
3 stayed inside `tui`, 4 stayed outside `repl`, and the other 18 touched
both sides.

| Area | File changes | Merges |
|---|---|---|
| `coding/core` without the two split refactors | 18 | 9 |
| `rules` cut | 13 | 1 |
| `context` cut | 11 | 2 |
| `tui` cut | 50 | 20 |
| rest of `apps/cli/src` (including the other `repl` files) | 67 | 22 |

## 3. Candidate cuts

The graph is every relative `@import` between the `.zig` files of
`packages/`, `apps/cli/src` and `src/`. A cut is a set of files whose
transitive imports stay inside the set and the packages below it, so moving
it creates no cycle and no upward edge.

### 3.1 `rules`: the rule engine, below `coding`

Files (10,993 lines, 25 inline tests), all from `packages/coding/src/`:

`core/rule_source_receipt.zig`, `core/rule_candidate.zig`,
`core/rule_candidate_source.zig`, `core/rule_author.zig`,
`core/rule_lifecycle.zig`, `core/rule_evaluation.zig`,
`core/rule_build_bundle.zig`, `core/project_rule_bundle.zig`,
`core/rule_impact_operational_observation.zig`, `core/project_rule_gate.zig`,
`core/project_rule_activation.zig`, `core/ontology_rule_projection.zig`,
`tools/project_rule_gate.zig`, and `core/templates/rule_author/`.

They import only `base`, `ai`, `kernel`, `guard`, `platform` and the
`project_harness_build_options` module, except for one edge:
`rule_author.zig` reads four bounds (`MIN_NEEDLE_LEN`, `MAX_NEEDLE_LEN`,
`MIN_OBLIGATION_REASON`, `MAX_OBLIGATION_REASON`) from `self_evolution.zig`,
which stays in `coding`. The preparatory change moves the four constants into
the `rules` package and has `self_evolution.zig` read them from there.

Stays in `coding` for this cut: `project_rule_evolution.zig` (it needs `kg/client.zig`),
`self_evolution.zig`, `learning_*.zig`. Inside `coding`, the importers are
`self_evolution.zig`, `learning_end_of_run.zig`, `project_rule_evolution.zig`,
`kg/reserved_types.zig`, `kg/ontology_rule_snapshot_adapter.zig`, `tools/agent.zig`,
`tools/context.zig`, `tools/project_rule_signal.zig`, `core/tool_exec.zig`
and `root.zig`. They switch to `@import("metacodes-rules")`. `coding`'s root
keeps exporting the same names, so `metacodes-internal` paths such as
`core.project_rule_activation`, the cli and the tests do not change.

### 3.2 `context`: compaction and the tool-result data plane, below `coding`

Files (7,790 lines, 110 inline tests), all in `packages/coding/src/core/`:
`compact_kernel.zig`, `compact_summary.zig`, `compaction_control.zig`,
`cache_break.zig`, `message_repair.zig`, `request_gate.zig`,
`result_projection.zig`, `task_store.zig`, `tool_error.zig`,
`tool_result.zig`, and `templates/compact/`.

The compaction files need `result_projection`, `request_gate` and
`task_store`, and those need `tool_result` and `tool_error`. The closure stops
there and imports only `base`, `ai`, `kernel`, `guard` and `platform`, so no
preparatory change is needed. `task_store.zig` is the odd one out: it is the
task list's store, and it comes along only because `compact_summary.zig`
reads it.

### 3.3 `tui`: terminal primitives and widgets, below `cli`

The `repl` files that import nothing of the cli outside `repl/` (29,260
lines, 687 inline tests): `cmd_output`, `complete`, `history`, `input`,
`model_command`, `model_picker`, `model_picker_view`, `msg_queue`,
`multiline`, `paste`, `progress`, `render`, `stream_json_backend`,
`transcript_viewer`, `user_echo`, and in `tui/`: `ansi`, `bg_probe`,
`char_width`, `config`, `event`, `frame_scheduler`, `layout`, `overlay`,
`reflow`, `remote`, `screen_mirror`, `splash`, `splash_player`, `term`,
`test_capture`, `theme`, `ui_state`, `verbs`, `zero_width`,
`dialog/answer_gate`, `dialog/ask_question`, `dialog/hard_to_undo`,
`dialog/permission` and `widget/agent_tree`, `widget/pager`,
`widget/thinking`, `widget/tool_card`.

Stays in `cli`: `loop`, `headless`, `dialogs`, `next_step`, `picker_host`,
`replay`, `teamwork` and in `tui/`: `ui`, `tui_backend`, `render_region`,
`copy_select`, `terminal_title`, `dialog/pane`, `widget/status_bar`
(19,322 lines, 167 inline tests). Each of them reaches `app.zig`, `app/`,
`session_service.zig` or `session_intent.zig`, and `app.zig` imports
`repl/` back, so the two cannot be separated without changing code.

The `tui` files import lower packages through `metacodes-internal`, as the
cli does, so `tui` depends on `facade`. It lives in `apps/tui/` (a relative
import cannot leave its package's directory, and `packages/` holds only
packages below `facade`).

### 3.4 `jobs`: background job, cron and monitor registries, below `coding`

Files (3,665 lines, 75 inline tests), all in `packages/coding/src/core/`:
`job_registry.zig`, `cron_registry.zig`, `job_notification.zig`,
`monitor_stream.zig`. Their closure is the four files themselves and
imports only `base`, `kernel`, `guard` and `platform`, so no preparatory
change is needed. Their importers in `coding` are `agent_loop.zig`,
`subagent.zig`, `root.zig` and the tools `bash`, `bash_output`, `context`,
`cron`, `kill_shell` and `monitor`.

`agent_job_registry.zig` stays in `coding`: its closure reaches
`agent_loop.zig`.
The four files saw 6 file changes in 3 merges, 4 of them in the `c3e2f406`
refactor.

### 3.5 What has to stay in `coding`

The 23 files of `coding/core` whose closure reaches `agent_loop.zig`:
`agent_loop`, `tool_exec`, `tool_catalog`, `system_prompt`, `subagent`,
`agent_job_registry`, `mcp_session`, `stream_prefetch`, `command_file_changes`,
`file_reference`, `tool_changes`, `skill_changes`, `check_gate`,
`stall_gate`, `delivery_cadence`, `verification_progress`,
`isolated_verifier`, `test_integrity`, `evaluation_backend`, `host_check`,
`host_injection_meter`, `learning_turn` and `learning_end_of_run`. Moving
any of them out needs an inverted dependency (a hook or an interface),
which changes code rather than moving it.

The other 38 files can move as well, but they form no domain of their own
beyond the four cuts above: small helpers (`usage`, `cognitive_mode`,
`tee_backend`, ...), `memory/`, `protocol/wire`, `doctor`, `transcript`,
`verdict`, and `self_evolution` and `obligation_gate`, whose closure also
takes the `rules` cut and `kg/client.zig` (25 files, 21,638 lines).
They are covered by the whole-set estimate in §5.

## 4. Wiring

`layers.zon` (packages in declaration order, new and changed entries only):

```zon
.{ .name = "rules", .paths = .{"packages/rules/"}, .allowed_dependencies = .{ "base", "ai", "kernel", "guard" }, .root = "packages/rules/src/root.zig" },
.{ .name = "context", .paths = .{"packages/context/"}, .allowed_dependencies = .{ "base", "ai", "kernel", "guard" }, .root = "packages/context/src/root.zig" },
.{ .name = "jobs", .paths = .{"packages/jobs/"}, .allowed_dependencies = .{ "base", "kernel", "guard" }, .root = "packages/jobs/src/root.zig" },
.{ .name = "coding", ..., .allowed_dependencies = .{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "rules", "context", "jobs" } },
.{ .name = "facade", ..., .allowed_dependencies = .{ ..., "rules", "context", "jobs" } },
.{ .name = "agentcore", ..., .allowed_dependencies = .{ ..., "rules", "context", "jobs" } },
.{ .name = "tui", .paths = .{"apps/tui/"}, .allowed_dependencies = .{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "rules", "context", "jobs", "coding", "session", "teamwork", "facade" }, .root = "apps/tui/src/root.zig" },
.{ .name = "cli", ..., .allowed_dependencies = .{ ..., "facade", "tui" } },
```

`rules`, `context` and `jobs` go after `telemetry`. `tui` goes after
`agentcore` and before `cli`. `testing` and `tests` add the new packages to
their lists.

`facade` and `agentcore` need the new names even though no file of theirs
imports the new packages: `build.zig` wires their modules automatically.
`addPackages` gives the `facade` module (and every other module that calls
it) every entry of `lower_packages`, and `addAgentCorePackages` gives
`agentcore` every entry except `teamwork`, `lsp`, `jev` and `telemetry`.
`layer:check` holds `build.zig` module imports to `allowed_dependencies`, so
each split PR adds its package to both lists in the same change as it adds
it to `lower_packages`. The alternative, adding it to
`addAgentCorePackages`'s skip list, would also be a wiring change and is
not proposed.

`build.zig`:

- `rules`, `context` and `jobs` join `lower_packages` and
  `lower_package_deps` before `coding`, which picks up the modules through
  `packageModules`. Each gets a `test:<package>` step built with
  `addRecordedTest` and wired into `test:units` like the other package
  steps. `rules` also wires `project_harness_build_options`, and all three
  wire `platform`.
- `tui` gets a `metacodes-tui` module importing `metacodes-internal`, a
  `test:tui` step for its inline tests, and `test:units` depends on it.
  `test:cli` keeps `apps/cli/tests` and the remaining inline tests.
- `src/internal.zig` and `coding`'s root keep their exported names, so
  `tests/contract/zig_api` and every `@import("cc")` path stay as they are.

`scripts/ci_scope.py` needs no change: it reads packages, dependencies and
`test:<package>` steps from `layers.zon` and `build.zig`. Each new package
has to leave `layer_baseline.zon` empty and declare its step to qualify for
the `packages` scope.

## 5. Replay estimate

Method: the last 100 first-parent merges of main through
`ci_scope.replay`, with `load_layout` replaced by the layout of each column.
Each new package owns the current paths of the files it would receive, so a
historical change to `packages/coding/src/core/rule_author.zig` counts as a
change to `rules`. Inline tests are counted per file (`test` declarations)
and summed over the affected packages of each `packages`-scope merge.

| Layout | full | packages | Mean affected packages | Mean inline tests selected (of 5144) |
|---|---|---|---|---|
| now | 35 | 35 | 4.03 | 2173 |
| + `rules` | 35 | 35 | 4.26 | 2170 |
| + `rules`, `context` | 35 | 35 | 4.49 | 2154 |
| + `jobs` | 35 | 35 | 4.26 | 2162 |
| + `tui` | 35 | 35 | 4.97 | 2134 |
| + all four | 35 | 35 | 5.66 | 2104 |
| one package of the 64 movable `coding/core` files and their closures (72 files) | 35 | 35 | 4.29 | 2121 |
| the same + `tui` | 35 | 35 | 5.23 | 2082 |
| `jobs`, a package of the other 68 files, and `tui` | 35 | 35 | 5.46 | 2080 |

Why the gain is small:

- A split only saves the tests of the side that does not depend on the
  change. `rules`, `context` and `jobs` sit below `coding`, so they are
  skipped only when `coding` changes and they don't, and they hold 210 of
  coding's 1726 inline tests. The 72 files of §5's whole-set
  estimate hold 456. A change to them still runs everything above, as it does today.
- `tui` sits below `cli`, so a TUI change still runs every `cli` test.
  Only a change that leaves the `tui` files alone skips their 687 tests,
  and among the `packages`-scope merges that happened twice.
- The affected-set size is not a useful measure of a split. Every new
  package adds one to the set of each change below it.
- None of this touches `test:integration`, `test:product` or TTY. They run
  whenever `cli` is affected, and `cli` depends on every package.

## 6. Migration order, if approved

One package per pull request, each only moving code and changing the
dependency direction, behaviour unchanged:

1. Preparation for `rules`: move the four bounds (§3.1). Ordinary PR.
2. `rules` (§3.1), `migration` label.
3. `context` (§3.2), `migration` label.
4. `jobs` (§3.4), `migration` label.
5. `tui` (§3.3), `migration` label.

Every split PR:

- moves files with `git mv`, so `layer:check` and the test-ID comparison
  follow the renames, and adds a `tests/test_ids/renamed.tsv` entry where a
  moved test's name is not unique;
- carries the `migration` label, so `Test IDs (Linux)` compares a complete
  run in enforcing mode and proves no test went missing;
- leaves the contract snapshots (`test:contract`) byte-identical;
- passes `zig build layer:check -Dlayer-base=<base>` with
  `layer_baseline.zon` still empty;
- updates `doc/CORE_REFERENCE.md` and the package tables in `AGENTS.md`
  and `tests/README.md` where they name the moved files.

After the last one, the replay of §5 is re-run with the real tree and
compared with the "now" row.

## 7. Decision requested

1. **Recommended**: no split for test selection. Put the effort into
   dependency-based selection of the component, integration and TTY suites,
   then of inline tests by file (§1, last bullet).
2. Split `rules` only (steps 1–2 of §6), for the boundary, accepting a
   test-selection gain close to zero.
3. Split all four (§6), accepting a gain of about 3% of the inline tests
   and none on the suites that set a run's length.
