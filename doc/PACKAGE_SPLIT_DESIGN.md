# Splitting coding/core and cli/repl: candidate cuts and what they buy

Status: proposal, waiting for a decision (§7). Nothing here is implemented.

The question was whether splitting the two largest, most edited areas,
`packages/coding/src/core` and `apps/cli/src/repl`, into packages of their
own would let CI run fewer tests per change (`scripts/ci_scope.py`,
[CI design](CI_DESIGN.md) §2). This document finds the cuts the import graph
allows, wires each one into `layers.zon` and `build.zig`, and replays the
last 100 merges to main with each layout to measure the effect.

All numbers are for main at `3bc16966` and its last 100 first-parent merges.

## 1. Summary

- The import graph has three clean cuts: a `rules` package (the rule engine,
  13 files) and a `context` package (compaction and the tool-result data
  plane, 10 files), both below `coding`, and a `tui` package (43 `repl`
  files that import nothing else of the cli) below `cli`. Everything else in
  `coding/core` is reachable from `agent_loop.zig` and pulls in 179 of
  coding's 228 files, so it cannot be cut without changing code.
- Replayed over the last 100 merges, all three cuts together lower the
  inline tests a `packages`-scope merge selects from 2173 to 2115 on average
  (-2.7%). No merge changes scope. The affected set grows from 4.0 to 5.4
  packages, because there are more packages to count.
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
Those files are at the centre of the graph (§3), not in a separable corner.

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

Stays in `coding`: `project_rule_evolution.zig` (it needs `kg/client.zig`),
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
`transcript_viewer`, `user_echo`, `vim`, and in `tui/`: `ansi`, `bg_probe`,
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

### 3.4 Not cut

- **Jobs** (`job_registry`, `agent_job_registry`, `cron_registry`,
  `job_notification`, `monitor_stream`): they import `agent_loop.zig`,
  whose closure is 179 files of `coding`.
- **Gates** (`check_gate`, `stall_gate`, `obligation_gate`, `verdict`,
  `verification_progress`, `isolated_verifier`, `test_integrity`, ...):
  they import `tool_exec.zig` and `agent_loop.zig`, and `agent_loop.zig`
  imports them, so they form a cycle with the loop.
- **Learning and self-evolution**: `agent_loop.zig` imports
  `learning_turn.zig`, and `host_check.zig` and `learning_turn.zig` import
  each other.

Splitting any of these means inverting a dependency (a hook or an
interface), which changes code rather than moving it.

## 4. Wiring

`layers.zon` (packages in declaration order, new and changed entries only):

```zon
.{ .name = "rules", .paths = .{"packages/rules/"}, .allowed_dependencies = .{ "base", "ai", "kernel", "guard" }, .root = "packages/rules/src/root.zig" },
.{ .name = "context", .paths = .{"packages/context/"}, .allowed_dependencies = .{ "base", "ai", "kernel", "guard" }, .root = "packages/context/src/root.zig" },
.{ .name = "coding", ..., .allowed_dependencies = .{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "rules", "context" } },
.{ .name = "tui", .paths = .{"apps/tui/"}, .allowed_dependencies = .{ "base", "lsp", "ai", "kernel", "guard", "jev", "telemetry", "rules", "context", "coding", "session", "teamwork", "facade" }, .root = "apps/tui/src/root.zig" },
.{ .name = "cli", ..., .allowed_dependencies = .{ ..., "facade", "tui" } },
```

`rules` and `context` go after `telemetry`. `tui` goes after `agentcore`
and before `cli`. `testing` and `tests` add the new packages to their lists.

`build.zig`:

- `rules` and `context` join `lower_packages` and `lower_package_deps`
  before `coding`, which picks up both modules through `packageModules`.
  Each gets a `test:rules` / `test:context` step built with
  `addRecordedTest` and wired into `test:units` like the other package
  steps. `rules` also wires `project_harness_build_options`, and both wire
  `platform`.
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
| + `tui` | 35 | 35 | 4.97 | 2134 |
| + all three | 35 | 35 | 5.43 | 2115 |

Why the gain is small:

- A split only saves the tests of the side that does not depend on the
  change. `rules` and `context` sit below `coding`, so they are skipped only
  when `coding` changes and they don't, and they hold 135 of coding's 1726
  inline tests. A change to them still runs everything above, as it does
  today.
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
4. `tui` (§3.3), `migration` label.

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
3. Split all three (§6), accepting a gain of about 3% of the inline tests
   and none on the suites that set a run's length.
