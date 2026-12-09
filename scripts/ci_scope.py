#!/usr/bin/env python3
"""Decide which of CI's suites a change can affect.

Design: doc/CI_DESIGN.md §2, "Change scope". The gate legs, TTY shards and
the result jobs over them (the required checks) always run and report under
their own names; the legs' and shards' expensive steps read the scope decided
here, so a change that cannot affect a suite does not pay for it. Skipping
whole jobs instead would leave a matrix job unnamed and a required check
pending or, for a skipped result job, passing (the `on.pull_request.paths`
filter of #134 blocked PRs the same way).

Scopes, narrowest first:

- `docs`: `doc/**`, top-level Markdown, the sources in
  release/documents.json, and protocol edits confined to documentation
  entries in implementation_paths. Removals and moves remain documents;
  path type changes run in full. Links/facts, version state and gate
  manifest run; suites and TTY do not. Independent doc_references and
  release_docs outputs select protocol path/pin validation and the real
  documents-only release copy/verification steps, respectively.
- `bench`: every changed path is documentation or a file of the standalone
  Bench package (`bench/**`). Only the Bench/Harbor Python unit suites, lint
  and basic doc/version checks run; when Bench runtime code or the CLI smoke
  changes, `bench_smoke=true` also runs `bench_cli_smoke.py` on POSIX: the
  pip-installed package against the pinned metacodes release bundle, with no
  Zig build. Unrelated unit, integration, product, release, Lean, TTY and SDK
  suites are skipped. In every other scope a changed Bench file sets the same
  two flags, since the evaluation suites no longer run the Bench suites.
- `eval`: every changed path is documentation, Bench or the Python evaluation
  harness (`scripts/eval/**`, `evals/**`). The gates run in full, since
  `zig build test` runs the harness's suites and smokes against the built
  binary; the TTY suites, which drive the interactive binary and read
  neither, report success without running: `suites=true`, `tty=false`.
- `tests`: every changed path is documentation, the evaluation harness or
  a test: `scripts/tests/test_*.py` (a suite build.zig names runs in
  test:units, on Windows too; `script_tests` names the others),
  `tests/tty/cases/**` (`tty=true`), or another file of the `tests` package in
  layers.zon, which may be a fixture both suites read (`units`, `product`
  and `tty` run). The Rust TUI (`apps/cli/tui-rs/**`) counts as such a
  path that no suite belongs to: no suite of ci.yml builds it, tui-rs.yml
  tests it. The gate legs run their checks; a suite no changed test
  belongs to reports success without running.
- `packages`: every changed path is one of the above or a file of a product
  package in layers.zon, and every package in the affected set (the changed
  packages and every package that depends on them, directly or not) has no
  entry left in layer_baseline.zon and a `test:<package>` build step. Only
  then is the declared dependency graph the real one, so the unit step runs
  `package_tests` (those steps) instead of `test:units`; integration,
  product, TTY and the contract snapshots still run. A test kept inside a
  product package's directory (`apps/cli/tests/`, in the `cli_tests` package of
  layers.zon) is that package's change: its `test:<package>` runs it.
  Within those steps each package's inline test binary runs only the tests
  of the files whose import closure (scripts/zig_closure.py) reaches a
  changed file or is incomplete (`test_selection`, which build.zig reads as
  METACODES_TEST_SELECTION); all of them when a changed file is neither Zig
  nor read by a Zig source.
- `ci`: every changed path is one of the above or a CI file whose affected
  jobs are known: `.github/workflows/ci.yml` (the gate legs whose steps
  changed, the TTY or SDK jobs), `.github/workflows/tui-rs.yml` (the checks
  leg, whose lint reads every workflow), `scripts/ci_scope.py` (the checks leg and
  a replay of main's last 100 merges, `replay=true`) or a `build/*.zig`
  domain in BUILD_DOMAINS. The rest of the change selects as above, and
  what the CI files affect runs as well.
- `full`: anything else, every manual run, an empty diff, a `migration`
  pull request (its test IDs are compared on a complete run), a changed
  gates-linux step that runs with the test IDs recorded (only a full run
  attests their sources against tests/test_ids/linux-sources.tsv), a package with
  a baseline entry or without its test step anywhere in the affected set,
  and any error: `suites=true`, `tty=true`.

ci.yml: `ci_scope.py --event "$GITHUB_EVENT_NAME" --base <rev> --candidate
HEAD --github-output "$GITHUB_OUTPUT"`, with the base `HEAD^1` on a pull
request (the merge commit's base) and the group's `base_sha` in a merge
queue. It writes scope, suites, tty, units, product, packages,
package_tests, test_selection, script_tests, skip_tests (the component and integration
test files the change cannot reach, doc/CI_DESIGN.md §2 "Tests by
dependency"), tty_domains and tty_cases (the TTY case files the coverage
map ties to the change, same section), complete, replay, doc_references,
release_docs and reason outputs. It always exits 0: a doubt is the full scope, never a red
job. `--event local --run` (`zig build test:affected`) applies the same
decision to the working tree against origin/main and runs what it selects;
`merged` reports the scope each merged pull request's CI run recorded
(`--record`; the nightly run's summary), and `replay` recomputes the
decision for commits already on main, to measure the rules. Python 3.9, stdlib only; tests in scripts/tests/test_ci_scope.py.
"""
from __future__ import annotations

import argparse
import datetime
import difflib
import html
import json
import os
import posixpath
import re
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import dataclass, replace
from pathlib import Path, PurePosixPath
from typing import Callable, Dict, FrozenSet, List, Optional, Sequence, Tuple

import zig_closure
from zon_parser import parse_zon

ROOT = Path(__file__).resolve().parents[1]
# Manual and unknown events always run in full.
DIFF_EVENTS = ("pull_request", "merge_group", "local")
# Defaults for pure-function callers; main reads all release sources from the
# same manifest as build.zig, including licence files outside the doc tree.
RELEASE_DOCS = ("README.md", "CHANGELOG.md", "THIRD_PARTY_NOTICES.md")
PROTOCOL = "evals/plugin-v1/protocol.json"
BENCH_PREFIXES = ("bench/",)
BENCH_TEST_PREFIX = "bench/tests/"
BENCH_NO_SMOKE_PREFIXES = ("bench/harbor/viewer/static/",)
BENCH_NO_SMOKE_FILES = ("bench/bench_ui_smoke.py",)
EVAL_PREFIXES = ("scripts/eval/", "evals/")
LAYERS = "layers.zon"
LAYER_BASELINE = "layer_baseline.zon"
BUILD = "build.zig"
BUILD_DIR = "build/"
CI_WORKFLOW_PATH = ".github/workflows/ci.yml"
RUST_TUI_PREFIX = "apps/cli/tui-rs/"
RUST_TUI_WORKFLOW = ".github/workflows/tui-rs.yml"
CI_SCOPE_SCRIPT = "scripts/ci_scope.py"
CI_SCOPE_TESTS = "scripts.tests.test_ci_scope"
GATE_LEGS = ("checks", "units", "integration", "product", "release")
BUILD_DOMAINS = {
    "build/agentcore.zig": ("checks", "units", "release", "sdk", "tty"),
    "build/agentcore_bundle_sources.zig": ("checks", "units", "release", "sdk", "tty"),
    "build/agentcore_toolchain_homes.zig": ("checks", "units", "release", "sdk", "tty"),
    "build/checks.zig": ("checks", "units"),
    "build/docs.zig": ("checks", "units"),
    "build/eval.zig": ("checks", "product"),
    "build/release.zig": ("checks", "units", "release"),
    "build/spawn_serial.zig": ("checks", "units", "integration", "product", "release", "sdk", "tty"),
    "build/spawn_serial_child.zig": ("checks", "units"),
    "build/spawn_serial_test.zig": ("checks", "units"),
}
GATE_JOBS = ("gates-linux", "gates-macos", "gates-macos-vm", "windows-gates", "windows-gates-vm")
TEST_ID_JOB = "gates-linux"
TEST_ID_LEGS = ("units", "product", "checks")
TEST_ID_RECORD = "METACODES_TEST_IDS_DIR="
TEST_ID_WRITERS = ("zig build", "zig test", "unittest", "scripts.tests", "scripts/tests", TEST_ID_RECORD)
TEST_ID_SOURCES = "tests/test_ids/linux-sources.tsv"
JOB_LEGS = {
    "gates-macos-watch": GATE_LEGS,
    "windows-gates-watch": GATE_LEGS,
    "gates-linux-result": GATE_LEGS,
    "gates-macos-result": GATE_LEGS,
    "gates-windows-result": GATE_LEGS,
    "tty-linux": ("tty",),
    "tty-windows": ("tty",),
    "tty-linux-result": ("tty",),
    "tty-windows-result": ("tty",),
    "sdk-bindings": ("sdk",),
    "sdk-bindings-macos": ("sdk",),
    "sdk-bindings-macos-result": ("sdk",),
    "merged-scopes": (),
    "tty-coverage": (),
}
WORKFLOW_JOB = re.compile(r"^  ([A-Za-z0-9_-]+):$")
JOB_STEPS = re.compile(r"^    steps:(?: &[A-Za-z0-9_-]+)?$")
ANCHOR = re.compile(r"&([A-Za-z0-9_-]+)\s*$")
STEP_CONDITION = re.compile(r"^(?:        |      - )if:(.*)$")
MATRIX_ROW = re.compile(r"^          (- |  )([A-Za-z_][\w-]*): (.+)$")
SCOPE_ENV = re.compile(r"^      ([A-Z_][A-Z0-9_]*): \$\{\{ needs\.scope\.outputs\.([a-z_]+) \}\}$")
STEP_NAME = re.compile(r"^(?:      - |        )name: (.+)$")
CONDITION_TOKEN = re.compile(r"\s*(&&|\|\||==|!=|<=|>=|[!()<>]|'[^']*'|[A-Za-z_][\w.-]*(?:\([^()]*\))?|\d+)")
SCRIPT_TESTS = "scripts/tests/"
TTY_TESTS = "tests/tty/"
TTY_DOMAINS = "tests/tty/domains.json"
TTY_CASES = "tests/tty/cases/"
TTY_COVERAGE = "tests/tty/coverage.json"
TTY_COVERAGE_MAX_AGE_DAYS = 14
TTY_UNRELATED_TESTS = ("tests/component/", "tests/contract/", "tests/integration/", "tests/test_ids/")
TESTS_PACKAGE = "tests"
TEST_PACKAGES = ("testing", TESTS_PACKAGE, "cli_tests")
CLI_NO_TTY_PREFIXES = ("apps/cli/src/web/", "apps/cli/src/daemon/")
PROVIDER_TTY_FILES = (
    "packages/runner/src/model_picker.zig",
    "apps/cli/src/repl/model_picker_view.zig",
    "packages/runner/src/next_step.zig",
)
AGENTCORE_SDK_PREFIXES = ("sdk/python/", "sdk/node/", "sdk/rust/")
AGENTCORE_SDK_FILES = (
    "sdk/metask/agentcore.h",
    "sdk/zig/protocol.zig",
    "sdk/zig/root.zig",
    "sdk/zig/build.zig",
)
TEST_STEP = re.compile(r'\bb\.step\(\s*"(test:[\w-]+)"')
BUILD_SCRIPT_SUITE = re.compile(r'"(scripts\.tests\.test_\w+)"')
MIGRATION_LABEL = "migration"
SUITE_ROOTS = ("tests/integration_suite.zig", "apps/cli/tests/suite.zig")
TTY_BINARY = "apps/cli/src/main.zig"
RUNNER_BINARY = "packages/runner/src/runner_main.zig"
TEST_SOURCES = ("tests/", "apps/cli/tests/")
TEST_MODULES: Dict[str, Optional[str]] = {
    "cc": TTY_BINARY,
    "test_core": "tests/helpers/test_core.zig",
    "test_runner": "tests/helpers/test_runner.zig",
    "harness": "tests/_harness/mock_sse_server.zig",
    "platform": "packages/base/src/platform/platform.zig",
    "tinykg_binary": "tests/component/tinykg_binary.zig",
    "metacodes-internal": "src/internal.zig",
    "metacodes-runner": "packages/runner/src/root.zig",
    "metacodes-core": "src/lib.zig",
    "agentcore-sdk": "sdk/zig/root.zig",
    "agentcore-abi": "packages/agentcore/abi_v1.zig",
    "metask_agentcore_types": "sdk/zig/types.zig",
    "metask_agentcore_protocol": "sdk/zig/protocol.zig",
    "hl": "lib/highlight-zig/src/lib.zig",
    "code_runtime": "packages/base/src/code/runtime.zig",
    "toolchain": "packages/base/src/util/toolchain.zig",
    "install_root": "apps/cli/src/install_root.zig",
    "vterm_screen_parity": "tests/fixtures/vterm/screen_parity.jsonl",
    "build_info": None,
    "project_harness_build_options": None,
}
TEST_BINARIES = {
    "metacodes": TTY_BINARY,
    "metacodes-debug": TTY_BINARY,
    "metacodes-runner": RUNNER_BINARY,
    "mock_mcp_server": "tests/_harness/mock_mcp_server.zig",
    "mock_mcp_abi_server": "tests/_harness/mock_mcp_abi_server.zig",
    "selfexe_probe": "tests/_harness/selfexe_probe.zig",
    "handover_probe": "tests/_harness/handover_probe.zig",
    "update_unit_probe": "apps/cli/tests/_harness/update_unit_probe.zig",
    "tui_stub": "apps/cli/tests/_harness/tui_stub.zig",
}
TEST_ENVIRONMENT = {"METACODES_TEST_CLI_BIN": TTY_BINARY, "METACODES_TEST_RUNNER_BIN": RUNNER_BINARY}
SKIP_FILES_ENV = "METACODES_TEST_SKIP_FILES"
TEST_SELECTION_ENV = "METACODES_TEST_SELECTION"
UNRELATED_TO_SUITES = ("docs", "script-test", "tty-test", "rust-tui")
OTHER_SUITE_INPUTS = ("tests/tty/", "tests/contract/", "tests/test_ids/")
SCOPE_CHECK_FAILED = "full scope: the scope check failed"
SHOWN = 5


def is_docs(path: str, release_sources: Sequence[str] = RELEASE_DOCS) -> bool:
    if path in release_sources:
        return True
    if path.startswith("doc/"):
        return True
    return "/" not in path and path.endswith(".md")


def is_bench_test(path: str) -> bool:
    return path.startswith(BENCH_TEST_PREFIX)


def is_bench(path: str) -> bool:
    return path.startswith(BENCH_PREFIXES)


def bench_needs_smoke(status: str, path: str) -> bool:
    if is_bench_test(path):
        return False
    if path.startswith(BENCH_PREFIXES) and path.endswith(".md"):
        return False
    if status == "D":
        return True
    if path.startswith(BENCH_NO_SMOKE_PREFIXES) or path in BENCH_NO_SMOKE_FILES:
        return False
    return True


def is_eval(path: str) -> bool:
    return path.startswith(EVAL_PREFIXES)


def is_ci(path: str) -> bool:
    return path in (CI_WORKFLOW_PATH, CI_SCOPE_SCRIPT, RUST_TUI_WORKFLOW) or path in BUILD_DOMAINS


def is_rust_tui(path: str) -> bool:
    return path.startswith(RUST_TUI_PREFIX)


def _significant_lines(text: str) -> List[str]:
    return [line.rstrip() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]


def workflow_jobs(text: str) -> Optional[Dict[str, Tuple[str, ...]]]:
    lines = _significant_lines(text)
    if lines.count("jobs:") != 1:
        return None
    start = lines.index("jobs:")
    jobs: Dict[str, List[str]] = {"": lines[:start]}
    name = None
    for line in lines[start + 1:]:
        match = WORKFLOW_JOB.match(line)
        if match:
            name = match.group(1)
            if name in jobs:
                return None
            jobs[name] = []
        elif name is None or not line.startswith("    "):
            return None
        else:
            jobs[name].append(line)
    return {job: tuple(body) for job, body in jobs.items()}


def job_steps(lines: Sequence[str]) -> Optional[Tuple[Tuple[str, ...], List[Tuple[str, ...]]]]:
    found = [index for index, line in enumerate(lines) if JOB_STEPS.match(line)]
    if len(found) != 1:
        return None
    at = found[0]
    steps: List[List[str]] = []
    for line in lines[at + 1:]:
        if line.startswith("      - "):
            steps.append([line])
        elif line.startswith("        ") and steps:
            steps[-1].append(line)
        else:
            return None
    return tuple(lines[:at]), [tuple(step) for step in steps]


def condition_tokens(condition: str) -> Optional[Tuple[str, ...]]:
    text = condition.strip()
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2]
    tokens, at = [], 0
    while text[at:].strip():
        match = CONDITION_TOKEN.match(text, at)
        if not match:
            return None
        tokens.append(match.group(1))
        at = match.end()
    return tuple(tokens) or None


Value = Optional[object]


def condition_value(tokens: Sequence[str], matrix: Callable[[str], Value], env: Callable[[str], Value],
                    runner: Callable[[str], Value] = lambda name: None) -> Optional[bool]:
    position = 0

    def peek() -> Optional[str]:
        return tokens[position] if position < len(tokens) else None

    def take() -> str:
        nonlocal position
        position += 1
        return tokens[position - 1]

    def truth(value: Value) -> Optional[bool]:
        return None if value is None else bool(value)

    def either() -> Optional[bool]:
        value = both()
        while peek() == "||":
            take()
            right = both()
            value = True if value is True or right is True else (False if value is False and right is False else None)
        return value

    def both() -> Optional[bool]:
        value = negated()
        while peek() == "&&":
            take()
            right = negated()
            value = False if value is False or right is False else (True if value is True and right is True else None)
        return value

    def negated() -> Optional[bool]:
        if peek() == "!":
            take()
            value = negated()
            return None if value is None else not value
        return primary()

    def operand(token: str) -> Value:
        if token in ("&&", "||", ")", "==", "!=", "<", ">", "<=", ">=", "!"):
            raise ValueError(f"unexpected {token!r} in condition")
        if token.startswith("'"):
            return token[1:-1]
        if token.startswith("matrix."):
            return matrix(token[len("matrix."):])
        if token.startswith("env."):
            return env(token[len("env."):])
        if token.startswith("runner."):
            return runner(token[len("runner."):])
        return None

    def primary() -> Optional[bool]:
        token = take()
        if token == "(":
            value = either()
            if take() != ")":
                raise ValueError("unbalanced condition")
            return value
        left = operand(token)
        if peek() in ("==", "!=", "<", ">", "<=", ">="):
            relation, right = take(), operand(take())
            if relation not in ("==", "!=") or left is None or right is None or type(left) is not type(right):
                return None
            if isinstance(left, str):
                left, right = left.casefold(), right.casefold()
            return (left == right) == (relation == "==")
        return truth(left)

    try:
        value = either()
    except (IndexError, ValueError):
        return None
    return value if position == len(tokens) else None


def gate_flag(leg: Optional[str]) -> Callable[[str], Value]:
    return lambda key: (key == leg) if key in GATE_LEGS else None


def step_condition(step: Sequence[str]) -> Optional[Tuple[str, ...]]:
    conditions = [match.group(1) for match in map(STEP_CONDITION.match, step) if match]
    return condition_tokens(conditions[0]) if len(conditions) == 1 else None


def step_legs(step: Sequence[str]) -> FrozenSet[str]:
    tokens = step_condition(step)
    if tokens is None:
        return frozenset(GATE_LEGS)
    return frozenset(leg for leg in GATE_LEGS if condition_value(tokens, gate_flag(leg), lambda name: None) is not False)


MatrixRow = Tuple[Tuple[str, object], ...]


def matrix_rows(header: Sequence[str]) -> Tuple[MatrixRow, ...]:
    if "        include:" not in header:
        return ((),)
    rows: List[Dict[str, object]] = []
    for line in header[list(header).index("        include:") + 1:]:
        row = MATRIX_ROW.match(line)
        if not row:
            break
        if row.group(1) == "- ":
            rows.append({})
        if not rows:
            return ((),)
        value = row.group(3).strip().strip("'\"")
        rows[-1][row.group(2)] = {"true": True, "false": False}.get(value, value)
    return tuple(tuple(sorted(row.items())) for row in rows) or ((),)


def scope_env(header: Sequence[str]) -> Tuple[Tuple[str, str], ...]:
    return tuple(match.groups() for match in map(SCOPE_ENV.match, header) if match)


@dataclass(frozen=True)
class StepRun:
    name: str
    condition: Tuple[str, ...]
    rows: Tuple[MatrixRow, ...]
    env: Tuple[Tuple[str, str], ...]


@dataclass(frozen=True)
class Requirement:
    legs: FrozenSet[str]
    steps: Tuple[StepRun, ...] = ()
    test_id_steps: Tuple[str, ...] = ()


def changed_steps(before: Sequence[str], after: Sequence[str]) -> Optional[Tuple[FrozenSet[str], List[Tuple[str, ...]]]]:
    old, new = job_steps(before), job_steps(after)
    if old is None or new is None or old[0] != new[0]:
        return None
    legs: set = set()
    added: List[Tuple[str, ...]] = []
    matcher = difflib.SequenceMatcher(a=old[1], b=new[1], autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag != "equal":
            for step in old[1][i1:i2] + new[1][j1:j2]:
                legs |= step_legs(step)
            added.extend(new[1][j1:j2])
    return frozenset(legs), added


def records_test_ids(step: Sequence[str], rows: Sequence[MatrixRow]) -> bool:
    if not any(writer in line for line in step for writer in TEST_ID_WRITERS):
        return False
    tokens = step_condition(step)
    if tokens is None:
        return True
    for row in rows:
        values = dict(row)
        if any(values.get(leg) is True for leg in TEST_ID_LEGS) and condition_value(
                tokens, lambda key: values.get(key, False if key in GATE_LEGS else None), lambda name: None,
                lambda name: "Linux" if name == "os" else None) is not False:
            return True
    return False


def test_id_steps(before: Sequence[str], after: Sequence[str]) -> Tuple[str, ...]:
    old, new = job_steps(before), job_steps(after)
    if old is None or new is None or old[0] != new[0]:
        return (f"the {TEST_ID_JOB} job settings",)

    def recorded_from(steps: Sequence[Tuple[str, ...]]) -> int:
        return next((index for index, step in enumerate(steps) if any(TEST_ID_RECORD in line for line in step)),
                    len(steps))

    rows = matrix_rows(old[0])
    start = (recorded_from(old[1]), recorded_from(new[1]))
    found: List[str] = []
    matcher = difflib.SequenceMatcher(a=old[1], b=new[1], autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == "equal":
            continue
        changed = [step for index, step in enumerate(old[1][i1:i2], i1) if index >= start[0]]
        changed += [step for index, step in enumerate(new[1][j1:j2], j1) if index >= start[1]]
        found.extend(step_name(step) for step in changed if records_test_ids(step, rows))
    return tuple(dict.fromkeys(found))


def gate_job_legs(before: Sequence[str], after: Sequence[str]) -> FrozenSet[str]:
    found = changed_steps(before, after)
    return frozenset(GATE_LEGS) if found is None else found[0]


def workflow_requirement(before: str, after: str) -> Optional[Requirement]:
    old, new = workflow_jobs(before), workflow_jobs(after)
    if old is None or new is None or set(old) != set(new):
        return None
    changed = {job for job in old if old[job] != new[job]}
    anchors = {match.group(1) for job in changed for line in old[job] + new[job] for match in [ANCHOR.search(line)] if match}
    aliasing = {job for job in old for anchor in anchors if any(f"*{anchor}" in line for line in old[job])} - changed
    legs: set = set()
    steps: List[StepRun] = []
    recording = test_id_steps(old[TEST_ID_JOB], new[TEST_ID_JOB]) if TEST_ID_JOB in changed else ()
    for job in sorted(changed | aliasing):
        if job in GATE_JOBS and job in changed:
            found = changed_steps(old[job], new[job])
            if found is None:
                legs |= set(GATE_LEGS)
                continue
            legs |= found[0]
            owned = [match.group(1) for line in new[job] for match in [ANCHOR.search(line)] if match]
            users = [job] + sorted(user for user in old if user != job and any(
                f"steps: *{anchor}" == line.strip() for anchor in owned for line in new[user]))
            for user in users:
                header = job_header(new[user])
                for step in found[1]:
                    condition = step_condition(step)
                    if condition is not None:
                        steps.append(StepRun(step_name(step), condition, matrix_rows(header), scope_env(header)))
        elif job in GATE_JOBS:
            continue
        elif job in JOB_LEGS:
            legs |= set(JOB_LEGS[job])
        else:
            return None
    return Requirement(frozenset(legs), tuple(steps), recording)


def workflow_legs(before: str, after: str) -> Optional[FrozenSet[str]]:
    found = workflow_requirement(before, after)
    return None if found is None else found.legs


def job_header(lines: Sequence[str]) -> Tuple[str, ...]:
    found = [index for index, line in enumerate(lines) if line.startswith("    steps:")]
    return tuple(lines[:found[0]]) if found else tuple(lines)


def step_name(step: Sequence[str]) -> str:
    for line in step:
        match = STEP_NAME.match(line)
        if match:
            return match.group(1).strip()
    return step[0].strip()


def ci_requirement(changes: Sequence["Change"], before: Callable[[str], str],
                   after: Callable[[str], str]) -> Optional[Requirement]:
    legs = set()
    steps: List[StepRun] = []
    recording: List[str] = []
    for status, path in changes:
        if not is_ci(path):
            continue
        if path == RUST_TUI_WORKFLOW:
            legs.add("checks")
            continue
        if status != "M" and not (status == "A" and path in BUILD_DOMAINS):
            return None
        legs.add("checks")
        if path == CI_SCOPE_SCRIPT:
            legs.add("replay")
        elif path in BUILD_DOMAINS:
            legs.update(BUILD_DOMAINS[path])
        else:
            found = workflow_requirement(before(path), after(path))
            if found is None:
                return None
            legs.update(found.legs)
            steps.extend(found.steps)
            recording.extend(found.test_id_steps)
    return Requirement(frozenset(legs), tuple(steps), tuple(recording))


def skipped_step(requirement: Requirement, chosen: Dict[str, str], full: Dict[str, str]) -> Optional[str]:
    for step in requirement.steps:
        for row in step.rows:
            values = dict(row)

            def runs(outputs: Dict[str, str]) -> Optional[bool]:
                env = {name: outputs.get(output) for name, output in step.env}
                return condition_value(step.condition,
                                       lambda key: values.get(key, False if key in GATE_LEGS else None), env.get)
            if runs(full) is not False and runs(chosen) is False:
                return step.name
    return None


def _shown(paths: Sequence[str]) -> str:
    listed = ", ".join(paths[:SHOWN])
    return listed + (f" and {len(paths) - SHOWN} more" if len(paths) > SHOWN else "")


@dataclass(frozen=True)
class Layout:
    order: Tuple[str, ...]
    paths: Tuple[Tuple[str, str], ...]
    dependencies: Dict[str, Tuple[str, ...]]
    violations: Dict[str, int]
    test_steps: frozenset
    build_suites: frozenset = frozenset()
    roots: Tuple[Tuple[str, str], ...] = ()

    def owner(self, path: str, among: Optional[Sequence[str]] = None) -> Optional[str]:
        best, best_len = None, -1
        for entry, package in self.paths:
            if among is not None and package not in among:
                continue
            matches = path.startswith(entry) if entry.endswith("/") else path == entry
            if matches and len(entry) >= best_len:
                best, best_len = package, len(entry)
        return best

    def package(self, path: str) -> Optional[str]:
        """The product package whose tests a change to `path` selects: its
        owner, or for a test kept inside a product package's directory
        (apps/cli/tests/ in cli's apps/cli/), that package."""
        owner = self.owner(path)
        if owner in TEST_PACKAGES:
            return self.owner(path, among=self.products)
        if owner in self.products:
            return owner
        if "agentcore" in self.products and (path.startswith(AGENTCORE_SDK_PREFIXES) or path in AGENTCORE_SDK_FILES):
            return "agentcore"
        return None

    @property
    def products(self) -> Tuple[str, ...]:
        return tuple(package for package in self.order if package not in TEST_PACKAGES)

    def affected(self, changed: Sequence[str]) -> Tuple[str, ...]:
        """The changed packages and every product package that depends on
        one of them, directly or not, in layers.zon order."""
        found = set(changed)
        grew = True
        while grew:
            grew = False
            for package in self.products:
                if package not in found and found & set(self.dependencies[package]):
                    found.add(package)
                    grew = True
        return tuple(package for package in self.order if package in found)

    def cleared(self) -> "Layout":
        """The layout once every package is out of the baseline and has its
        test step: what the replay reports as the migration's end state."""
        return replace(self, violations={}, test_steps=frozenset(f"test:{package}" for package in self.products))


def load_layout(read: Callable[[str], str], build_parts: Sequence[str] = ()) -> Layout:
    manifest = parse_zon(read(LAYERS))
    baseline = parse_zon(read(LAYER_BASELINE)) or {}
    build = "".join(read(path) for path in (BUILD, *build_parts))
    packages = manifest["packages"]
    layout = Layout(
        order=tuple(package["name"] for package in packages),
        paths=tuple((entry, package["name"]) for package in packages for entry in package["paths"]),
        dependencies={package["name"]: tuple(package["allowed_dependencies"]) for package in packages},
        violations={},
        test_steps=frozenset(TEST_STEP.findall(build)),
        build_suites=frozenset(BUILD_SCRIPT_SUITE.findall(build)),
        roots=tuple((package["name"], package["root"]) for package in packages if "root" in package),
    )
    violations: Counter = Counter()

    def charge(*files: str) -> None:
        for package in {layout.owner(path) for path in files} - {None}:
            violations[package] += 1

    for source, target in list(baseline.get("upward", [])) + list(baseline.get("deep", [])):
        charge(source, target)
    for cycle in baseline.get("cycles", []):
        violations.update(set(cycle))
    for root, _ in baseline.get("wiring", []):
        charge(root)
    for root in baseline.get("wide_roots", []):
        charge(root)
    return replace(layout, violations=dict(violations))


def path_kind(path: str, layout: Optional[Layout], release_sources: Sequence[str] = RELEASE_DOCS,
              document_protocol: bool = False) -> str:
    """docs, bench, eval, script-test, ci, rust-tui, tty-test, suite-test, package or full."""
    if is_docs(path, release_sources) or (path == PROTOCOL and document_protocol):
        return "docs"
    if is_bench(path):
        return "bench"
    if is_eval(path):
        return "eval"
    if path.startswith(SCRIPT_TESTS):
        name = path[len(SCRIPT_TESTS):]
        return "script-test" if "/" not in name and name.startswith("test_") and name.endswith(".py") else "full"
    if is_ci(path):
        return "ci"
    if is_rust_tui(path):
        return "rust-tui"
    if layout is None:
        return "full"
    if layout.package(path) is not None:
        return "package"
    if layout.owner(path) == TESTS_PACKAGE:
        return "tty-test" if path.startswith(TTY_CASES) or path == TTY_COVERAGE else "suite-test"
    return "full"


def classify(paths: Sequence[str], deleted: Sequence[str] = (), *,
             document_protocol: bool = False,
             release_sources: Sequence[str] = RELEASE_DOCS,
             layout: Optional[Layout] = None,
             requirement: Optional[Requirement] = None) -> Tuple[str, str]:
    """(scope, reason) for the changed `paths`, of which `deleted` were
    removed or changed type (a rename is a removal plus an addition), and
    `requirement` is what the changed CI files must run (ci_requirement)."""
    if not paths:
        return "full", "full scope: the change has no paths"
    kinds = {path: path_kind(path, layout, release_sources, document_protocol) for path in paths}
    ci_paths = [path for path in paths if kinds[path] == "ci"]
    if ci_paths:
        if requirement is None:
            return "full", f"full scope: the CI jobs {_shown(ci_paths)} affects are not known"
        rest = [path for path in paths if kinds[path] != "ci"]
        runs = f"ci scope: {_shown(ci_paths)} changed; {', '.join(sorted(requirement.legs))} run"
        if not rest:
            return "ci", runs
        scope, reason = classify(rest, [path for path in deleted if path in rest], document_protocol=document_protocol,
                                 release_sources=release_sources, layout=layout)
        return (scope, reason) if scope == "full" else ("ci", f"{runs}; the rest is the {reason}")
    if all(kind == "docs" for kind in kinds.values()):
        return "docs", f"docs scope: only documents or their protocol paths changed ({_shown(paths)}); references and release documents are checked independently"
    outside_bench = [path for path in paths if kinds[path] not in ("docs", "bench")]
    if not outside_bench:
        return "bench", f"bench scope: only bench platform files and documentation changed ({_shown(paths)}); unrelated suites and TTY are skipped"
    outside = [path for path in paths if kinds[path] not in ("docs", "bench", "eval")]
    if not outside:
        return "eval", "eval scope: only documentation and the evaluation harness changed; the TTY suites are skipped"
    unknown = [path for path in outside if kinds[path] == "full"]
    if unknown:
        return "full", f"full scope: {_shown(unknown)} can affect every suite"
    changed = {layout.package(path) for path in outside if kinds[path] == "package"}
    if not changed:
        rust_tui = [path for path in outside if kinds[path] == "rust-tui"]
        if len(rust_tui) == len(outside):
            return "tests", (f"tests scope: only the Rust TUI changed ({_shown(rust_tui)}); no suite of {CI_WORKFLOW_PATH} "
                             f"builds it, so the gate legs run their checks and {RUST_TUI_WORKFLOW} tests it")
        if rust_tui:
            return "tests", (f"tests scope: only tests and the Rust TUI changed ({_shown(outside)}); only the suites "
                             f"the tests belong to run, and {RUST_TUI_WORKFLOW} tests the Rust TUI")
        return "tests", f"tests scope: only tests changed ({_shown(outside)}); only the suites they belong to run"
    affected = layout.affected(sorted(changed))
    uncleared = [package for package in affected if layout.violations.get(package)]
    if uncleared:
        listed = ", ".join(f"{package} ({layout.violations[package]})" for package in uncleared)
        return "full", f"full scope: affected packages still have {LAYER_BASELINE} entries, so their imports are not yet the declared dependencies: {listed}"
    untested = [package for package in affected if f"test:{package}" not in layout.test_steps]
    if untested:
        return "full", f"full scope: affected packages have no test:<package> step in {BUILD}: {', '.join(untested)}"
    ordered = [package for package in layout.order if package in changed]
    if affected == layout.products:
        return "full", f"full scope: {', '.join(ordered)} affects every product package, so the full suite runs"
    return "packages", f"packages scope: {', '.join(ordered)} changed; the affected packages are {', '.join(affected)}"


@dataclass(frozen=True)
class TtyDomains:
    domains: Dict[str, Tuple[str, ...]]
    by_module: Dict[str, Tuple[str, ...]]


def load_tty_domains(read: Callable[[str], str]) -> TtyDomains:
    data = json.loads(read(TTY_DOMAINS))
    if not isinstance(data, dict) or data.get("schema") != "metacodes.tty-domains/v1":
        raise ValueError(f"invalid tty domains schema in {TTY_DOMAINS}")
    raw = data.get("domains")
    if not isinstance(raw, dict) or not raw:
        raise ValueError(f"invalid tty domains mapping in {TTY_DOMAINS}")
    domains: Dict[str, Tuple[str, ...]] = {}
    by_module: Dict[str, List[str]] = {}
    for name, modules in raw.items():
        if not isinstance(name, str) or not name or not isinstance(modules, list) or not modules:
            raise ValueError(f"invalid tty domain entry: {name!r}")
        if not all(isinstance(mod, str) and mod.startswith("test_") for mod in modules):
            raise ValueError(f"invalid module name in tty domain {name!r}")
        if len(modules) != len(set(modules)):
            raise ValueError(f"duplicate module in tty domain {name!r}")
        domains[name] = tuple(modules)
        for mod in modules:
            by_module.setdefault(mod, []).append(name)
    return TtyDomains(
        domains=domains,
        by_module={mod: tuple(sorted(names)) for mod, names in by_module.items()},
    )


@dataclass(frozen=True)
class TtyCoverage:
    files: Dict[str, FrozenSet[str]]
    always: FrozenSet[str]


def load_tty_coverage(read: Callable[[str], str], tree_cases: FrozenSet[str],
                      today: Optional[datetime.date]) -> Optional[TtyCoverage]:
    data = json.loads(read(TTY_COVERAGE))
    if not isinstance(data, dict) or data.get("schema") != "metacodes.tty-coverage/v1":
        raise ValueError(f"invalid tty coverage schema in {TTY_COVERAGE}")
    collected = datetime.date.fromisoformat(data["collected"])
    if today is not None and not 0 <= (today - collected).days <= TTY_COVERAGE_MAX_AGE_DAYS:
        return None
    cases = data["cases"]
    failed = data["failed"]
    files = data["files"]
    if not (isinstance(cases, list) and isinstance(failed, list) and isinstance(files, dict)):
        raise ValueError(f"invalid tty coverage mapping in {TTY_COVERAGE}")
    for path, modules in files.items():
        if not isinstance(modules, list) or not modules or not set(modules) <= set(cases):
            raise ValueError(f"invalid tty coverage entry: {path!r}")
    measured = frozenset(module for modules in files.values() for module in modules) - frozenset(failed)
    return TtyCoverage(
        files={path: frozenset(modules) & tree_cases for path, modules in files.items()},
        always=tree_cases - measured,
    )


def tree_tty_cases(root: Path, rev: Optional[str]) -> FrozenSet[str]:
    if rev is None:
        paths = [path.relative_to(root).as_posix() for path in (root / TTY_CASES).glob("test_*.py")]
    else:
        paths = git_bytes(root, "ls-tree", "--name-only", rev, "--", TTY_CASES).decode("utf-8").split("\n")
    names = [PurePosixPath(path).name for path in paths if path]
    return frozenset(name[:-3] for name in names if name.startswith("test_") and name.endswith(".py"))


def read_optional_tty_coverage(root: Path, rev: Optional[str], map_rev: Optional[str] = None
                               ) -> Optional[TtyCoverage]:
    source = map_rev or rev
    if source is None:
        if not (root / TTY_COVERAGE).is_file():
            return None
    elif not git_bytes(root, "ls-tree", "--name-only", source, "--", TTY_COVERAGE).decode("utf-8").strip():
        return None
    if map_rev is not None:
        today = None
    elif rev is None:
        today = datetime.date.today()
    else:
        today = datetime.date.fromisoformat(git_bytes(root, "log", "-1", "--format=%cs", rev).decode("utf-8").strip())
    return load_tty_coverage(tree_reader(root, source), tree_tty_cases(root, rev), today)


@dataclass(frozen=True)
class InlineModule:
    package: str
    root: str
    binary: FrozenSet[str]
    tests: Dict[str, int]
    closures: Dict[str, zig_closure.Closure]
    eager: FrozenSet[str] = frozenset()


@dataclass(frozen=True)
class SuiteGraph:
    suites: Dict[str, zig_closure.Closure]
    binary: zig_closure.Closure
    new_tests: Optional[frozenset] = None
    inline: Tuple[InlineModule, ...] = ()
    closure: Optional[Callable[[str], zig_closure.Closure]] = None


def inline_roots(layout: Layout) -> Tuple[Tuple[str, str], ...]:
    roots = tuple((package, root) for package, root in layout.roots if package in layout.products)
    return roots + ((("cli", TTY_BINARY),) if "cli" in layout.products else ())


def module_namespace(root: str, path: str) -> str:
    return posixpath.relpath(path, posixpath.dirname(root))[:-len(".zig")].replace("/", ".")


def in_namespaces(namespaces: Sequence[str], namespace: str) -> bool:
    return any(namespace == chosen or namespace.startswith(chosen + ".") for chosen in namespaces)


def inline_module(graph: zig_closure.Graph, files: Dict[str, str], package: str, root: str) -> InlineModule:
    directory = posixpath.dirname(root) + "/"
    tests = {path: graph.tests(path) for path in files if path.startswith(directory) and path.endswith(".zig")}
    tests = {path: count for path, count in tests.items() if count}
    return InlineModule(package, root, graph.module_files(root), tests, {path: graph.closure(path) for path in tests},
                        frozenset(path for path in graph.eager_files(root) | {root} if not graph.nested_tests(path)))


def suite_graph(files: Dict[str, str], read: Callable[[str], str], layout: Layout,
                parsed: Optional[Dict[str, zig_closure.Parsed]] = None,
                base_read: Optional[Callable[[str], Optional[str]]] = None) -> SuiteGraph:
    modules = dict(TEST_MODULES)
    modules.update({f"metacodes-{package}": root for package, root in layout.roots})
    graph = zig_closure.Graph(files, read, zig_closure.Roots(modules, TEST_BINARIES, TEST_ENVIRONMENT, TEST_SOURCES),
                              parsed)
    texts = {root: read(root) for root in SUITE_ROOTS if root in files}
    suites = {test: graph.closure(test) for root, text in texts.items() for test in zig_closure.inventory(root, text)}
    new_tests: Optional[frozenset] = None
    if base_read is not None and all(zig_closure.inventory_only(text) for text in texts.values()):
        before = {test for root in texts for test in zig_closure.inventory(root, base_read(root) or "")}
        new_tests = frozenset(set(suites) - before)
    inline = tuple(inline_module(graph, files, package, root) for package, root in inline_roots(layout) if root in files)
    return SuiteGraph(suites=suites, binary=graph.closure(TTY_BINARY), new_tests=new_tests, inline=inline,
                      closure=graph.closure)


def inline_tests(changes: Sequence["Change"], layout: Layout, affected: Sequence[str],
                 graph: SuiteGraph) -> Tuple[Tuple[Tuple[str, Tuple[str, ...]], ...], str]:
    changed = {path for _, path in changes if path_kind(path, layout) == "package"}
    present = {path for status, path in changes if status != "D" and path in changed and path.endswith(".zig")}
    read = {path for module in graph.inline for found in module.closures.values() for path in found.files}
    package_roots = {root for _, root in layout.roots}
    for path in sorted(changed):
        if path in package_roots:
            return (), f"whole packages: the package root {path} changed"
        if not path.endswith(".zig") and path not in read:
            return (), f"whole packages: {path} is neither a Zig source nor a file a Zig source reads"
    if graph.closure is None:
        return (), "whole packages: the import closures are unknown"
    modules = {module.package: module for module in graph.inline}
    groups = []
    for package in affected:
        module = modules.get(package)
        if module is None:
            continue
        reached = [graph.closure(path) for path in sorted(present) if path in module.binary or path in module.closures]
        if any(found.unknown for found in reached):
            continue
        eager = frozenset() if module.root in changed else module.eager
        brought = {path for found in reached for path in found.files} - eager
        chosen = {path for path, found in module.closures.items()
                  if found.unknown or found.files & changed or path in brought}
        if chosen != set(module.closures):
            groups.append((package, tuple(sorted(module_namespace(module.root, path) for path in chosen))))
    listed = ", ".join(f"{package} ({len(namespaces)} files)" for package, namespaces in groups)
    return tuple(groups), (f"inline tests by file: {listed}" if groups else "whole packages: every tested file reaches the change")


def inline_test_counts(graph: SuiteGraph, selection: "Selection") -> Tuple[int, int]:
    whole = chosen = 0
    groups = dict(selection.inline_tests)
    for module in graph.inline:
        if module.package not in selection.packages:
            continue
        for path in module.binary:
            count = module.tests.get(path, 0)
            whole += count
            if module.package not in groups or in_namespaces(groups[module.package], module_namespace(module.root, path)):
                chosen += count
    return whole, chosen


def tree_sources(root: Path, rev: Optional[str], known: Sequence[str] = ()) -> Tuple[Dict[str, str], Callable[[str], str]]:
    if rev is None:
        listed = git_bytes(root, "ls-files", "-z", "--cached", "--others", "--exclude-standard").decode("utf-8")
        files = {path: path for path in listed.split("\0") if path and (root / path).is_file()}
        return files, lambda path: (root / path).read_text(encoding="utf-8", errors="replace")
    files = {}
    for entry in git_bytes(root, "ls-tree", "-r", "-z", rev).decode("utf-8").split("\0"):
        if entry:
            meta, path = entry.split("\t", 1)
            _, kind, blob = meta.split()
            if kind == "blob":
                files[path] = blob
    wanted = sorted({blob for path, blob in files.items() if path.endswith(".zig")} - set(known))
    texts: Dict[str, str] = {}
    if wanted:
        proc = subprocess.run(["git", "cat-file", "--batch"], cwd=str(root), input=("\n".join(wanted) + "\n").encode(),
                              capture_output=True, check=True)
        out, offset = proc.stdout, 0
        for blob in wanted:
            end = out.index(b"\n", offset)
            size = int(out[offset:end].split()[2])
            texts[blob] = out[end + 1:end + 1 + size].decode("utf-8", "replace")
            offset = end + 2 + size

    def read(path: str) -> str:
        blob = files[path]
        if blob not in texts:
            texts[blob] = git_bytes(root, "cat-file", "blob", blob).decode("utf-8", "replace")
        return texts[blob]

    return files, read


def optional_reader(root: Path, rev: str) -> Callable[[str], Optional[str]]:
    def read(path: str) -> Optional[str]:
        proc = subprocess.run(["git", "show", f"{rev}:{path}"], cwd=str(root), capture_output=True, check=False)
        return proc.stdout.decode("utf-8", "replace") if proc.returncode == 0 else None
    return read


def unaffected_suite_tests(changes: Sequence["Change"], kinds: Dict[str, str], graph: SuiteGraph) -> Tuple[str, ...]:
    paths = [path for _, path in changes if kinds[path] not in UNRELATED_TO_SUITES]
    if any(not path.endswith(".zig") and not path.startswith(OTHER_SUITE_INPUTS) for path in paths):
        return ()
    selected = set(zig_closure.reaching(graph.suites, paths))
    if any(path in SUITE_ROOTS for path in paths):
        if graph.new_tests is None:
            return ()
        selected |= graph.new_tests
    return tuple(sorted(set(graph.suites) - selected))


def read_optional_tty_domains(root: Path, rev: Optional[str]) -> Optional[TtyDomains]:
    if rev is None:
        if not (root / TTY_DOMAINS).is_file():
            return None
    else:
        listed = git_bytes(root, "ls-tree", "--name-only", rev, "--", TTY_DOMAINS).decode("utf-8").strip()
        if not listed:
            return None
    return load_tty_domains(tree_reader(root, rev))


@dataclass(frozen=True)
class Selection:
    """What a scope runs. `package_tests`, when set, replaces `test:units`."""
    suites: bool
    tty: bool
    units: bool
    product: bool
    sdk: bool = True
    integration: bool = True
    release: bool = True
    packages: Tuple[str, ...] = ()
    package_tests: Tuple[str, ...] = ()
    script_tests: Tuple[str, ...] = ()
    tty_domains: Tuple[str, ...] = ()
    tty_cases: Tuple[str, ...] = ()
    skip_tests: Tuple[str, ...] = ()
    offline_eval: bool = True
    bench_tests: bool = False
    bench_smoke: bool = False
    inline_tests: Tuple[Tuple[str, Tuple[str, ...]], ...] = ()
    inline_note: str = ""

    @property
    def test_selection(self) -> str:
        return " ".join(f"{package}={','.join(namespaces)}" for package, namespaces in self.inline_tests)
    replay: bool = False

    @property
    def complete(self) -> bool:
        """Every Zig and script suite of `zig build test` runs, so the run's
        test IDs are comparable with a full run's (scripts/test_ids.py)."""
        return (self.units and self.integration and self.product
                and self.release and self.offline_eval and not self.package_tests and not self.skip_tests)


def path_tty_domains(
    status: str,
    path: str,
    kind: str,
    layout: Layout,
    tty_domains: Optional[TtyDomains],
    binary: Optional[zig_closure.Closure] = None,
) -> Optional[Tuple[str, ...]]:
    if kind in ("docs", "script-test", "bench", "rust-tui"):
        return ()
    if kind == "tty-test":
        if status != "D" and tty_domains is not None:
            rest = path[len(TTY_TESTS + "cases/"):]
            if "/" not in rest and rest.startswith("test_") and rest.endswith(".py"):
                stem = rest[:-3]
                if stem in tty_domains.by_module:
                    return tty_domains.by_module[stem]
        return None
    if kind == "suite-test" and path.startswith(TTY_UNRELATED_TESTS):
        return ()
    if kind in ("suite-test", "eval"):
        return None
    if kind == "package":
        package = layout.package(path)
        if package == "agentcore":
            return ()
        if (binary is not None and not binary.unknown and status != "D" and path.endswith(".zig")
                and path not in binary.files):
            return ()
        if package == "cli" and path.startswith(CLI_NO_TTY_PREFIXES):
            return ()
        if package in ("lsp", "jev", "telemetry"):
            return ("smoke",)
        if package == "teamwork" or path == "apps/cli/src/repl/teamwork.zig":
            return ("smoke", "teamwork")
        if package == "coding" and path.startswith("packages/coding/src/mcp/"):
            return ("mcp", "smoke")
        if package == "coding" and path.startswith("packages/coding/src/kg/"):
            return ("kg", "smoke")
        if path in PROVIDER_TTY_FILES:
            return ("provider", "smoke")
        return None
    return None


def path_tty_cases(status: str, path: str, kind: str, coverage: Optional[TtyCoverage]) -> Optional[FrozenSet[str]]:
    if coverage is None or kind != "package" or status == "D" or not path.endswith(".zig"):
        return None
    cases = coverage.files.get(path)
    return cases | coverage.always if cases else None


def _resolve_tty(
    changes: Sequence["Change"],
    kinds: Dict[str, str],
    layout: Layout,
    tty_domains: Optional[TtyDomains],
    binary: Optional[zig_closure.Closure] = None,
    coverage: Optional[TtyCoverage] = None,
) -> Tuple[bool, Tuple[str, ...], Tuple[str, ...]]:
    if not changes:
        return True, (), ()
    selected = set()
    cases = set()
    for status, path in changes:
        domains = path_tty_domains(status, path, kinds[path], layout, tty_domains, binary)
        covered = path_tty_cases(status, path, kinds[path], coverage)
        if domains is None and covered is None:
            return True, (), ()
        selected.update(domains or ())
        cases.update(covered or ())
    if not selected and not cases:
        return False, (), ()
    if selected and (tty_domains is None or not selected.issubset(tty_domains.domains)):
        return True, (), ()
    return True, tuple(sorted(selected)), tuple(sorted(cases))


def with_requirement(chosen: Selection, requirement: FrozenSet[str]) -> Selection:
    units = bool(requirement & {"units", "integration"})
    product = "product" in requirement
    merged = replace(
        chosen,
        suites=chosen.suites or bool(requirement & set(GATE_LEGS)),
        units=chosen.units or units,
        integration=chosen.integration or units,
        package_tests=() if units else chosen.package_tests,
        inline_tests=() if units else chosen.inline_tests,
        inline_note="" if units else chosen.inline_note,
        skip_tests=() if units else chosen.skip_tests,
        product=chosen.product or product,
        offline_eval=chosen.offline_eval or product,
        release=chosen.release or "release" in requirement,
        sdk=chosen.sdk or "sdk" in requirement,
        tty=chosen.tty or "tty" in requirement,
        tty_domains=() if "tty" in requirement else chosen.tty_domains,
        tty_cases=() if "tty" in requirement else chosen.tty_cases,
        replay="replay" in requirement,
    )
    return replace(merged, script_tests=()) if merged.complete else merged


def bench_selection(changes: Sequence["Change"]) -> Tuple[bool, bool]:
    if not changes:
        return True, True
    bench = [(status, path) for status, path in changes if is_bench(path)]
    return bool(bench), any(bench_needs_smoke(status, path) for status, path in bench)


def select(scope: str, changes: Sequence["Change"] = (), layout: Optional[Layout] = None,
           release_sources: Sequence[str] = RELEASE_DOCS,
           tty_domains: Optional[TtyDomains] = None,
           requirement: Optional[Requirement] = None,
           graph: Optional[SuiteGraph] = None,
           tty_coverage: Optional[TtyCoverage] = None) -> Selection:
    chosen = suite_selection(scope, changes, layout, release_sources, tty_domains, requirement, graph, tty_coverage)
    if scope == "docs":
        return chosen
    tests, smoke = bench_selection(changes)
    return replace(chosen, bench_tests=chosen.bench_tests or tests, bench_smoke=chosen.bench_smoke or smoke)


def suite_selection(scope: str, changes: Sequence["Change"], layout: Optional[Layout],
                    release_sources: Sequence[str], tty_domains: Optional[TtyDomains],
                    requirement: Optional[Requirement], graph: Optional[SuiteGraph],
                    tty_coverage: Optional[TtyCoverage]) -> Selection:
    if scope == "ci" and requirement is not None:
        rest = [(status, path) for status, path in changes if not is_ci(path)]
        if not rest:
            return with_requirement(select("docs"), requirement.legs)
        rest_scope, _ = classify([path for _, path in rest], [path for status, path in rest if status == "D"],
                                 release_sources=release_sources, layout=layout)
        if rest_scope == "bench" and requirement.legs & set(GATE_LEGS):
            rest_scope = "eval"
        return with_requirement(select(rest_scope, rest, layout, release_sources, tty_domains, graph=graph,
                                       tty_coverage=tty_coverage), requirement.legs)
    if scope == "docs":
        return Selection(suites=False, tty=False, sdk=False, units=False,
                         integration=False, product=False, release=False, offline_eval=False)
    if scope == "bench":
        return Selection(suites=False, tty=False, sdk=False, units=False,
                         integration=False, product=False, release=False, offline_eval=False)
    if scope == "eval":
        return Selection(suites=True, tty=False, sdk=False, units=True,
                         integration=True, product=True, release=True)
    if scope not in ("tests", "packages") or layout is None:
        return Selection(suites=True, tty=True, sdk=True, units=True,
                         integration=True, product=True, release=True,
                         packages=layout.products if layout else (), bench_tests=True, bench_smoke=True)
    kinds = {path: path_kind(path, layout, release_sources) for _, path in changes}
    modules = {"scripts.tests." + PurePosixPath(path).stem
               for status, path in changes if status != "D" and kinds[path] == "script-test"}
    # A shared fixture under tests/ can feed the TTY cases as well as the Zig
    # suites; a script suite build.zig names runs in test:units on every
    # platform, Windows included, so it keeps test:units.
    suites = any(kind in ("suite-test", "eval") for kind in kinds.values())
    units = suites or bool(modules & layout.build_suites)
    if scope == "tests":
        tty_changes = [(status, path) for status, path in changes if kinds[path] in ("tty-test", "suite-test")]
        tty, selected_domains, selected_cases = (_resolve_tty(tty_changes, kinds, layout, tty_domains)
                                                 if tty_changes else (False, (), ()))
        chosen = Selection(suites=True, tty=tty, tty_domains=selected_domains, tty_cases=selected_cases,
                           sdk=suites, units=units,
                           integration=units, product=suites, release=suites)
    else:
        affected = layout.affected(sorted({layout.package(path) for path, kind in kinds.items() if kind == "package"}))
        package_tests = () if units else tuple(f"test:{package}" for package in affected)
        cli_affected = suites or ("cli" in affected) or ("cli" not in layout.products)
        sdk_affected = suites or ("agentcore" in affected) or ("agentcore" not in layout.products)
        tty, selected_domains, selected_cases = _resolve_tty(changes, kinds, layout, tty_domains,
                                                             graph.binary if graph else None, tty_coverage)
        inline, note = inline_tests(changes, layout, affected, graph) if package_tests and graph else ((), "")
        chosen = Selection(suites=True, tty=tty, tty_domains=selected_domains, tty_cases=selected_cases,
                           sdk=sdk_affected, units=True,
                           integration=cli_affected, product=cli_affected, release=cli_affected,
                           packages=affected, package_tests=package_tests, inline_tests=inline, inline_note=note)
    offline_eval = chosen.product and any(
        kind not in ("docs", "script-test", "tty-test", "rust-tui") and not path.startswith(("apps/cli/src/repl/tui/", "apps/cli/tests/"))
        for path, kind in kinds.items()
    )
    chosen = replace(chosen, offline_eval=offline_eval,
                     skip_tests=unaffected_suite_tests(changes, kinds, graph) if graph else ())
    if chosen.complete:
        return chosen
    return replace(chosen, script_tests=tuple(sorted(modules - layout.build_suites)))


Change = Tuple[str, str]  # (git status letter, path)


def scope_outputs(scope: str, selection: Selection, doc_references: bool = True, release_docs: bool = True,
                  reason: str = "") -> Dict[str, str]:
    def flag(value: bool) -> str:
        return "true" if value else "false"

    return {
        "scope": scope, "suites": flag(selection.suites), "tty": flag(selection.tty),
        "tty_domains": ",".join(selection.tty_domains), "tty_cases": ",".join(selection.tty_cases),
        "sdk": flag(selection.sdk),
        "units": flag(selection.units), "integration": flag(selection.integration),
        "product": flag(selection.product), "release": flag(selection.release),
        "offline_eval": flag(selection.offline_eval), "bench_tests": flag(selection.bench_tests),
        "bench_smoke": flag(selection.bench_smoke),
        "replay": flag(selection.replay),
        "packages": ",".join(selection.packages), "package_tests": " ".join(selection.package_tests),
        "test_selection": selection.test_selection,
        "script_tests": " ".join(selection.script_tests), "complete": flag(selection.complete),
        "skip_tests": ",".join(selection.skip_tests),
        "reason": reason, "doc_references": flag(doc_references), "release_docs": flag(release_docs),
    }


@dataclass(frozen=True)
class DocumentInputs:
    release_sources: frozenset[str]
    protocol_paths: frozenset[str]


def protocol_paths(value: dict) -> list[str]:
    paths = value["implementation_paths"]
    if not isinstance(paths, list) or not paths or not all(isinstance(path, str) for path in paths):
        raise ValueError("invalid protocol implementation_paths")
    if len(paths) != len(set(paths)):
        raise ValueError("duplicate protocol implementation_paths")
    for path in paths:
        parsed = PurePosixPath(path)
        if parsed.is_absolute() or parsed.as_posix() != path or ".." in parsed.parts or "\\" in path:
            raise ValueError(f"unsafe protocol path: {path!r}")
    return paths


def document_inputs(root: Path) -> DocumentInputs:
    from check_release_docs import documents
    release_sources = frozenset(source for source, _ in documents(root))
    protocol = json.loads((root / PROTOCOL).read_text(encoding="utf-8"))
    return DocumentInputs(release_sources, frozenset(protocol_paths(protocol)))


def protocol_documents_only(before: dict, after: dict, release_sources: Sequence[str] = RELEASE_DOCS) -> bool:
    """Only the documentation entries of implementation_paths may change.

    Every other field, including budgets, runtime pins, source inputs and
    the frozen implementation fingerprint, retains its original value.
    """
    old_paths, new_paths = protocol_paths(before), protocol_paths(after)
    old = {key: value for key, value in before.items() if key != "implementation_paths"}
    new = {key: value for key, value in after.items() if key != "implementation_paths"}
    return (json.dumps(old, sort_keys=True) == json.dumps(new, sort_keys=True)
            and ([path for path in old_paths if not is_docs(path, release_sources)]
                 == [path for path in new_paths if not is_docs(path, release_sources)]))


def document_checks(scope: str, changes: Sequence[Change], inputs: DocumentInputs) -> Tuple[bool, bool]:
    if scope not in ("docs", "bench"):
        return True, True
    paths = {path for _, path in changes}
    return (PROTOCOL in paths or bool(paths & inputs.protocol_paths), bool(paths & inputs.release_sources))


def git_bytes(root: Path, *argv: str) -> bytes:
    proc = subprocess.run(["git", *argv], cwd=str(root), capture_output=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"git {argv[0]} failed: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return proc.stdout


def changed_paths(root: Path, base: str, candidate: Optional[str]) -> Tuple[Change, ...]:
    """The changes from `base` to `candidate`, or to the working tree and its
    untracked files when `candidate` is None."""
    revs = [base] if candidate is None else [base, candidate]
    out = git_bytes(root, "diff", "--name-status", "--no-renames", "-z", *revs)
    fields = [field for field in out.decode("utf-8").split("\0") if field]
    if len(fields) % 2:
        raise RuntimeError("git diff --name-status output is not status/path pairs")
    found = [(fields[i][:1], fields[i + 1]) for i in range(0, len(fields), 2)]
    if candidate is None:
        untracked = git_bytes(root, "ls-files", "--others", "--exclude-standard", "-z").decode("utf-8")
        found.extend(("A", path) for path in untracked.split("\0") if path)
    return tuple(found)


def build_parts(root: Path, rev: Optional[str]) -> Tuple[str, ...]:
    if rev is None:
        return tuple(sorted(path.relative_to(root).as_posix() for path in (root / BUILD_DIR).glob("*.zig")))
    listed = git_bytes(root, "ls-tree", "--name-only", "-z", rev, "--", BUILD_DIR).decode("utf-8").split("\0")
    return tuple(sorted(path for path in listed if path.endswith(".zig")))


def tree_reader(root: Path, rev: Optional[str]) -> Callable[[str], str]:
    if rev is None:
        return lambda path: (root / path).read_text(encoding="utf-8")
    return lambda path: git_bytes(root, "show", f"{rev}:{path}").decode("utf-8")


def decide(
    event: str,
    base: str,
    candidate: Optional[str],
    changes: Callable[[str, Optional[str]], Sequence[Change]],
    protocol_change: Optional[Callable[[str, Optional[str]], bool]] = None,
    release_sources: Sequence[str] = RELEASE_DOCS,
    layout: Optional[Callable[[], Layout]] = None,
    labels: Sequence[str] = (),
    requirement: Optional[Callable[[Sequence[Change]], Optional[Requirement]]] = None,
) -> Tuple[str, str]:
    if event not in DIFF_EVENTS:
        return "full", f"full scope: {event or 'unknown'} run"
    if not base:
        return "full", f"full scope: no base for the {event} run"
    try:
        found = list(changes(base, candidate))
        if MIGRATION_LABEL in labels:
            return "full", f"full scope: a {MIGRATION_LABEL} pull request compares the complete set of executed test IDs"
        if "model-eval" in labels:
            return "full", "full scope: the model-eval label requests full offline evaluation"
        if any(status not in ("A", "M", "D") for status, _ in found):
            return "full", "full scope: a path changed type or has an unknown Git status"
        paths = [path for _, path in found]
        document_protocol = (PROTOCOL in paths and protocol_change is not None
                             and all(path == PROTOCOL or is_docs(path, release_sources) for path in paths)
                             and protocol_change(base, candidate))
        needs_layout = layout is not None and any(
            not (is_docs(path, release_sources) or is_bench(path) or is_eval(path) or is_ci(path)) for path in paths
        )
        needed = requirement(found) if requirement is not None and any(is_ci(path) for path in paths) else None
        loaded = layout() if needs_layout else None
        scope, reason = classify(paths, [path for status, path in found if status == "D"],
                                 document_protocol=document_protocol, release_sources=release_sources,
                                 layout=loaded, requirement=needed)
        if scope == "ci" and needed is not None and needed.test_id_steps:
            return "full", (f"full scope: the changed step {needed.test_id_steps[0]!r} runs with the test IDs recorded, "
                            f"and only a full run attests their sources against {TEST_ID_SOURCES}")
        if scope == "ci" and needed is not None:
            chosen = select(scope, found, loaded, release_sources, requirement=needed)
            skipped = skipped_step(needed, scope_outputs(scope, chosen), scope_outputs("full", select("full")))
            if skipped is not None:
                return "full", f"full scope: the ci scope would skip the changed step {skipped!r}, which a full run can run"
        return scope, reason
    except Exception as exc:  # any doubt is the full scope, never a red job
        return "full", f"{SCOPE_CHECK_FAILED}: {exc}"


def write_summary(destination: str, event: str, base: str, candidate: str,
                  scope: str, reason: str, changes: Sequence[Change], *,
                  selection: Optional[Selection] = None,
                  doc_references: bool = True, release_docs: bool = True,
                  release_sources: Sequence[str] = RELEASE_DOCS,
                  layout: Optional[Layout] = None,
                  requirement: Optional[Requirement] = None) -> None:
    """Explain the decision without treating Git paths as Markdown or HTML."""
    def cell(value: str) -> str:
        escaped = html.escape(" ".join(value.split()), quote=True)
        for char in "\\|`[]*_~":
            escaped = escaped.replace(char, f"&#{ord(char)};")
        return escaped

    def run(flag: bool) -> str:
        return "Run" if flag else "Skip"

    chosen = selection or select(scope)
    units = ("Run: " + " ".join(chosen.package_tests) + " instead of test:units") if chosen.units and chosen.package_tests else run(chosen.units)
    if chosen.units and chosen.inline_note:
        units += "; " + cell(chosen.inline_note)
    narrowed_tty = [f"domains: {', '.join(chosen.tty_domains)}"] if chosen.tty_domains else []
    narrowed_tty += [f"case files: {', '.join(chosen.tty_cases)}"] if chosen.tty_cases else []
    tty_label = f"Run ({'; '.join(narrowed_tty)})" if chosen.tty and narrowed_tty else run(chosen.tty)
    lines = ["### CI change attribution", "", f"Scope: **{scope}**", "", cell(reason), "",
             f"Event: {cell(event)}; base: {cell(base or '(none)')}; candidate: {cell(candidate)}", "",
             f"Packages: {cell(', '.join(chosen.packages) or '(none)')}", "",
             "| Checks | Decision |", "|---|---|",
             "| Documentation, version state, gate manifest, whitespace | Run |",
             f"| Protocol document references and pins | {run(doc_references)} |",
             f"| Release documents, licences and notices | {run(release_docs)} |",
             f"| Build, unit, integration, product, release | {run(chosen.suites)} |",
             f"| Unit suite | {units if chosen.suites else 'Skip'} |",
             f"| Integration suite | {run(chosen.suites and chosen.integration)} |",
             f"| Product suite | {run(chosen.suites and chosen.product)} |",
             f"| Release layout | {run(chosen.suites and chosen.release)} |",
             f"| Offline evaluation | {run(chosen.offline_eval)} |",
             f"| Bench unit suites | {run(chosen.bench_tests)} |",
             f"| Bench CLI smoke | {run(chosen.bench_smoke)} |",
             f"| Changed script suites | {cell(' '.join(chosen.script_tests)) or 'None'} |",
             f"| Component and integration test files the change cannot reach (skipped) | {len(chosen.skip_tests)} |",
             f"| TTY | {tty_label} |",
             f"| SDK bindings | {run(chosen.sdk)} |",
             f"| Change scope replay | {run(chosen.replay)} |"]
    lines.extend(["", "| Status | Changed path | Path scope |", "|---|---|---|"])
    for status, path in changes[:200]:
        path_scope, _ = classify([path], [path] if status not in ("A", "M") else [],
                                 document_protocol=path == PROTOCOL and scope == "docs",
                                 release_sources=release_sources, layout=layout, requirement=requirement)
        lines.append(f"| {cell(status)} | {cell(path)} | {path_scope} |")
    if len(changes) > 200:
        lines.extend(["", f"Showing 200 of {len(changes)} changed paths; the decision uses all paths."])
    with open(destination, "a", encoding="utf-8") as handle:
        handle.write("\n".join(lines) + "\n")


def script_suites(changes: Sequence[Change]) -> Tuple[str, ...]:
    """The changed scripts/tests modules that still exist."""
    return tuple(sorted({"scripts.tests." + PurePosixPath(path).stem for status, path in changes
                         if status != "D" and path_kind(path, None) == "script-test"}))


def local_commands(scope: str, selection: Selection, zig: str = "zig", windows: bool = False,
                   scripts: Sequence[str] = ()) -> List[List[str]]:
    """What `zig build test:affected` runs for a decision: the test part of
    CI's selection, offline (run_local sets TTY_SKIP_MODEL, as CI does), and
    every changed script suite, which CI runs on a checks-leg step of its own
    when build.zig does not. The rest of the AGENTS.md checklist runs on its
    own."""
    bench = [
        [sys.executable, "-m", "unittest", "scripts.tests.test_bench_feature_contract"],
        [sys.executable, "bench/tests/run.py", "--jobs", "4", "-v"],
    ] if selection.bench_tests else []
    if selection.bench_smoke and not windows:
        bench.append([sys.executable, "bench/bench_cli_smoke.py"])
    if not selection.suites:
        return bench
    scripts = tuple(scripts) + ((CI_SCOPE_TESTS,) if selection.replay and CI_SCOPE_TESTS not in scripts else ())
    unittest = [[sys.executable, "-m", "unittest", *scripts]] if scripts else []
    if scope in ("full", "eval"):
        return [[zig, "build", "test"], *unittest, *bench]
    steps = []
    if selection.units:
        steps.extend(list(selection.package_tests) or ["test:units"])
    if selection.integration:
        steps.append("test:integration")
    if selection.product:
        steps.append("test:product" if selection.offline_eval else "test:product-runtime")
    steps.append("test:contract")
    commands = [[zig, "build", *steps], *unittest]
    if selection.tty and windows:
        commands.append([zig, "build", "windows:tty", "-Dtarget=x86_64-windows-gnu"])
    elif selection.tty:
        commands.append([zig, "build", "dev", "test:harness"])
        tty_cmd = [sys.executable, "tests/tty/run_tty_tests.py", "--bin", "zig-out/bin/metacodes-debug"]
        if selection.tty_domains:
            tty_cmd.extend(["--domains", ",".join(selection.tty_domains)])
        if selection.tty_cases:
            tty_cmd.extend(["--cases", ",".join(selection.tty_cases)])
        commands.append(tty_cmd)
    return commands + bench


def run_local(root: Path, scope: str, selection: Selection, zig: str, scripts: Sequence[str] = ()) -> int:
    env = dict(os.environ, TTY_SKIP_MODEL="1")
    for name, values in (("TTY_DOMAINS", selection.tty_domains), ("TTY_CASES", selection.tty_cases)):
        if values:
            env[name] = ",".join(values)
        else:
            env.pop(name, None)
    if selection.skip_tests:
        env[SKIP_FILES_ENV] = ",".join(selection.skip_tests)
    else:
        env.pop(SKIP_FILES_ENV, None)
    env[TEST_SELECTION_ENV] = selection.test_selection
    for command in local_commands(scope, selection, zig, windows=os.name == "nt", scripts=scripts):
        print("+ " + " ".join(command), flush=True)
        status = subprocess.run(command, cwd=str(root), env=env, check=False).returncode
        if status:
            return status
    return 0


SUBJECT_PR = re.compile(r"\(#(\d+)\)\s*$")


def _replay_decision(root: Path, commit: str, rules: Optional[str], cleared: bool, release_sources: Sequence[str]
                     ) -> Tuple[str, str, List[Change], Callable[[], Layout], Optional[Requirement]]:
    read = tree_reader(root, rules or commit)
    parts = build_parts(root, rules or commit)

    def layout() -> Layout:
        found = load_layout(read, parts)
        return found.cleared() if cleared else found

    observed: List[Change] = []

    def changes(base: str, candidate: Optional[str]) -> Sequence[Change]:
        observed.extend(changed_paths(root, base, candidate))
        return observed

    def protocol_change(base: str, candidate: Optional[str]) -> bool:
        def payload(rev: str) -> dict:
            return json.loads(tree_reader(root, rev)(PROTOCOL))
        return protocol_documents_only(payload(base), payload(candidate or commit), release_sources)

    needed: List[Optional[Requirement]] = []

    def requirement(found: Sequence[Change]) -> Optional[Requirement]:
        needed.append(ci_requirement(found, tree_reader(root, f"{commit}^1"), tree_reader(root, commit)))
        return needed[-1]

    scope, reason = decide("merge_group", f"{commit}^1", commit, changes, protocol_change, release_sources, layout,
                           requirement=requirement)
    return scope, reason, observed, layout, needed[-1] if needed else None


def replay(root: Path, commits: Sequence[str], rules: Optional[str], cleared: bool,
           release_sources: Sequence[str] = RELEASE_DOCS) -> List[Tuple[str, str, str, Tuple[str, ...], str]]:
    """(commit, subject, scope, packages, reason) for each commit already on
    main against its first parent: what its pull request's scope job decided,
    with layers.zon, layer_baseline.zon and build.zig read at `rules` or, when
    None, at the commit itself."""
    rows = []
    for commit in commits:
        subject = git_bytes(root, "log", "-1", "--format=%s", commit).decode("utf-8").strip()
        scope, reason, observed, layout, requirement = _replay_decision(root, commit, rules, cleared, release_sources)
        try:
            packages = (select(scope, observed, layout(), release_sources, requirement=requirement).packages
                        if scope in ("packages", "ci") else ())
        except Exception:
            packages = ()
        rows.append((commit, subject, scope, packages, " ".join(reason.split())))
    return rows


@dataclass(frozen=True)
class ReplayedTests:
    commit: str
    subject: str
    scope: str
    suite_tests: int
    suite_total: int
    tty_cases: int
    tty_total: int
    inline_tests: int = 0
    inline_total: int = 0


def suites_run(selection: Selection) -> Tuple[str, ...]:
    if not (selection.suites and selection.units):
        return ()
    integration = selection.integration or not selection.package_tests
    cli = not selection.package_tests or "test:cli" in selection.package_tests
    return tuple(root for root, runs in zip(SUITE_ROOTS, (integration, cli)) if runs)


def tests_run(root: Path, commit: str, scope: str, observed: Sequence[Change], layout: Callable[[], Layout],
              requirement: Optional[Requirement], release_sources: Sequence[str], closures: bool,
              parsed: Dict[str, zig_closure.Parsed], coverage_rev: Optional[str] = None
              ) -> Tuple[int, int, int, int, int, int]:
    files, read = tree_sources(root, commit, parsed)
    inventories = {suite: zig_closure.inventory(suite, read(suite)) for suite in SUITE_ROOTS if suite in files}
    tty_domains = read_optional_tty_domains(root, commit)
    narrowed = scope in ("tests", "packages", "ci")
    found = layout() if narrowed else None
    graph = suite_graph(files, read, found, parsed, optional_reader(root, f"{commit}^1")) if narrowed else None
    try:
        coverage = read_optional_tty_coverage(root, commit, coverage_rev) if narrowed else None
    except Exception:
        coverage = None
    chosen = select(scope, observed, found, release_sources, tty_domains if narrowed else None, requirement,
                    graph if closures else None, coverage)
    inline_total, inline_tests = inline_test_counts(graph, chosen) if graph else (0, 0)
    skipped = set(chosen.skip_tests)
    suite_tests = sum(len([test for test in inventories.get(suite, ()) if test not in skipped])
                      for suite in suites_run(chosen))
    tty_total = len([path for path in files if PurePosixPath(path).parent.as_posix() == TTY_TESTS + "cases"
                     and PurePosixPath(path).name.startswith("test_") and path.endswith(".py")])
    if not chosen.tty:
        tty_cases = 0
    elif (chosen.tty_domains and tty_domains) or chosen.tty_cases:
        tty_cases = len({case for domain in chosen.tty_domains for case in tty_domains.domains[domain]}
                        | set(chosen.tty_cases))
    else:
        tty_cases = tty_total
    return (suite_tests, sum(len(tests) for tests in inventories.values()), tty_cases, tty_total,
            inline_tests, inline_total)


def replay_tests(root: Path, commits: Sequence[str], rules: Optional[str], closures: bool,
                 release_sources: Sequence[str] = RELEASE_DOCS, coverage_rev: Optional[str] = None
                 ) -> List[ReplayedTests]:
    parsed: Dict[str, zig_closure.Parsed] = {}
    rows = []
    for commit in commits:
        subject = git_bytes(root, "log", "-1", "--format=%s", commit).decode("utf-8").strip()
        scope, _, observed, layout, requirement = _replay_decision(root, commit, rules, False, release_sources)
        counts = tests_run(root, commit, scope, observed, layout, requirement, release_sources, closures, parsed,
                           coverage_rev)
        rows.append(ReplayedTests(commit, subject, scope, *counts))
    return rows


def replay_tests_report(rows: Sequence[ReplayedTests], title: str) -> str:
    lines = [f"### {title}", ""]
    if not rows:
        return "\n".join(lines + ["No commits in the window.", ""])

    def share(part: int, whole: int) -> str:
        return f"{part} of {whole} ({100 * part / whole:.0f}%)" if whole else "0 of 0"

    suite_tests = sum(row.suite_tests for row in rows)
    tty_cases = sum(row.tty_cases for row in rows)
    lines.extend([
        "| Tests | Run over the commits |", "|---|---|",
        f"| Component and integration test files | {share(suite_tests, sum(row.suite_total for row in rows))} |",
        f"| TTY cases | {share(tty_cases, sum(row.tty_total for row in rows))} |",
        f"| Inline tests of the affected packages | {share(sum(row.inline_tests for row in rows), sum(row.inline_total for row in rows))} |",
        "", "| Commit | PR | Scope | Component and integration test files | TTY cases | Inline tests |",
        "|---|---|---|---|---|---|",
    ])
    for row in rows:
        match = SUBJECT_PR.search(row.subject)
        pr = f"#{match.group(1)}" if match else html.escape(row.subject[:60], quote=False).replace("|", "&#124;")
        lines.append(f"| `{row.commit[:12]}` | {pr} | {row.scope} | {row.suite_tests}/{row.suite_total} | "
                     f"{row.tty_cases}/{row.tty_total} | {row.inline_tests}/{row.inline_total} |")
    return "\n".join(lines) + "\n"


def replay_report(rows: Sequence[Tuple[str, str, str, Tuple[str, ...], str]], title: str) -> str:
    def cell(value: str) -> str:
        return html.escape(value, quote=False).replace("|", "&#124;")

    counts = Counter(scope for _, _, scope, _, _ in rows)
    lines = [f"### {title}", ""]
    if not rows:
        return "\n".join(lines + ["No commits in the window.", ""])
    lines.extend(["| Scope | Commits | Share |", "|---|---|---|"])
    for scope in ("docs", "bench", "eval", "tests", "ci", "packages", "full") + tuple(
            extra for extra in ("fast-path", "unknown") if counts[extra]):
        lines.append(f"| {scope} | {counts[scope]} | {100 * counts[scope] / len(rows):.0f}% |")
    lines.extend(["", "| Commit | PR | Scope | Packages | Reason |", "|---|---|---|---|---|"])
    for commit, subject, scope, packages, reason in rows:
        match = SUBJECT_PR.search(subject)
        pr = f"#{match.group(1)}" if match else cell(subject[:60])
        lines.append(f"| `{commit[:12]}` | {pr} | {scope} | {', '.join(packages) or '-'} | {cell(reason)} |")
    return "\n".join(lines) + "\n"


CI_WORKFLOW = "ci.yml"
SCOPE_ARTIFACT = "change-scope"
SCOPE_RECORD = "change-scope.json"


def gh_json(path: str):
    return json.loads(subprocess.run(["gh", "api", path], capture_output=True, check=True).stdout)


def download_scope(repository: str, run_id: int) -> Optional[dict]:
    with tempfile.TemporaryDirectory(prefix="metacodes-change-scope-") as tmp:
        proc = subprocess.run(["gh", "run", "download", str(run_id), "--repo", repository, "--name", SCOPE_ARTIFACT,
                               "--dir", tmp], capture_output=True, check=False)
        if proc.returncode:
            return None
        try:
            return json.loads((Path(tmp) / SCOPE_RECORD).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None


def recorded_scope(repository: str, sha: str, query: Callable = gh_json,
                   download: Callable = download_scope) -> Optional[dict]:
    """The scope the newest CI run of the pull request merged as `sha`
    recorded (the scope job's change-scope artifact), or None. Only the
    newest: an older run of the same head may have had other labels."""
    for pr in query(f"repos/{repository}/commits/{sha}/pulls?per_page=100"):
        if not (pr.get("merged_at") and pr.get("merge_commit_sha") == sha):
            continue
        runs = query(f"repos/{repository}/actions/workflows/{CI_WORKFLOW}/runs"
                     f"?head_sha={pr['head']['sha']}&event=pull_request&per_page=20")["workflow_runs"]
        newest = max(runs, key=lambda run: run.get("created_at", ""), default=None)
        return None if newest is None else download(repository, newest["id"])
    return None


def merged(root: Path, commits: Sequence[str], repository: str, query: Callable = gh_json,
           download: Callable = download_scope) -> List[Tuple[str, str, str, Tuple[str, ...], str]]:
    rows = []
    for commit in commits:
        subject = git_bytes(root, "log", "-1", "--format=%s", commit).decode("utf-8").strip()
        try:
            found = recorded_scope(repository, commit, query, download)
        except Exception as exc:
            found, missing = None, f"the lookup failed: {exc}"
        else:
            missing = "its pull request's CI runs recorded no change scope"
        if found is None:
            rows.append((commit, subject, "unknown", (), missing))
        elif found.get("fast_path"):
            rows.append((commit, subject, "fast-path", (),
                         "release fast path: the suites' results were reused from the base's CI run, not run again"))
        else:
            rows.append((commit, subject, str(found.get("scope", "unknown")),
                         tuple(found.get("packages", ())), " ".join(str(found.get("reason", "")).split())))
    return rows


def first_parent_commits(root: Path, ref: str, since: Optional[str], max_count: Optional[int]) -> List[str]:
    log = ["log", "--first-parent", "--format=%H"]
    if since:
        log.append(f"--since={since}")
    if max_count:
        log.append(f"--max-count={max_count}")
    return [line for line in git_bytes(root, *log, ref).decode("utf-8").split() if line]


def merged_main(argv: Sequence[str]) -> int:
    parser = argparse.ArgumentParser(prog="ci_scope.py merged",
                                     description="Report the change scope each merged pull request's CI run recorded.")
    parser.add_argument("--since", default="24 hours ago", help="commits after this date (git log --since)")
    parser.add_argument("--ref", default="HEAD")
    parser.add_argument("--repository", required=True)
    parser.add_argument("--github-summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    parser.add_argument("--repo-root", default=str(ROOT))
    args = parser.parse_args(argv)
    root = Path(args.repo_root)
    rows = merged(root, first_parent_commits(root, args.ref, args.since, None), args.repository)
    report = replay_report(rows, f"Scopes the merges since {args.since} ran")
    print(report, end="")
    if args.github_summary:
        with open(args.github_summary, "a", encoding="utf-8") as handle:
            handle.write(report)
    return 0


def replay_main(argv: Sequence[str]) -> int:
    parser = argparse.ArgumentParser(prog="ci_scope.py replay",
                                     description="Report the change scope of commits already on main against their first parent.")
    parser.add_argument("--since", help="only commits after this date (git log --since)")
    parser.add_argument("--max-count", type=int, help="at most this many of the newest commits")
    parser.add_argument("--ref", default="HEAD")
    parser.add_argument("--rules", help="read layers.zon, layer_baseline.zon and build.zig at this revision instead of at each commit")
    parser.add_argument("--assume-cleared", action="store_true",
                        help="as if every package had left the baseline and had its test step")
    parser.add_argument("--tests", action="store_true",
                        help="also report the component, integration and TTY tests each commit runs")
    parser.add_argument("--without-closures", action="store_true",
                        help="with --tests: as if no import closure narrowed the tests a running suite selects")
    parser.add_argument("--tty-coverage", metavar="REV",
                        help=f"with --tests: read {TTY_COVERAGE} at this revision for every commit, whatever its age")
    parser.add_argument("--fail-on-error", action="store_true",
                        help="exit 1 when the decision failed on a commit, so the rules cannot judge it")
    parser.add_argument("--github-summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    parser.add_argument("--repo-root", default=str(ROOT))
    args = parser.parse_args(argv)
    root = Path(args.repo_root)
    commits = first_parent_commits(root, args.ref, args.since, args.max_count)
    try:
        release_sources: Sequence[str] = document_inputs(root).release_sources
    except Exception:
        release_sources = RELEASE_DOCS
    title = "Change scope of the merged commits" + (" (every package cleared)" if args.assume_cleared else "")
    rows = replay(root, commits, args.rules, args.assume_cleared, release_sources)
    report = replay_report(rows, title)
    if args.tests:
        tests_title = ("Tests the merged commits run" + (" (without import closures)" if args.without_closures else "")
                       + (f" (TTY coverage map at {args.tty_coverage})" if args.tty_coverage else ""))
        report += "\n" + replay_tests_report(
            replay_tests(root, commits, args.rules, not args.without_closures, release_sources, args.tty_coverage),
            tests_title)
    print(report, end="")
    if args.github_summary:
        with open(args.github_summary, "a", encoding="utf-8") as handle:
            handle.write(report)
    failed = [commit[:12] for commit, _, _, _, reason in rows if reason.startswith(SCOPE_CHECK_FAILED)]
    if args.fail_on_error and failed:
        print(f"the scope check failed on {', '.join(failed)}", file=sys.stderr)
        return 1
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["replay"]:
        return replay_main(argv[1:])
    if argv[:1] == ["merged"]:
        return merged_main(argv[1:])
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--event", required=True)
    parser.add_argument("--base", default="")
    parser.add_argument("--candidate", default="HEAD", help="a revision, or empty for the working tree")
    parser.add_argument("--github-output")
    parser.add_argument("--github-summary", default=os.environ.get("GITHUB_STEP_SUMMARY"))
    parser.add_argument("--repo-root", default=str(ROOT))
    parser.add_argument("--run", action="store_true", help="run the selected tests (zig build test:affected)")
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--labels", default="", help="the pull request's labels, comma-separated")
    parser.add_argument("--record", help=f"write the decision as JSON here (the {SCOPE_ARTIFACT} artifact)")
    parser.add_argument("--fast-path", default="", help="the release fast path's decision, recorded with the scope")
    args = parser.parse_args(argv)
    root = Path(args.repo_root)
    candidate = args.candidate or None
    observed: List[Change] = []
    layouts: List[Layout] = []

    def changes(base: str, candidate: Optional[str]) -> Sequence[Change]:
        observed.extend(changed_paths(root, base, candidate))
        return observed

    def layout() -> Layout:
        layouts.append(load_layout(tree_reader(root, candidate), build_parts(root, candidate)))
        return layouts[-1]

    needed: List[Optional[Requirement]] = []

    base = args.base
    if args.event == "local" and base:
        try:
            base = git_bytes(root, "merge-base", base, "HEAD").decode("utf-8").strip()
        except Exception:
            base = ""
    try:
        inputs = document_inputs(root)

        def protocol_change(base: str, candidate: Optional[str]) -> bool:
            def payload(rev: Optional[str]) -> dict:
                return json.loads(tree_reader(root, rev)(PROTOCOL))
            return protocol_documents_only(payload(base), payload(candidate), inputs.release_sources)

        def requirement(found: Sequence[Change]) -> Optional[Requirement]:
            needed.append(ci_requirement(found, tree_reader(root, base), tree_reader(root, candidate)))
            return needed[-1]

        scope, reason = decide(args.event, base, candidate, changes,
                               protocol_change, inputs.release_sources, layout,
                               [label for label in args.labels.split(",") if label], requirement)
        doc_references, release_docs = document_checks(scope, observed, inputs)
    except Exception as exc:
        scope, reason = "full", f"full scope: document input attribution failed: {exc}"
        inputs = DocumentInputs(frozenset(RELEASE_DOCS), frozenset())
        doc_references, release_docs = True, True
    graph: Optional[SuiteGraph] = None
    if scope in ("tests", "packages", "ci") and layouts:
        try:
            graph = suite_graph(*tree_sources(root, candidate), layouts[-1], base_read=optional_reader(root, base))
        except Exception as exc:
            print(f"test closures unavailable, every suite test runs: {exc}", file=sys.stderr)
    try:
        narrowed = scope in ("tests", "packages", "ci")
        tty_domains = read_optional_tty_domains(root, candidate) if narrowed else None
        tty_coverage = None
        if narrowed:
            try:
                tty_coverage = read_optional_tty_coverage(root, candidate)
            except Exception as exc:
                print(f"TTY coverage map unavailable, changed package files run every TTY case: {exc}", file=sys.stderr)
        selection = select(scope, observed, layouts[-1] if layouts else None, inputs.release_sources, tty_domains,
                           needed[-1] if needed else None, graph, tty_coverage)
    except Exception as exc:
        scope, reason = "full", f"full scope: the test selection failed: {exc}"
        selection = select(scope)
    reason = " ".join(reason.split())
    print(reason)

    if args.github_output:
        outputs = scope_outputs(scope, selection, doc_references, release_docs, reason)
        with open(args.github_output, "a", encoding="utf-8") as handle:
            handle.write("".join(f"{name}={value}\n" for name, value in outputs.items()))
    if args.record:
        with open(args.record, "w", encoding="utf-8") as handle:
            json.dump({"scope": scope, "packages": list(selection.packages), "reason": reason,
                       "fast_path": args.fast_path == "true"}, handle, sort_keys=True)
            handle.write("\n")
    if args.github_summary:
        write_summary(args.github_summary, args.event, base, args.candidate or "(working tree)", scope, reason, observed,
                      selection=selection, doc_references=doc_references, release_docs=release_docs,
                      release_sources=inputs.release_sources, layout=layouts[-1] if layouts else None,
                      requirement=needed[-1] if needed else None)
    if args.run:
        return run_local(root, scope, selection, args.zig, script_suites(observed))
    return 0


if __name__ == "__main__":
    sys.exit(main())
