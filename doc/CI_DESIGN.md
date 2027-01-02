# CI design: PR validation, release targets and the legs

`ci.yml` runs the AGENTS.md pre-submit checklist on three platforms plus the
CLI cases that need a pseudo terminal (`tests/cli_pty/`). This document covers how a required job skips work (§1),
which of that work a change has to pay for (§2), how approved PRs
land after validation against current main (§3), and how one
platform's work is spread over several runners so that a run takes about as
long as its longest leg rather than the sum of a platform's steps (§4),
which run writes the caches the others read (§5), and where the macOS and
Windows gates run: a self-hosted VM pool first, the hosted legs as the
fallback (§6).

## 1. Required checks and how a job skips work

The `Protect main` ruleset requires five checks: `Gates (Linux)`,
`Gates (macOS)`, `Gates (Windows)`, `CLI PTY (Linux)` and
`TUI (Rust, Linux)`. It does not require the branch to be up to date with
`main`. Each `Gates` check is a result job over that platform's legs (§4).
`CLI PTY (Linux)` (`cli-pty`) and `CLI PTY (Windows)` (`cli-pty-windows`)
always start and report under their own names, so they can be required
without a result job; only the Linux one is. The workflow starts on every PR. The scope
decision can skip a test matrix before runner allocation. Each required result
job has a fixed name and runs under `always()` to verify which jobs succeeded
or skipped. A workflow-level path filter would leave required checks pending
on unrelated PRs, as happened in #134.

The Rust TUI's own checks are `ci.yml`'s `TUI (Rust, Linux)`
(`tui-rs-linux`) and `TUI (Rust, macOS)` and `TUI (Rust, Windows)` (`tui-rs`),
which share their steps. Until #1239 they were a workflow of their own,
`tui-rs.yml`, with a `paths` filter, which no required check can have (above).
Like the SDK jobs they always start and report under their own names, with
their steps behind `TUI_RS` (below), so they hold no unrelated PR. `TUI (Rust,
Linux)` is the one the `Protect main` ruleset requires (the owner's choice
in #1239: about seven minutes); Windows runs on the same `TUI_RS` selection,
and macOS runs when both `TUI_RS` and `TUI_MACOS` are not `false` (neither
blocks a merge). Linux and macOS
fetch the released AgentCore archive pinned for their target under
`apps/cli/tui-rs/agentcore-lock/`. The lock verifies the archive SHA-256
and ABI revision. The `kernel` feature compiles the bindings in that
archive and links its static library. To upgrade, regenerate both entries
with `python3 scripts/agentcore_release.py lock --version VERSION --target TARGET`
and set the bundle reader checkout in those jobs' steps to that release's
commit. The reader and release ledger then come from the pinned revision on
every PR. `scripts/ci_tui_rs.sh <target>` is the one test step: Linux and
macOS run format, Clippy and tests, including Clippy and tests with the
`kernel` feature; Windows runs Clippy and the tests without the `kernel`
feature, under ConPTY where a test drives a terminal. Every
platform then copies the executable the tests built aside and starts it as
the release job starts the installed one
([RELEASE_RUNNER.md](RELEASE_RUNNER.md)): a pseudo terminal (ConPTY on Windows),
a fake kernel script, the first frame, `exit`, exit code 0.

The locked bundle moves only when a release is cut, so between releases it
is not the kernel of the tree under test: in December 2026 the lock held
AgentCore 0.21.1 (ABI revision 31) while `main` was at revision 32, and no
check built the Rust TUI against that kernel before the release workflow
did. `ci.yml`'s `TUI kernel` job (`tui-kernel`) is that check. On Linux,
macOS and Windows (`TUI kernel (Linux)`, `TUI kernel (macOS)`,
`TUI kernel (Windows)`, the last on `x86_64-windows-msvc`) it runs
`scripts/ci_tui_kernel.sh <target>`, which:

- builds the AgentCore bundle from the tree and links the bundle's Rust
  crate against it (`zig build agentcore:rust -Doptimize=ReleaseSafe`), and
  prints the bundle's version and ABI revision;
- puts the bundle's `bin` directory on `PATH`: the bundle carries the
  repository's pinned ripgrep (`scripts/stage_ripgrep_binary.py` stages
  `vendor/ripgrep`'s binary into it), so the TUI starts with Glob and Grep
  as it does where rg is installed and a test cannot pass because the start
  failed (#1762). The `TUI (Rust, …)` jobs do the same with the locked
  bundle's `bin`;
- on Linux and macOS, builds the launcher from the tree (`zig build dev`)
  and runs the launcher smoke, `tests/launcher_smoke.rs`: the real `metacodes`
  beside the real `metacodes-tui` in a pseudo terminal, started as a user
  starts it, hands over, and the session answers a message from a loopback
  mock provider and exits with its resume line. The test is `#[ignore]`d
  wherever no launcher is built, the `TUI (Rust, …)` jobs included, and here the script
  fails unless it ran. The smoke drives a Unix pseudo terminal, so Windows
  does not run it; `CLI PTY (Windows)` covers the Windows start;
- runs `cargo test --features kernel` against that bundle, the same command
  the `TUI (Rust, …)` jobs run against the locked one;
- lists the tests that skipped. Each skip in `tests/kernel_support` appends
  a line to the file `METACODES_TUI_SKIP_LOG` names: `revision` (the linked
  kernel's ABI revision is older than the test needs), `version` (its
  AgentCore version is) or `environment` (a host tool is missing). On the
  tree's own kernel a `revision` or `version` skip fails the job: that
  kernel is the newest there is, so such a test must run here.
  `skip_below_abi_revision` also refuses a revision newer than the tree's
  (`sdk/rust/src/raw.rs`), which would skip on every kernel, and
  `tests/kernel_skip_guard.rs` checks every revision and version the tests
  ask for against the tree. The `TUI (Rust, …)` jobs print the same list
  without failing, since the locked kernel is expected to skip.

It adds to those jobs and replaces nothing there: the locked bundle keeps
testing the Rust TUI against the kernel users have. The job is not
required, and no result job or `Full PR evidence` waits for it. Like the SDK
jobs it always starts and reports under its own names, with its steps
behind `TUI_KERNEL` (below), so it can be required, or added to the gates'
result jobs, without holding unrelated PRs; that is a maintainer decision
(#1239). Windows is not in its matrix yet: `TUI (Rust, Windows)` links no
kernel, and a Windows row is one more matrix entry once it does. Besides these
and the `TUI (Rust, …)` jobs, only `CLI PTY (Linux)` builds the Rust TUI:
`scripts/ci_cli_pty.sh` builds the tree's AgentCore bundle and
`metacodes-tui` on it (`cargo build --features kernel`), and its
first-start cases (`tests/cli_pty/cases/test_first_model_choice.py`) run
that TUI beside the launcher, with the bundle's `rg` and
`metacodes-fs-helper` next to it as an install has them, and fail when
`METACODES_TEST_TUI_BIN` or `METACODES_TEST_BUNDLE_BIN` (the bundle's
`bin`) is not set. Its other cases hand `metacodes-debug` over to a stub
(`tui_stub`), and the release leg stages none, so a Rust TUI change is
classified as §2 describes and `ci.yml` runs no Zig suite that tests
nothing of it.

The switches below select jobs and steps. The required Linux gate validates
the scope and the switches that control worker allocation.

| Switch | Decided by | Effect |
|---|---|---|
| `FAST_PATH` | `Release fast path` job (`scripts/release_fast_path.py`) | `true` for a generated release or reopen bump over a green base: only the checkout and the version state gate run ([RELEASE_AUTOMATION_DESIGN.md](RELEASE_AUTOMATION_DESIGN.md) §3). |
| `SUITES` | `Change scope` job (`scripts/ci_scope.py`), combined with the leg's flags in each gate job's `env` | `false` on every gate leg for a documentation-only change, and on a leg none of whose own suites is selected (`UNITS`, `INTEGRATION`, `PRODUCT`, `RELEASE`, `PACKAGE_TESTS`): the leg skips its full-history checkout, caches, Lean install and kernel build along with the suites, and only reports. The Linux `checks` leg always has work outside a documentation-only change. |
| `PLATFORM_GATES` | `Change scope` job (`platform_gates`) | `false` when Linux settles everything the change can affect: documentation, and the Rust TUI with the files of it `test:cli` reads (§2, "The Rust TUI"). No macOS or Windows gate leg runs a step, the macOS legs report from `ubuntu-latest`, and `runner-plan` leaves the pool VMs alone (§6). Any other path keeps both platforms. |
| `PRODUCT` | `Change scope` job | Also read by `cli-pty` and `cli-pty-windows`: `false` (no product suite runs) skips the steps of `cli-pty-windows`, and those of `cli-pty` when `TUI_KERNEL` is `false` too; each job still reports under its own name. |
| `SDK` | `Change scope` job | `false` when the change cannot affect `agentcore` (documentation, evaluation harness, Rust TUI, CLI-only changes, or script-test-only changes): the SDK steps skip. On Linux and macOS those jobs first run `zig build agentcore:test` in ReleaseSafe (the AgentCore ABI unit tests and the `tests/component/agentcore_abi_test.zig` L2 suite, which `zig build test` does not include); Windows runs it in `agentcore-windows.yml`. They are not required, but they report under their own names so they can become required without holding unrelated PRs. Those jobs also rehearse a formal AgentCore release on the real build ([RELEASE_AUTOMATION_DESIGN.md](RELEASE_AUTOMATION_DESIGN.md) §2a). |
| `TUI_KERNEL` | `Change scope` job | `false` when the change reaches nothing the `TUI kernel` job builds (§2, "The Rust TUI"): documentation, the evaluation harness, tests other than its fixtures, and `cli` files outside the hand-over. The steps skip and the macOS and Windows rows report from `ubuntu-latest`. `cli-pty` also runs when it is not `false`, since it builds the same TUI. On macOS, `TUI_MACOS` must also not be `false`. |
| `TUI_RS` | `Change scope` job | `false` when the change reaches nothing the `TUI (Rust, …)` jobs build or read (§2, "The Rust TUI"): the same paths as `TUI_KERNEL` except the packages AgentCore and the launcher's startup are built from, which those jobs take from the locked release. The steps skip and the macOS and Windows rows report from `ubuntu-latest`; they also skip, and report from `ubuntu-latest`, when `FAST_PATH` is `true`. On macOS, `TUI_MACOS` must also not be `false`. |
| `TUI_MACOS` | `Change scope` job | Gates only the non-required macOS rows of `TUI kernel (macOS)` and `TUI (Rust, macOS)` so non-TUI pull requests preserve the 5-slot hosted macOS cap while keeping full Linux and Windows coverage. `true` on scheduled/dispatched runs, empty diffs or scope-check fallbacks, and pull requests touching `apps/cli/tui-rs/`, `TUI_KERNEL_FILES`, `scripts/ci_tui_*.sh`, the TUI workflow jobs, or a full-scope `.github/workflows/ci.yml` change; `false` otherwise, causing those two macOS rows to report from `ubuntu-latest`. |
| `INTEGRATION` / `RELEASE` | `Change scope` job | `false` when a `packages` change affects neither `cli` nor `launcher`: the CLI integration suite and CLI release-layout/archive steps skip while `test:agentcore`, `test:contract` and `SDK bindings` run. |
| `DOC_REFERENCES` | `Change scope` job | Runs protocol path/pin validation on the Linux checks leg when a protocol-listed path changes, or the protocol's documentation path list changes. |
| `RELEASE_DOCS` | `Change scope` job | Runs documents-only release staging, byte/inventory verification and notices checks on the Linux checks leg when a source in `release/documents.json` changes. Only this leg installs Zig for a narrow release-document change; it builds no application or Lean kernel. |

`scripts/tests/test_ci_scope.py` pins the wiring:

- the gate steps that still run on a documentation-only change;
- that a leg with no selected suite runs no step, on every platform, and that
  a leg with one keeps all of its setup;
- that every other step of the legs and shards reads its switch, as
  `!= 'false'`, together with `FAST_PATH`;
- that each required check is a result job that passes only when every leg
  or shard under it succeeded (§4);
- which base each decision step diffs against, per event.

## 2. Change scope

`scripts/ci_scope.py` compares the changed paths against a base. On a pull
request the base is `HEAD^1`, the first parent of the merge commit CI tests.
In a legacy merge queue group it is the group's `base_sha`. Renames count as a delete
plus an add. A move remains documentation when both paths are document
inputs; moving into a code/input tree takes the wider scope.

| Scope | Every changed path is | What runs |
|---|---|---|
| `docs` | `doc/**`, top-level `*.md`, single-level `changelog.d/*.md` and `sdk/changelog.d/*.md`, release-document sources, plus protocol edits limited to documentation paths; additions, edits and deletions | Documentation links/facts, their tests, gate manifest, version state, changelog fragment validation and whitespace; independently selected protocol references and release-document checks |
| `eval` | documentation, `scripts/eval/**` or `evals/**` | All three gates in full, and the CLI PTY job |
| `tests` | one of the above, a test under `scripts/tests/test_*.py` or in the `tests` package, or a file of the Rust TUI (`apps/cli/tui-rs/**`) | A file of the `tests` package (the CLI PTY cases and helpers included) runs units, integration, product and the CLI PTY job. Script suites named by `build.zig` keep `test:units` on every platform. Other changed script suites run by name. A Rust TUI file that no Zig suite reads selects no Zig suite, `CLI PTY (Windows)` or SDK job, since none of them builds it: it selects the `TUI kernel` job and the `TUI (Rust, …)` jobs, which test it against this tree's kernel and the released one (§1), and `CLI PTY (Linux)`, whose first-start cases run it on this tree's kernel; the Linux `checks` leg still runs, whose `scripts/lint.py` reads its scripts, and every other gate leg only reports. The files `test:cli` reads (`TUI_CLI_TEST_INPUT_DIRS`, `TUI_CLI_TEST_INPUT_FILES`) add that one suite on Linux. |
| `packages` | one of the above, a file of a product package in `layers.zon`, or an AgentCore SDK binding file (`sdk/python/**`, `sdk/node/**`, `sdk/rust/**`, `sdk/metask/agentcore.h`, `sdk/zig/{protocol,root,build}.zig`), when every affected package is trusted (below) | The affected packages' `test:<package>` steps in place of `test:units` (skipping the ReleaseSafe core gate and native platform modules) plus contract snapshots. `SDK bindings` runs only when `agentcore` is affected; `TUI kernel` when `agentcore` or `runner` is affected or a hand-over file changed ("The Rust TUI"); `test:integration`, `test:product` (with the CLI PTY job) and CLI `release` steps run only when `cli` is affected. |
| `ci` | one of the above, `.github/workflows/ci.yml`, `scripts/ci_scope.py` or a `build/<domain>.zig` file, when every changed CI file's affected jobs are known (below) | What the other paths select, plus the gate legs and jobs the CI files affect |
| `products` | known package changes affecting every product package | All product gates, SDK and the CLI PTY job. |
| `full` | anything else | Everything |

Manual and scheduled runs are always `full`, and so are a pull request
labelled `migration` (the labels come from the event, so labelling reruns
CI), an empty diff and any error. Neither CI workflow runs on ordinary pushes to main; their nightly
run on main is a full run on all three platforms that saves the caches (§5).

### Affected packages

On a narrowed package run confined to the CLI package's tests
(`apps/cli/tests/`), the Rust TUI inputs those tests read
(`TUI_CLI_TEST_INPUT_DIRS`, `TUI_CLI_TEST_INPUT_FILES`), other Rust TUI
files and documentation, the product leg runs
`test:product-runtime`. This keeps the installed CLI and daemon smokes. Changes to the evaluation harness, shared inputs or
core runtime keep the complete offline evaluation. The nightly run and a migration
test-ID comparison include it too.

`layers.zon` assigns every path under `src/`, `apps/`, `packages/` and
`tests/` to a package and
lists what each may import (`allowed_dependencies`); `layer:check` holds the
imports to it, except for what `layer_baseline.zon` still lists. A change to
a product package affects that package and every package that depends on it,
directly or not. The scope job writes that set as `packages=`.

`apps/cli/src` uses `base` and the AgentCore SDK. Both `metacodes-internal`
and `metacodes-runner` have zero uses there. The package rules reject either
dependency in CLI source and module wiring independently of the count
([REPO_SPLIT_DESIGN.md](REPO_SPLIT_DESIGN.md) §7.1). `layer:check` counts
the occurrences of each name in the `.zig` files under
`apps/cli/src`, prints the counts and, given `-Dlayer-summary=<file>`, appends
them to that Markdown file; CI passes the job summary. Given a base, neither
count may exceed the base's: a PR that adds a use fails and the gate prints the
added lines. The two counts are compared apart, so removing a use of one does
not pay for a use of the other. The counts are computed from both trees, so a
PR that removes uses edits no baseline file and does not conflict with others doing the same. An
urgent fix that needs a new use carries the `cli-internal-growth` label: CI
then passes `-Dlayer-allow-cli-internal-growth=true`, and the gate still
prints the added lines. This flag affects only the counts. Labelling a PR reruns CI with the new labels.
Outside CI (no `CI` variable) and without `-Dlayer-base`, `layer:check`, and
so `gate:static` and `gate:pr`, compares against `git merge-base HEAD
origin/main`, so a growth fails before the push rather than in CI's "Layer
baseline only shrinks" step (#1133 took an extra CI run and review round);
with no `origin/main` it prints a note and skips the comparison. A labelled
PR passes the matching `-Dlayer-allow-…=true` locally as well.
A package's `allowed_dependencies` do not widen against the base either. A
change to the layering itself, in a PR of its own, carries the
`layer-widening` label: CI then passes `-Dlayer-allow-widening=true`, and the
gate prints each dependency the PR newly allows instead of failing on it. The
label waives nothing else; the baseline and the kernel budget still only
shrink.

The set is narrower than everything only if the declared dependencies are the
real ones, so a package is **trusted** when no baseline entry involves it: no
upward or deep import from or into one of its files, no package cycle it is
part of, no module wiring or wide module root it owns. A change takes the
`packages` scope only when every package in its affected set is trusted and
has a `test:<package>` build step; otherwise it is `full`, and the reason
names the packages and their entry counts. The rules are read from the
candidate tree, so the pull request that empties a package's entries is the
first one narrowed for it. There is no global switch: the scope opens up
package by package as the migration empties the baseline, upper packages
first, because a package's affected set includes everything above it. On
the tree of 0b (#792) every product package but `agentcore` has entries, and
`agentcore`'s set includes `cli`, so every product change is still `full`.
`test:cli` runs the inline tests of `apps/cli/src`, the
component suite in `apps/cli/tests/` and the termios spike. The more specific
`cli_tests` path owns those fixtures. Changes there select the CLI tests.
The executable at `apps/metacodes/main.zig` is in `launcher`, which depends on
both `cli` and `runner`. Its step `test:launcher` builds the executable and
depends on `test:cli`. A runner change therefore still runs the CLI suite,
integration, product and release checks. With `layer_baseline.zon` empty and `test:base`, `test:lsp`,
`test:ai`, `test:kernel`, `test:guard`, `test:jev`, `test:telemetry`,
`test:coding`, `test:session`, `test:teamwork`, `test:facade`,
`test:agentcore`, `test:runner`, `test:cli` and `test:launcher` declared in `build.zig`, every
product package above `base` narrows to its affected closure under the
`packages` scope; a change touching `base` affects every product package and
takes the `products` scope so the native platform spawn suite (`METACODES_PROC_TEST`)
and ReleaseSafe core gate continue to run.

### CI files

Every CI file runs the Linux checks leg, which tests the workflow and the
scope decision; a CI file whose effect is not known takes the full scope.

- **`build/<domain>.zig`.** `build.zig` keeps the options, the module wiring
  and the aggregate steps; each file under `build/` adds one domain's steps
  and is listed in `BUILD_DOMAINS` with the legs that run them:
  `agentcore.zig` units, product (with the CLI PTY job), release, SDK
  bindings and the TUI kernel job (it runs `agentcore:rust`); `checks.zig` (source
  guards and script suites) and `docs.zig` units; `eval.zig` product;
  `release.zig` units and release; `spawn_serial.zig` (every child process
  the build starts, §4) every gate leg, SDK bindings and the TUI
  kernel job, and its test
  and the child that test spawns (`spawn_serial_test.zig`,
  `spawn_serial_child.zig`) units. A file not listed, a removed one and
  `build.zig` itself take the full scope.
- **`.github/workflows/ci.yml`.** The job blocks of the base and candidate
  are compared, without comments and blank lines. A changed step of a gate
  job runs the legs on which its `if:` can hold (`matrix.checks`, ...);
  a step without one, or a change to the job's own settings, runs every leg.
  A job sharing the steps through a YAML anchor counts as changed with them.
  Then every changed or added gate step is evaluated on every matrix row of
  each job that runs it, with the environment that job maps from the scope
  outputs: when the step can run there on a full run but cannot on this
  selection (a step gated on `COMPLETE`, or a step needing two legs on the
  macOS pool's single row), the change takes the full scope.
  So does a changed `gates-linux` step that can write test IDs: at or after
  **Record the executed test IDs**, able to run on Linux on the units,
  product or checks row, with a command that runs tests (`zig build`,
  `zig test`, `unittest`, `scripts/tests`), and any change to that job's
  settings. Only a full run attests the recorded sources against
  `tests/test_ids/linux-sources.tsv`, so a narrowed run would pass a
  changed source and leave every later full run failing (#1056).
  `cli-pty` runs the product leg, `sdk-bindings`, `sdk-bindings-linux`,
  `sdk-bindings-linux-result`, `sdk-bindings-macos` and
  `sdk-bindings-macos-result` the SDK bindings, `tui-kernel` the TUI kernel
  job, `tui-rs-linux` and `tui-rs`
  (which share their steps) the `TUI (Rust, …)` jobs, `merged-scopes` (nightly only)
  nothing more. Triggers,
  environment, permissions, an added or removed job, and the release fast
  path, scope, runner plan, migration, test-ID and full-evidence jobs take
  the full scope.
- **`scripts/ci_scope.py`.** Its own tests run on the checks leg, and
  **Change scope replay** (`replay=true`) recomputes the decision for main's
  last 100 merges with the candidate's rules
  (`ci_scope.py replay --max-count 100 --ref HEAD^1 --rules HEAD --fail-on-error`):
  the job summary shows how the new rules judge them, and a decision that
  fails on one of them fails the step.

The legs are one set of flags for all three platforms, so a Linux step's
leg also runs on macOS and Windows.

`build.zig`, `build.zig.zon`, `layers.zon`, `layer_baseline.zon`, the
`testing` package (`tests/_harness/`, `tests/helpers/`), `.github/` other
than `ci.yml`, `scripts/` outside `scripts/eval/`, the test modules and
`ci_scope.py`, `vendor/`, the
toolchain and release manifests, and anything unowned take the full scope.
So does a release, which changes `build.zig.zon`.

### Tests by dependency

Within a `tests` or `packages` scope the component and integration suites
(`tests/integration_suite.zig`, run by `test:integration`, and
`apps/cli/tests/suite.zig`, run by `test:cli`) run only the test files the
change can reach. `scripts/zig_closure.py` follows every test file's
`@import` and `@embedFile` closure from the candidate tree. A use of a named
module goes to the file the module root re-exports under that name
(`@import("test_core").agent_loop`), not the whole module. Only a struct that holds
nothing but re-exports is followed this way. A struct with fields or
functions brings in its whole file. A test file that runs a
built binary (`METACODES_TEST_CLI_BIN`, `zig-out/bin/<name>`) depends on that
binary's closure. A repository file or directory the test names in a string
is one of its inputs, and a directory brings in everything under it. `scripts/ci_scope.py` maps the named modules and binaries to their
root files (`TEST_MODULES`, `TEST_BINARIES`), and
`scripts/tests/test_zig_closure.py` holds them to `build.zig`. The scope job
writes the test files no changed path reaches as `skip_tests=`. The gate jobs
pass it to the suites as `METACODES_TEST_SKIP_FILES`, and
`scripts/sharded_test_runner.zig` reports those files' tests as skipped
without running them. The step names, the required checks and the shard
reporter's coverage check stay as they were. `zig build test:affected` sets
the same variable.

Every test runs when the scan cannot settle it: a closure that reaches an
unmapped module, binary or build output, or a missing file, selects its
test, and so does an `@import` or `@embedFile` whose argument is not a
string literal. A changed path that is not Zig source selects every test, since a test
may read it at run time. Documents, script suites and the inputs of other
suites (`tests/cli_pty/`, `tests/contract/`, `tests/test_ids/`) are the
exceptions; a test that names one of them still selects itself. A changed
inventory narrows only when both roots hold nothing but their `_ =
@import(...)` lines. The test files the base's inventory did not list then
run too. If the closures cannot be computed, every test runs. A run that skipped a test file is not complete, so
its test IDs are not compared. The full scope and main's nightly run skip
nothing.

The CLI PTY cases (`tests/cli_pty/`) drive the whole binary. The `cli-pty`
job runs them whenever the product suite runs (`product`): a change to them,
to another file of the `tests` package or to a product package selects it.
It also runs when `tui_kernel` does, since it builds the Rust TUI on the
tree's AgentCore; `cli-pty-windows` follows `product` alone. `zig build
test:affected` runs `scripts/ci_cli_pty.sh` when it selects `product`, on
Linux and macOS.
`ci_scope.py replay --tests` reports how many component and integration
test files each commit would run, and `--without-closures` reports the same
without this narrowing.

### The Rust TUI

`layers.zon` assigns `apps/cli/` to the `cli` package, and so
`apps/cli/tui-rs/`, but that tree holds no Zig and no Zig suite of `ci.yml`
builds it, so `ci_scope.py` gives its files a kind of their own (`rust-tui`)
before it asks `layers.zon`, with two explicit exceptions:

- `TTY_SCREEN_MODEL` (`apps/cli/tui-rs/tests/support/screen.py`,
  `terminal_width.py`), which the CLI PTY screen-model checks load, takes
  `suite-test`.
- `TUI_CLI_TEST_INPUT_DIRS` (`apps/cli/tui-rs/src/commands/**/*.rs`, matching
  prefix `apps/cli/tui-rs/src/commands/` and suffix `.rs`) and
  `TUI_CLI_TEST_INPUT_FILES` (`apps/cli/tui-rs/l10n/en.json`) take
  `tui-cli-input`. Their one reader outside the Rust TUI is
  `apps/cli/tests/component/session_api_parity_test.zig`
  (`TUI_CLI_TEST_INPUT_READERS`), which compares them as text, the same on
  every platform, and is compiled into no product. Editing them therefore
  adds `test:cli` on the Linux `units` leg, with `skip_tests` naming every
  suite test that does not reach the reader, to what any Rust TUI file
  selects. It starts no macOS or Windows gate, integration, product or
  release suite. Mixed with a change that selects suites of its own, they
  add the reader to those suites' tests.

`scripts/tests/test_ci_scope.py` (`TuiCliTestInputTest`, run on the Linux
`checks` leg for every non-docs change) scans Zig sources for
standalone string literals and explicit `.{ ... }` path-segment tuples
pointing under `apps/cli/tui-rs/` and fails if any referenced file or
directory is not covered by `TUI_CLI_TEST_INPUT_DIRS`,
`TUI_CLI_TEST_INPUT_FILES` or `TTY_SCREEN_MODEL`, or if a file other than
`TUI_CLI_TEST_INPUT_READERS` reads the first two. That static guard covers
literal paths and literal `.{ ... }` `std.fs.path.join` segment tuples
(ignoring comments), and does not attempt to resolve paths assembled
dynamically at runtime or through comptime string concatenation.

All other files under `apps/cli/tui-rs/` add no package to the affected set
and do not widen the inline test selection or the skipped
suite tests. A change confined to them and documentation takes the `tests`
scope with the Linux `checks` leg, the `TUI kernel` job and the `TUI (Rust,
…)` jobs; mixed with Zig files it selects what the Zig files select, and
those jobs.
`apps/cli/src/tui_handoff.zig`, the hand-over call site, and the AgentCore
SDK binding files stay what they were: `cli` and `agentcore` changes.

The `TUI kernel` job (§1) runs, as `tui_kernel=true`, when the change
reaches something it builds or reads:

- **The Rust TUI.** Any file under `apps/cli/tui-rs/`, its README and lock
  files included: a file there is an input until it is shown not to be.
- **The kernel it links.** A package `agentcore` is built from, which is
  `agentcore` in the affected set: `agentcore` itself, every package below
  it, and the SDK binding files, among them `sdk/metask/agentcore.h` and
  `sdk/rust/**`, the crate the bundle ships.
- **The launcher that hands over.** Changes affecting `runner`, the executable
  entry `apps/metacodes/main.zig` or either side of the handoff in
  `apps/cli/src/main.zig` and `apps/cli/src/tui_handoff.zig` select this job.
- **The files its tests read** outside that tree: none besides the version
  file, which is `base`. The terminal model its screen replay reads,
  `apps/cli/tui-rs/tests/support/screen.py` and `terminal_width.py`, is inside
  the tree; the CLI PTY job's screen-model checks
  (`tests/cli_pty/cases/test_vterm_parity.py`, `test_screen_resize.py`,
  `test_sgr_color.py`) load the same files, so a change to them also runs the
  suites and that job (`TTY_SCREEN_MODEL`).
- **The job itself.** A changed step of `tui-kernel`, and the build domains
  it runs (`build/agentcore*.zig`, `build/spawn_serial.zig`).

The `TUI (Rust, …)` jobs run, as `tui_rs=true`, on the Rust TUI and
`TUI_KERNEL_FILES`, the hand-over call site included, on the `full` and
`products` scopes (a `base` change, the version file among them), on an empty
output, and on a changed step of `tui-rs-linux` or `tui-rs` (with the
non-required `TUI (Rust, macOS)` and `TUI kernel (macOS)` rows additionally
gated on `tui_macos=true`, so indirect pull requests keep full Linux and
Windows coverage without spending hosted macOS slots). A change that
reaches only the kernel of this tree (`agentcore`, `runner`, the SDK binding
files) leaves them off: they link the locked release, which that change does
not touch, and the `TUI kernel` job tests it. `scripts/tests/test_ci_scope.py`
(`TuiRsTest`) holds both the selection and the wiring, and refuses a
workflow other than `ci.yml` that runs Rust TUI checks on a pull request.

Everything else leaves it off: documentation, the evaluation harness, CLI
PTY cases and other tests, script suites, and the rest of `cli`.
`test:cli`'s component suite already runs the hand-over
against a stub when a `cli` change reaches it
(`apps/cli/tests/component/tui_handoff_test.zig`); what this job adds is
the real interface and the real kernel behind it. The `full` and
`products` scopes run it, and so does an empty output, since the switch
fails open. `zig build test:affected` does not: it runs Zig suites only,
and `scripts/ci_tui_kernel.sh <target>` is the local command, as
`scripts/ci_tui_rs.sh <target>` is for the `TUI (Rust, …)` jobs (with
`METASK_AGENTCORE_BUNDLE_DIR` naming the locked bundle on Linux and macOS).

### Inline tests by file

The same closures narrow the inline tests inside the `test:<package>` steps
of a `packages` scope. Every affected package with an inline test binary
(the lower packages, rooted at `packages/<package>/src/root.zig`, and
`cli`, rooted at `apps/cli/src/main.zig`) runs only the tests of its files
whose closure reaches a changed file or is incomplete, and of the files a
changed file's own closure reaches, since Zig finds a file's tests only when
it analyses the file and a change can be the first code to reach it (a new
`_ = @import`, or a first call into a function that imports it). Files the
root's test blocks always analyse are exempt from that second rule: a
top-level test block of the root counts only when every statement in it is
`_ = @import("<file>.zig");` or `std.testing.refAllDecls(<namespace>);`,
with `@This()` or a namespace the root declares, and then exempts the files
those lines import and the namespaces' `pub` re-exports of a file. A file
with tests in a nested container, and every file once the root itself
changed, stays subject to it. A change to
`packages/coding/src/core/agent_loop.zig` runs the tests of the files that
import it, directly or through a re-export such as
`@import("metacodes-internal").core.agent_loop`, and no others. A changed
module root is in the closure of every file that resolves an import through
it, so a retargeted re-export selects them too; a changed package root
(`packages/<package>/src/root.zig`) still runs every inline test. The scope job writes the
files' test namespaces (the path below the root's directory without `.zig`,
`core/agent_loop.zig` is `core.agent_loop`, which is how Zig names their
tests) as `test_selection=<package>=<namespace>,... ...`; a package whose
every tested file is selected has no group. The legs pass it to `zig build`
as `METACODES_TEST_SELECTION`, `build.zig` gives each package's group only
to that package's inline binary as `METACODES_TEST_NAMESPACES`, and
`scripts/recording_test_runner.zig` runs only the tests whose names start
with one of them. The step's other binaries (the platform, provider and MCP
roots, `apps/cli/tests`) run as before. A changed path that is
neither Zig nor read by a Zig source (a C source, a README) runs every
inline test, and so does a scope that runs `test:units`. `zig build
test:affected` sets the same variable. Over the 100 merges up to
`327dd775`, `ci_scope.py replay --tests` selects 45443 of the 60135 inline
tests the 31 `packages`-scope merges ran (`--without-closures`), and 13371
of 20193 for the 19 that changed only `cli`.

### Running the selection

The legs keep their names and report success for a step they skip: the
unit step reads `UNITS` and `PACKAGE_TESTS`, the product step `PRODUCT`, the
checks leg's **Changed script unit suites** step `SCRIPT_TESTS`. Every
output fails open: empty runs `test:units`, integration and product. The
source-level guards (`gate:static`, which includes `layer:check`), lint and
`test:contract` run on every scope but `docs`.

Only a run of every Zig and script suite (`complete=true`: `full`, `eval`,
and `tests` when the suites ran and skipped no test file) records and uploads its executed test IDs.
A narrowed run's IDs are a subset that `scripts/test_ids.py` would report as
missing tests, so the **Test IDs (Linux)** job neither compares nor keeps
them. A `migration` PR always takes the full scope, so its comparison runs;
on a narrowed run it would fail there. Bases come from complete runs and
main's nightly run. **Changed script unit suites** runs only on runs that
are not complete, so no test is recorded twice.

`zig build test:affected` applies the same decision to the working tree,
untracked files included, against its merge base with `origin/main`
(`-Daffected-base=<rev>`), and runs the selected suites offline
(`TTY_SKIP_MODEL=1`; `zig build test` for `full` and `eval`, and the CLI
PTY cases off Windows when the product suite runs), plus every changed script suite, as CI's checks leg
does; the AGENTS.md checklist uses it in place of `zig build test`.

### The nightly backstop

main's nightly run (`schedule`, or `gh workflow run ci.yml --ref main`) is
`full` on Linux, macOS and Windows. Every scope job records its decision,
with the release fast path's, as the `change-scope` artifact (90 days). The
nightly **Scopes of the day's merges** job (`scripts/ci_scope.py merged`)
finds the pull request of every first-parent commit of the last 24 hours,
reads the record of its newest CI run only (an older run may have had other
labels) and writes commit, PR, scope, packages and reason to the job
summary. Without a record the row is `unknown`; a fast-path run, which
reused the base's suite results, is `fast-path`. When the nightly run
fails, the `packages`, `tests`, `fast-path` and `unknown` rows are the pull
requests that may not have run the failing suite. Recomputing the decision measures the rules
instead: `python3 scripts/ci_scope.py replay --max-count 300 --rules HEAD`,
with `--assume-cleared` for the end state of the migration.

The scope step writes a **CI change attribution** job summary: the base,
event, effective scope, reason, planned checks and a status/path/scope table.
The decision considers every changed path; the table displays at most 200.
A path's narrow scope does not override a wider scope required by another
path or by unavailable attribution inputs. This is a plan, not test-result evidence.

`agentcore-windows.yml` evaluates its native-gate path filter on Linux before allocating a Windows runner for pull requests
and legacy merge groups, including `build.zig` and every file under `build/`.
Documentation-only and evaluation-only changes still skip the native build.
The required native gate keeps its existing name and fails if the scope is missing.

The document checks have separate boundaries:

- **Links and documented facts.** These existing cheap checks run on every
  documentation change, including deletion and relocation, and catch broken
  backlinks and fact registrations.
- **Protocol references.** A change to a path named in
  `evals/plugin-v1/protocol.json` runs
  `python3 scripts/eval/plugin_release_gate.py --validate-only`
  (`zig build doc:references`). This checks regular paths, schema and
  candidate/scenario/evaluator pins without a product build or provider
  request. The implementation fingerprint remains stale between freezes by
  design. A protocol edit can stay in `docs` only when its parsed before/after
  values differ solely in documentation entries of `implementation_paths`;
  non-document paths, budgets, runtime pins and all other fields must retain
  their values and types. Other protocol edits keep the evaluation suites.
- **Release documents.** `release/documents.json` is shared by
  `release:stage` and `release:docs`. The latter copies only those documents
  and licences. `zig build release:docs:check --prefix <empty-directory>`
  additionally checks generated notices and verifies that each installed byte
  matches its source (for the changelog, the section of the declared version:
  `## <version> — <date>`, or the empty `## Unreleased` heading for `X.Y.Z-dev`),
  the versioned changelog name is correct, and the prefix contains exactly the
  document inventory. README, changelog, notices and
  listed licence changes trigger this check without compiling binaries.
- **Type changes and unknown metadata.** A file changed into a symlink, an
  unreadable source manifest or an unclassifiable protocol edit takes the
  full scope. The check scripts and manifest definitions themselves take the
  full scope when changed.

The remaining boundaries are deliberately narrow:
- **Markdown outside `doc/` and the top level is an input.** Prompt templates
  are `@embedFile`'d, and agent and Skill fixtures are read by tests.
- **The evaluation harness keeps the gates.** `zig build test` runs its suites
  and the smokes against the built binary, for example
  `scripts/eval/chained_memory_smoke.py`. The native E2E harness
  (`tests/e2e/run_e2e.sh`, `tests/e2e/lib.sh`) runs each single-segment
  scenario as one `-p` run and refuses a multi-segment one before the binary
  starts (exit 92).

## 3. PR-only validation and merge policy

Run full primary-platform CI on `pull_request`, then merge the exact reviewed
head. A label change runs it again (the `labeled` and `unlabeled` events),
because the test ID comparison and the version state gate judge the
labels the PR has when they run. Ordinary pushes to `main` do not repeat that run. The five required
check names and their GitHub Actions source stay unchanged. The one workflow a
push to `main` (or to a `release/X.Y` maintenance branch) starts is
`agentcore-dev.yml`: it runs no suite, only builds, publishes and links that
commit's AgentCore development bundle on the three PR platforms
([RELEASE_AUTOMATION_DESIGN.md](RELEASE_AUTOMATION_DESIGN.md) §2b).

Confirm the required checks and independent review cover the same commit.
Set `REVIEWED_SHA` to the full commit ID recorded in the review, check the
head against the current main, and merge:

```sh
python3 scripts/premerge_check.py --pr "${PR_NUMBER:?}" --head "${REVIEWED_SHA:?}" &&
gh pr merge "${PR_NUMBER:?}" --repo metask-ai/metacodes --squash --match-head-commit "${REVIEWED_SHA:?}"
```

PR CI tests the head merged onto main as it was when the run started, and
the ruleset does not require the branch to be up to date, so the merge can
land on a main CI never combined with the head. Two PRs that each passed
can then turn main red together: #1110 added a guard that every case of the
retired TTY suite was registered, #1116 had added an unregistered case after #1110's last run,
and from #1110's merge every PR failed `gate:static` until #1124 fixed main
an hour later. `scripts/premerge_check.py` finds the head's latest
`pull_request` run of `ci.yml`; when main has first-parent commits from two
minutes before that run was created onward (or there is no run), it merges
the head into the current main in a temporary worktree and runs
`zig build gate:static -Dlayer-base=<main>` there, with the
`-Dlayer-allow-…` options of the PR's labels as CI passes them. It exits 1 when the head is no longer the
reviewed one, the merge conflicts or a guard fails: merge main into the
branch and let CI run again. It checks only the source-level guards, a few
minutes, not the full suites; requiring up-to-date branches would rerun
every open PR's full CI each time main moves.

If the head advances, review and validate the new commit before merging.
The workflows also support GitHub's `merge_group` event.
The legacy handler diffs against `base_sha` and retains release version
ordering checks; it is not the normal delivery path.

### Reusable full-CI evidence

`Full PR evidence` waits for every CI suite, including SDK and the CLI PTY
job, to succeed; macOS and Windows through `Gates (macOS)` and `Gates (Windows)`,
wherever the gates ran (§6). Only full-scope, non-fast-path PR runs upload `pr-ci-evidence`:
the tested merge commit/tree, head/base, repository, run ID and attempt.
The release fast path finds a merged PR for the exact base commit, requires
a successful run of `ci.yml`, and compares downloaded evidence with the base's
actual Git tree. Head-only checks, docs/eval/fast-path runs, unrelated trees,
push runs and missing or expired artifacts do not prove full validation.
Evidence expires after 90 days; expiration costs a full run.

### Platform allocation

| Platform | PR CI | Release |
|---|---|---|
| Linux x86_64, macOS ARM64, Windows x86_64 | Full native suites, subject to scope rules in §2 | Native release suites and artifacts |
| Linux ARM64 | No extra cross-stage leg | Native ARM64 release suite plus musl cross-stage check |
| macOS x86_64 | No Intel cross-build | Native Intel release suite and executable baseline check |
| Windows ARM64 GNU/MSVC | No cross-build | SDK cross-build and consumer link checks for both ABIs; the MSVC SDK is packaged and then run on `windows-11-arm`; all required before drafting |

Windows ARM64 is an AgentCore target, not a CLI release unit, and the full
suite does not run on it. Lightweight manifest and installer
fixture tests stay in PR CI; they do not build every target. Formal release
builds remain cold and tied to the release ref.

## 4. Legs, shards and result jobs

Until October 2026 each platform's gates ran on one runner and the TTY
suites of the built-in Zig interface (retired since) ran one case after
another, so a run took about 31 minutes: Gates
(Linux) about 25, Gates (macOS) 22 to 33, Gates (Windows) about 19, TTY
(Linux) about 17 and TTY (Windows) about 31. Little of that is a single
long task:

- On a three-core macOS runner `zig build test` compiles about twenty
  artifacts that each take in most of the tree (the ReleaseSmall app and its
  shadow, the Debug app, the test binaries, the drivers), all through LLVM.
- Gates (Linux) ran the ReleaseSafe core suite, the arm64 cross-stage and
  the release layout one after another behind its suite.

So the work is spread over runners, and each required check is a result job
over its platform's share:

| Job | Runners | What each one runs |
|---|---|---|
| `gates-linux` | `units`, `product`, `release`, `checks`, `core` | One flag each, below |
| `gates-macos` | `units-checks`, `product`, `release` | `units` and `checks` on one; one flag each on the others |
| `gates-macos-vm` | `all`, on a pool VM (§6) | Every flag of the `gates-macos` legs in one job |
| `windows-gates` | `units`, `integration`, `product`, `release` | One flag each |
| `windows-gates-vm` | `all`, on a pool VM (§6) | Every flag of the `windows-gates` legs in one job |
| `cli-pty` | one | Every case of `tests/cli_pty`, on Linux, through `scripts/ci_cli_pty.sh` |
| `cli-pty-windows` | one | Every case of `tests/cli_pty` under ConPTY (pywinpty); cases that need a POSIX pty skip there |

The Rust TUI's checks are not a leg of this table. They are the `TUI (Rust,
…)` jobs, one per platform, each running the whole Cargo check against the
released kernel on its own runner, and the `tui-kernel` job, one runner per
platform running the kernel tests and the launcher smoke against the tree's
kernel; neither has a result job over it, and of all of them only `TUI (Rust,
Linux)` is required (§1). Since no gate leg builds
`apps/cli/tui-rs`, a change confined to it runs only the Linux `checks` leg,
`tui-kernel` and the `TUI (Rust, …)` jobs (§2, "The Rust TUI").

The gate flags (Windows has no `checks` leg; its version state gate runs on
`release`):

| Flag | Steps |
|---|---|
| `units` | `zig build test:units`, and on POSIX `test:integration` in the same build; the native platform modules (on `product` on Windows) |
| `integration` | Windows only: `zig build test:integration`, whose integration suite waits five minutes for the ReleaseSmall app there |
| `product` | `zig build test:product` (the smokes, and the evaluation suite as three shards), with the pinned WorkBuddy-Bench checkout (POSIX); the native platform modules on Windows |
| `release` | The bundle verification, the install prefix, kernel provenance and staging, the release layout, `install.sh` (`install.ps1` on Windows) and the reproducible archive; on POSIX also the footprint red lines (`scripts/perf_baseline.sh`, report-only: written to the job summary, never fails the leg); on macOS also its native ARM64 executable built for the release target and held to it (`scripts/check_binary_baseline.py`); on Windows also the version state gate and the Windows script suites |
| `checks` | The linters (`scripts/lint.py`, Linux), the version state gate, the contract snapshots (`zig build test:contract`, Linux; `tests/README.md`), the coverage audit, the documentation checks and notices (Linux), the script unit suites and `git diff --check` |
| `core` | Linux only: `zig build test:lib -Doptimize=ReleaseSafe`, split off `checks` so full-scope runs overlap it with contract snapshots and linters |

On both Windows gate jobs, the full and affected-package unit steps and the
integration step run through `scripts/ci/with-git-bash-anchor.ps1`. The wrapper
starts the selected Git installation's `usr/bin/sleep.exe` directly, then uses
Git Bash for a separate readiness probe before the original `cmd` test command
runs. It checks the sleep process throughout the tests and stops that PID before
the step ends. Git Bash selection matches the Bash tool:
`METACODES_GIT_BASH_PATH`, the two standard installation paths, then the
installation beside `git.exe`. An unavailable anchor warns without changing
the test result; one that exits during tests writes an error annotation and a
step summary, but the test command's exit code still determines the step result.
Keeping start, test and cleanup in one step avoids the runner's process-tree
cleanup between steps. The product and release steps do not use this wrapper.

Before any of these, every leg with a suite to run, on every platform, runs `zig build
gate:static`: `zig fmt --check`, the scans of `http-status:gate`,
`subsystem:boundary` and `layer:check`, the `scripts/tests/test_*_discipline.py`
scans and `git diff --check`, the guards that only read the source. It
compiles only the three small scanners: the boundary gates' self-tests are test binaries,
which install the fs-helper, so they stay in `test:units`. They take seconds, and the build runner
has no fail-fast: inside a suite step a failed guard is reported only when
the whole step has finished, minutes later (#587). The boundary gates and
the discipline scans stay in `test:units` as well, so `zig build test`
alone still runs them.

The rules that keep the split from dropping coverage:

- **`zig build test` is exactly its three parts.** In `build.zig`, `test`
  depends on `test:units` (the unit and component test binaries and the
  script unit suites), `test:integration` (the integration suite, which runs
  against the installed ReleaseSmall CLI, and the spikes) and
  `test:product` (the built product end to end: the evaluation harness, the
  smokes, the daemon, the TinyKG transport), and nothing else is wired into
  it. Every part runs with the same options.
  `scripts/tests/test_gate_manifest.py` checks both, and
  `scripts/tests/test_ci_scope.py` that every platform runs all three. A new
  check goes into one of the parts; wired straight into `test`, it would run
  on no CI runner.
- **Every step a flag gates runs on some runner.** A step without a flag is
  environment setup (the checkout, Zig, Lean, ripgrep, bubblewrap, the
  Python dependencies) and runs on every leg that has a suite to run, so each
  such leg sees the environment the single job had; a leg with none skips it
  and reports (`SUITES`, §1). `scripts/tests/test_ci_scope.py` checks
  that every flag a step reads on a platform is set by one of its legs, and
  that both POSIX jobs run one step list (a YAML alias).
- **Required results validate the selected jobs.** The result jobs use
  `always()` and keep their ruleset names. Gates (Linux) checks the
  gate legs and test-ID result. A failed or
  cancelled matrix, unexpected skip, or missing selection fails the gate.
  Full PR evidence requires the Core and
  terminal results. Scheduled and dispatched runs exercise all three platforms.
- **The tests that ran are recorded by ID.** On Linux the `units`,
  `product`, `checks` and `core` legs set `METACODES_TEST_IDS_DIR` before their
  suites. Every Zig test binary records the tests it runs: the sharded
  suites through `scripts/sharded_test_runner.zig`, all the others, and the
  native `zig test packages/base/src/platform/platform.zig` step, through
  `scripts/recording_test_runner.zig`, which speaks the build runner's
  protocol as Zig's default runner does, so `--test-timeout` still applies.
  `METACODES_TEST_ROOT` tells both where the binary's root file lives, so a
  test's namespace is the same whichever root compiled it. The
  `scripts/tests` suites and the evaluation shards record too. The legs
  upload the records as `test-ids-raw-<leg>`; no test runs twice for it.
- **The build spawns one child process at a time.** `build.zig` replaces
  `b.graph.io` with the wrapper of `build/spawn_serial.zig`, which holds a
  lock across every `processSpawn`. Zig 0.16's `std.Io.Threaded` lets a
  child inherit the pipe ends of another child spawned at the same moment:
  on Windows every inheritable handle crosses `CreateProcessW`, and macOS
  has no `pipe2`, so a `fork` on another thread can land between `pipe` and
  the `fcntl` that marks its ends close-on-exec (Linux has `pipe2`). The
  build runner waits for a test binary's stdout and stderr to end after its
  last test. While a longer-lived child, such as a five-minute ReleaseSmall
  compilation, holds a copy of them, that end does not come, and the step
  fails with `test runner failed to respond for 5m` and no test name
  although every test passed (#1231). A step whose duration in the Build
  Summary equals an unrelated longer step's is the same thing, ended in
  time. `zig build test:spawn-serial`, part of `test:units`, spawns children
  side by side through the wrapper and fails when a finished child's output
  does not end, and fails when the graph's `Io` is not the wrapper. The lock
  covers the children of this build's runner; a test that leaves a process
  of its own running with the binary's stderr still fails this way.
- **A test binary can record its protocol steps.** With
  `METACODES_TEST_RUNNER_TRACE=<directory>` (or `--trace-dir=<directory>`),
  every binary that runs `scripts/recording_test_runner.zig` under the
  build runner writes each step to a file of its own there: startup, the
  metadata answer, every command it waits for, each test's start and
  result, and the exit (`<binary>.log`, then `<binary>.2.log` when the
  build runner restarts it or a second binary has the name). The Windows
  units leg sets it, and its `Test runner events` step prints the last
  lines of every file when the suite fails. A binary whose last line is
  `exiting` finished and something else kept its output open; any other
  last line is where the runner stopped.
  `Test IDs (Linux)` waits for every Linux leg to pass, merges the records
  into the `test-ids` artifact (kept 90 days) and, on a pull request,
  compares it with the IDs recorded on the base's tree. The comparison goes
  to the job summary. It fails a PR labelled `migration` that drops a test
  without explaining it in `tests/test_ids/` in that PR. The required `Gates (Linux)` check needs this verdict.
  Full-scope migration runs pin the tested merge, its first parent and both
  trees after scope selection. The baseline uses the full Linux PR inventory,
  including tests executed in both units and checks. A same-tree artifact is
  reusable only if its producer covered that inventory. A scheduled or manual
  main run that skipped a PR-only shard cannot supply the baseline. On a miss,
  four independent Linux jobs replay the parent
  revision's own test setup and recording steps while the head gates run.
  The base checkout supplies the collector. The collector
  verifies each leg, source, root and shard against
  `tests/test_ids/linux-sources.tsv` at the corresponding revision. Update
  that inventory alongside changes to the Linux recording plan. `zig build
  gate:static` (`test-ids:inventory`) checks its `py-scripts-tests` counts
  before CI: it walks the build graph for the `python -m unittest
  scripts.tests...` runs behind each `zig build` step a Linux leg runs, adds
  the leg's own unittest steps from `ci.yml` under full-scope conditions, and
  prints the counts to set. Old artifacts
  require the producer's full-scope record and raw shards for validation.
  Incomplete head scope or baseline evidence fails the migration check. Adding or removing the label runs CI again
  ([tests/README.md](../tests/README.md)).

The [baseline replay for migration PR #809](history/TEST_ID_BASELINE_REPLAY.md) measures the Linux work needed to reconstruct a missing base.

What it costs:

- **Duplicate compilation.** Each leg compiles what its steps need, so the
  ReleaseSmall app, for example, is built on several runners of a platform.
  Hosted standard runners are free for a public repository; only wall time
  is scarce.
- **Concurrency.** The organization runs at most 60 hosted jobs and five
  macOS jobs at once. A run uses about thirty jobs, up to six of them on
  macOS (three gate legs, two `SDK bindings (macOS)` hosted legs,
  `agentcore-test` and `packages-rehearsal`, and, when the
  change selects them, `TUI kernel (macOS)` and `TUI (Rust, macOS)`, which
  until #1239 ran in a workflow of its own and so counted against the same
  limit), so macOS groups the flags
  instead of giving each its own runner. Runs that overlap can still queue
  macOS jobs; the self-hosted pool (§6), when it is on, takes the gates off
  that limit. A macOS job that would only check out reports from
  `ubuntu-latest` under the same name instead of holding one of the five:
  the release and product legs on the release fast path or when their suite is
  not selected, every gate leg when `PLATFORM_GATES` is `false`, the hosted SDK job when `SDK` is `false`, the TUI kernel job
  when `TUI_KERNEL` is `false` (and `TUI kernel (macOS)` when `TUI_MACOS` is
  `false`), and `TUI (Rust, macOS)` when `TUI_RS` or `TUI_MACOS` is
  `false`. `TUI_MACOS` is `true` on scheduled/dispatched runs, empty diffs or
  scope-check fallbacks, and pull requests that directly touch
  `apps/cli/tui-rs/`, `TUI_KERNEL_FILES`, `scripts/ci_tui_*.sh`, the TUI
  workflow jobs, or a full-scope `.github/workflows/ci.yml` change; other
  non-TUI pull requests keep full Linux and Windows TUI coverage without
  spending hosted macOS slots. An
  empty switch keeps the job on macOS; `scripts/tests/test_ci_scope.py` checks
  that a moved leg runs the same steps on Linux that it would on macOS, and
  only setup ones.
- **Cache lines.** Each gate leg keeps its own Zig cache line
  (`gates-<leg>`, §5), since each builds a different share of the graph. The
  CLI PTY jobs keep one of their own per platform (`cli-pty`).
- **Build runner jobs.** The suite steps pass `-j$ZIG_BUILD_JOBS`: 8 on the
  four-core Linux and Windows runners, 6 on the three-core macOS one, whose
  7 GB cannot hold more overlapping LLVM builds. The build runner runs that
  many steps at once, one per core by default, and a run step keeps its slot
  while its child mostly waits. At one per core the smokes kept the two
  drivers the evaluation suite needs from compiling for several minutes.
- **Commands that inherit the terminal run one at a time.** The build
  runner holds its stderr lock while such a command runs, whatever `-j`
  says. The smokes still do, so they run in series. The evaluation suite
  ran behind them as one such process and was the longest; it now runs as
  three shards with captured output (`scripts/eval/tests/run_shard.py`,
  every third module group), beside the smokes and each other. The
  plugin-v1 modules are one group: one of them edits a pinned input of the
  live checkout and restores it, and the first merge-queue run of the
  shards caught another one, in a different shard, hashing that file. The build runner
  prints a captured command's output when it ends.

### Where a new check goes

Each kind of addition has one place, and the tests named here refuse the
ones that land nowhere:

| Adding | Goes into | Runs on | Enforced by |
|---|---|---|---|
| A Zig test in an existing root (`src/**`, `apps/cli/src/**`, a file the aggregate inventories `tests/integration_suite.zig` or `apps/cli/tests/suite.zig` import) | Nothing to wire | The part that compiles that root | The roots' own inventories and `scripts/test_coverage_audit.sh` |
| A new test binary or build step | A test binary is created with `addRecordedTest` (its tests then appear in the test IDs); `test:units` if it needs no installed product, `test:integration` if it runs the installed CLI, `test:product` if it drives the built product end to end | Every platform's legs for that part | `test_gate_manifest.py`: `test` is exactly the three parts |
| A module under `scripts/eval/tests/` | Nothing to wire, unless it shares state outside its own temporary directories with another module (the live checkout, a fixed path): then both declare one `EVAL_SHARD_GROUP`, and the group runs in one shard, in order | An evaluation suite shard of `test:product` | `test_run_shard.py`: the shards partition the modules and the plugin-v1 group stays in one shard |
| A case under `tests/cli_pty/cases/` | Nothing to wire; a case that needs `metacodes-tui` takes the one `scripts/ci_cli_pty.sh` builds from `METACODES_TEST_TUI_BIN` | The `cli-pty` job | `tests/cli_pty/run_cli_pty_tests.py` collects every `test_*` function |
| A suite under `scripts/tests/` | A command in a `test:*` part of `build.zig`, or a step with a leg flag in `ci.yml` | That part or leg | `test_gate_manifest.py`: every module runs on pull requests, or is listed with where it runs instead |
| A guard that only reads the source (a `test_*_discipline.py` scan, a boundary gate) | `test:units`, and also `gate:static` in `build.zig` | First on every gate leg, and in `test:units` | `test_gate_manifest.py`: every discipline scan is in `gate:static`; `test_ci_scope.py`: every gate leg runs it before anything else that builds |
| A step in `ci.yml` | The leg flag of the work it belongs to (`units`, `integration`, `product`, `release`, `checks`) | Those legs | `test_ci_scope.py`: only the listed setup steps carry no flag, and every flag is set by a leg |
| A check of the Rust TUI (`apps/cli/tui-rs/`) | A command of `scripts/ci_tui_rs.sh`, the one test step the `tui-rs-linux` and `tui-rs` jobs share; a path outside `apps/cli/tui-rs/` it reads goes into `TUI_KERNEL_FILES` | `TUI (Rust, Linux)` and `TUI (Rust, Windows)` when `TUI_RS` is not `false`, and `TUI (Rust, macOS)` when `TUI_MACOS` is also not `false` | `test_ci_scope.py` (`TuiRsTest`): the switch, the selection, the shared steps and that no other workflow runs Rust TUI checks on a pull request; `TUI (Rust, Linux)` is required and blocks a merge (§1) |
| A check of the Rust TUI against the tree's kernel or launcher | A command of `scripts/ci_tui_kernel.sh`, which is the `tui-kernel` job's one test step and belongs to no gate leg; a path outside `apps/cli/tui-rs/` it reads goes into `TUI_KERNEL_FILES` | `TUI kernel (Linux)` and `TUI kernel (Windows)` when `TUI_KERNEL` is not `false`, and `TUI kernel (macOS)` when `TUI_MACOS` is also not `false` | `test_ci_scope.py` (`TuiKernelTest`): the switch, the selection, and that the job builds from the tree and runs the smoke; nothing blocks a merge on it while it is not required (§1) |
| A smoke or another long command in `test:product` | Captured output (`expectExitCode(0)`) when it should overlap the rest; inheriting the terminal, it waits for every other such command | The product legs | Build Summary durations |

When a part outgrows its legs, the Build Summary of the slowest leg says
which steps to move; a new leg is a matrix entry plus, on Linux and Windows,
nothing else (macOS is held to three by the five-job limit).

The suite steps run with `--summary all`, so every run records the duration
of each build step. When one leg becomes the long pole, its Build Summary
says which steps to move: between the parts in `build.zig`, or between the
flags in `ci.yml`.

### Measured

The runs of the change that introduced the legs (#353). It touched no file
under `src/`, so from the second run on most compilations were cache hits;
a change to `src/` recompiles what depends on it, and its legs take longer.

| Run | Layout | Wall time |
|---|---|---|
| Before | One gate job per platform, one TTY job per platform | About 31 minutes (the 30 runs before) |
| 1 | First split, every cache cold | 20.4 minutes |
| 2 | The resume smoke's capture server answers in full; Windows halves | 13.8 minutes |
| 3 | Legs rebalanced from run 2's Build Summaries | 12.9 minutes |
| 4 | Three parts, three macOS legs, a Linux `cross` leg, six Windows TTY shards | 13.1 minutes, 10.9 without the 2.2 minutes a macOS leg queued behind another PR's run |
| 5 | Every cache line warm | 11.9 minutes |
| 6 | Suite steps at `-j8` (`-j6` on macOS) | 10.4 minutes |
| 7 | Evaluation suite as three captured shards, eight Windows TTY shards | 9.1 minutes |

In run 7 the longest jobs were Windows TTY shards (5.0 to 8.8 minutes; the
slowest holds a 78-second case and a slow debug build), Gates (Windows) /
product (8.2), Gates (macOS) / product (7.2) and Gates (Linux) / units
(7.1). The organization's job limits bound what more legs can buy: a run
uses about thirty-five jobs, so two overlapping runs already reach the limit
of 60, and four macOS jobs leave one of the five for every other run.

## 5. Caches: main writes, pull requests read

Every runner starts empty, so a job compiles only what it cannot restore.
Until November 2026 every run both restored and saved, through setup-zig's
`use-cache` and `actions/cache`, and two things went wrong (measured
2026-11-18):

- **The first run of every pull request compiled cold.** A run can restore
  what its own ref saved and what its base branch saved, never another pull
  request's caches. Pull requests saved only to their own ref, and since main
  pushes stopped running CI (§3) nothing saved to `main`: it held three
  entries, a macOS Lean cache, one 92 MB Zig cache and the Zig tarball.
- **Pull requests crowded each other out.** Cache keys are immutable, so
  every run saved a new copy of every line: 2 to 2.9 GB per run of a pull
  request. The repository held 12.3 GB against GitHub's 10 GB, and GitHub
  evicts the least recently used entries, so a pull request's entries could
  be gone before it pushed again.

So one run writes and every other run reads:

| Run | `WARM_CACHE` | Zig cache | Lean toolchain and products |
|---|---|---|---|
| `main`'s `schedule` run (19:00 UTC nightly) or a `workflow_dispatch` on `main` | `true` | Starts empty; each line saves what it built under `zig-0.16.0-<os>-<arch>-<line>-run-<run id>-<attempt>` | Restores; the `units` leg saves when no entry holds this hash of the Lean sources |
| Everything else: pull requests, a legacy merge group, a dispatch on another branch | `false` | Restores the newest entry `main` saved for its line (that key without the run ID, matched as a prefix); saves nothing | Restores; saves nothing |

A line is a gate leg (`gates-<leg>`), the CLI PTY job (`cli-pty`), a platform's SDK job (`sdk`, saved on Linux by the `packages` leg of `sdk-bindings-linux` and on macOS by the `packages-rehearsal` leg of `sdk-bindings-macos`), or the AgentCore Windows gate
(`agentcore-gate`, `agentcore-windows.yml`). `tui-kernel` keeps no cache line
of its own (the repository sits near GitHub's 10 GB cache limit): it restores
read-only from `sdk` (its ReleaseSafe AgentCore build shares what `sdk`
warms; the Cargo build is not cached) and saves nothing, like
`agentcore-dev.yml`. setup-zig still points
`ZIG_GLOBAL_CACHE_DIR` and `ZIG_LOCAL_CACHE_DIR` at `.zig-cache`, with its own
cache off because it saves on every run; `actions/cache` (restore, then save
at the end of the job) gave way to `actions/cache/restore` and
`actions/cache/save` for the same reason. setup-zig still caches the Zig
tarball itself (about 50 MB) under an exact key and saves it only on a miss,
so once `main`'s warm run holds it a pull request only reads it.

**Why nightly, not after every merge.** Zig 0.16's build runner cannot
compile tests without running them, so warming a line means running it. A
run after every merge would bring back the post-merge full run §3 removed,
and take macOS jobs during the working day. A cache a few hours old costs
little: Zig recompiles every artifact whose sources changed, so a pull
request that changes `src/` rebuilds the app and the large test binaries
from either cache. What `main`'s cache saves is what changes rarely: Zig's
runtime libraries, the Lean products, TinyKG staging, the tools, and test
binaries the change does not reach. Dispatch `CI` on `main` to warm at once,
for example after a Zig or Lean toolchain bump.

**What it costs.** One full CI run a night, about thirty jobs and five on
macOS, which also reports `main`'s health. A pull request's second push
restores `main`'s cache, not its own first run's; it recompiles what its
change reaches either way. The warm run starts each Zig line empty, so an
entry holds only what the current tree builds and does not grow night after
night (setup-zig's `cache-size-limit` guarded against that growth before);
at the end of `main`'s warm run, `prune-warm-caches` (which scopes
`actions: write` to that job alone and never runs on pull requests) deletes
earlier nights' `zig-*-run-*` entries for every line that saved a fresh entry
in the current run, keeping active cache usage well below GitHub's 10 GB
eviction limit while leaving any line whose save failed intact.
`rule-control.yml` (dispatch only) and `release.yml` (no Zig cache) keep
their own settings.

The macOS pool job keeps its caches on its host instead (§6).

`scripts/tests/test_ci_scope.py` (`CacheTest`) pins the wiring: nothing but
the warm run saves; every Zig job that owns a line restores its own save key
without the run ID and saves last, while a read-only consumer (`tui-kernel`)
restores an existing line (`sdk`) and saves nothing; `WARM_CACHE` is true only
for `main`'s scheduled or dispatched run.

## 6. The macOS and Windows gates: a self-hosted runner first, hosted legs as the fallback

Each of the two platforms has self-hosted runners for this repository:
macOS on the organization's Mac Studio and a dedicated macOS VM, Windows on
AIPC. The gates of an organization member's pull request try them first;
every other pull request stays on hosted runners.

**For now, a runner on the host.** Since 2026-11-19 macOS uses
`MacStudio-metacodes`, a runner on the Mac Studio's own `ci-host` account (no
VM: an idle macOS guest took all 32 GB), in the runner group
`metacodes-public-ephemeral` with the label `metacodes-macos-vm`. macOS now
has two self-hosted runners: the second serves the same label on a dedicated
macOS VM and runs under a non-administrator account, and its job-started
hook is owned by root and locked and lets through only organization members.
Each takes one job at a time (`slots: 2`). Windows stays switched off until
AIPC has a runner. Nothing isolates one job from the next or from the
runner's account, so the guard is who gets there, in two places:

- **The plan** sends a pull request to the runner only when GitHub reports
  its author as an organization `MEMBER` or `OWNER`, or as a `COLLABORATOR`;
  everyone else, and an unknown association, goes `hosted` ("external
  contributor"). It never decides by fork: most members open pull requests
  from their own forks.
- **The runner**, whatever a pull request's own `ci.yml` asks for: a hook
  before every job lets through only the authors on the host's allowlist,
  which holds the organization's members, and fails any other job, outside
  collaborators included whatever their access. That is the boundary, since a
  pull request runs its own copy of this plan; the plan only keeps external
  pull requests from turning red there. Outside contributors' fork pull
  requests also wait for a maintainer's approval before any workflow runs.

`COLLABORATOR` counts because GitHub reports a member whose membership is
private that way when they have direct access to the repository. The
repository has no outside collaborators (checked 2026-11-19); the plan would
send one's pull request to the runner and the hook would fail it, so an
outside collaborator's gates turn red there until they join the allowlist.
The same holds for a new member until the allowlist is updated. A private member without
direct access shows as `CONTRIBUTOR` and stays on hosted runners until they
make the membership public. The single-use VM pools
([VM_POOLS.md](VM_POOLS.md)) are kept for AIPC or a later host and would
serve the same labels and wiring. Below, "pool" means whichever runner
serves a platform's label.

Hosted macOS is the bottleneck: five jobs at once for the organization, three
cores and 7 GB each. On 2026-11-17/18 a macOS job waited a median 7.5 minutes
for a runner (p90 27.8) while Linux and Windows waited seconds, and macOS
finished last in 38 of 39 runs. Hosted Windows does not queue (median 0.1
minutes; the legs ran a median 7.2 minutes); its pool can win only on a job's
own speed, so each platform has its own switch and its own measurements.

**One job on a VM, legs on hosted runners.** A pool VM has the cores and
memory a hosted runner lacks, so `gates-macos-vm` and `windows-gates-vm` run
every flag of their hosted legs in one job (`Gates (macOS) / all`, `Gates
(Windows) / all`, the platform's shared step list, its own cache line
`gates-all`), without the legs' repeated checkout, setup and compilation.
Hosted runners keep the split legs of §4. The CLI PTY job, the Linux SDK job and
AgentCore Windows stay on hosted runners.

**The macOS SDK bindings follow the gates.** `Full PR evidence` needs the
macOS SDK bindings too, and on a hosted runner they waited for one like the
gates did: on 2026-12-02 `SDK bindings (macOS)` queued 30 minutes to 1 hour
40 minutes after the pool had finished the gates (#1047, #1050, #1049). So
when the plan sends the macOS gates to the pool (`self-hosted`), the pool job
also runs `scripts/ci_sdk_bindings.sh aarch64-macos` after them (step `SDK
bindings on the pool host`, `SDK_ON_POOL`), on the host's own Zig cache; the
hosted `SDK bindings (macOS)` job runs as two parallel legs (`agentcore-test`
and `packages-rehearsal`, `timeout-minutes: 60`) when the mode is `hosted` or
`both`, or the watch fell back, splitting `zig build agentcore:test` from
bundle/package tests and release rehearsal. Only `packages-rehearsal` restores
Lean and saves the macOS `sdk` Zig cache line on `WARM_CACHE == 'true'`.
`SDK bindings (macOS)` is a result job like
`Gates (macOS)` (`ci_pool_plan.py verdict --platform macos --hosted-job
sdk-bindings-macos`) and never waits for the pool job. On the pool an SDK
failure also fails `Gates (macOS) / all`, and so `Gates (macOS)`; either
way `Full PR evidence` needed both.
Each SDK bindings invocation uses a fresh directory under `RUNNER_TEMP` and
removes it on exit, so a previous job's temporary directory cannot collide
with its bundle, wheel, or Node header paths. Git Bash converts the Windows
runner path to an MSYS path before creating this directory.

**The pool host keeps its own caches.** The hosted runners start empty
and restore `main`'s caches (§5); the macOS pool job runs on a persistent
host, where those downloads cost the host's network about 650 MB a job (the
`gates-all` Zig cache, 342 MB, and the Lean cache, 312 MB, measured
2026-11-23 over 114 jobs) for data its disk already held. So the pool job
restores and saves neither: its checkout skips its own clean, and the step
`Keep the caches on the pool host` cleans the tree with `git clean -ffdx`
except `.zig-cache` and `control-plane/lean/.lake`, then fails unless the
tree is clean. Both stay real directories inside the workspace, at the paths
the hosted legs use, because tests and the kernel builds expect their
temporary and output paths under the checkout; `~/.elan` is already in the
host account's home. `main`'s warm run restores owner access before emptying
the Zig cache, so unreadable test directories cannot strand a later run. It
then holds what the current tree builds and does not grow night after night.
Zig's cache is content-addressed and Lake hash-verifies its products, so a
stale entry is rebuilt, never trusted. A pool of single-use VMs
([VM_POOLS.md](VM_POOLS.md)) would start each job cold under this step and
needs a cache on its host's network instead. The Windows pool job keeps the
hosted caches until AIPC has a runner.

**The switch.** `.github/runner-pools.json` holds, per platform, `self_hosted`
(on or off), the pool's `label`, its `slots`, the `pickup_timeout_minutes`,
the pool job's `zig_build_jobs` and `timeout_minutes`. A file, not a
repository variable: vars and secrets do not reach a fork's pull request,
which most pull requests here are, while every pull request's merge commit
carries `main`'s switch. Switching a pool off is a pull request whose own run
already obeys it.

**Where a run goes** (`runner-plan`, `scripts/ci_pool_plan.py plan`). With the
run's read-only token it lists this repository's other CI jobs once, counts
per platform those that hold or wait for one of its pool's VMs and those that
hold or wait for a hosted runner of its kind (`macos-latest`), and decides
each platform, first match wins:

| Situation | Mode |
|---|---|
| Switch off, unreadable or invalid | `hosted` |
| Release fast path, or a change Linux settles (`platform_gates` is `false`, §1) | `hosted` (the gates only report) |
| `main`'s warm run (§5) | `both`, so both cache lines stay warm |
| Not a pull request, or its author is not an organization `MEMBER`, `OWNER` or `COLLABORATOR` | `hosted` |
| Running pool jobs fill the slots, and fewer runs wait for the pool than whole rounds of hosted jobs wait (a round is as many as the organization runs at once, macOS: 5; at most 2 runs) | `self-hosted`, queued behind the running job |
| Running plus waiting pool jobs fill the slots | `hosted` |
| A pool job has waited longer than the pickup timeout | `hosted`: the pool may be down |
| Otherwise | `self-hosted` |
| Any error reading GitHub | `hosted` |

**Queuing behind a busy pool.** A plan that finds the pool full would send
the gates to the hosted legs, and that choice is final: GitHub cannot move a
queued job to another runner or cancel one job of a run, and the required
check waits for every hosted leg. On 2026-12-02 a batch of pull requests
filled the organization's five hosted macOS runners: each pull request's
three legs waited 26 to 120 minutes for a runner, while the pool, which runs
the gates in about 27 minutes, sat idle between its jobs. So when a whole round of
hosted macOS jobs already waits (as many as the organization runs at once)
and nobody waits for the pool yet, the plan queues the gates behind the
pool's running job instead, and sets the pickup timeout to the usual one plus
what is left of that job's `timeout_minutes`: the running job ends by then
whatever happens, so a pool that keeps working takes the gates before the
watch gives up, and a pool that died mid-job costs at most that time before
the hosted legs take over.

A deeper hosted backlog lets more runs queue: one per whole round of waiting
hosted jobs, at most two (`MAX_RUNS_BEHIND_THE_POOL`). From 2026-12-02 13:09
to 12-03 10:00 UTC, 11 runs queued first behind the pool and started their
gates after a median of 5.5 minutes; 19 runs that found one run already
queued went hosted and started after a median of 57 minutes (72 at most),
while a pool job ran the gates in about 21. A run second in line starts after
at most two pool jobs; a third would start no sooner than on the hosted
runners, hence the cap. Each round of runs queued ahead (one run per slot)
adds its whole `timeout_minutes` to the pickup timeout, and a partial round
counts as a whole one: with two slots, jobs 20 and 10 minutes in and one run
queued, the queued run takes the slot freed at minute 70 and the other frees
at minute 80, past 5 + 70. macOS waits at most 5 + 90 + 90 minutes either way,
and the watch's 300-minute limit covers that plus the pool job's 90-minute
limit with 25 minutes to spare.
A run that has waited longer than a running job's limit plus the pickup
timeout means the pool stopped taking jobs, and the next plan goes `hosted`.
Windows' hosted runners do not queue, so its gates never queue behind its
pool.

**Falling back after dispatch.** Two runs can see the same free slot, and a
pool can fail after a run chose it. `gates-macos-watch` and
`windows-gates-watch` (`… watch`) follow their run's pool job: a VM that
takes it within the pickup timeout is followed to the end and its conclusion
reported; otherwise `fallback=true`, and the hosted legs, which wait for the
watch on `self-hosted`, run. If a VM takes the pool job after that, its
stand-down step sees the finished watch and sets `FAST_PATH=true`, so every
later step skips (the pool job's env leaves `FAST_PATH` to that step).

**The required checks** (`gates-macos-result`, `gates-windows-result`, `…
verdict`) never need a pool job: a pool that is down would keep it queued for
GitHub's 24 hours. Each reads its platform's plan, watch and hosted legs:

| Mode | `Gates (macOS)` / `Gates (Windows)` passes when |
|---|---|
| `hosted`, or no plan | the hosted legs succeeded |
| `self-hosted` | the watch reports the pool job succeeded; after a fallback, the hosted legs succeeded |
| `both` | the hosted legs succeeded, and the pool job succeeded or no VM took it |

A pool job that fails (a test, or its VM) is a failure, not a fallback, and
its watch fails with it after writing its outputs, so `gh run rerun --failed`
reruns the pool job, the watch and the jobs that need it, and the gate decides
on the new pool job instead of the old `vm_result`; a watch that falls back
succeeds. Costs: the plan adds a few seconds before
the macOS and Windows gates; a run on a pool keeps an ubuntu watch job beside
it; a fallback after dispatch costs the pickup timeout, behind a busy pool up
to what is left of its running job's time limit and the limit of each run
queued ahead as well; on the nightly `both`
run the hosted legs start after the pool job ends, since they wait for the
watch; a pool job no VM ever takes stays queued in its run until a VM takes
it (and stands down) or GitHub's 24 hours pass, without affecting the
required check.

`scripts/tests/test_ci_pool_plan.py` pins the decisions, the watch, the
stand-down and the verdict for both platforms, and the wiring: each pool job
is every hosted leg of its platform in one, the required checks never need
them, and only they use the pools' labels (no workflow uses `self-hosted`).
