"""scripts/ci_scope.py and how ci.yml uses it (doc/CI_DESIGN.md §2-§4).

The classification is a pure function of the changed paths. The workflow
tests pin the wiring: which gate steps still run on a documentation-only
change, that every other step of a leg or shard reads its scope, that the
scope fails open, that each required check is a result job that passes only
when all of its legs did, and that the decision steps pick the right base for
a pull request and a legacy merge queue group."""
from __future__ import annotations

import dataclasses
import io
import itertools
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_scope  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
RELEASE_WORKFLOW = ROOT / ".github" / "workflows" / "release.yml"
AGENTCORE_WORKFLOW = ROOT / ".github" / "workflows" / "agentcore-windows.yml"
TUI_KERNEL_SCRIPT = ROOT / "scripts" / "ci_tui_kernel.sh"
TUI_RS_SCRIPT = ROOT / "scripts" / "ci_tui_rs.sh"
FIRST_FRAME_SCRIPT = ROOT / "apps" / "cli" / "tui-rs" / "scripts" / "first-frame.sh"
REMOVED_TUI_WORKFLOW = ".github/workflows/tui-rs.yml"
# The runner's own bash invocation for `run:` steps.
BASH = ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c"]
CHECKOUT = "actions/checkout@11d5960a326750d5838078e36cf38b85af677262"
# The `gates` steps that also run on a documentation-only change. A new step
# must either read SUITES or be added here on purpose.
DOC_STEPS = {
    "Release fast path",
    "Change scope",
    CHECKOUT,
    "Install Python development dependencies",
    "Version state gate and release rehearsal",
    "Documentation link check",
    "Documentation fact check",
    "Documentation fact-check unit tests",
    "Changelog entries are unreleased",
    "Changelog fragment check unit tests",
    "Gate manifest unit tests",
    "Diff whitespace check",
    "Protocol document references",
    "Release document package check",
    "Release document check unit tests",
    "Third-party notices check",
    "Third-party notices unit tests",
    # The macOS pool job's own switch: it decides FAST_PATH for that job and
    # does nothing elsewhere (doc/CI_DESIGN.md §6).
    "Stand down if the hosted legs took over",
}
ECHO_STEPS = {"Release fast path", "Change scope"}
UNBUILT_SCRIPT_SUITE = "scripts/tests/test_lint.py"
HOST_CACHE_STEP = "Keep the caches on the pool host"
NIGHTLY_ONLY = "${{ github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' }}"
# The jobs that do the work, one runner per leg or shard (doc/CI_DESIGN.md §4),
# and the switch each one's steps read.
LEG_JOBS = (("gates-linux", "SUITES"), ("gates-macos", "SUITES"), ("gates-macos-vm", "SUITES"),
            ("windows-gates", "SUITES"), ("windows-gates-vm", "SUITES"), ("cli-pty", "PRODUCT"),
            ("cli-pty-windows", "PRODUCT"))
# The checks the `Protect main` ruleset requires, and the job whose legs each
# one reports. Gates (macOS) and Gates (Windows)
# report where the gates ran, a pool or the hosted legs: test_ci_pool_plan.py.
RESULT_JOBS = {
    "Gates (Linux)": ["release-fast-path", "scope", "gates-linux", "test-ids"],
    "Gates (macOS)": ["scope", "runner-plan", "gates-macos-watch", "gates-macos"],
    "Gates (Windows)": ["scope", "runner-plan", "windows-gates-watch", "windows-gates"],
}
# The leg flags a gate step may be gated on; a step without one runs on every leg.
LEG_FLAGS = {"units", "integration", "product", "release", "cross", "checks", "core"}
# Each gate job, its runner OS and the flags its steps read there.
GATE_JOBS = (("gates-linux", "Linux", {"units", "product", "release", "checks", "core"}),
             ("gates-macos", "macOS", {"units", "product", "release", "checks", "core"}),
             ("gates-macos-vm", "macOS", {"units", "product", "release", "checks", "core"}),
             ("windows-gates", "Windows", {"units", "integration", "product", "release"}),
             ("windows-gates-vm", "Windows", {"units", "integration", "product", "release"}))
TEST_PARTS = {"test:units", "test:integration", "test:product"}
# The gate steps without a leg flag: environment setup, which runs on every
# leg. A new step names the leg it belongs to; added here instead, it runs on
# all twelve gate runners.
SETUP_STEPS = {
    "gates-linux": {
        "Release fast path", "Change scope",
        "Restore Lean toolchain and build products", "Install pinned elan", "Build pinned Lean kernel",
        "Install ripgrep", "Install bubblewrap",
        "Stand down if the hosted legs took over", "Keep the caches on the pool host",
    },
    "windows-gates": {
        "Release fast path", "Change scope", CHECKOUT,
        "Normalize line endings of the checkout", "Install Python development dependencies",
        "mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29",
        "Restore the Zig cache main saved", "Save the Zig cache for pull requests",
        "Stand down if the hosted legs took over",
        "Restore Lean toolchain and build products", "Install pinned elan",
    },
}
# Caches (doc/CI_DESIGN.md §5): what main's warm run saves carries its run ID
# after the prefix every other run restores.
RUN_SUFFIX = "${{ github.run_id }}-${{ github.run_attempt }}"


def runs_on(step: dict, os_name: str) -> bool:
    """Whether a step's `runner.os` conditions let it run on this OS."""
    condition = step.get("if", "")
    pinned = re.findall(r"runner\.os == '(\w+)'", condition)
    excluded = re.findall(r"runner\.os != '(\w+)'", condition)
    return all(name == os_name for name in pinned) and os_name not in excluded


def leg_flags(step: dict) -> set:
    return set(re.findall(r"\bmatrix\.(\w+)", step.get("if", "")))


class ClassifyTest(unittest.TestCase):
    def test_documentation_alone_is_the_docs_scope(self) -> None:
        for paths in (["doc/API.md"], ["ROADMAP.md", "doc/README.md"], ["AGENTS.md"], ["doc/history/X.md"]):
            with self.subTest(paths=paths):
                self.assertEqual(ci_scope.classify(paths)[0], "docs")

    def test_release_documents_use_the_docs_scope(self) -> None:
        for path in ("README.md", "CHANGELOG.md", "THIRD_PARTY_NOTICES.md"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "docs")
                self.assertEqual(ci_scope.classify(["doc/API.md", path])[0], "docs")

    def test_changelog_fragments_use_the_docs_scope(self) -> None:
        for path in ("changelog.d/1.fixed.md", "sdk/changelog.d/1.added.md", "changelog.d/README.md", "sdk/changelog.d/README.md"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "docs")
        for path in ("changelog.d/sub/1.fixed.md", "sdk/changelog.d/sub/1.added.md", "changelog.d/1.txt"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "full")

    def test_the_release_manifest_is_shared_with_the_build(self) -> None:
        build = (ROOT / "build.zig").read_text(encoding="utf-8")
        self.assertIn('"release/documents.json"', build)
        inputs = ci_scope.document_inputs(ROOT)
        self.assertIn("THIRD_PARTY_NOTICES.md", inputs.release_sources)
        self.assertIn("vendor/tinykg/LICENSE", inputs.release_sources)
        for path in inputs.release_sources:
            self.assertEqual(ci_scope.classify([path], release_sources=inputs.release_sources)[0], "docs")

    def test_a_removed_documentation_file_keeps_the_docs_scope(self) -> None:
        # evals/plugin-v1/protocol.json pins doc paths that zig build test resolves.
        scope, reason = ci_scope.classify(["doc/CORE_REFERENCE.md", "doc/history/CORE_REFERENCE.md"],
                                          deleted=["doc/CORE_REFERENCE.md"])
        self.assertEqual(scope, "docs")
        self.assertIn("checked independently", reason)
        # Removing harness files keeps the eval scope; only doc removals widen it.
        self.assertEqual(ci_scope.classify(["scripts/eval/old.py"], deleted=["scripts/eval/old.py"])[0], "eval")

    def test_document_checks_follow_the_actual_input_paths(self) -> None:
        inputs = ci_scope.DocumentInputs(frozenset(ci_scope.RELEASE_DOCS), frozenset(["doc/PINNED.md"]))
        for changes, expected in (([("D", "doc/unreferenced.md")], (False, False)),
                                  ([("D", "doc/PINNED.md")], (True, False)),
                                  ([("M", "README.md")], (False, True)),
                                  ([("M", ci_scope.PROTOCOL)], (True, False)),
                                  ([("D", "doc/PINNED.md"), ("M", "README.md")], (True, True))):
            with self.subTest(changes=changes):
                self.assertEqual(ci_scope.document_checks("docs", changes, inputs), expected)
        self.assertEqual(ci_scope.document_checks("full", [], inputs), (True, True))

    def test_protocol_document_relocation_cannot_change_other_inputs(self) -> None:
        before = {"implementation_paths": ["apps/cli/src/main.zig", "doc/A.md"], "budget": 0}
        moved = {"implementation_paths": ["apps/cli/src/main.zig", "doc/B.md"], "budget": 0}
        self.assertTrue(ci_scope.protocol_documents_only(before, moved))
        for after in ({**moved, "budget": 1}, {**moved, "budget": False},
                      {**moved, "implementation_paths": ["src/other.zig", "doc/B.md"]}):
            self.assertFalse(ci_scope.protocol_documents_only(before, after))

    def test_markdown_outside_doc_and_the_top_level_is_an_input(self) -> None:
        # Prompt templates are @embedFile'd; agent and Skill fixtures are read by tests.
        for path in ("packages/coding/src/core/templates/compact/prompt.md", "tests/e2e/fixtures/agents/release-mcp.md", "sdk/README.md"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "full")

    def test_the_eval_workbuddy_overlay_is_the_eval_scope(self) -> None:
        for path in ("scripts/eval/workbuddy/overlay/src/workbuddy_bench/agents/codex_agent.py",
                     "scripts/eval/workbuddy/install_overlay.py", "scripts/eval/tests/test_workbuddy_adapter.py"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "eval")
                chosen = ci_scope.select("eval", [("M", path)])
                self.assertTrue(chosen.suites and chosen.offline_eval)

    def test_the_evaluation_harness_is_the_eval_scope(self) -> None:
        for paths in (["scripts/eval/chained_runner.py"], ["evals/experiments/learning-turn-v1.md"],
                      ["evals/validators/d1_check_gate_v3_cron.py", "doc/README.md"]):
            with self.subTest(paths=paths):
                self.assertEqual(ci_scope.classify(paths)[0], "eval")

    def test_anything_else_is_the_full_scope_and_is_named(self) -> None:
        scope, reason = ci_scope.classify(["scripts/eval/cli.py", "apps/cli/src/main.zig"])
        self.assertEqual(scope, "full")
        self.assertIn("apps/cli/src/main.zig", reason)
        self.assertNotIn("scripts/eval/cli.py", reason)
        for path in ("build.zig", "scripts/release_cut.py", ".github/workflows/ci.yml", "tests/cli_pty/pty_cli.py", "scripts/evaluate.py"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "full")

    def test_no_paths_is_the_full_scope(self) -> None:
        self.assertEqual(ci_scope.classify([])[0], "full")

    def test_outputs_fail_open(self) -> None:
        def flags(scope):
            chosen = ci_scope.select(scope)
            return chosen.suites, chosen.units, chosen.product, chosen.complete

        self.assertEqual(flags("docs"), (False, False, False, False))
        self.assertEqual(flags("eval"), (True, True, True, True))
        self.assertEqual(flags("full"), (True, True, True, True))
        # Without the layout a narrow scope cannot be planned: everything runs.
        self.assertEqual(flags("packages"), (True, True, True, True))


CI_FIXTURE = """name: CI
on:
  pull_request:
jobs:
  scope:
    runs-on: ubuntu-latest
    steps:
      - run: python3 scripts/ci_scope.py
  gates-linux:
    strategy:
      matrix:
        include:
          - leg: checks
            checks: true
    steps: &gates-steps
      - uses: actions/checkout@v4
      - name: Unit suite
        if: matrix.units && env.SUITES != 'false'
        run: zig build test:units
      - name: Script suites
        if: matrix.checks && env.SUITES != 'false'
        run: python3 -m unittest scripts.tests.test_a
      - name: Release layout
        if: matrix.checks || (matrix.release && env.RELEASE != 'false')
        run: zig build release:verify
  gates-macos:
    steps: *gates-steps
  cli-pty:
    steps:
      - run: scripts/ci_cli_pty.sh x86_64-linux-gnu
  sdk-bindings:
    steps:
      - run: zig build agentcore:bundle
  merged-scopes:
    steps:
      - run: python3 scripts/ci_scope.py merged
"""
NO_CI_REQUIREMENT_JOBS = {"release-fast-path", "scope", "runner-plan", "migration-baseline", "migration-replay",
                          "test-ids", "full-pr-evidence", "release-tui"}


def edited(old: str, new: str, text: str = CI_FIXTURE) -> str:
    assert text.count(old) == 1, old
    return text.replace(old, new)


class CiChangeTest(unittest.TestCase):

    def legs(self, new: str) -> "frozenset | None":
        return ci_scope.workflow_legs(CI_FIXTURE, new)

    def test_a_gate_step_runs_the_legs_its_condition_names(self) -> None:
        self.assertEqual(self.legs(edited("unittest scripts.tests.test_a", "unittest scripts.tests.test_b")),
                         {"checks"})
        self.assertEqual(self.legs(edited("run: zig build release:verify", "run: zig build release:check")),
                         {"checks", "release"})
        self.assertEqual(self.legs(edited("        run: zig build test:units\n",
                                          "        run: zig build test:units\n"
                                          "      - if: matrix.product\n        run: zig build test:product\n")),
                         {"product"})

    def test_comments_and_blank_lines_run_nothing_more(self) -> None:
        self.assertEqual(self.legs(edited("      - name: Unit suite\n", "\n      # why\n      - name: Unit suite\n")),
                         frozenset())

    def test_a_step_on_every_leg_or_a_job_setting_runs_the_whole_gate(self) -> None:
        every = set(ci_scope.GATE_LEGS)
        self.assertEqual(self.legs(edited("actions/checkout@v4", "actions/checkout@v5")), every)
        self.assertEqual(self.legs(edited("if: matrix.units && env.SUITES != 'false'",
                                          "if: ${{ !matrix.checks }}")), every - {"checks"})
        self.assertEqual(self.legs(edited("if: matrix.units && env.SUITES != 'false'",
                                          "if: env.SUITES != 'false' || matrix.units")), every)
        self.assertEqual(self.legs(edited("if: matrix.units && env.SUITES != 'false'",
                                          "if: matrix.units && (")), every)
        self.assertEqual(self.legs(edited("          - leg: checks\n", "          - leg: checks\n          - leg: units\n")),
                         every)

    def test_the_cli_pty_sdk_and_nightly_jobs_run_themselves(self) -> None:
        self.assertEqual(self.legs(edited("ci_cli_pty.sh x86_64-linux-gnu", "ci_cli_pty.sh aarch64-linux-gnu")),
                         {"product", "tui_kernel"})
        self.assertEqual(self.legs(edited("agentcore:bundle", "agentcore:gate")), {"sdk"})
        self.assertEqual(self.legs(edited("ci_scope.py merged", "ci_scope.py merged --since 2d")), frozenset())

    def test_an_unknown_workflow_change_is_the_full_scope(self) -> None:
        for name, new in (
                ("trigger", edited("  pull_request:\n", "  pull_request:\n  push:\n")),
                ("scope job", edited("run: python3 scripts/ci_scope.py\n", "run: python3 scripts/ci_scope.py --x\n")),
                ("added job", CI_FIXTURE + "  extra:\n    steps:\n      - run: true\n"),
                ("removed job", edited("  merged-scopes:\n    steps:\n      - run: python3 scripts/ci_scope.py merged\n", "")),
                ("top-level key after jobs", CI_FIXTURE + "env:\n  A: b\n"),
                ("no jobs", "name: CI\n")):
            with self.subTest(change=name):
                self.assertIsNone(self.legs(new))

    def test_a_job_that_aliases_changed_steps_runs_them_too(self) -> None:
        aliased = edited("  gates-macos:\n    steps: *gates-steps\n", "  odd:\n    steps: *gates-steps\n")
        self.assertIsNone(ci_scope.workflow_legs(
            aliased, edited("unittest scripts.tests.test_a", "unittest scripts.tests.test_b", aliased)))
        kernel = edited("  gates-macos:\n    steps: *gates-steps\n", "  tui-kernel:\n    steps: *gates-steps\n")
        self.assertEqual(ci_scope.workflow_legs(
            kernel, edited("unittest scripts.tests.test_a", "unittest scripts.tests.test_b", kernel)),
            {"checks", "tui_kernel", "tui_macos"})

    def requirement(self, changes, before: str = CI_FIXTURE, after: str = CI_FIXTURE):
        texts = {"before": before, "after": after}
        found = ci_scope.ci_requirement(changes, lambda path: texts["before"], lambda path: texts["after"])
        return None if found is None else found.legs

    def test_the_requirement_of_each_ci_file(self) -> None:
        self.assertEqual(self.requirement([("M", ci_scope.CI_SCOPE_SCRIPT)]), {"checks", "replay"})
        self.assertEqual(self.requirement([("M", "build/release.zig")]), {"checks", "units", "release"})
        self.assertEqual(self.requirement([("A", "build/eval.zig")]), {"checks", "product"})
        self.assertEqual(self.requirement([("M", ci_scope.CI_WORKFLOW_PATH)], after=edited(
            "ci_cli_pty.sh x86_64-linux-gnu", "ci_cli_pty.sh aarch64-linux-gnu")), {"checks", "product", "tui_kernel"})
        self.assertEqual(self.requirement([("M", "doc/A.md")]), frozenset())

    def test_agentcore_build_changes_select_the_product_suite_and_the_cli_pty_job(self) -> None:
        changes = [("M", "build/agentcore.zig")]
        requirement = ci_scope.ci_requirement(changes, lambda path: "", lambda path: "")
        scope, _ = ci_scope.classify([path for _, path in changes], requirement=requirement)
        self.assertEqual(scope, "ci")
        chosen = ci_scope.select(scope, changes, requirement=requirement)
        self.assertTrue(chosen.product)
        self.assertTrue(chosen.units)
        self.assertTrue(chosen.release)
        self.assertTrue(chosen.sdk)

    def test_a_removed_or_added_ci_file_is_unknown(self) -> None:
        for change in (("D", ci_scope.CI_SCOPE_SCRIPT), ("D", "build/release.zig"), ("A", ci_scope.CI_WORKFLOW_PATH),
                       ("D", ci_scope.CI_WORKFLOW_PATH), ("A", ci_scope.CI_SCOPE_SCRIPT)):
            with self.subTest(change=change):
                self.assertIsNone(self.requirement([change]))
        self.assertIsNone(self.requirement([("M", ci_scope.CI_WORKFLOW_PATH)], after="name: CI\n"))

    def test_only_the_listed_build_files_are_ci_files(self) -> None:
        for path in ("build.zig", "build/new_domain.zig", "build/release.zig.orig", "control-plane/build.zig"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path])[0], "full")
                self.assertEqual(ci_scope.classify([path], requirement=ci_scope.Requirement(frozenset({"checks"})))[0], "full")
        self.assertEqual(tuple(sorted(ci_scope.BUILD_DOMAINS)), ci_scope.build_parts(ROOT, None),
                         "every build/*.zig names the legs that run its steps")

    def test_ci_files_alone_take_the_ci_scope(self) -> None:
        scope, reason = ci_scope.classify([ci_scope.CI_SCOPE_SCRIPT, "build/release.zig"],
                                          requirement=ci_scope.Requirement(frozenset({"checks", "replay", "units", "release"})))
        self.assertEqual(scope, "ci")
        self.assertIn("checks, release, replay, units run", reason)
        self.assertEqual(ci_scope.classify([ci_scope.CI_WORKFLOW_PATH, "doc/A.md"],
                                           requirement=ci_scope.Requirement(frozenset({"checks"})))[0], "ci")

    def test_ci_files_with_an_unknown_effect_or_beside_a_full_change_are_the_full_scope(self) -> None:
        self.assertEqual(ci_scope.classify([ci_scope.CI_WORKFLOW_PATH])[0], "full")
        for other in ("build.zig", "layers.zon", "scripts/ci_pool_plan.py", ".github/workflows/release.yml"):
            with self.subTest(other=other):
                self.assertEqual(ci_scope.classify([ci_scope.CI_SCOPE_SCRIPT, other],
                                                   requirement=ci_scope.Requirement(frozenset({"checks", "replay"})))[0], "full")

    def test_a_change_to_this_script_runs_its_tests_and_the_replay_only(self) -> None:
        changes = [("M", ci_scope.CI_SCOPE_SCRIPT)]
        chosen = ci_scope.select("ci", changes, requirement=ci_scope.Requirement(frozenset({"checks", "replay"})))
        self.assertEqual((chosen.suites, chosen.replay), (True, True))
        self.assertEqual((chosen.units, chosen.integration, chosen.product, chosen.release, chosen.sdk),
                         (False,) * 5)
        commands = ci_scope.local_commands("ci", chosen)
        self.assertIn([sys.executable, "-m", "unittest", ci_scope.CI_SCOPE_TESTS], commands)
        self.assertFalse(ci_scope.select("full").replay)

    def test_the_requirement_adds_to_what_the_rest_of_the_change_runs(self) -> None:
        release = ci_scope.select("ci", [("M", "build/release.zig")], requirement=ci_scope.Requirement(frozenset({"checks", "units", "release"})))
        self.assertEqual((release.units, release.integration, release.release, release.package_tests),
                         (True, True, True, ()))
        self.assertEqual((release.product, release.sdk, release.complete), (False, False, False))
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        pty = ci_scope.select("ci", [("M", ci_scope.CI_WORKFLOW_PATH), ("M", "tests/cli_pty/cases/test_x.py")], layout,
                              requirement=ci_scope.Requirement(frozenset({"checks", "product"})))
        self.assertEqual((pty.product, pty.units), (True, True))
        every = ci_scope.select("ci", [("M", ci_scope.CI_WORKFLOW_PATH)], requirement=ci_scope.Requirement(frozenset(ci_scope.GATE_LEGS)))
        self.assertTrue(every.complete)
        unknown = ci_scope.select("ci", [("M", ci_scope.CI_WORKFLOW_PATH)])
        self.assertEqual(unknown, ci_scope.select("full"))

    def test_the_real_workflow_names_every_job_and_parses_every_gate(self) -> None:
        jobs = ci_scope.workflow_jobs(WORKFLOW.read_text(encoding="utf-8"))
        self.assertIsNotNone(jobs)
        mapped = set(ci_scope.GATE_JOBS) | set(ci_scope.JOB_LEGS)
        self.assertEqual(set(jobs) - {""}, mapped | NO_CI_REQUIREMENT_JOBS,
                         "a new ci.yml job is mapped in ci_scope.JOB_LEGS or left to the full scope here")
        self.assertFalse(mapped & NO_CI_REQUIREMENT_JOBS)
        for job in ("gates-linux", "windows-gates"):
            with self.subTest(job=job):
                self.assertIsNotNone(ci_scope.job_steps(jobs[job]))

    def test_the_legs_a_step_names_cover_every_leg_it_runs_on(self) -> None:
        workflow = load_workflow()
        jobs = ci_scope.workflow_jobs(WORKFLOW.read_text(encoding="utf-8"))
        for job in ("gates-linux", "windows-gates"):
            legs = workflow["jobs"][job]["strategy"]["matrix"]["include"]
            _, steps = ci_scope.job_steps(jobs[job])
            self.assertEqual(len(steps), len(workflow["jobs"][job]["steps"]))
            for lines, step in zip(steps, workflow["jobs"][job]["steps"]):
                named = ci_scope.step_legs(lines)
                for leg in legs:
                    runs = any(gate_step_selected(step, leg, os_name, **{name: value for name in GATE_ENV})
                               for os_name in ("Linux", "macOS", "Windows") for value in ("", "true", "false"))
                    with self.subTest(job=job, step=step_label(step), leg=leg["leg"]):
                        self.assertTrue(not runs or leg["leg"] in named, named)

    def decide_workflow(self, after: str):
        before = WORKFLOW.read_text(encoding="utf-8")
        changes = [("M", ci_scope.CI_WORKFLOW_PATH)]
        texts = {"base": before, "candidate": after}
        return ci_scope.decide("pull_request", "base", "candidate", lambda base, candidate: changes,
                               requirement=lambda found: ci_scope.ci_requirement(
                                   found, lambda path: texts["base"], lambda path: texts["candidate"]))

    def test_a_step_the_ci_selection_would_skip_takes_the_full_scope(self) -> None:
        before = WORKFLOW.read_text(encoding="utf-8")
        upload = before.index("      - name: Upload the executed test IDs")
        retention = before.index("retention-days:", upload)
        end = before.index("\n", retention)
        after = before[:retention] + "retention-days: 7" + before[end:]
        scope, reason = self.decide_workflow(after)
        self.assertEqual(scope, "full")
        self.assertIn("Upload the executed test IDs", reason)
        shared = before.replace("      - name: Change scope unit tests\n",
                                "      - name: Units and product together\n"
                                "        if: matrix.units && matrix.product && env.SUITES != 'false' && env.PRODUCT != 'false'\n"
                                "        run: zig build test:units test:product\n"
                                "      - name: Change scope unit tests\n", 1)
        scope, reason = self.decide_workflow(shared)
        self.assertEqual(scope, "full")
        self.assertIn("Units and product together", reason)

    def test_a_changed_step_that_records_test_ids_takes_the_full_scope(self) -> None:
        current = WORKFLOW.read_text(encoding="utf-8")
        for name, before, after in (
                ("Native platform modules", current, current.replace(
                    "--test-runner scripts/recording_test_runner.zig", "--test-runner scripts/recording_test_runner.zig ", 1)),
                ("Record the executed test IDs", current, current.replace(
                    "(matrix.units || matrix.product || matrix.checks || matrix.core)", "(matrix.units || matrix.checks || matrix.core)", 1)),
                *((f"Python floor on {spelling}", current, current.replace(
                    "      - name: Native platform modules\n",
                    f"      - name: Python floor on {spelling}\n"
                    f"        if: matrix.product && runner.os == '{spelling}' && env.FAST_PATH != 'true' && env.SUITES != 'false'\n"
                    "        run: python3 -m unittest scripts.tests.test_python_floor\n"
                    "      - name: Native platform modules\n", 1)) for spelling in ("Linux", "linux", "LINUX"))):
            with self.subTest(step=name):
                self.assertNotEqual(before, after)
                changes = [("M", ci_scope.CI_WORKFLOW_PATH)]
                scope, reason = ci_scope.decide(
                    "pull_request", "base", "candidate", lambda base, candidate: changes,
                    requirement=lambda found: ci_scope.ci_requirement(found, lambda path: before, lambda path: after))
                self.assertEqual(scope, "full")
                self.assertIn(repr(name), reason)
                self.assertIn(ci_scope.TEST_ID_SOURCES, reason)

    def test_a_changed_step_that_cannot_record_test_ids_keeps_the_ci_scope(self) -> None:
        before = WORKFLOW.read_text(encoding="utf-8")
        for name, old, new in (
                ("before the Record step", "        run: zig build gate:static\n",
                 "        run: zig build gate:static --summary all\n"),
                ("release leg only", "run: zig build --prefix \"$RELEASE_WORK_DIR/install-prefix\" &&",
                 "run: zig build --prefix \"$RELEASE_WORK_DIR/install-prefix\" --summary all &&"),
                ("no test runner", "        run: python3 scripts/lint.py\n",
                 "        run: python3 scripts/lint.py --verbose\n")):
            with self.subTest(change=name):
                self.assertLess(before.index(old), before.index("\n  gates-macos:\n"))
                scope, reason = self.decide_workflow(before.replace(old, new, 1))
                self.assertEqual(scope, "ci", reason)

    def test_only_a_linux_step_on_a_recording_leg_records_test_ids(self) -> None:
        jobs = ci_scope.workflow_jobs(WORKFLOW.read_text(encoding="utf-8"))
        header, _ = ci_scope.job_steps(jobs[ci_scope.TEST_ID_JOB])
        rows = ci_scope.matrix_rows(header)

        def step(condition: str, command: str = "zig build test:units") -> tuple:
            return ("      - name: Step", f"        if: {condition}", f"        run: {command}")

        self.assertTrue(ci_scope.records_test_ids(step("matrix.units"), rows))
        self.assertTrue(ci_scope.records_test_ids(step("matrix.checks && runner.os == 'Linux'"), rows))
        self.assertTrue(ci_scope.records_test_ids(step("matrix.product && (env.X == 'a'"), rows))
        self.assertFalse(ci_scope.records_test_ids(step("matrix.units && runner.os == 'macOS'"), rows))
        self.assertTrue(ci_scope.records_test_ids(step("matrix.units && runner.os == 'linux'"), rows))
        self.assertFalse(ci_scope.records_test_ids(step("matrix.units && runner.os != 'LINUX'"), rows))
        self.assertFalse(ci_scope.records_test_ids(step("matrix.release"), rows))
        self.assertFalse(ci_scope.records_test_ids(step("matrix.units", "python3 scripts/lint.py"), rows))
        self.assertTrue(ci_scope.records_test_ids(("      - name: Step", "        run: python3 -m unittest x"), rows))

    def test_a_changed_test_id_job_setting_takes_the_full_scope(self) -> None:
        before = WORKFLOW.read_text(encoding="utf-8")
        after = before.replace('      ZIG_BUILD_JOBS: "8"\n', '      ZIG_BUILD_JOBS: "4"\n', 1)
        self.assertNotEqual(before, after)
        scope, reason = self.decide_workflow(after)
        self.assertEqual(scope, "full")
        self.assertIn("the gates-linux job settings", reason)

    def test_every_gate_step_a_full_run_runs_still_runs_on_the_ci_scope(self) -> None:
        workflow = load_workflow()
        before = WORKFLOW.read_text(encoding="utf-8")
        full = ci_scope.scope_outputs("full", ci_scope.select("full"))
        platforms = {"gates-linux": "Linux", "gates-macos": "macOS", "gates-macos-vm": "macOS",
                     "windows-gates": "Windows", "windows-gates-vm": "Windows"}
        narrowed = 0
        for owner, users in (("gates-linux", ("gates-linux", "gates-macos", "gates-macos-vm")),
                             ("windows-gates", ("windows-gates", "windows-gates-vm"))):
            for step in workflow["jobs"][owner]["steps"]:
                name = step.get("name")
                if not name or before.count(f"      - name: {name}\n") != 1:
                    continue
                after = before.replace(f"      - name: {name}\n", f"      - name: {name} (edited)\n")
                scope, _ = self.decide_workflow(after)
                if scope != "ci":
                    continue
                narrowed += 1
                requirement = ci_scope.ci_requirement([("M", ci_scope.CI_WORKFLOW_PATH)], lambda path: before,
                                                      lambda path: after)
                chosen = ci_scope.scope_outputs("ci", ci_scope.select("ci", [("M", ci_scope.CI_WORKFLOW_PATH)],
                                                                      requirement=requirement))
                for job in users:
                    for row in workflow["jobs"][job]["strategy"]["matrix"]["include"]:
                        def env(outputs: dict) -> dict:
                            return job_env(workflow["jobs"][job], row, outputs)
                        with self.subTest(step=name, job=job, row=row["leg"]):
                            if gate_step_selected(step, row, platforms[job], **env(full)):
                                self.assertTrue(gate_step_selected(step, row, platforms[job], **env(chosen)))
        self.assertGreater(narrowed, 20)

    def test_a_change_to_this_script_replays_its_decision_in_ci(self) -> None:
        workflow = load_workflow()
        self.assertEqual(workflow["jobs"]["scope"]["outputs"]["replay"], "${{ steps.decide.outputs.replay }}")
        self.assertEqual(workflow["jobs"]["gates-linux"]["env"]["SCOPE_REPLAY"], "${{ needs.scope.outputs.replay }}")
        step = next(s for s in workflow["jobs"]["gates-linux"]["steps"] if s.get("name") == "Change scope replay")
        self.assertEqual(step["run"], "python3 scripts/ci_scope.py replay --max-count 100 --ref HEAD^1 --rules HEAD --fail-on-error")
        self.assertIn("env.SCOPE_REPLAY == 'true'", step["if"])
        self.assertEqual(ci_scope.step_legs(next(lines for lines in ci_scope.job_steps(
            ci_scope.workflow_jobs(WORKFLOW.read_text(encoding="utf-8"))["gates-linux"])[1]
            if "      - name: Change scope replay" in lines)), {"checks"})


GATE_ENV = ("FAST_PATH", "SUITES", "UNITS", "INTEGRATION", "PRODUCT", "RELEASE", "OFFLINE_EVAL",
            "PACKAGE_TESTS", "PLATFORM_GATES", "SCRIPT_TESTS", "COMPLETE", "SCOPE_REPLAY", "DOC_REFERENCES",
            "RELEASE_DOCS", "POOL_JOB", "WARM_CACHE", "SDK")


class DecideTest(unittest.TestCase):
    def test_manual_and_unknown_runs_are_full_without_a_diff(self) -> None:
        def no_diff(base: str, candidate: str):
            raise AssertionError("a manual run must not diff")

        for event in ("workflow_dispatch", "push", ""):
            with self.subTest(event=event):
                self.assertEqual(ci_scope.decide(event, "abc", "HEAD", no_diff)[0], "full")

    def test_pull_requests_and_merge_groups_diff_against_their_base(self) -> None:
        seen = []

        def diff(base: str, candidate: str):
            seen.append((base, candidate))
            return [("M", "doc/API.md")]

        self.assertEqual(ci_scope.decide("pull_request", "HEAD^1", "HEAD", diff)[0], "docs")
        self.assertEqual(ci_scope.decide("merge_group", "a" * 40, "HEAD", diff)[0], "docs")
        self.assertEqual(seen, [("HEAD^1", "HEAD"), ("a" * 40, "HEAD")])

    def test_a_missing_base_or_a_failing_diff_is_the_full_scope(self) -> None:
        def broken(base: str, candidate: str):
            raise RuntimeError("bad object")

        self.assertEqual(ci_scope.decide("merge_group", "", "HEAD", broken)[0], "full")
        scope, reason = ci_scope.decide("merge_group", "a" * 40, "HEAD", broken)
        self.assertEqual(scope, "full")
        self.assertIn("bad object", reason)


class MainTest(unittest.TestCase):
    """The real `git diff` of a fixture repository, through main()."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name)
        self.git("init", "-q")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("config", "user.name", "ci")
        (self.repo / ".gitignore").write_text("github-output\nsummary.md\n", encoding="utf-8")
        (self.repo / "doc").mkdir()
        (self.repo / "doc" / "A.md").write_text("a\n", encoding="utf-8")
        (self.repo / "main.zig").write_text("x\n", encoding="utf-8")
        (self.repo / "README.md").write_text("readme\n", encoding="utf-8")
        (self.repo / "build.zig.zon").write_text('.{ .version = "1.2.3-dev" }\n', encoding="utf-8")
        (self.repo / "release").mkdir()
        (self.repo / "release/documents.json").write_text(json.dumps({
            "schema": "metacodes.release-documents/v1", "files": [
                {"source": "README.md", "destination": "share/doc/README.md"}]}), encoding="utf-8")
        (self.repo / "evals/plugin-v1").mkdir(parents=True)
        self.protocol = {"implementation_paths": ["main.zig", "doc/A.md"], "budget": 0}
        self.write_protocol()
        self.commit("base")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def git(self, *argv: str) -> str:
        return subprocess.run(["git", *argv], cwd=str(self.repo), check=True, capture_output=True, text=True).stdout

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def write_protocol(self):
        (self.repo / ci_scope.PROTOCOL).write_text(json.dumps(self.protocol), encoding="utf-8")

    def run_main(self, event: str, base: str) -> dict:
        out = self.repo / "github-output"
        out.write_text("", encoding="utf-8")
        with redirect_stdout(io.StringIO()):
            code = ci_scope.main(["--event", event, "--base", base, "--candidate", "HEAD",
                                  "--github-output", str(out), "--repo-root", str(self.repo),
                                  "--github-summary", str(self.repo / "summary.md")])
        self.assertEqual(code, 0)
        return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())

    def test_a_documentation_change_skips_the_suites(self) -> None:
        (self.repo / "doc" / "A.md").write_text("b\n", encoding="utf-8")
        self.commit("docs")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual((got["scope"], got["suites"], got["product"]), ("docs", "false", "false"))
        self.assertEqual((got["sdk"], got["tui_kernel"]), ("false", "false"))
        summary = (self.repo / "summary.md").read_text(encoding="utf-8")
        self.assertIn("| M | doc/A.md | docs |", summary)
        self.assertIn("| Build, unit, integration, product, release | Skip |", summary)
        self.assertIn("| Rust TUI on this tree's kernel | Skip |", summary)

    def test_diff_uses_the_whole_change_instead_of_just_the_last_commit(self) -> None:
        base = self.git("rev-parse", "HEAD").strip()
        (self.repo / "main.zig").write_text("code change\n", encoding="utf-8")
        self.commit("code")
        (self.repo / "doc" / "A.md").write_text("docs\n", encoding="utf-8")
        self.commit("docs")
        self.assertEqual(self.run_main("pull_request", base)["scope"], "full")
        self.assertEqual(self.run_main("pull_request", "HEAD^1")["scope"], "docs")

    def test_summary_escapes_paths_and_does_not_truncate_the_decision(self) -> None:
        name = "doc/a|`<img>.md"
        destination = self.repo / "report.md"
        changes = [("M", name)] + [("M", f"doc/{i}.md") for i in range(200)] + [("M", "apps/cli/src/main.zig")]
        scope, reason = ci_scope.classify([path for _, path in changes])
        ci_scope.write_summary(str(destination), "pull_request", "base", "HEAD", scope, reason, changes)
        summary = destination.read_text(encoding="utf-8")
        self.assertIn("Scope: **full**", summary)
        self.assertIn("doc/a&#124;&#96;&lt;img&gt;.md", summary)
        self.assertIn("Showing 200 of 202 changed paths", summary)

    def test_a_rename_out_of_doc_is_the_full_scope(self) -> None:
        self.git("mv", "doc/A.md", "notes.zig")
        self.commit("rename")
        got = self.run_main("merge_group", self.git("rev-parse", "HEAD^1").strip())
        self.assertEqual((got["scope"], got["suites"], got["product"]), ("full", "true", "true"))

    def test_a_move_within_doc_only_runs_reference_checks(self) -> None:
        (self.repo / "doc" / "history").mkdir()
        self.git("mv", "doc/A.md", "doc/history/A.md")
        self.commit("retire")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual((got["scope"], got["suites"], got["product"]), ("docs", "false", "false"))
        self.assertEqual((got["doc_references"], got["release_docs"]), ("true", "false"))

    def test_a_move_and_its_protocol_path_update_remain_document_only(self) -> None:
        self.git("mv", "doc/A.md", "doc/B.md")
        self.protocol["implementation_paths"][-1] = "doc/B.md"
        self.write_protocol()
        self.commit("move documentation and update its protocol path")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual((got["scope"], got["suites"], got["doc_references"]), ("docs", "false", "true"))
        self.protocol["budget"] = 1
        self.write_protocol()
        self.commit("change protocol budget")
        self.assertEqual(self.run_main("pull_request", "HEAD^1")["scope"], "eval")

    def test_readme_runs_release_document_checks_without_build_suites(self) -> None:
        (self.repo / "README.md").write_text("updated readme\n", encoding="utf-8")
        self.commit("readme")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual((got["scope"], got["suites"], got["release_docs"]), ("docs", "false", "true"))

    def test_unreadable_attribution_inputs_default_to_full(self) -> None:
        (self.repo / "release/documents.json").write_text("invalid", encoding="utf-8")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual((got["scope"], got["doc_references"], got["release_docs"]), ("full", "true", "true"))

    @unittest.skipIf(os.name == "nt", "POSIX symlink fixture")
    def test_a_documentation_file_turned_into_a_symlink_is_the_full_scope(self) -> None:
        # plugin_release_gate refuses a pinned path that is a symlink.
        (self.repo / "doc" / "A.md").unlink()
        os.symlink("../main.zig", self.repo / "doc" / "A.md")
        self.commit("symlink")
        got = self.run_main("pull_request", "HEAD^1")
        self.assertEqual(got["scope"], "full")
        self.assertIn("changed type", got["reason"])

    def test_an_added_documentation_file_keeps_the_docs_scope(self) -> None:
        (self.repo / "doc" / "B.md").write_text("b\n", encoding="utf-8")
        self.commit("add")
        self.assertEqual(self.run_main("pull_request", "HEAD^1")["scope"], "docs")

    def test_an_unknown_base_is_the_full_scope_and_exits_zero(self) -> None:
        got = self.run_main("merge_group", "0" * 40)
        self.assertEqual((got["scope"], got["suites"], got["product"]), ("full", "true", "true"))
        self.assertIn("scope check failed", got["reason"])


FIXTURE_LAYERS = """.{
    .packages = .{
        .{ .name = "low", .paths = .{ "src/low/", "src/low.zig" }, .allowed_dependencies = .{} },
        .{ .name = "mid", .paths = .{"src/mid/"}, .allowed_dependencies = .{"low"} },
        .{ .name = "side", .paths = .{"src/side/"}, .allowed_dependencies = .{"low"} },
        .{ .name = "top", .paths = .{"src/top/"}, .allowed_dependencies = .{ "low", "mid" } },
        .{ .name = "testing", .paths = .{"tests/helpers/"}, .allowed_dependencies = .{ "low", "mid", "side", "top" } },
        .{ .name = "tests", .paths = .{"tests/"}, .allowed_dependencies = .{ "low", "mid", "side", "top", "testing" } },
    },
    .kernel_budget = .{ .package = "low", .max_lines = 10, .max_dependencies = .{} },
}
"""
# One deep import charged to both side and low: low, and side, are not yet
# trusted; mid and top are.
FIXTURE_BASELINE = """.{
    .upward = .{},
    .deep = .{
        .{ "src/side/a.zig", "src/low/inner.zig" },
    },
    .cycles = .{},
    .wiring = .{},
    .wide_roots = .{},
}
"""
FIXTURE_BUILD = """const s = &.{ "python3", "-m", "unittest", "scripts.tests.test_everywhere" };
const x = b.step("test:low", "");
const y = b.step(
    "test:mid",
    "",
);
const z = b.step("test:top", "");
"""


def fixture_layout(baseline: str = FIXTURE_BASELINE, build: str = FIXTURE_BUILD) -> "ci_scope.Layout":
    files = {ci_scope.LAYERS: FIXTURE_LAYERS, ci_scope.LAYER_BASELINE: baseline, ci_scope.BUILD: build}
    return ci_scope.load_layout(files.__getitem__)


class LayoutTest(unittest.TestCase):
    """The packages scope: layers.zon's dependency closure, narrowed only
    where layer_baseline.zon has nothing left for every affected package."""

    def test_zon_subset(self) -> None:
        self.assertEqual(ci_scope.parse_zon('.{ .a = .{ "x", "y\\"z" }, .b = 3, .c = .{}, // note\n }'),
                         {"a": ["x", 'y"z'], "b": 3, "c": []})
        for broken in ('.{ .a = 1 ', '.{ "x", .a = 1 }', '.{ @import("x") }', '.{} .{}'):
            with self.subTest(text=broken), self.assertRaises((ValueError, IndexError)):
                ci_scope.parse_zon(broken)

    def test_the_real_layers_parse_and_every_product_package_is_a_dependent_of_base(self) -> None:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        self.assertNotIn("tests", layout.products)
        self.assertNotIn("testing", layout.products)
        self.assertEqual(layout.affected(["base"]), layout.products)
        self.assertEqual(layout.violations, {})
        for package in layout.products:
            self.assertIn(f"test:{package}", layout.test_steps)
        # A change confined to the cli package, sources or tests, runs test:cli
        # and skips the unrelated AgentCore SDK job.
        for path in ("apps/cli/src/web/server.zig", "apps/cli/tests/component/web_ui_test.zig"):
            with self.subTest(path=path):
                changes = [("M", path)]
                scope, reason = ci_scope.classify([path], layout=layout)
                self.assertEqual(scope, "packages", reason)
                chosen = ci_scope.select(scope, changes, layout)
                self.assertEqual((chosen.packages, chosen.package_tests), (("cli", "launcher"), ("test:cli", "test:launcher")))
                self.assertTrue(chosen.product and chosen.integration and chosen.release)
                self.assertFalse(chosen.sdk)
        # AgentCore and its non-version SDK files narrow to test:agentcore,
        # SDK bindings and, since the CLI embeds the ABI, the CLI suites.
        for path in (
            "packages/agentcore/abi_v1.zig",
            "sdk/python/src/metacodes/client.py",
            "sdk/node/index.js",
            "sdk/rust/src/lib.rs",
            "sdk/metask/agentcore.h",
            "sdk/zig/protocol.zig",
            "sdk/zig/root.zig",
            "sdk/zig/build.zig",
        ):
            with self.subTest(path=path):
                scope, reason = ci_scope.classify([path], layout=layout)
                self.assertEqual(scope, "packages", reason)
                chosen = ci_scope.select(scope, [("M", path)], layout)
                self.assertEqual((chosen.packages, chosen.package_tests), (("agentcore", "cli", "launcher"), ("test:agentcore", "test:cli", "test:launcher")))
                self.assertTrue(chosen.sdk and chosen.units and chosen.integration and chosen.product and chosen.release)
                self.assertEqual(ci_scope.local_commands(scope, chosen, "zig"),
                                 [["zig", "build", "test:agentcore", "test:cli", "test:launcher", "test:integration", "test:product", "test:contract"],
                                  ["bash", ci_scope.CLI_PTY_SCRIPT]])
        mixed_ac_pty = [("M", "packages/agentcore/abi_v1.zig"), ("M", "tests/cli_pty/cases/test_mcp_login.py")]
        scope, _ = ci_scope.classify([p for _, p in mixed_ac_pty], layout=layout)
        self.assertEqual(scope, "packages")
        chosen = ci_scope.select(scope, mixed_ac_pty, layout)
        self.assertTrue(chosen.sdk and chosen.integration and chosen.product and chosen.release)
        # sdk/zig/types.zig is imported by build.zig and release_manifest.zig;
        # fixtures and release metadata stay full.
        for path in ("sdk/zig/types.zig", "sdk/fixtures/skill-rsi-v1.json", "sdk/VERSION", "sdk/agentcore-releases.json", "sdk/README.md"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify([path], layout=layout)[0], "full")
        for path, expected, expect_sdk in (
            ("apps/metacodes/main.zig", ("launcher",), False),
            ("packages/runner/src/startup.zig", ("runner", "launcher"), False),
            ("src/lib.zig", ("facade", "runner", "launcher"), False),
            ("packages/teamwork/src/root.zig", ("teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/session/src/root.zig", ("session", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/coding/src/core/agent_loop.zig", ("coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/lsp/src/client.zig", ("lsp", "coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/jev/src/advisor.zig", ("jev", "coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/telemetry/src/span.zig", ("telemetry", "coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/guard/src/root.zig", ("guard", "jev", "telemetry", "coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
            ("packages/ai/src/root.zig", ("ai", "kernel", "guard", "jev", "telemetry", "coding", "session", "teamwork", "facade", "agentcore", "runner", "cli", "launcher"), True),
        ):
            with self.subTest(path=path):
                scope, reason = ci_scope.classify([path], layout=layout)
                self.assertEqual(scope, "packages", reason)
                chosen = ci_scope.select(scope, [("M", path)], layout)
                self.assertEqual(chosen.packages, expected)
                self.assertEqual(chosen.package_tests, tuple(f"test:{pkg}" for pkg in expected))
                self.assertIn("apps/cli/tests/suite.zig", ci_scope.suites_run(chosen))
                self.assertEqual(chosen.sdk, expect_sdk)
                self.assertTrue(chosen.integration and chosen.product and chosen.release)
        scope, reason = ci_scope.classify(["packages/base/src/platform/process.zig"], layout=layout)
        self.assertEqual(scope, "products", reason)
        self.assertIn("every product package", reason)
        selected = ci_scope.select(scope, [("M", "packages/base/src/platform/process.zig")], layout)
        self.assertTrue(selected.complete and selected.sdk and selected.product)
        self.assertEqual(layout.owner("packages/kernel/src/conversation.zig"), "kernel")
        self.assertEqual(layout.owner("packages/coding/src/core/agent_loop.zig"), "coding")
        self.assertEqual(layout.owner("packages/coding/src/core/tools_extra.zig"), "coding")
        self.assertEqual(layout.owner("tests/helpers/x.zig"), "testing")

    def test_a_package_is_charged_for_each_baseline_entry_it_is_part_of(self) -> None:
        layout = fixture_layout()
        self.assertEqual(layout.violations, {"side": 1, "low": 1})
        crowded = fixture_layout(FIXTURE_BASELINE.replace(".cycles = .{}", '.cycles = .{ .{ "mid", "top" } }')
                                 .replace(".wide_roots = .{}", '.wide_roots = .{ "src/top/root.zig" }')
                                 .replace(".wiring = .{}", '.wiring = .{ .{ "src/mid/root.zig", "top" } }'))
        self.assertEqual(crowded.violations, {"side": 1, "low": 1, "mid": 2, "top": 2})
        self.assertEqual(fixture_layout(".{}").violations, {})

    def test_the_closure_is_the_changed_packages_and_their_dependents(self) -> None:
        layout = fixture_layout()
        self.assertEqual(layout.affected(["top"]), ("top",))
        self.assertEqual(layout.affected(["mid"]), ("mid", "top"))
        self.assertEqual(layout.affected(["low"]), ("low", "mid", "side", "top"))
        self.assertEqual(layout.affected(["side", "mid"]), ("mid", "side", "top"))

    def test_a_cleared_upper_package_runs_only_itself_and_its_dependents(self) -> None:
        layout = fixture_layout()
        scope, reason = ci_scope.classify(["src/mid/a.zig", "doc/A.md"], layout=layout)
        self.assertEqual(scope, "packages")
        self.assertIn("the affected packages are mid, top", reason)
        chosen = ci_scope.select(scope, [("M", "src/mid/a.zig"), ("M", "doc/A.md")], layout)
        self.assertEqual(chosen.packages, ("mid", "top"))
        self.assertEqual(chosen.package_tests, ("test:mid", "test:top"))
        self.assertEqual((chosen.suites, chosen.units, chosen.product, chosen.complete),
                         (True, True, True, False))

    def test_a_package_left_in_the_baseline_is_the_full_scope(self) -> None:
        layout = fixture_layout()
        for paths, named in ((["src/side/a.zig"], "side (1)"), (["src/low.zig"], "low (1)"),
                             (["src/mid/a.zig", "src/side/b.zig"], "side (1)")):
            with self.subTest(paths=paths):
                scope, reason = ci_scope.classify(paths, layout=layout)
                self.assertEqual(scope, "full")
                self.assertIn(named, reason)
                self.assertEqual(ci_scope.select(scope, [("M", path) for path in paths], layout).packages,
                                 layout.products)
        # Cleared in the baseline, then narrowed: the scope opens up as the
        # migration empties layer_baseline.zon.
        self.assertEqual(ci_scope.classify(["src/side/a.zig"], layout=fixture_layout(".{}"))[0], "full")
        self.assertIn("no test:<package> step", ci_scope.classify(["src/side/a.zig"], layout=fixture_layout(".{}"))[1])
        self.assertEqual(ci_scope.classify(["src/side/a.zig"], layout=fixture_layout(".{}").cleared())[0], "packages")
        scope, reason = ci_scope.classify(["src/low/x.zig"], layout=fixture_layout(".{}").cleared())
        self.assertEqual(scope, "products")
        self.assertIn("every product package", reason)

    def test_an_affected_package_without_its_test_step_is_the_full_scope(self) -> None:
        layout = fixture_layout(build=FIXTURE_BUILD.replace('"test:top"', '"test:top-other"'))
        scope, reason = ci_scope.classify(["src/mid/a.zig"], layout=layout)
        self.assertEqual(scope, "full")
        self.assertIn("top", reason)

    def test_infrastructure_is_the_full_scope(self) -> None:
        layout = fixture_layout()
        for path in ("build.zig", "build.zig.zon", "layers.zon", "layer_baseline.zon", "tests/helpers/fake.zig",
                     ".github/workflows/ci.yml", "vendor/tinykg/x.c", "scripts/ci_scope.py", "scripts/tests/fixture.json",
                     "src/unowned.zig", "release/documents.json", "control-plane/lean/X.lean", "sdk/node/x.js"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.classify(["src/mid/a.zig", path], layout=layout)[0], "full")
                self.assertEqual(ci_scope.classify(["tests/cli_pty/cases/a.py", path], layout=layout)[0], "full")

    def test_only_tests_run_only_their_suites(self) -> None:
        layout = fixture_layout()

        def chosen(changes):
            scope, _ = ci_scope.classify([path for _, path in changes], layout=layout)
            self.assertEqual(scope, "tests")
            got = ci_scope.select(scope, changes, layout)
            return got.units, got.product, got.script_tests, got.complete

        self.assertEqual(chosen([("M", "tests/cli_pty/cases/a.py")]), (True, True, (), True))
        self.assertEqual(chosen([("A", "scripts/tests/test_lint.py"), ("D", "scripts/tests/test_old.py")]),
                         (False, False, ("scripts.tests.test_lint",), False))
        self.assertEqual(chosen([("M", "tests/fixtures/vterm/screen_parity.jsonl")]), (True, True, (), True))
        self.assertEqual(chosen([("M", "tests/component/x_test.zig"), ("M", "scripts/eval/cli.py")]),
                         (True, True, (), True))
        # A suite build.zig runs (on every platform) keeps test:units; only
        # the others run by name, and a complete run names none, so no test
        # runs twice and records twice.
        self.assertEqual(chosen([("M", "scripts/tests/test_everywhere.py"), ("M", "scripts/tests/test_lint.py")]),
                         (True, False, ("scripts.tests.test_lint",), False))
        self.assertEqual(chosen([("M", "tests/component/x_test.zig"), ("M", "scripts/tests/test_lint.py")]),
                         (True, True, (), True))
        # A suite test next to a package change keeps all of test:units.
        both = ci_scope.select("packages", [("M", "src/top/a.zig"), ("M", "tests/component/x_test.zig")], layout)
        self.assertEqual((both.packages, both.package_tests, both.complete), (("top",), (), True))
        script = ci_scope.select("packages", [("M", "src/top/a.zig"), ("M", "scripts/tests/test_lint.py")], layout)
        self.assertEqual((script.package_tests, script.script_tests), (("test:top",), ("scripts.tests.test_lint",)))

    def test_a_package_outside_src_is_still_a_product_dependent(self) -> None:
        moved = fixture_layout(".{}").cleared()
        moved = ci_scope.replace(moved, paths=tuple(("apps/top/", owner) if owner == "top" else (entry, owner)
                                                     for entry, owner in moved.paths))
        self.assertEqual(moved.affected(["mid"]), ("mid", "top"))
        self.assertEqual(ci_scope.classify(["apps/top/main.zig"], layout=moved)[0], "packages")
        # A test kept inside a package directory selects that package.
        layout = ci_scope.replace(moved, paths=moved.paths + (("apps/top/tests/", "tests"),))
        self.assertEqual(layout.owner("apps/top/tests/component/a_test.zig"), "tests")
        self.assertEqual(layout.package("apps/top/tests/component/a_test.zig"), "top")
        self.assertIsNone(layout.package("tests/component/a_test.zig"))
        self.assertIsNone(layout.package("tests/helpers/fake.zig"))
        changes = [("M", "apps/top/tests/component/a_test.zig")]
        scope, _ = ci_scope.classify([path for _, path in changes], layout=layout)
        self.assertEqual(scope, "packages")
        self.assertEqual(ci_scope.select(scope, changes, layout).package_tests, ("test:top",))
        self.assertEqual(ci_scope.classify(["tests/component/a_test.zig"], layout=layout)[0], "tests")

    def test_a_migration_pull_request_is_the_full_scope(self) -> None:
        def diff(base, candidate):
            return [("M", "doc/A.md")]

        self.assertEqual(ci_scope.decide("pull_request", "HEAD^1", "HEAD", diff)[0], "docs")
        scope, reason = ci_scope.decide("pull_request", "HEAD^1", "HEAD", diff, labels=["bug", "migration"])
        self.assertEqual(scope, "full")
        self.assertIn("migration", reason)

    def test_product_runtime_still_runs_for_a_cli_test_only_change(self) -> None:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        paths = ["apps/cli/tests/component/web_ui_test.zig", "README.md"]
        for extra, target in (([], "test:product-runtime"), (["scripts/eval/cli.py"], "test:product"),
                              (["tests/cli_pty/slow_mock_server.py"], "test:product")):
            changes = [("M", path) for path in paths + extra]
            scope, _ = ci_scope.classify(paths + extra, layout=layout)
            selection = ci_scope.select(scope, changes, layout)
            self.assertEqual(selection.offline_eval, bool(extra))
            self.assertIn(target, ci_scope.local_commands(scope, selection)[0])

    def test_local_commands_follow_the_selection(self) -> None:
        layout = fixture_layout()
        narrowed = ci_scope.select("packages", [("M", "src/mid/a.zig"), ("M", "scripts/tests/test_x.py")], layout)
        commands = ci_scope.local_commands("packages", narrowed, "zig", scripts=("scripts.tests.test_x",))
        self.assertEqual(commands[0], ["zig", "build", "test:mid", "test:top", "test:integration", "test:product", "test:contract"])
        self.assertEqual(commands[1][1:], ["-m", "unittest", "scripts.tests.test_x"])
        # CI runs a changed suite build.zig does not name on a checks-leg step,
        # even on a complete run that leaves script_tests empty; so does the
        # local run.
        mixed = [("M", "tests/component/vterm_test.zig"), ("M", "scripts/tests/test_lint.py"), ("D", "scripts/tests/test_old.py")]
        complete = ci_scope.select("tests", mixed, layout)
        self.assertEqual((complete.complete, complete.script_tests), (True, ()))
        self.assertEqual(ci_scope.script_suites(mixed), ("scripts.tests.test_lint",))
        local = ci_scope.local_commands("tests", complete, "zig", scripts=ci_scope.script_suites(mixed))
        self.assertIn([sys.executable, "-m", "unittest", "scripts.tests.test_lint"], local)
        self.assertEqual(ci_scope.local_commands("full", ci_scope.select("full"), "zig", scripts=("scripts.tests.test_x",))[1][1:],
                         ["-m", "unittest", "scripts.tests.test_x"])
        self.assertIn(["bash", ci_scope.CLI_PTY_SCRIPT], commands)
        self.assertNotIn(["bash", ci_scope.CLI_PTY_SCRIPT],
                         ci_scope.local_commands("packages", narrowed, "zig", windows=True))
        self.assertEqual(ci_scope.local_commands("full", ci_scope.select("full"), "zig"), [
            ["zig", "build", "test"],
        ])
        self.assertEqual(ci_scope.local_commands("docs", ci_scope.select("docs"), "zig"), [])
        scripts_only = ci_scope.select("tests", [("M", "scripts/tests/test_lint.py")], layout)
        self.assertNotIn(ci_scope.CLI_PTY_SCRIPT, [part for command in ci_scope.local_commands("tests", scripts_only, "zig")
                                                    for part in command])

    def test_the_local_run_never_reaches_a_real_model(self) -> None:
        seen = []

        def run(command, cwd, env, check):
            seen.append(env.get("TTY_SKIP_MODEL"))
            return subprocess.CompletedProcess(command, 0)

        pty = ci_scope.select("tests", [("M", "tests/cli_pty/cases/a.py")], fixture_layout())
        with mock.patch.dict(os.environ, {"TTY_SKIP_MODEL": ""}), \
                mock.patch.object(ci_scope.subprocess, "run", run), redirect_stdout(io.StringIO()):
            self.assertEqual(ci_scope.run_local(ROOT, "tests", pty, "zig"), 0)
        self.assertTrue(seen)
        self.assertEqual(set(seen), {"1"})


def fixture_graph(binary: frozenset = frozenset({"src/mid/a.zig"}), unknown: tuple = (),
                  new_tests: frozenset = None) -> "ci_scope.SuiteGraph":
    closure = ci_scope.zig_closure.Closure
    return ci_scope.SuiteGraph(
        suites={"tests/component/mid_test.zig": closure(frozenset({"tests/component/mid_test.zig", "src/mid/a.zig"})),
                "tests/component/top_test.zig": closure(frozenset({"tests/component/top_test.zig", "src/top/a.zig",
                                                                   "tests/contract/top.txt"})),
                "tests/component/doubt_test.zig": closure(frozenset({"tests/component/doubt_test.zig"}), ("doubt",))},
        binary=closure(binary, unknown), new_tests=new_tests)


class SuiteSelectionTest(unittest.TestCase):
    def chosen(self, changes, graph=None, scope="packages") -> "ci_scope.Selection":
        layout = fixture_layout()
        self.assertEqual(ci_scope.classify([path for _, path in changes], layout=layout)[0], scope)
        return ci_scope.select(scope, changes, layout, graph=graph if graph is not None else fixture_graph())

    def test_a_test_no_changed_path_reaches_is_skipped(self) -> None:
        chosen = self.chosen([("M", "src/mid/a.zig")])
        self.assertEqual(chosen.skip_tests, ("tests/component/top_test.zig",))
        self.assertFalse(chosen.complete)
        self.assertEqual(self.chosen([("M", "tests/component/top_test.zig")], scope="tests").skip_tests,
                         ("tests/component/mid_test.zig",))

    def test_a_test_whose_closure_is_unknown_always_runs(self) -> None:
        self.assertNotIn("tests/component/doubt_test.zig", self.chosen([("M", "src/top/a.zig")]).skip_tests)

    def test_what_a_test_may_read_at_run_time_runs_every_test(self) -> None:
        for changes in ([("M", "src/mid/a.zig"), ("M", "src/mid/data.json")],
                        [("M", "src/mid/a.zig"), ("M", "tests/integration_suite.zig")],
                        [("M", "tests/component/fixture.txt")]):
            with self.subTest(changes=changes):
                scope = ci_scope.classify([path for _, path in changes], layout=fixture_layout())[0]
                self.assertEqual(self.chosen(changes, scope=scope).skip_tests, ())

    def test_another_suites_inputs_select_only_a_test_that_names_them(self) -> None:
        changes = [("M", "src/mid/a.zig"), ("M", "tests/cli_pty/metask_mock.py"), ("M", "tests/test_ids/removed.tsv")]
        self.assertEqual(self.chosen(changes).skip_tests, ("tests/component/top_test.zig",))
        self.assertEqual(self.chosen([("M", "src/mid/a.zig"), ("M", "tests/contract/top.txt")]).skip_tests, ())

    def test_an_inventory_edit_runs_the_tests_new_to_it(self) -> None:
        changes = [("M", "src/mid/a.zig"), ("M", "tests/integration_suite.zig")]
        listed = fixture_graph(new_tests=frozenset({"tests/component/top_test.zig"}))
        self.assertEqual(self.chosen(changes, listed).skip_tests, ())
        unchanged = fixture_graph(new_tests=frozenset())
        self.assertEqual(self.chosen(changes, unchanged).skip_tests, ("tests/component/top_test.zig",))
        self.assertEqual(self.chosen(changes).skip_tests, ())

    def test_documents_scripts_and_cli_pty_cases_beside_zig_keep_the_narrowing(self) -> None:
        changes = [("M", "src/mid/a.zig"), ("M", "doc/A.md"), ("M", "scripts/tests/test_x.py"), ("M", "tests/cli_pty/cases/a.py")]
        self.assertEqual(self.chosen(changes).skip_tests, ("tests/component/top_test.zig",))

    def test_without_closures_every_test_runs(self) -> None:
        chosen = ci_scope.select("packages", [("M", "src/mid/a.zig")], fixture_layout())
        self.assertEqual(chosen.skip_tests, ())

    def test_a_local_run_hands_the_skipped_files_to_the_runner(self) -> None:
        chosen = self.chosen([("M", "src/mid/a.zig")])
        seen = []
        with mock.patch.object(ci_scope.subprocess, "run",
                               side_effect=lambda command, **kw: seen.append(kw["env"]) or mock.Mock(returncode=0)), \
                mock.patch.dict(os.environ, {ci_scope.SKIP_FILES_ENV: "stale"}), redirect_stdout(io.StringIO()):
            self.assertEqual(ci_scope.run_local(ROOT, "packages", chosen, "zig"), 0)
            self.assertEqual(ci_scope.run_local(ROOT, "packages", ci_scope.replace(chosen, skip_tests=()), "zig"), 0)
        self.assertEqual(seen[0][ci_scope.SKIP_FILES_ENV], "tests/component/top_test.zig")
        self.assertNotIn(ci_scope.SKIP_FILES_ENV, seen[-1])


class PackageScopeMainTest(unittest.TestCase):
    """layers.zon, layer_baseline.zon and build.zig as committed in a fixture
    repository, through main() and through the replay of main's commits."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name)
        self.git("init", "-q")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("config", "user.name", "ci")
        (self.repo / ".gitignore").write_text("github-output\nsummary.md\n", encoding="utf-8")
        (self.repo / "release").mkdir()
        (self.repo / "README.md").write_text("readme\n", encoding="utf-8")
        (self.repo / "build.zig.zon").write_text('.{ .version = "1.2.3-dev" }\n', encoding="utf-8")
        (self.repo / "release/documents.json").write_text(json.dumps({
            "schema": "metacodes.release-documents/v1", "files": [
                {"source": "README.md", "destination": "share/doc/README.md"}]}), encoding="utf-8")
        (self.repo / "evals/plugin-v1").mkdir(parents=True)
        (self.repo / ci_scope.PROTOCOL).write_text(json.dumps({"implementation_paths": ["build.zig"]}), encoding="utf-8")
        (self.repo / ci_scope.LAYERS).write_text(FIXTURE_LAYERS, encoding="utf-8")
        (self.repo / ci_scope.LAYER_BASELINE).write_text(FIXTURE_BASELINE, encoding="utf-8")
        (self.repo / ci_scope.BUILD).write_text(FIXTURE_BUILD, encoding="utf-8")
        for path in ("src/mid/a.zig", "src/side/a.zig", "tests/cli_pty/cases/a.py"):
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text("x\n", encoding="utf-8")
        self.commit("base")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def git(self, *argv: str) -> str:
        return subprocess.run(["git", *argv], cwd=str(self.repo), check=True, capture_output=True, text=True).stdout

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)

    def edit(self, path: str) -> None:
        with open(self.repo / path, "a", encoding="utf-8") as handle:
            handle.write("y\n")

    def run_main(self, *argv: str) -> dict:
        out = self.repo / "github-output"
        out.write_text("", encoding="utf-8")
        with redirect_stdout(io.StringIO()):
            code = ci_scope.main([*argv, "--github-output", str(out), "--repo-root", str(self.repo),
                                  "--github-summary", str(self.repo / "summary.md")])
        self.assertEqual(code, 0)
        return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())

    def test_a_cleared_package_writes_its_closure_and_test_steps(self) -> None:
        self.edit("src/mid/a.zig")
        self.commit("mid (#7)")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual((got["scope"], got["packages"], got["package_tests"]), ("packages", "mid,top", "test:mid test:top"))
        self.assertEqual((got["suites"], got["units"], got["product"], got["complete"]),
                         ("true", "true", "true", "false"))
        summary = (self.repo / "summary.md").read_text(encoding="utf-8")
        self.assertIn("Packages: mid, top", summary)
        self.assertIn("| M | src/mid/a.zig | packages |", summary)

    def test_a_package_left_in_the_baseline_runs_in_full(self) -> None:
        self.edit("src/side/a.zig")
        self.commit("side")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual((got["scope"], got["package_tests"], got["complete"]), ("full", "", "true"))
        self.assertEqual(got["packages"], "low,mid,side,top")
        self.assertIn("side (1)", got["reason"])

    def test_the_rules_come_from_the_candidate(self) -> None:
        # The change that clears side's entry narrows its own run.
        (self.repo / ci_scope.LAYER_BASELINE).write_text(".{}\n", encoding="utf-8")
        (self.repo / ci_scope.BUILD).write_text(FIXTURE_BUILD + 'const s = b.step("test:side", "");\n', encoding="utf-8")
        self.commit("clear side")
        self.edit("src/side/a.zig")
        self.commit("side")
        self.assertEqual(self.run_main("--event", "pull_request", "--base", "HEAD^1")["scope"], "packages")
        self.assertEqual(self.run_main("--event", "pull_request", "--base", "HEAD~2")["scope"], "full")

    def test_a_migration_label_writes_the_full_scope_and_the_record(self) -> None:
        self.edit("src/mid/a.zig")
        self.commit("mid")
        record = self.repo / "record.json"
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1", "--labels", "migration,ci", "--record", str(record))
        self.assertEqual((got["scope"], got["complete"]), ("full", "true"))
        self.assertEqual(json.loads(record.read_text(encoding="utf-8"))["scope"], "full")
        narrowed = self.run_main("--event", "pull_request", "--base", "HEAD^1", "--labels", "", "--record", str(record))
        self.assertEqual(json.loads(record.read_text(encoding="utf-8")),
                         {"scope": "packages", "packages": ["mid", "top"], "reason": narrowed["reason"], "fast_path": False})
        self.run_main("--event", "pull_request", "--base", "HEAD^1", "--fast-path", "true", "--record", str(record))
        self.assertTrue(json.loads(record.read_text(encoding="utf-8"))["fast_path"])

    def test_core_changes_keep_offline_evaluation_without_a_provider_report(self) -> None:
        (self.repo / "packages/kernel/src").mkdir(parents=True)
        self.edit("packages/kernel/src/loop.zig")
        self.commit("loop")
        for event in ("pull_request", "merge_group"):
            got = self.run_main("--event", event, "--base", "HEAD^1")
            self.assertEqual(got["offline_eval"], "true")
            self.assertNotIn("model_eval", got)

    def test_the_nightly_report_reads_what_each_pull_request_recorded(self) -> None:
        self.edit("src/mid/a.zig")
        self.commit("mid (#7)")
        self.edit("src/side/a.zig")
        self.commit("side (#8)")
        (self.repo / "build.zig.zon").write_text('.{ .version = "1.2.4" }\n', encoding="utf-8")
        self.commit("release (#9)")
        mid, side, release = (self.git("rev-parse", rev).strip() for rev in ("HEAD~2", "HEAD^1", "HEAD"))

        def query(path):
            if "/commits/" in path:
                sha = path.split("/commits/")[1].split("/")[0]
                return [{"merged_at": "x", "merge_commit_sha": sha, "head": {"sha": "h" + sha[:8]}}]
            return {"workflow_runs": [{"id": 1, "created_at": "a"}, {"id": 2, "created_at": "b"}]}

        # side's newest run recorded nothing: an older run's record (with
        # other labels, say) is not its scope.
        records = {("h" + mid[:8], 2): {"scope": "packages", "packages": ["mid", "top"], "reason": "r"},
                   ("h" + side[:8], 1): {"scope": "docs", "packages": [], "reason": "old"},
                   ("h" + release[:8], 2): {"scope": "full", "packages": [], "reason": "r", "fast_path": True}}
        asked = []

        def download(repository, run_id):
            asked.append(run_id)
            return records.get((asked_head[0], run_id))

        asked_head = [""]

        def tracking_query(path):
            if "head_sha=" in path:
                asked_head[0] = path.split("head_sha=")[1].split("&")[0]
            return query(path)

        rows = ci_scope.merged(self.repo, [release, side, mid], "o/r", tracking_query, download)
        self.assertEqual([(scope, packages) for _, _, scope, packages, _ in rows],
                         [("fast-path", ()), ("unknown", ()), ("packages", ("mid", "top"))])
        self.assertEqual(asked, [2, 2, 2])
        report = ci_scope.replay_report(rows, "Merged")
        self.assertIn("| unknown | 1 | 33% |", report)
        self.assertIn("| fast-path | 1 | 33% |", report)
        self.assertIn("| #8 | unknown | - |", report)
        self.assertIn("reused from the base", report)

    def test_replay_keeps_a_documentation_only_protocol_edit_in_docs(self) -> None:
        (self.repo / "doc").mkdir()
        (self.repo / "doc/A.md").write_text("a\n", encoding="utf-8")
        (self.repo / ci_scope.PROTOCOL).write_text(json.dumps({"implementation_paths": ["build.zig", "doc/A.md"]}),
                                                   encoding="utf-8")
        self.commit("pin a document")
        self.git("mv", "doc/A.md", "doc/B.md")
        (self.repo / ci_scope.PROTOCOL).write_text(json.dumps({"implementation_paths": ["build.zig", "doc/B.md"]}),
                                                   encoding="utf-8")
        self.commit("move it")
        rows = ci_scope.replay(self.repo, [self.git("rev-parse", "HEAD").strip()], None, False)
        self.assertEqual(rows[0][2], "docs")

    def test_a_local_run_diffs_the_working_tree_against_the_merge_base(self) -> None:
        self.git("branch", "main-copy")
        self.edit("tests/cli_pty/cases/a.py")
        (self.repo / "tests/cli_pty/cases/b.py").write_text("new\n", encoding="utf-8")
        got = self.run_main("--event", "local", "--base", "main-copy", "--candidate", "")
        self.assertEqual((got["scope"], got["product"], got["units"]), ("tests", "true", "true"))
        summary = (self.repo / "summary.md").read_text(encoding="utf-8")
        self.assertIn("| A | tests/cli&#95;pty/cases/b.py | tests |", summary)
        self.assertIn("| CLI PTY (Linux) | Run |", summary)
        self.assertIn("| CLI PTY (Windows) | Run |", summary)

    def test_replay_reports_each_merge_with_its_scope(self) -> None:
        self.edit("src/mid/a.zig")
        self.commit("mid (#7)")
        self.edit("src/side/a.zig")
        self.commit("side (#8)")
        rows = ci_scope.replay(self.repo, [self.git("rev-parse", rev).strip() for rev in ("HEAD", "HEAD^1")], None, False)
        self.assertEqual([(scope, packages) for _, _, scope, packages, _ in rows],
                         [("full", ()), ("packages", ("mid", "top"))])
        report = ci_scope.replay_report(rows, "Scopes")
        self.assertIn("| packages | 1 | 50% |", report)
        self.assertIn("| #8 | full | - |", report)
        self.assertIn("| #7 | packages | mid, top |", report)
        cleared = ci_scope.replay(self.repo, [self.git("rev-parse", "HEAD").strip()], "HEAD", True)
        self.assertEqual(cleared[0][2:4], ("packages", ("side",)))

    def write_suite(self) -> None:
        files = {
            "tests/integration_suite.zig": 'test {\n    _ = @import("component/mid_test.zig");\n'
                                           '    _ = @import("component/side_test.zig");\n}\n',
            "tests/component/mid_test.zig": 'const a = @import("../../src/mid/a.zig");\ntest { _ = a; }\n',
            "tests/component/side_test.zig": 'const a = @import("../../src/side/a.zig");\ntest { _ = a; }\n',
            "src/mid/a.zig": "pub const x = 1;\n",
            "src/top/b.zig": "pub const x = 1;\n",
        }
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text, encoding="utf-8")
        self.commit("suite")

    def test_the_skipped_suite_tests_are_an_output(self) -> None:
        self.write_suite()
        self.edit("src/mid/a.zig")
        self.commit("mid")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual((got["scope"], got["skip_tests"], got["complete"]),
                         ("packages", "tests/component/side_test.zig", "false"))
        self.assertIn("cannot reach (skipped) | 1 |", (self.repo / "summary.md").read_text(encoding="utf-8"))
        self.edit("src/top/b.zig")
        self.commit("top")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual(got["skip_tests"], "tests/component/mid_test.zig,tests/component/side_test.zig")

    def test_a_test_added_to_the_inventory_runs_and_the_others_narrow(self) -> None:
        self.write_suite()
        (self.repo / "tests/component/top_test.zig").write_text('const b = @import("../../src/top/b.zig");\ntest { _ = b; }\n',
                                                                 encoding="utf-8")
        self.commit("top test file")
        suite = self.repo / "tests/integration_suite.zig"
        suite.write_text(suite.read_text(encoding="utf-8").replace("}\n", '    _ = @import("component/top_test.zig");\n}\n'),
                         encoding="utf-8")
        self.edit("src/mid/a.zig")
        self.commit("list top test")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual(got["skip_tests"], "tests/component/side_test.zig")
        suite.write_text("pub const std_options = .{};\n" + suite.read_text(encoding="utf-8"), encoding="utf-8")
        self.commit("options")
        self.assertEqual(self.run_main("--event", "pull_request", "--base", "HEAD^1")["skip_tests"], "")

    def test_replay_counts_the_suite_tests_each_commit_runs(self) -> None:
        self.write_suite()
        self.edit("src/mid/a.zig")
        self.commit("mid (#9)")
        head = [self.git("rev-parse", "HEAD").strip()]
        narrowed = ci_scope.replay_tests(self.repo, head, None, True)
        whole = ci_scope.replay_tests(self.repo, head, None, False)
        self.assertEqual([(row.scope, row.suite_tests, row.suite_total) for row in narrowed], [("packages", 1, 2)])
        self.assertEqual([(row.suite_tests, row.suite_total) for row in whole], [(2, 2)])
        report = ci_scope.replay_tests_report(narrowed, "Tests")
        self.assertIn("| Component and integration test files | 1 of 2 (50%) |", report)
        self.assertIn("| #9 | packages | 1/2 |", report)

    def test_replay_preserves_pre_split_bench_classification(self) -> None:
        self.write_suite()
        (self.repo / "tests/cli_pty/cases/test_sample.py").write_text("def test_x(b): pass\n", encoding="utf-8")
        self.commit("add cli pty case")
        (self.repo / "bench/harbor/store/ingest.py").parent.mkdir(parents=True, exist_ok=True)
        (self.repo / "bench/harbor/store/ingest.py").write_text("x = 1\n", encoding="utf-8")
        self.commit("bench only (#1372)")
        bench_only = self.git("rev-parse", "HEAD").strip()
        (self.repo / "bench/harbor/store/ingest.py").write_text("x = 2\n", encoding="utf-8")
        self.edit("README.md")
        self.commit("bench and docs (#1373)")
        bench_docs = self.git("rev-parse", "HEAD").strip()

        rows = ci_scope.replay(self.repo, [bench_only, bench_docs], None, False)
        self.assertEqual([scope for _, _, scope, _, _ in rows], ["bench", "bench"])
        replayed = ci_scope.replay_tests(self.repo, [bench_only, bench_docs], None, True)
        self.assertEqual(
            [(row.scope, row.suite_tests, row.suite_total) for row in replayed],
            [("bench", 0, 2), ("bench", 0, 2)],
        )
        live = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual(live["scope"], "full")


def yaml_load(path: Path):
    try:
        import yaml
    except ImportError:  # requirements-dev.txt
        raise unittest.SkipTest("PyYAML is not installed")
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def load_workflow():
    return yaml_load(WORKFLOW)


def step_label(step: dict) -> str:
    return step.get("name") or step.get("uses", "")


def gate_step_selected(step: dict, leg: dict, os_name: str, **env: str) -> bool:
    values = {"runner.os": os_name}
    values.update({f"matrix.{key}": value for key, value in leg.items()})
    values.update({f"env.{key}": value for key, value in env.items()})
    condition = re.sub(r"\b(?:env|matrix|runner)\.\w+|\bsteps\.[\w.-]+",
                       lambda match: repr(values.get(match.group(), False)), step.get("if", "True"))
    return bool(eval(condition.replace("&&", " and ").replace("||", " or "),
                     {"__builtins__": {}, "failure": lambda: False, "always": lambda: True}, {}))


def runner_selected(expression: str, values: dict) -> str:
    body = re.fullmatch(r"\$\{\{ (.*) \}\}", expression).group(1)
    condition = re.sub(r"\b(?:needs\.[\w-]+\.outputs|matrix)\.\w+",
                       lambda match: repr(values.get(match.group(), "" if match.group().startswith("needs.") else None)), body)
    condition = re.sub(r"!(?!=)", " not ", condition)
    return eval(condition.replace("&&", " and ").replace("||", " or "), {"__builtins__": {}}, {})


def job_env(spec: dict, row: dict, outputs: dict, fast: str = "") -> dict:
    values = {f"needs.scope.outputs.{key}": value for key, value in outputs.items()}
    values.update({f"matrix.{key}": value for key, value in row.items()})
    values["needs.release-fast-path.outputs.fast"] = fast
    env = {}
    for name, value in spec.get("env", {}).items():
        if str(value).startswith("${{"):
            value = runner_selected(value, values)
        env[name] = "" if value is None else str(value).lower() if isinstance(value, bool) else str(value)
    return env


def selected_steps(spec: dict, row: dict, os_name: str, outputs: dict, fast: str = "") -> set:
    env = job_env(spec, row, outputs, fast)
    env.setdefault("FAST_PATH", env.get("RELEASE_FAST_PATH", ""))
    return {step_label(step) for step in spec["steps"] if gate_step_selected(step, row, os_name, **env)}


class WorkflowTest(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = load_workflow()
        self.jobs = self.workflow["jobs"]

    def test_the_merge_queue_runs_the_workflow(self) -> None:
        triggers = self.workflow.get("on", self.workflow.get(True))  # YAML 1.1 reads `on` as true
        self.assertIn("merge_group", triggers)
        self.assertIn("pull_request", triggers)
        self.assertNotIn("push", triggers)  # no duplicate full run after merging

    def test_extended_architectures_are_release_only_and_block_publishing(self) -> None:
        import yaml
        release = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())
        targets = release["jobs"]["build-posix"]["strategy"]["matrix"]["include"]
        self.assertTrue(any(t["zig_target"] == "x86_64-macos" and t["runner"] == "macos-15-intel" for t in targets))
        self.assertTrue(any(t["zig_target"] == "aarch64-linux-gnu" and t["runner"] == "ubuntu-24.04-arm" for t in targets))
        self.assertNotIn("cross", {t["leg"] for t in self.jobs["gates-linux"]["strategy"]["matrix"]["include"]})
        baseline = next(s for s in self.jobs["gates-macos"]["steps"] if s.get("name") == "macOS release executables need no more than their targets")
        self.assertNotIn("x86_64-macos", baseline["run"])
        self.assertIn("aarch64-macos.13.0", baseline["run"])
        arm = release["jobs"]["windows-arm-cross"]
        self.assertEqual(arm["strategy"]["matrix"]["target"], ["aarch64-windows-gnu", "aarch64-windows-msvc"])
        self.assertIn("agentcore:sdk-check", arm["steps"][-1]["run"])
        self.assertIn("windows-arm-cross", release["jobs"]["publish"]["needs"])
        self.assertTrue(any("tinykg:stage -Dtarget=aarch64-linux-musl" in s.get("run", "")
                            for s in release["jobs"]["build-posix"]["steps"]))

    def test_full_evidence_requires_all_suites_and_excludes_scope_fast_paths(self) -> None:
        job = self.jobs["full-pr-evidence"]
        # macOS and Windows through their result jobs: a pool job or the hosted legs.
        self.assertEqual(set(job["needs"]), {"release-fast-path", "scope", "gates-linux-result", "gates-macos-result",
                                            "gates-windows-result", "cli-pty", "cli-pty-windows", "sdk-bindings",
                                            "sdk-bindings-linux-result", "sdk-bindings-macos-result", "tui-rs-linux"})
        self.assertIn(f"length == {len(job['needs'])} and", job["steps"][0]["run"])
        self.assertIn("needs.scope.outputs.scope == 'full'", job["if"])
        self.assertIn("needs.release-fast-path.outputs.fast == 'false'", job["if"])
        self.assertIn("github.event_name == 'pull_request'", job["if"])
        self.assertIn('.result == "success"', job["steps"][0]["run"])
        self.assertIn("ci_evidence.py", job["steps"][2]["run"])

    def test_a_macos_leg_reports_from_linux_only_when_it_would_just_check_out(self) -> None:
        job = self.jobs["gates-macos"]
        scopes = {
            "docs": ci_scope.scope_outputs("docs", ci_scope.select("docs")),
            "tui": self.selected([("M", RustTuiTest.RUST)]),
            "script": self.selected([("M", UNBUILT_SCRIPT_SUITE)]),
            "full": ci_scope.scope_outputs("full", ci_scope.select("full")),
            "failed": {},
        }
        linux = set()
        for (name, outputs), fast in itertools.product(scopes.items(), ("", "true")):
            values = {f"needs.scope.outputs.{key}": value for key, value in outputs.items()}
            values["needs.release-fast-path.outputs.fast"] = fast
            for row in job["strategy"]["matrix"]["include"]:
                with self.subTest(scope=name, fast=fast, leg=row["leg"]):
                    runner = runner_selected(job["runs-on"], {**values, **{f"matrix.{k}": v for k, v in row.items()}})
                    if runner == "macos-latest":
                        continue
                    self.assertEqual(runner, "ubuntu-latest")
                    linux.add((name, fast, row["leg"]))
                    for os_name in ("macOS", "Linux"):
                        self.assertEqual(selected_steps(job, row, os_name, outputs, fast), ECHO_STEPS)
        self.assertIn(("docs", "", "product"), linux)
        self.assertIn(("docs", "", "release"), linux)
        self.assertIn(("full", "true", "product"), linux)
        self.assertEqual({key[0] for key in linux if key[2] == "units-checks"}, {"docs", "tui"})
        self.assertIn(("script", "", "product"), linux)
        self.assertFalse({key for key in linux if key[0] in ("full", "failed") and not key[1]})

    def test_the_sdk_macos_row_reports_from_linux_only_when_it_runs_nothing(self) -> None:
        for job in (self.jobs["sdk-bindings"], self.jobs["sdk-bindings-macos"]):
            for step in job["steps"]:
                if step.get("name") != "Change scope":
                    self.assertIn("env.SDK != 'false'", step.get("if", ""), step.get("name") or step.get("uses"))
            for row in job["strategy"]["matrix"]["include"]:
                for sdk, expected in (("false", "ubuntu-latest"), ("true", row["runner"]), ("", row["runner"])):
                    with self.subTest(os=row["os"], sdk=sdk):
                        values = {"needs.scope.outputs.sdk": sdk, **{f"matrix.{k}": v for k, v in row.items()}}
                        self.assertEqual(runner_selected(job["runs-on"], values), expected)

    def test_every_leg_reads_its_scope(self) -> None:
        for job, var in LEG_JOBS:
            with self.subTest(job=job):
                spec = self.jobs[job]
                # The macOS and Windows jobs also wait for where they run (test_ci_pool_plan.py).
                self.assertLessEqual({"release-fast-path", "scope"}, set(spec["needs"]))
                self.assertTrue(spec["if"].startswith("${{ !cancelled()"), spec["if"])
                if var != "SUITES":
                    self.assertEqual(spec["env"][var], "${{ needs.scope.outputs.%s }}" % var.lower())

    def selected(self, changes: list) -> dict:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        scope, _ = ci_scope.classify([path for _, path in changes], layout=layout)
        return ci_scope.scope_outputs(scope, ci_scope.select(scope, changes, layout))

    def legs_with_work(self, outputs: dict, fast: str = "") -> set:
        active = set()
        for job, os_name, _ in GATE_JOBS:
            for row in self.jobs[job]["strategy"]["matrix"]["include"]:
                steps = selected_steps(self.jobs[job], row, os_name, outputs, fast)
                if "Install pinned elan" in steps:
                    active.add((job, row["leg"]))
                else:
                    self.assertFalse({step for step in steps if "suite" in step.lower() or "gate" in step.lower()}
                                     - DOC_STEPS, (job, row["leg"]))
        return active

    def test_a_leg_sets_up_only_when_one_of_its_suites_is_selected(self) -> None:
        every = {(job, row["leg"]) for job, _, _ in GATE_JOBS
                 for row in self.jobs[job]["strategy"]["matrix"]["include"]}
        linux_checks = ("gates-linux", "checks")
        full = ci_scope.scope_outputs("full", ci_scope.select("full"))
        cases = {
            "full": (full, every),
            "failed": ({}, every),
            "docs": (ci_scope.scope_outputs("docs", ci_scope.select("docs")), set()),
            "tui": (self.selected([("M", RustTuiTest.RUST)]), {linux_checks}),
            "tui text": (self.selected([("M", "apps/cli/tui-rs/l10n/en.json")]), {linux_checks, ("gates-linux", "units")}),
            "script": (self.selected([("M", UNBUILT_SCRIPT_SUITE)]),
                       {linux_checks, ("gates-macos", "units-checks"), ("gates-macos-vm", "all")}),
            "agentcore": (self.selected([("M", "packages/agentcore/abi_v1.zig")]), every - {("gates-linux", "core")}),
            "no release": ({**full, "release": "false"}, every - {(job, "release") for job, _, _ in GATE_JOBS}),
            "packages without cli": (
                {**full, "package_tests": "test:mid", "integration": "false", "product": "false", "release": "false"},
                {linux_checks, ("gates-linux", "units"), ("gates-macos", "units-checks"), ("gates-macos-vm", "all"),
                 ("windows-gates", "units"), ("windows-gates-vm", "all")}),
        }
        for name, (outputs, expected) in cases.items():
            with self.subTest(change=name):
                self.assertEqual(self.legs_with_work(outputs), expected)

    def test_an_idle_leg_skips_every_step_but_the_linux_checks(self) -> None:
        for name, changes in (("tui", [("M", RustTuiTest.RUST)]), ("docs", [("M", "doc/API.md")])):
            outputs = self.selected(changes)
            for job, os_name, _ in GATE_JOBS:
                if job.endswith("-vm"):
                    continue
                for row in self.jobs[job]["strategy"]["matrix"]["include"]:
                    if (job, row["leg"]) == ("gates-linux", "checks"):
                        continue
                    with self.subTest(change=name, job=job, leg=row["leg"]):
                        self.assertEqual(selected_steps(self.jobs[job], row, os_name, outputs), ECHO_STEPS)

    def test_the_linux_checks_leg_keeps_its_checks_on_a_rust_tui_change(self) -> None:
        steps = selected_steps(self.jobs["gates-linux"], {"leg": "checks", "checks": True}, "Linux",
                               self.selected([("M", RustTuiTest.RUST)]))
        self.assertLessEqual({CHECKOUT, "Source-level guards", "Version state gate and release rehearsal", "Lint",
                              "Contract snapshots", "Repository coverage audit", "Documentation link check",
                              "Documentation fact check", "Gate manifest unit tests", "Change scope unit tests",
                              "Third-party notices unit tests", "Diff whitespace check"}, steps)

    def test_the_script_reads_each_gate_job_environment_as_github_does(self) -> None:
        jobs = ci_scope.workflow_jobs(WORKFLOW.read_text(encoding="utf-8"))
        scopes = [ci_scope.scope_outputs(scope, ci_scope.select(scope)) for scope in ("full", "docs", "eval")]
        scopes += [self.selected([("M", path)]) for path in (RustTuiTest.RUST, "apps/cli/tui-rs/l10n/en.json",
                                                            UNBUILT_SCRIPT_SUITE, "packages/agentcore/abi_v1.zig")]
        for job, _, _ in GATE_JOBS:
            parsed = dict(ci_scope.scope_env(ci_scope.job_header(jobs[job])))
            for row in self.jobs[job]["strategy"]["matrix"]["include"]:
                for outputs in scopes:
                    expected = job_env(self.jobs[job], row, outputs)
                    for name in ("SUITES", "UNITS", "PRODUCT", "RELEASE", "PACKAGE_TESTS"):
                        with self.subTest(job=job, leg=row["leg"], env=name):
                            self.assertEqual(ci_scope.scope_env_value(
                                parsed[name], lambda key: row.get(key, False), outputs), expected[name])

    def test_no_suite_is_selected_off_linux_without_platform_gates(self) -> None:
        for changes in ([("M", RustTuiTest.RUST)], [("M", "apps/cli/tui-rs/l10n/en.json")], [("M", "doc/API.md")]):
            outputs = self.selected(changes)
            with self.subTest(changes=changes):
                self.assertEqual(outputs["platform_gates"], "false")
                self.assertEqual({outputs[name] for name in ("sdk", "integration", "product", "release")}, {"false"})
        for changes in ([("M", UNBUILT_SCRIPT_SUITE)], [("M", "tests/component/auth_test.zig")],
                        [("M", "apps/cli/src/main.zig")], [("M", "scripts/eval/run.py")],
                        [("M", "apps/cli/tui-rs/l10n/en.json"), ("M", "apps/cli/src/main.zig")]):
            with self.subTest(changes=changes):
                self.assertEqual(self.selected(changes)["platform_gates"], "true")
        for leg in (*ci_scope.GATE_LEGS, "sdk"):
            with self.subTest(requirement=leg):
                chosen = ci_scope.with_requirement(ci_scope.select("docs"), frozenset({leg}))
                self.assertTrue(chosen.platform_gates)
        self.assertEqual(self.jobs["scope"]["outputs"]["platform_gates"], "${{ steps.decide.outputs.platform_gates }}")

    def test_only_the_documentation_checks_run_on_a_docs_change(self) -> None:
        running = set()
        job = self.jobs["gates-linux"]
        for leg in job["strategy"]["matrix"]["include"]:
            for step in job["steps"]:
                if gate_step_selected(step, leg, "Linux", FAST_PATH="false", SUITES="false",
                                      POOL_JOB="false", WARM_CACHE="false", RELEASE_DOCS="true",
                                      DOC_REFERENCES="true"):
                    running.add(step_label(step))
                if step_label(step) not in DOC_STEPS:
                    self.assertIn("env.FAST_PATH != 'true'", step.get("if", ""), step_label(step))
        zig = next(s for s in job["steps"] if s.get("uses", "").startswith("mlugg/setup-zig@"))
        self.assertEqual(running, (DOC_STEPS - {"Stand down if the hosted legs took over"}) |
                         {step_label(zig), "Restore the Zig cache main saved"})

    def test_posix_rehearsal_selection_preserves_checks_and_skips_inactive_release_legs(self) -> None:
        for job, os_name, _ in GATE_JOBS:
            if os_name == "Windows":
                continue
            spec = self.jobs[job]
            steps = [s for s in spec["steps"] if step_label(s) == "Version state gate and release rehearsal"]
            self.assertEqual(len(steps), 1)
            for leg in spec["strategy"]["matrix"]["include"]:
                for fast, suites, release in (("false", "true", "true"), ("true", "true", "true"),
                                              ("false", "false", "true"), ("false", "true", "false")):
                    with self.subTest(job=job, leg=leg["leg"], fast=fast, suites=suites, release=release):
                        expected = leg.get("checks", False) or (leg.get("release", False) and
                                    fast != "true" and suites != "false" and release != "false")
                        self.assertEqual(gate_step_selected(steps[0], leg, os_name, FAST_PATH=fast,
                                                           SUITES=suites, RELEASE=release), expected)

    def test_every_release_leg_rehearses_before_verifying_and_archiving(self) -> None:
        for job, os_name, _ in GATE_JOBS:
            spec = self.jobs[job]
            for leg in spec["strategy"]["matrix"]["include"]:
                with self.subTest(job=job, leg=leg["leg"]):
                    selected = [s for s in spec["steps"] if gate_step_selected(
                        s, leg, os_name, FAST_PATH="false", SUITES="true", RELEASE="true")]
                    labels = [step_label(s) for s in selected]
                    for name in ("Release layout prefix", "Release archive is reproducible"):
                        self.assertEqual(name in labels, leg.get("release", False))
                        if name in labels:
                            self.assertIn("Version state gate and release rehearsal", labels)
                            rehearsal = labels.index("Version state gate and release rehearsal")
                            self.assertLess(rehearsal, labels.index(name))
                            run = selected[rehearsal]["run"]
                            if os_name != "Windows":
                                run = run[run.index('if [ "$FAST_PATH" = "true" ]; then'):]
                            else:
                                run = run.splitlines()[-1]
                            stub = 'python() { printf "%s\\n" "$*"; }; python3() { python "$@"; };\n'
                            proc = subprocess.run([*BASH, stub + run], env=dict(os.environ, FAST_PATH="false"),
                                                  capture_output=True, text=True)
                            self.assertEqual(proc.returncode, 0, proc.stderr)
                            self.assertEqual(proc.stdout.strip(), "scripts/check_version_state.py --rehearse")
                            if os_name != "Windows":
                                proc = subprocess.run([*BASH, stub + run], env=dict(os.environ, FAST_PATH="true"),
                                                      capture_output=True, text=True)
                                self.assertEqual(proc.returncode, 0, proc.stderr)
                                self.assertEqual(proc.stdout.strip(), "scripts/check_version_state.py")

    def release_layout_builds(self, jobs: dict) -> list:
        found = []
        for job, spec in jobs.items():
            for step in spec.get("steps", []):
                for command in re.split(r"&&|\|\||\n", step.get("run", "")):
                    if re.search(r"\bzig build release:(?:verify|archive|sums) ", command) and "-Drelease-layout=true" in command:
                        found.append((job, step_label(step), command.strip()))
        return found

    def without_interface(self, jobs: dict) -> list:
        return [build for build in self.release_layout_builds(jobs)
                if not {"$TUI_OPTIONS", "%TUI_OPTIONS%"} & set(build[2].split())]

    def test_every_release_layout_build_embeds_the_interface(self) -> None:
        release = yaml_load(RELEASE_WORKFLOW)["jobs"]
        for name, jobs, owners in (("ci.yml", self.jobs, {job for job, _, _ in GATE_JOBS}),
                                   ("release.yml", release, {"build-posix", "build-windows"})):
            with self.subTest(workflow=name):
                self.assertEqual({job for job, _, _ in self.release_layout_builds(jobs)}, owners)
                self.assertEqual(self.without_interface(jobs), [])
                bare = json.loads(json.dumps(jobs).replace("$TUI_OPTIONS ", "").replace("%TUI_OPTIONS% ", ""))
                self.assertEqual(len(self.without_interface(bare)), len(self.release_layout_builds(jobs)))

    def test_a_stable_version_takes_every_release_step_with_the_interface(self) -> None:
        for job, os_name, _ in GATE_JOBS:
            spec = self.jobs[job]
            for leg in spec["strategy"]["matrix"]["include"]:
                if not leg.get("release"):
                    continue
                with self.subTest(job=job, leg=leg["leg"]):
                    steps = [s for s in spec["steps"] if gate_step_selected(
                        s, leg, os_name, FAST_PATH="false", SUITES="true", RELEASE="true")]
                    labels = [step_label(s) for s in steps]
                    layout = labels.index("Release layout prefix")
                    self.assertIn("scripts/check_version_state.py --rehearse",
                                  steps[labels.index("Version state gate and release rehearsal")]["run"])
                    self.assertLess(labels.index("Version state gate and release rehearsal"), layout)
                    exports = [i for i, s in enumerate(steps) if "TUI_OPTIONS=-Dtui-lib=" in s.get("run", "")]
                    self.assertEqual(len(exports), 1)
                    self.assertIn("-Dtui-notices=", steps[exports[0]]["run"])
                    self.assertLess(labels.index("Create a private temporary directory for release verification"), exports[0])
                    self.assertLess(exports[0], layout)
                    uses = [i for i, s in enumerate(steps) if "-Drelease-layout=true" in s.get("run", "")]
                    self.assertEqual(uses[0], layout)
                    for i in uses:
                        self.assertRegex(steps[i]["run"], r"[$%]TUI_OPTIONS\b")
                    source = "Build the Rust terminal interface" if os_name in ("Linux", "macOS") else "Fetch the Rust terminal interface"
                    for i in {labels.index(source), exports[0], layout}:
                        self.assertNotIn("continue-on-error", steps[i])
                        self.assertEqual(steps[i]["if"].removeprefix(f"runner.os == '{os_name}' && "), steps[layout]["if"])
                    if os_name == "Windows":
                        self.assertEqual(steps[labels.index(source)]["env"], {
                            "GH_TOKEN": "${{ github.token }}", "TUI_JOB": f"Release interface ({os_name})",
                            "TUI_ARTIFACT": f"release-tui-{os_name}"})

    def test_the_gates_build_the_interface_the_release_ships(self) -> None:
        release = yaml_load(RELEASE_WORKFLOW)
        self.assertEqual(self.workflow["env"]["TUI_RUST_TOOLCHAIN"], release["env"]["TUI_RUST_TOOLCHAIN"])
        script = "apps/cli/tui-rs/scripts/release-build.sh --staticlib "
        shipped = {(row["rust_target"], row["cli_target"]) for row in release["jobs"]["build-posix"]["strategy"]["matrix"]["include"]}
        windows = next(s["run"] for s in release["jobs"]["tui-windows"]["steps"] if script in s.get("run", ""))
        shipped.add(tuple(windows.split(script)[1].split()[:2]))
        job = self.jobs["release-tui"]
        rows = {row["os"]: row for row in job["strategy"]["matrix"]["include"]}
        built = {(row["rust_target"], row["cli_target"]) for row in rows.values()}
        for step in self.jobs["gates-linux"]["steps"]:
            if script in step.get("run", ""):
                built.add(tuple(step["run"].split(script)[1].split()[:2]))
        self.assertEqual(built, {("x86_64-unknown-linux-gnu", "x86_64-linux-gnu.2.31"),
                                 ("aarch64-apple-darwin", "aarch64-macos.13.0"),
                                 ("x86_64-pc-windows-gnu", "x86_64-windows-gnu")})
        self.assertLessEqual(built, shipped)
        self.assertEqual(set(rows), {"Windows"})
        self.assertEqual(job["name"], "Release interface (${{ matrix.os }})")
        self.assertEqual(job["needs"], ["release-fast-path", "scope"])
        self.assertEqual(job["if"], "${{ !cancelled() && needs.release-fast-path.outputs.fast != 'true' "
                                    "&& needs.scope.outputs.suites != 'false' && needs.scope.outputs.release != 'false' }}")
        self.assertIn(script + '"$RUST_TARGET" "$CLI_TARGET"', job["steps"][-2]["run"])
        upload = job["steps"][-1]["with"]
        self.assertEqual((upload["name"], upload["if-no-files-found"], upload["overwrite"]),
                         ("release-tui-${{ matrix.os }}", "error", True))
        for mac_job in ("gates-macos", "gates-macos-vm"):
            names = [s.get("name") for s in self.jobs[mac_job]["steps"]]
            self.assertNotIn("Fetch the Rust terminal interface", names)
            self.assertTrue(any(
                s.get("name") == "Build the Rust terminal interface" and "runner.os == 'macOS'" in s.get("if", "")
                for s in self.jobs[mac_job]["steps"]
            ))

    @unittest.skipIf(os.name == "nt", "a shell function stands in for gh")
    def test_a_release_leg_fails_when_its_interface_was_not_built_or_fetched(self) -> None:
        stub = ('sleep() { :; }\n'
                'gh() {\n'
                '  if [ "$1" = api ]; then\n'
                '    state=$(head -n 1 "$STATES"); sed 1d "$STATES" > "$STATES.next"; mv "$STATES.next" "$STATES"\n'
                '    if [ "$state" = error ]; then return 1; fi\n'
                '    printf "%s\\n" "$state"; return 0\n'
                '  fi\n'
                '  echo download >> "$STATES.downloads"\n'
                '  mkdir -p "$RELEASE_WORK_DIR/tui"\n'
                '  for file in $FILES; do echo built > "$RELEASE_WORK_DIR/tui/$file"; done\n'
                '  [ -n "$FILES" ]\n'
                '}\n')
        both = "libmetacodes_tui.a metacodes-tui-NOTICES.md"
        for job in ("windows-gates",):
            step = next(s for s in self.jobs[job]["steps"] if s.get("name") == "Fetch the Rust terminal interface")
            for states, files, passes, downloads in (
                    (["success"], both, True, 1),
                    (["", "queued", "error", "in_progress", "success"], both, True, 1),
                    (["failure"], both, False, 0), (["cancelled"], both, False, 0), (["skipped"], both, False, 0),
                    (["in_progress", "timed_out"], both, False, 0),
                    (["success"], "", False, 3), (["success"], "libmetacodes_tui.a", False, 1)):
                with self.subTest(job=job, states=states, files=files), tempfile.TemporaryDirectory() as directory:
                    root = Path(directory)
                    (root / "states").write_text("\n".join(states) + "\n", encoding="utf-8")
                    env = dict(os.environ, STATES=str(root / "states"), FILES=files, RELEASE_WORK_DIR=str(root / "work"),
                               GITHUB_ENV=str(root / "env"), GITHUB_REPOSITORY="o/r", GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1",
                               TUI_JOB=step["env"]["TUI_JOB"], TUI_ARTIFACT=step["env"]["TUI_ARTIFACT"])
                    proc = subprocess.run([*BASH, stub + step["run"]], env=env, capture_output=True, text=True, timeout=60)
                    self.assertEqual(proc.returncode == 0, passes, proc.stdout + proc.stderr)
                    log = root / "states.downloads"
                    self.assertEqual(len(log.read_text(encoding="utf-8").splitlines()) if log.exists() else 0, downloads)
                    exported = (root / "env").read_text(encoding="utf-8") if (root / "env").exists() else ""
                    self.assertFalse("TUI_OPTIONS=-Dtui-lib=" in exported)

    @unittest.skipIf(os.name == "nt", "a POSIX shell runs the macOS release interface build")
    def test_macos_release_interface_step_bootstraps_rustup_only_when_needed(self) -> None:
        step = next(
            s for s in self.jobs["gates-macos-vm"]["steps"]
            if s.get("name") == "Build the Rust terminal interface" and "runner.os == 'macOS'" in s.get("if", "")
        )
        scenarios = (
            ("preinstalled", True, True, True, False),
            ("rustup_only", True, False, False, False),
            ("missing_target", True, True, False, False),
            ("homebrew_keg", True, True, True, True),
            ("missing_rustup", False, False, False, False),
        )
        for label, has_rustup, has_toolchain, has_target, via_brew in scenarios:
            with self.subTest(scenario=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                fake_bin = root / "bin"
                fake_home = root / "home"
                brew_rustup_bin = root / "brew-rustup/bin"
                toolchain_bin = root / "toolchain/bin"
                fake_bin.mkdir()
                fake_home.mkdir()
                toolchain_bin.mkdir(parents=True)
                (fake_bin / "cargo").write_text("#!/bin/sh\necho wrong-cargo\n", encoding="utf-8")
                (fake_bin / "cargo").chmod(0o755)
                (toolchain_bin / "cargo").write_text("#!/bin/sh\necho pinned-cargo\n", encoding="utf-8")
                (toolchain_bin / "cargo").chmod(0o755)
                log = root / "calls.log"
                repo = root / "repo"
                script = repo / "apps/cli/tui-rs/scripts/release-build.sh"
                script.parent.mkdir(parents=True)
                script.write_text(
                    "#!/bin/sh\n"
                    "printf 'release-build %s %s %s %s\\n' \"$1\" \"$2\" \"$3\" \"$4\" >> \"$LOG\"\n"
                    "printf 'env toolchain=%s work=%s cargo=%s\\n' \"$RUSTUP_TOOLCHAIN\" \"$METACODES_TUI_WORK\" \"$(command -v cargo)\" >> \"$LOG\"\n"
                    "mkdir -p \"$4\"\n"
                    "echo lib > \"$4/libmetacodes_tui.a\"\n"
                    "echo notices > \"$4/metacodes-tui-NOTICES.md\"\n",
                    encoding="utf-8",
                )
                script.chmod(0o755)
                rustup_stub = (
                    "#!/bin/sh\n"
                    "printf 'rustup %s\\n' \"$*\" >> \"$LOG\"\n"
                    "if [ \"$1\" = which ]; then\n"
                    "  [ -f \"$STATE_DIR/toolchain\" ] || exit 1\n"
                    "  printf '%s/cargo\\n' \"$TOOLCHAIN_BIN\"\n"
                    "  exit 0\n"
                    "fi\n"
                    "if [ \"$1\" = target ]; then\n"
                    "  [ -f \"$STATE_DIR/target\" ] && echo aarch64-apple-darwin\n"
                    "  exit 0\n"
                    "fi\n"
                    "if [ \"$1\" = toolchain ]; then\n"
                    "  : > \"$STATE_DIR/toolchain\"\n"
                    "  : > \"$STATE_DIR/target\"\n"
                    "  exit 0\n"
                    "fi\n"
                )
                state_dir = root / "state"
                state_dir.mkdir()
                if has_toolchain:
                    (state_dir / "toolchain").write_text("", encoding="utf-8")
                if has_target:
                    (state_dir / "target").write_text("", encoding="utf-8")
                if has_rustup:
                    rustup_dir = brew_rustup_bin if via_brew else fake_home / ".cargo/bin"
                    rustup_dir.mkdir(parents=True)
                    rustup_path = rustup_dir / "rustup"
                    rustup_path.write_text(rustup_stub, encoding="utf-8")
                    rustup_path.chmod(0o755)
                curl_path = fake_bin / "curl"
                curl_path.write_text(
                    "#!/bin/sh\n"
                    "printf 'curl\\n' >> \"$LOG\"\n"
                    "out=''\n"
                    "while [ \"$#\" -gt 0 ]; do\n"
                    "  if [ \"$1\" = -o ]; then out=$2; shift 2; else shift; fi\n"
                    "done\n"
                    "printf 'curl-out %s\\n' \"$out\" >> \"$LOG\"\n"
                    "cat > \"$out\" <<'EOF'\n"
                    "#!/bin/sh\n"
                    "printf 'rustup-init\\n' >> \"$LOG\"\n"
                    "mkdir -p \"$HOME/.cargo/bin\"\n"
                    "cp \"$RUSTUP_STUB\" \"$HOME/.cargo/bin/rustup\"\n"
                    "chmod +x \"$HOME/.cargo/bin/rustup\"\n"
                    "EOF\n",
                    encoding="utf-8",
                )
                curl_path.chmod(0o755)
                stub_copy = root / "rustup_stub.sh"
                stub_copy.write_text(rustup_stub, encoding="utf-8")
                stub_copy.chmod(0o755)
                work_dir = root / "work"
                work_dir.mkdir()
                env = {
                    "PATH": f"{fake_bin}:/usr/bin:/bin",
                    "HOME": str(fake_home),
                    "RUSTUP_BREW_BIN": str(brew_rustup_bin),
                    "TOOLCHAIN_BIN": str(toolchain_bin),
                    "LOG": str(log),
                    "STATE_DIR": str(state_dir),
                    "RUSTUP_STUB": str(stub_copy),
                    "RELEASE_WORK_DIR": str(work_dir),
                    "GITHUB_ENV": str(root / "github_env"),
                    "TUI_RUST_TOOLCHAIN": "1.98.0",
                }
                proc = subprocess.run([*BASH, step["run"]], cwd=repo, env=env, capture_output=True, text=True, timeout=30)
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                calls = log.read_text(encoding="utf-8").splitlines()
                self.assertEqual("curl" in calls, not has_rustup)
                self.assertEqual("rustup-init" in calls, not has_rustup)
                if not has_rustup:
                    self.assertIn(f"curl-out {work_dir / 'rustup-init.sh'}", calls)
                needs_install = not (has_rustup and has_toolchain and has_target)
                self.assertEqual(any(c.startswith("rustup toolchain install 1.98.0") for c in calls), needs_install)
                self.assertIn(f"release-build --staticlib aarch64-apple-darwin aarch64-macos.13.0 {work_dir / 'tui'}", calls)
                self.assertIn(f"env toolchain=1.98.0 work={work_dir / 'tui-work'} cargo={toolchain_bin / 'cargo'}", calls)
                exported = (root / "github_env").read_text(encoding="utf-8")
                self.assertIn(f"TUI_OPTIONS=-Dtui-lib={work_dir / 'tui/libmetacodes_tui.a'} -Dtui-notices={work_dir / 'tui/metacodes-tui-NOTICES.md'}", exported)

    def test_document_switches_do_not_enable_product_builds(self) -> None:
        def selected(step, references, release_docs, os_name="Linux", checks=True):
            values = {"env.FAST_PATH": "false", "env.SUITES": "false",
                      "env.DOC_REFERENCES": references, "env.RELEASE_DOCS": release_docs,
                      "runner.os": os_name, "matrix.checks": checks}
            condition = step.get("if", "True")
            condition = re.sub(r"\b(?:env|matrix|runner)\.\w+|\bsteps\.[\w.-]+",
                               lambda match: repr(values.get(match.group(), False)), condition)
            condition = condition.replace("&&", "and").replace("||", "or")
            return eval(condition, {"__builtins__": {}, "failure": lambda: False, "always": lambda: True}, {})

        steps = self.jobs["gates-linux"]["steps"]
        zig = next(step for step in steps if step.get("uses", "").startswith("mlugg/setup-zig@"))
        for references, release_docs in (("false", "false"), ("true", "false"),
                                          ("false", "true"), ("true", "true")):
            with self.subTest(references=references, release_docs=release_docs):
                ran = [step for step in steps if selected(step, references, release_docs)]
                commands = [step["run"] for step in ran if "zig build " in step.get("run", "")]
                self.assertEqual(commands, [
                    'zig build release:docs:check --prefix "$RUNNER_TEMP/release-documents" --summary all'
                ] if release_docs == "true" else [])
                names = {step_label(step) for step in ran}
                self.assertEqual("Protocol document references" in names, references == "true")
                self.assertEqual(selected(zig, references, release_docs), release_docs == "true")
                self.assertFalse(selected(zig, references, release_docs, os_name="macOS"))
                self.assertFalse(selected(zig, references, release_docs, checks=False))

    def test_document_outputs_are_wired_to_the_posix_legs(self) -> None:
        for name in ("doc_references", "release_docs"):
            self.assertEqual(self.jobs["scope"]["outputs"][name], "${{ steps.decide.outputs.%s }}" % name)
            for job in ("gates-linux", "gates-macos"):
                self.assertEqual(self.jobs[job]["env"][name.upper()], "${{ needs.scope.outputs.%s }}" % name)
        notices = next(step for step in self.jobs["gates-linux"]["steps"]
                       if step.get("name") == "Third-party notices unit tests")
        self.assertTrue(runs_on(notices, "macOS"))

    def test_every_other_step_of_a_leg_fails_open(self) -> None:
        for job, var in (("windows-gates", "SUITES"), ("cli-pty", "PRODUCT"), ("cli-pty-windows", "PRODUCT")):
            for step in self.jobs[job]["steps"]:
                label = step_label(step)
                if label in ECHO_STEPS:
                    continue
                with self.subTest(job=job, step=label):
                    condition = step.get("if", "")
                    # `!= 'false'`, never `== 'true'`: an empty output (the
                    # scope job failed) runs the full step.
                    self.assertIn("env.%s != 'false'" % var, condition)
                    self.assertIn("env.FAST_PATH != 'true'", condition)

    def test_each_required_check_is_a_result_job_over_its_legs(self) -> None:
        by_name = {}
        for job_id, spec in self.jobs.items():
            by_name.setdefault(spec.get("name", job_id), []).append(job_id)
        for name, legs in RESULT_JOBS.items():
            with self.subTest(check=name):
                self.assertEqual(len(by_name.get(name, [])), 1, by_name.get(name))
                spec = self.jobs[by_name[name][0]]
                self.assertNotIn("strategy", spec)  # a matrix name is not the literal check name
                self.assertEqual(spec["needs"], legs)
                # Never skipped: a skipped job passes a required check.
                self.assertEqual(spec["if"], "${{ always() }}")

    @unittest.skipIf(os.name == "nt", "bash and jq")
    def test_gates_linux_passes_only_when_its_legs_and_the_test_id_comparison_did(self) -> None:
        step = self.jobs["gates-linux-result"]["steps"][0]
        self.assertEqual(step["env"]["NEEDS"], "${{ toJSON(needs) }}")
        for legs, test_ids, passes in (
            ("success", "success", True),
            ("success", "skipped", True),
            ("success", "failure", False),
            ("success", "cancelled", False),
            ("failure", "skipped", False),
            ("skipped", "skipped", False),
        ):
            needs = {"gates-linux": {"result": legs}, "test-ids": {"result": test_ids},
                     "release-fast-path": {"result": "success", "outputs": {"fast": "false"}},
                     "scope": {"result": "success", "outputs": ci_scope.scope_outputs("full", ci_scope.select("full"))}}
            with self.subTest(needs=needs):
                proc = subprocess.run([*BASH, step["run"]], env=dict(os.environ, NEEDS=json.dumps(needs), VERDICT=step["env"]["VERDICT"]),
                                      capture_output=True, text=True)
                self.assertEqual(proc.returncode == 0, passes, proc.stdout + proc.stderr)

    def test_every_leg_flag_a_step_reads_is_set_by_a_leg(self) -> None:
        # A flag no leg sets is a step that runs on no runner at all. A step
        # the OS condition keeps off this platform (the arm64 cross-stage on
        # macOS) does not count.
        for job, os_name, flags in GATE_JOBS:
            with self.subTest(job=job):
                spec = self.jobs[job]
                read = set()
                for step in spec["steps"]:
                    if runs_on(step, os_name):
                        read |= leg_flags(step)
                self.assertLessEqual(read, LEG_FLAGS)
                legs = spec["strategy"]["matrix"]["include"]
                set_by_legs = {key for leg in legs for key, value in leg.items() if value is True}
                self.assertEqual(read, flags)
                self.assertEqual(set_by_legs, flags)
                self.assertEqual(len({leg["leg"] for leg in legs}), len(legs))
                self.assertIn("${{ matrix.leg }}", spec["name"])

    def test_every_gate_job_sets_the_build_runner_jobs_its_suite_steps_pass(self) -> None:
        # An unset ZIG_BUILD_JOBS turns `-j"$ZIG_BUILD_JOBS"` into a bare `-j`.
        for job, _, _ in GATE_JOBS:
            with self.subTest(job=job):
                spec = self.jobs[job]
                if job.endswith("-vm"):
                    # Sized to the VM in .github/runner-pools.json, a positive
                    # integer (test_ci_pool_plan.py).
                    platform = "macos" if job.startswith("gates-macos") else "windows"
                    self.assertEqual(spec["env"]["ZIG_BUILD_JOBS"],
                                     "${{ needs.runner-plan.outputs.%s_zig_build_jobs }}" % platform)
                else:
                    self.assertRegex(str(spec["env"].get("ZIG_BUILD_JOBS", "")), r"^[1-9][0-9]*$")
                uses = [step for step in spec["steps"] if "ZIG_BUILD_JOBS" in step.get("run", "")]
                self.assertTrue(uses)
                for step in uses:
                    self.assertTrue(all("test:" in line or "PACKAGE_TESTS" in line
                                        for line in step["run"].splitlines() if "ZIG_BUILD_JOBS" in line))

    def test_only_environment_setup_runs_on_every_leg(self) -> None:
        for job, setup in SETUP_STEPS.items():
            with self.subTest(job=job):
                unflagged = {step_label(step) for step in self.jobs[job]["steps"] if not leg_flags(step)}
                self.assertEqual(unflagged, setup)

    def test_every_gate_leg_runs_the_source_level_guards_first(self) -> None:
        # `zig build gate:static` takes seconds, and a failed guard inside a
        # suite step is reported only when the step ends (#587): every leg
        # runs it before anything else that builds.
        for job, os_name, flags in GATE_JOBS:
            with self.subTest(job=job):
                steps = [step for step in self.jobs[job]["steps"] if runs_on(step, os_name)]
                guards = [i for i, step in enumerate(steps) if step.get("run", "").strip() == "zig build gate:static"]
                self.assertEqual(len(guards), 1)
                guard = steps[guards[0]]
                self.assertEqual(leg_flags(guard), flags)
                self.assertNotIn("runner.os", guard["if"])
                for step in steps[:guards[0]]:
                    run = step.get("run", "")
                    self.assertNotRegex(run, r"\b(zig|lake) ", step_label(step))

    def test_every_platform_runs_every_part_of_the_suite(self) -> None:
        # `zig build test` is exactly its three parts (build.zig); each
        # platform must run all three on legs it has.
        for job, os_name, _ in GATE_JOBS:
            with self.subTest(job=job):
                spec = self.jobs[job]
                legs = spec["strategy"]["matrix"]["include"]
                ran = set()
                for step in spec["steps"]:
                    if not runs_on(step, os_name) or "run" not in step:
                        continue
                    flags = leg_flags(step)
                    if not any(leg.get(flag) is True for leg in legs for flag in flags):
                        continue
                    for words in (line.split() for line in step["run"].splitlines()):
                        if words[:2] == ["zig", "build"]:
                            ran |= TEST_PARTS & set(words[2:])
                self.assertEqual(ran, TEST_PARTS)

    def test_both_posix_gates_and_both_windows_gates_run_one_step_list(self) -> None:
        self.assertEqual(self.jobs["gates-macos"]["steps"], self.jobs["gates-linux"]["steps"])
        self.assertEqual(self.jobs["gates-macos-vm"]["steps"], self.jobs["gates-linux"]["steps"])
        self.assertEqual(self.jobs["windows-gates-vm"]["steps"], self.jobs["windows-gates"]["steps"])

    def test_the_cli_pty_job_runs_every_case_on_the_debug_binary_when_the_product_suite_runs(self) -> None:
        spec = self.jobs["cli-pty"]
        self.assertEqual(spec["name"], "CLI PTY (Linux)")
        self.assertNotIn("strategy", spec)
        self.assertEqual(spec["if"], "${{ !cancelled() }}")
        run = next(step for step in spec["steps"] if step.get("name") == "CLI cases on a pseudo terminal")["run"]
        self.assertEqual(run, f"{ci_scope.CLI_PTY_SCRIPT} x86_64-linux-gnu")
        script = (ROOT / ci_scope.CLI_PTY_SCRIPT).read_text(encoding="utf-8")
        self.assertIn('zig build agentcore:rust ${target:+-Dtarget=$target} -Doptimize=ReleaseSafe', script)
        self.assertIn('METASK_AGENTCORE_BUNDLE_DIR="$bundle" cargo build --locked --features kernel --bin metacodes-tui',
                      script)
        self.assertIn("zig build dev runner test:harness", script)
        self.assertIn(f'METACODES_TEST_TUI_BIN="$tui_bin" METACODES_TEST_BUNDLE_BIN="$bundle/bin" python3 '
                      f'{ci_scope.CLI_PTY_RUNNER} --bin zig-out/bin/metacodes-debug', script)
        self.assertNotIn("agentcore-lock", script)
        cases = (ROOT / "tests/cli_pty/cases/test_first_model_choice.py").read_text(encoding="utf-8")
        self.assertIn('TUI_BIN_ENV = "METACODES_TEST_TUI_BIN"', cases)
        self.assertIn('BUNDLE_BIN_ENV = "METACODES_TEST_BUNDLE_BIN"', cases)
        self.assertEqual(spec["env"]["TUI_KERNEL"], "${{ needs.scope.outputs.tui_kernel }}")
        for step in spec["steps"]:
            if step_label(step) in ECHO_STEPS:
                continue
            with self.subTest(step=step_label(step)):
                self.assertIn("(env.PRODUCT != 'false' || env.TUI_KERNEL != 'false')", step.get("if", ""))
        self.assertEqual(ci_scope.JOB_LEGS["cli-pty"], ("product", "tui_kernel"))
        windows = self.jobs["cli-pty-windows"]
        self.assertEqual(windows["name"], "CLI PTY (Windows)")
        self.assertEqual(windows["runs-on"], "windows-latest")
        self.assertEqual(windows["if"], "${{ !cancelled() }}")
        conpty = next(step for step in windows["steps"] if step.get("name") == "CLI cases on a pseudo console (ConPTY)")["run"]
        self.assertIn("pywinpty==", conpty)
        self.assertIn("zig build dev runner test:harness -Dtarget=x86_64-windows-gnu", conpty)
        self.assertIn(f"python {ci_scope.CLI_PTY_RUNNER} --bin zig-out/bin/metacodes-debug.exe", conpty)
        self.assertEqual(ci_scope.JOB_LEGS["cli-pty-windows"], ("product",))
        self.assertFalse((ROOT / "tests" / "tty").exists())
        for job in self.jobs.values():
            self.assertNotIn("tests/tty/", json.dumps(job))

    def test_every_gate_job_hands_the_skipped_suite_tests_to_the_runner(self) -> None:
        self.assertEqual(self.jobs["scope"]["outputs"]["skip_tests"], "${{ steps.decide.outputs.skip_tests }}")
        for job, _, _ in GATE_JOBS:
            with self.subTest(job=job):
                self.assertEqual(self.jobs[job]["env"][ci_scope.SKIP_FILES_ENV], "${{ needs.scope.outputs.skip_tests }}")

    def test_the_sdk_job_reports_on_every_run(self) -> None:
        # Not a required check today; reporting under its own name on every
        # run keeps it safe to make one.
        spec = self.jobs["sdk-bindings"]
        self.assertEqual(spec["if"], "${{ !cancelled() }}")
        self.assertEqual(spec["env"]["SDK"], "${{ needs.scope.outputs.sdk }}")
        self.assertEqual({row["os"] for row in spec["strategy"]["matrix"]["include"]}, {"Windows"})
        for step in spec["steps"]:
            label = step_label(step)
            if label in ECHO_STEPS:
                continue
            with self.subTest(step=label):
                if step.get("uses", "").startswith(("actions/cache/restore@", "actions/cache/save@")):
                    self.assertTrue(step.get("if", "").endswith(" && env.SDK != 'false'"))  # CacheTest
                else:
                    self.assertEqual(step.get("if"), "env.SDK != 'false'")

    def test_linux_sdk_bindings_split_into_three_legs_with_fail_closed_result(self) -> None:
        legs = self.jobs["sdk-bindings-linux"]
        self.assertEqual(legs["needs"], "scope")
        self.assertEqual(legs["if"], "${{ !cancelled() && needs.scope.outputs.sdk != 'false' }}")
        self.assertEqual(legs["runs-on"], "ubuntu-latest")
        rows = legs["strategy"]["matrix"]["include"]
        self.assertEqual([row["leg"] for row in rows], ["abi-unit", "packages", "rehearsal"])
        self.assertEqual([row["leg"] for row in rows if row["save_cache"]], ["packages"])
        self.assertEqual([row["leg"] for row in rows if row["need_lean"]], ["rehearsal"])
        result = self.jobs["sdk-bindings-linux-result"]
        self.assertEqual(result["name"], "SDK bindings (Linux)")
        self.assertEqual(result["needs"], ["scope", "sdk-bindings-linux"])
        self.assertEqual(result["if"], "${{ always() }}")
        step = result["steps"][0]
        self.assertEqual(step["env"]["NEEDS"], "${{ toJSON(needs) }}")
        if os.name == "nt":
            return
        verdict = step["env"]["VERDICT"]
        for scope_res, sdk_out, leg_res, expect_ok in (
            ("success", "true", "success", True),
            ("success", "false", "skipped", True),
            ("success", "false", "success", True),
            ("success", "true", "failure", False),
            ("success", "true", "cancelled", False),
            ("success", "true", "skipped", False),
            ("success", "false", "failure", False),
            ("success", "false", "cancelled", False),
            ("success", "", "success", False),
            ("failure", "true", "success", False),
            ("cancelled", "true", "skipped", False),
        ):
            payload = json.dumps({
                "scope": {"result": scope_res, "outputs": {"sdk": sdk_out}},
                "sdk-bindings-linux": {"result": leg_res},
            })
            with self.subTest(scope=scope_res, sdk=sdk_out, legs=leg_res):
                ran = subprocess.run(
                    [*BASH, step["run"]],
                    env=dict(os.environ, NEEDS=payload, VERDICT=verdict),
                    text=True,
                    capture_output=True,
                    check=False,
                )
                self.assertEqual(ran.returncode == 0, expect_ok, ran.stdout + ran.stderr)

    def test_macos_sdk_bindings_split_into_two_parallel_legs(self) -> None:
        legs = self.jobs["sdk-bindings-macos"]
        self.assertEqual(legs["name"], "SDK bindings (macOS) / ${{ matrix.leg }}")
        self.assertEqual(legs["timeout-minutes"], 60)
        rows = legs["strategy"]["matrix"]["include"]
        self.assertEqual([row["leg"] for row in rows], ["agentcore-test", "packages-rehearsal"])
        self.assertEqual([row["leg"] for row in rows if row["save_cache"]], ["packages-rehearsal"])
        self.assertEqual([row["leg"] for row in rows if row["need_lean"]], ["packages-rehearsal"])
        self.assertTrue(all(row["target"] == "aarch64-macos" for row in rows))
        lean_restore = next(s for s in legs["steps"] if s.get("name") == "Restore Lean toolchain and build products")
        lean_install = next(s for s in legs["steps"] if s.get("name") == "Install pinned elan")
        save = next(s for s in legs["steps"] if s.get("name") == "Save the Zig cache for pull requests")
        self.assertIn("matrix.need_lean", lean_restore["if"])
        self.assertIn("matrix.need_lean", lean_install["if"])
        self.assertIn("matrix.save_cache", save["if"])
        run_step = next(s for s in legs["steps"] if s.get("name") == "SDK bindings (${{ matrix.leg }})")
        self.assertEqual(run_step["run"], "scripts/ci_sdk_bindings.sh ${{ matrix.target }} ${{ matrix.leg }}")
        result = self.jobs["sdk-bindings-macos-result"]
        self.assertEqual(result["name"], "SDK bindings (macOS)")
        self.assertEqual(result["needs"], ["scope", "runner-plan", "gates-macos-watch", "sdk-bindings-macos"])
        self.assertEqual(result["if"], "${{ always() }}")

    def test_the_selection_outputs_reach_the_suite_steps(self) -> None:
        for name in ("sdk", "units", "integration", "product", "release",
                     "packages", "package_tests", "test_selection", "script_tests", "complete"):
            self.assertEqual(self.jobs["scope"]["outputs"][name], "${{ steps.decide.outputs.%s }}" % name)
        narrowed = [job for job, spec in self.jobs.items() if "PACKAGE_TESTS" in spec.get("env", {})]
        self.assertEqual(len(narrowed), 5)
        for job in narrowed:
            with self.subTest(job=job, output="test_selection"):
                self.assertEqual(self.jobs[job]["env"][ci_scope.TEST_SELECTION_ENV],
                                 "${{ needs.scope.outputs.test_selection }}")
        for job, names in (("gates-linux", ("units", "integration", "product", "release",
                                            "package_tests", "script_tests", "complete")),
                           ("gates-macos", ("units", "integration", "product", "release",
                                            "package_tests", "script_tests", "complete")),
                           ("gates-macos-vm", ("units", "integration", "product", "release",
                                               "package_tests", "script_tests", "complete")),
                           ("windows-gates", ("units", "integration", "product", "release",
                                              "package_tests")),
                           ("windows-gates-vm", ("units", "integration", "product", "release",
                                                 "package_tests"))):
            for name in names:
                with self.subTest(job=job, output=name):
                    self.assertEqual(self.jobs[job]["env"][name.upper()], "${{ needs.scope.outputs.%s }}" % name)

    def test_a_narrowed_scope_skips_only_the_suites_it_does_not_select(self) -> None:
        # Fail open: an empty output (the scope job failed) runs test:units,
        # integration and product, never the package steps alone.
        for job in ("gates-linux", "windows-gates"):
            steps = {step_label(step): step for step in self.jobs[job]["steps"]}
            with self.subTest(job=job):
                units = "Offline test suite (units and integration)" if job == "gates-linux" else "Offline test suite (units)"
                packages = ("Offline test suite (affected packages and integration)" if job == "gates-linux"
                            else "Offline test suite (affected packages)")
                self.assertTrue(steps[units]["if"].endswith("&& env.UNITS != 'false' && env.PACKAGE_TESTS == ''"))
                self.assertTrue(steps[packages]["if"].endswith("&& env.UNITS != 'false' && env.PACKAGE_TESTS != ''"))
                self.assertIn("PACKAGE_TESTS", steps[packages]["run"])
                self.assertNotIn("test:units", steps[packages]["run"])
                for name, condition, target in (("product", "!=", "test:product"),
                                                ("product runtime", "==", "test:product-runtime")):
                    step = steps[f"Offline test suite ({name})"]
                    self.assertTrue(step["if"].endswith(f"&& env.PRODUCT != 'false' && env.OFFLINE_EVAL {condition} 'false'"))
                    self.assertIn(f"zig build {target} ", step["run"])
                # The lower packages' other unit runs skip with test:units.
                self.assertTrue(steps["Native platform modules"]["if"].endswith(
                    "&& env.UNITS != 'false' && env.PACKAGE_TESTS == ''"))
        core = next(step for step in self.jobs["gates-linux"]["steps"] if step.get("name") == "ReleaseSafe core gate")
        self.assertTrue(core["if"].endswith("&& env.UNITS != 'false' && env.PACKAGE_TESTS == ''"))
        integration = next(step for step in self.jobs["windows-gates"]["steps"]
                           if step.get("name") == "Offline test suite (integration)")
        self.assertTrue(integration["if"].endswith("&& env.UNITS != 'false' && env.INTEGRATION != 'false'"))
        changed = next(step for step in self.jobs["gates-linux"]["steps"] if step.get("name") == "Changed script unit suites")
        self.assertTrue(changed["if"].startswith("matrix.checks &&"))
        self.assertTrue(changed["if"].endswith("&& env.SCRIPT_TESTS != ''"))
        self.assertIn('python3 -m unittest "${modules[@]}" -v', changed["run"])

    @unittest.skipIf(os.name == "nt", "bash")
    def test_the_package_steps_split_the_selection_into_words(self) -> None:
        step = next(step for step in self.jobs["gates-linux"]["steps"]
                    if step.get("name") == "Offline test suite (affected packages and integration)")
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "zig"
            fake.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\n', encoding="utf-8")
            fake.chmod(0o755)
            base_env = dict(os.environ, PATH=f"{tmp}{os.pathsep}{os.environ['PATH']}",
                            PACKAGE_TESTS="test:mid test:top", ZIG_BUILD_JOBS="4")
            base_env.pop("INTEGRATION", None)
            for integration in (None, "true"):
                env = base_env if integration is None else dict(base_env, INTEGRATION=integration)
                proc = subprocess.run([*BASH, step["run"]], env=env, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(proc.stdout.splitlines()[:4], ["build", "test:mid", "test:top", "test:integration"])
            proc_no_int = subprocess.run([*BASH, step["run"]], env=dict(base_env, INTEGRATION="false"),
                                         capture_output=True, text=True)
        self.assertEqual(proc_no_int.returncode, 0, proc_no_int.stderr)
        self.assertEqual(proc_no_int.stdout.splitlines()[:3], ["build", "test:mid", "test:top"])
        self.assertNotIn("test:integration", proc_no_int.stdout.splitlines())

    def test_only_a_complete_run_records_and_keeps_its_test_ids(self) -> None:
        steps = {step_label(step): step for step in self.jobs["gates-linux"]["steps"]}
        for name in ("Record the executed test IDs", "Upload the executed test IDs"):
            self.assertTrue(steps[name]["if"].endswith("&& env.COMPLETE != 'false'"), name)
        job = self.jobs["test-ids"]
        kept = [step for step in job["steps"] if step.get("with", {}).get("name") == "test-ids" or step.get("with", {}).get("pattern") == "test-ids-raw-*"
                or step.get("name") == "Collect the executed test IDs"]
        self.assertEqual(len(kept), 3)
        for step in kept:
            self.assertEqual(step["if"], "needs.scope.outputs.complete != 'false'", step_label(step))
        compare = next(step for step in job["steps"] if step.get("name") == "Compare with the base's test IDs")
        self.assertEqual(compare["env"]["COMPLETE"], "${{ needs.scope.outputs.complete }}")
        self.assertIn('--scope-complete "$COMPLETE"', compare["run"])

    def test_the_nightly_run_lists_the_scopes_of_the_days_merges(self) -> None:
        job = self.jobs["merged-scopes"]
        self.assertEqual(job["if"], "${{ github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' }}")
        self.assertNotIn("needs", job)
        self.assertEqual(job["steps"][0]["with"]["fetch-depth"], 0)
        self.assertEqual(job["steps"][1]["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertIn('python3 scripts/ci_scope.py merged --since "24 hours ago" --repository "$GITHUB_REPOSITORY"',
                      job["steps"][1]["run"])
        decide = next(step for step in self.jobs["scope"]["steps"] if step.get("id") == "decide")
        self.assertEqual(decide["env"]["PR_LABELS"], "${{ join(github.event.pull_request.labels.*.name, ',') }}")
        self.assertIn('--labels "$PR_LABELS" --record "$RUNNER_TEMP/change-scope.json" --fast-path "$FAST_PATH"', decide["run"])
        self.assertEqual(decide["env"]["FAST_PATH"], "${{ needs.release-fast-path.outputs.fast }}")
        self.assertEqual((self.jobs["scope"]["needs"], self.jobs["scope"]["if"]), ("release-fast-path", "${{ !cancelled() }}"))
        upload = self.jobs["scope"]["steps"][-1]
        self.assertTrue(upload["uses"].startswith("actions/upload-artifact@"))
        self.assertEqual((upload["with"]["name"], upload["with"]["path"]),
                         (ci_scope.SCOPE_ARTIFACT, "${{ runner.temp }}/" + ci_scope.SCOPE_RECORD))
        triggers = self.workflow.get("on", self.workflow.get(True))
        self.assertIn("schedule", triggers)
        self.assertIn("workflow_dispatch", triggers)
        for result in ("gates-linux-result", "gates-macos-result", "gates-windows-result", "full-pr-evidence"):
            self.assertNotIn("merged-scopes", self.jobs[result]["needs"])

    def run_decide(self, job: str, event: str) -> tuple:
        step = next(s for s in self.jobs[job]["steps"] if s.get("name") == "Decide")
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            log = Path(tmp) / "calls.log"
            for name in ("git", "python3"):
                fake = bindir / name
                fake.write_text('#!/bin/sh\necho "%s $*" >> "$FAKE_LOG"\n' % name, encoding="utf-8")
                fake.chmod(0o755)
            output = Path(tmp) / "github-output"
            output.write_text("", encoding="utf-8")
            env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_LOG=str(log),
                       GITHUB_EVENT_NAME=event, GITHUB_OUTPUT=str(output), GITHUB_REPOSITORY="o/r",
                       MERGE_GROUP_BASE_SHA="b" * 40 if event == "merge_group" else "",
                       PR_LABELS="", FAST_PATH="", RUNNER_TEMP=tmp)
            proc = subprocess.run([*BASH, step["run"]], env=env, capture_output=True, text=True)
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return proc, calls, output.read_text(encoding="utf-8")

    @unittest.skipIf(os.name == "nt", "POSIX executable fixture")
    def test_each_decision_takes_the_base_of_its_event(self) -> None:
        for job, script in (("release-fast-path", "scripts/release_fast_path.py"), ("scope", "scripts/ci_scope.py")):
            with self.subTest(job=job, event="pull_request"):
                proc, calls, _ = self.run_decide(job, "pull_request")
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(len(calls), 1, calls)
                self.assertTrue(calls[0].startswith(f"python3 {script} "), calls)
                self.assertIn("--base HEAD^1 --candidate HEAD", calls[0])
            with self.subTest(job=job, event="merge_group"):
                proc, calls, _ = self.run_decide(job, "merge_group")
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(calls[0], "git fetch -q --no-tags --depth=1 origin " + "b" * 40)
                self.assertIn("--base %s --candidate HEAD" % ("b" * 40), calls[1])

    @unittest.skipIf(os.name == "nt", "POSIX executable fixture")
    def test_a_push_is_not_a_narrow_scope_event(self) -> None:
        proc, calls, output = self.run_decide("release-fast-path", "push")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls, [])
        self.assertIn("fast=false", output)
        proc, calls, _ = self.run_decide("scope", "push")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(len(calls), 1, calls)
        self.assertTrue(calls[0].startswith('python3 scripts/ci_scope.py --event push --base  --candidate HEAD '), calls)

    def test_scope_uses_only_checkout_inputs(self) -> None:
        self.assertEqual(self.jobs["scope"]["permissions"], {"contents": "read"})
        step = next(s for s in self.jobs["scope"]["steps"] if s.get("id") == "decide")
        self.assertNotIn("GH_TOKEN", step["env"])
        self.assertNotIn("PUSH_BASE_SHA", step["env"])

    def test_windows_8dot3_short_name_steps_run_only_on_active_units_legs(self) -> None:
        enable_name = "Enable 8.3 short names on the Windows test volume"
        verify_name = "Verify Windows 8.3 short-name test executed"
        restore_name = "Restore 8.3 short-name state on the Windows test volume"
        step_names = {enable_name, verify_name, restore_name}
        for job_id in ("windows-gates", "windows-gates-vm"):
            steps = self.jobs[job_id]["steps"]
            names = [step.get("name") for step in steps]
            enable_idx = names.index(enable_name)
            units_idx = names.index("Offline test suite (units)")
            packages_idx = names.index("Offline test suite (affected packages)")
            verify_idx = names.index(verify_name)
            restore_idx = names.index(restore_name)
            save_idx = names.index("Save the Zig cache for pull requests")
            self.assertLess(enable_idx, units_idx, job_id)
            self.assertLess(packages_idx, verify_idx, job_id)
            self.assertLess(verify_idx, restore_idx, job_id)
            self.assertLess(restore_idx, save_idx, job_id)
            for idx in (units_idx, packages_idx):
                env = steps[idx].get("env", {})
                self.assertEqual(env.get("METACODES_TEST_REQUIRE_WINDOWS_8DOT3"), "1", (job_id, names[idx]))
                self.assertIn("METACODES_TEST_RUNNER_TRACE", env, (job_id, names[idx]))
            restore_if = steps[restore_idx].get("if", "")
            self.assertIn("always()", restore_if, job_id)
            self.assertIn("env.WINDOWS_8DOT3_RESTORE != ''", restore_if, job_id)
        inactive_outputs = (
            ("docs", ci_scope.scope_outputs("docs", ci_scope.select("docs")), ""),
            ("tui", self.selected([("M", RustTuiTest.RUST)]), ""),
            ("tui_cli_input", self.selected([("M", "apps/cli/tui-rs/l10n/en.json")]), ""),
            ("script", self.selected([("M", UNBUILT_SCRIPT_SUITE)]), ""),
            ("fast_path", ci_scope.scope_outputs("full", ci_scope.select("full")), "true"),
        )
        for label, outputs, fast in inactive_outputs:
            for job_id in ("windows-gates", "windows-gates-vm"):
                for row in self.jobs[job_id]["strategy"]["matrix"]["include"]:
                    with self.subTest(case=label, job=job_id, leg=row["leg"]):
                        ran = selected_steps(self.jobs[job_id], row, "Windows", outputs, fast)
                        self.assertFalse(step_names & ran, ran)
        active_outputs = (
            ("full", ci_scope.scope_outputs("full", ci_scope.select("full"))),
            ("guard", self.selected([("M", "packages/guard/src/permission/decision.zig")])),
        )
        for label, outputs in active_outputs:
            for job_id in ("windows-gates", "windows-gates-vm"):
                for row in self.jobs[job_id]["strategy"]["matrix"]["include"]:
                    with self.subTest(case=label, job=job_id, leg=row["leg"]):
                        ran = selected_steps(self.jobs[job_id], row, "Windows", outputs)
                        if row.get("units"):
                            self.assertLessEqual(step_names, ran)
                        else:
                            self.assertFalse(step_names & ran, ran)



class AgentCoreWorkflowTest(unittest.TestCase):
    """agentcore-windows.yml's scope step, with its `${{ }}` expressions
    rendered the way the runner renders them."""

    def setUp(self) -> None:
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load(AGENTCORE_WORKFLOW.read_text(encoding="utf-8"))
        self.workflow = workflow
        self.step = next(s for s in workflow["jobs"]["scope"]["steps"] if s.get("id") == "scope")

    def test_native_gate_pattern_covers_build_files(self) -> None:
        pattern = re.search(r"^\s*pattern='([^']+)'$", self.step["run"], re.MULTILINE)
        self.assertIsNotNone(pattern)
        paths = ["build.zig", *(path.relative_to(ROOT).as_posix() for path in sorted((ROOT / "build").rglob("*")) if path.is_file()),
                 "build/new_domain.zig", "build/nested/new_domain.zig"]
        for path in paths + ["doc/README.md", "scripts/eval/cli.py", "build.zig.orig"]:
            with self.subTest(path=path):
                self.assertEqual(bool(re.search(pattern.group(1), path)), path in paths)

    def test_the_merge_queue_runs_the_workflow(self) -> None:
        self.assertIn("merge_group", self.workflow.get("on", self.workflow.get(True)))
        self.assertNotIn("push", self.workflow.get("on", self.workflow.get(True)))

    def test_pull_requests_cancel_obsolete_runs_without_cancelling_non_pr_runs(self) -> None:
        self.assertEqual(
            self.workflow.get("concurrency"),
            {
                "group": "ci-${{ github.workflow }}-${{ github.ref }}",
                "cancel-in-progress": "${{ github.event_name == 'pull_request' }}",
            },
        )

    def render(self, event: str) -> str:
        values = {
            "github.event_name": event,
            "github.event.pull_request.base.sha": "p" * 40 if event == "pull_request" else "",
            "github.event.merge_group.base_sha": "m" * 40 if event == "merge_group" else "",
        }
        rendered = re.sub(r"\$\{\{\s*([^}]+?)\s*\}\}", lambda m: values[m.group(1)], self.step["run"])
        self.assertNotIn("${{", rendered)
        return rendered

    def run_step(self, event: str, changed: str) -> tuple:
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            log = Path(tmp) / "calls.log"
            fake = bindir / "git"
            fake.write_text('#!/bin/sh\necho "git $*" >> "$FAKE_LOG"\n'
                            'case "$1" in diff) printf "%s\\n" "$FAKE_CHANGED" ;; esac\n', encoding="utf-8")
            fake.chmod(0o755)
            output = Path(tmp) / "github-output"
            output.write_text("", encoding="utf-8")
            env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_LOG=str(log),
                       FAKE_CHANGED=changed, GITHUB_OUTPUT=str(output))
            proc = subprocess.run([*BASH, self.render(event)], env=env, capture_output=True, text=True)
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return proc, calls, output.read_text(encoding="utf-8")

    @unittest.skipIf(os.name == "nt", "POSIX executable fixture")
    def test_a_merge_group_is_judged_by_its_diff_against_the_group_base(self) -> None:
        proc, calls, output = self.run_step("merge_group", "doc/API.md")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls, ["git fetch -q --depth=1 origin " + "m" * 40, "git diff --no-renames --name-only %s HEAD" % ("m" * 40)])
        self.assertIn("relevant=false", output)
        proc, _, output = self.run_step("merge_group", "packages/agentcore/abi_v1.zig")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("relevant=true", output)

    @unittest.skipIf(os.name == "nt", "POSIX executable fixture")
    def test_a_pull_request_uses_its_base_and_unknown_events_run_in_full(self) -> None:
        proc, calls, _ = self.run_step("pull_request", "doc/API.md")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls[0], "git fetch -q --depth=1 origin " + "p" * 40)
        proc, calls, output = self.run_step("push", "")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(calls, [])
        self.assertIn("relevant=true", output)

    @unittest.skipIf(os.name == "nt", "POSIX executable fixture")
    def test_native_gate_follows_moved_core_and_isolated_roots(self) -> None:
        for path in (
            "build.zig",
            "build/agentcore.zig",
            "packages/ai/src/core/auth.zig",
            "packages/kernel/src/loop.zig",
            "packages/guard/src/core/goal.zig",
            "packages/coding/src/core/agent_loop.zig",
            "packages/session/src/core/session_host.zig",
            "packages/lsp/src/root.zig",
            "packages/base/src/platform/platform.zig",
            "packages/base/src/root.zig",
        ):
            with self.subTest(path=path):
                proc, _, output = self.run_step("pull_request", path)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertIn("relevant=true", output)

    def test_native_steps_read_relevance(self) -> None:
        jobs = self.workflow["jobs"]
        self.assertEqual(jobs["scope"]["outputs"]["relevant"], "${{ steps.scope.outputs.relevant }}")
        worker = jobs["native-windows-tests"]
        self.assertEqual(worker["runs-on"], "windows-latest")
        self.assertEqual(worker["needs"], "scope")
        self.assertEqual(worker["if"], "needs.scope.outputs.relevant == 'true'")
        result = jobs["native-windows-gate"]
        self.assertEqual(result["if"], "${{ always() }}")
        self.assertEqual(result["needs"], ["scope", "native-windows-tests"])
        for relevant, outcome in itertools.product(("true", "false", ""), ("success", "failure", "cancelled", "skipped")):
            env = dict(os.environ, SCOPE_RESULT="success", RELEVANT=relevant, RESULT=outcome)
            passed = subprocess.run([*BASH, result["steps"][0]["run"]], env=env).returncode == 0
            self.assertEqual(passed, (relevant, outcome) in (("true", "success"), ("false", "skipped")))


def render_warm_cache(expression: str, ref: str, event: str) -> bool:
    """The WARM_CACHE expression as the runner evaluates it for one run."""
    body = re.fullmatch(r"\$\{\{\s*(.*?)\s*\}\}", expression).group(1)
    body = body.replace("github.event_name", repr(event)).replace("github.ref", repr(ref))
    return eval(body.replace("&&", " and ").replace("||", " or "), {"__builtins__": {}}, {})


def zig_cache_steps(steps: list, action: str) -> list:
    return [step for step in steps
            if step.get("uses", "").startswith(action) and step.get("with", {}).get("path") == ".zig-cache"]


class CacheTest(unittest.TestCase):
    """Pull requests restore the caches main's nightly run saves, and save
    none (doc/CI_DESIGN.md §5): a pull request can read its base branch's
    caches but no other pull request's, and pull requests that saved their own
    filled the repository's 10 GB with copies nobody else could read."""

    def setUp(self) -> None:
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        self.workflows = {path.name: yaml.safe_load(path.read_text(encoding="utf-8"))
                          for path in (WORKFLOW, AGENTCORE_WORKFLOW)}

    def test_only_mains_scheduled_or_dispatched_run_warms(self) -> None:
        for name, workflow in self.workflows.items():
            with self.subTest(workflow=name):
                triggers = workflow.get("on", workflow.get(True))
                self.assertNotIn("push", triggers)  # no full run after every merge
                self.assertTrue(triggers["schedule"][0]["cron"])
                expression = workflow["env"]["WARM_CACHE"]
                for ref, event, warm in (("refs/heads/main", "schedule", True),
                                         ("refs/heads/main", "workflow_dispatch", True),
                                         ("refs/pull/7/merge", "pull_request", False),
                                         ("refs/heads/topic", "workflow_dispatch", False),
                                         ("refs/heads/gh-readonly-queue/main/pr-7-" + "a" * 40, "merge_group", False)):
                    self.assertEqual(render_warm_cache(expression, ref, event), warm, (ref, event))

    def test_nothing_saves_outside_the_warm_run(self) -> None:
        for name, workflow in self.workflows.items():
            for job_id, job in workflow["jobs"].items():
                for step in job.get("steps", []):
                    uses = step.get("uses", "")
                    with self.subTest(workflow=name, job=job_id, step=step_label(step)):
                        # actions/cache and setup-zig's own cache save at the end of every run.
                        self.assertFalse(uses.startswith("actions/cache@"))
                        if uses.startswith("mlugg/setup-zig@"):
                            self.assertIs(step["with"]["use-cache"], False)
                        if uses.startswith("actions/cache/save@"):
                            self.assertEqual(step["if"].split(" && ")[0], "env.WARM_CACHE == 'true'")

    READ_ONLY_ZIG_CACHE_LINES = {("ci.yml", "tui-kernel"): "sdk", ("ci.yml", "release-tui"): "sdk"}

    def test_every_zig_job_restores_exactly_what_main_saves(self) -> None:
        for name, workflow in self.workflows.items():
            saved_prefixes = {
                step["with"]["key"][: -len(RUN_SUFFIX)]
                for job in workflow["jobs"].values()
                for step in zig_cache_steps(job.get("steps", []), "actions/cache/save@")
                if step["with"]["key"].endswith(RUN_SUFFIX)
            }
            for job_id, job in workflow["jobs"].items():
                steps = job.get("steps", [])
                zig = [step for step in steps if step.get("uses", "").startswith("mlugg/setup-zig@")]
                if not zig:
                    continue
                with self.subTest(workflow=name, job=job_id):
                    restores = zig_cache_steps(steps, "actions/cache/restore@")
                    saves = zig_cache_steps(steps, "actions/cache/save@")
                    if job.get("if") == NIGHTLY_ONLY:
                        self.assertEqual((len(zig), len(restores), len(saves)), (1, 0, 0))
                        continue
                    shared_line = self.READ_ONLY_ZIG_CACHE_LINES.get((name, job_id))
                    if shared_line is not None:
                        self.assertEqual((len(zig), len(restores), len(saves)), (1, 1, 0))
                        zig, restore = zig[0], restores[0]
                        prefix = f"zig-0.16.0-${{{{ runner.os }}}}-${{{{ runner.arch }}}}-{shared_line}-run-"
                        self.assertIn(prefix, saved_prefixes)
                        self.assertEqual(restore["with"]["key"], prefix)
                        self.assertEqual(restore["with"]["restore-keys"], prefix)
                        self.assertEqual(restore.get("if"), zig.get("if"))
                        self.assertEqual(steps.index(restore), steps.index(zig) + 1)
                        continue
                    self.assertEqual((len(zig), len(restores), len(saves)), (1, 1, 1))
                    zig, restore, save = zig[0], restores[0], saves[0]
                    key = save["with"]["key"]
                    self.assertTrue(key.endswith(RUN_SUFFIX), key)
                    self.assertTrue(key.startswith("zig-0.16.0-${{ runner.os }}-${{ runner.arch }}-"), key)
                    self.assertEqual(restore["with"]["key"], key[: -len(RUN_SUFFIX)])
                    self.assertEqual(restore["with"]["restore-keys"], restore["with"]["key"])
                    # Both run wherever Zig is set up: the restore first, the save last.
                    # A job sharing the pool job's steps reads neither on the pool host.
                    pool = "env.POOL_JOB != 'true' && " if any(
                        step.get("name") == HOST_CACHE_STEP for step in steps) else ""
                    suffix = " && " + pool + zig["if"] if "if" in zig else ""
                    self.assertEqual(restore["if"], "env.WARM_CACHE != 'true'" + suffix)
                    self.assertEqual(save["if"].split(" && ")[0], "env.WARM_CACHE == 'true'")
                    if "if" in zig:
                        self.assertTrue(save["if"].startswith("env.WARM_CACHE == 'true' && " + pool), save["if"])
                        self.assertTrue(save["if"].endswith(" && " + zig["if"]), save["if"])
                    else:
                        self.assertEqual(save["if"], "env.WARM_CACHE == 'true'")
                    self.assertEqual(steps.index(restore), steps.index(zig) + 1)
                    self.assertEqual(steps.index(save), len(steps) - 1)

    def test_the_pool_host_keeps_its_caches_on_disk(self) -> None:
        jobs = self.workflows["ci.yml"]["jobs"]
        steps = jobs["gates-macos-vm"]["steps"]
        host = next(step for step in steps if step.get("name") == HOST_CACHE_STEP)
        self.assertTrue(host["if"].startswith("env.POOL_JOB == 'true' && "), host["if"])
        self.assertIn("git clean -ffdx -e /.zig-cache -e /control-plane/lean/.lake", host["run"])
        checkout = next(step for step in steps if step.get("uses") == CHECKOUT)
        self.assertEqual(checkout["with"]["clean"], "${{ env.POOL_JOB != 'true' }}")
        self.assertTrue(host["run"].rstrip().endswith('test -z "$(git status --porcelain --untracked-files=normal)"'))
        self.assertLess(steps.index(host), next(i for i, step in enumerate(steps)
                                                if step.get("uses", "").startswith("mlugg/setup-zig@")))
        for step in steps:
            if step.get("uses", "").startswith(("actions/cache/restore@", "actions/cache/save@")):
                with self.subTest(step=step_label(step)):
                    self.assertIn("env.POOL_JOB != 'true' && ", step["if"])

    def test_lean_products_are_restored_everywhere_and_saved_by_the_warm_run(self) -> None:
        jobs = self.workflows["ci.yml"]["jobs"]
        for job_id in ("gates-linux", "gates-macos", "windows-gates"):
            with self.subTest(job=job_id):
                steps = jobs[job_id]["steps"]
                restore = next(s for s in steps if s.get("name") == "Restore Lean toolchain and build products")
                save = next(s for s in steps if s.get("name") == "Save Lean toolchain and build products")
                self.assertEqual(restore["id"], "lean")
                self.assertTrue(restore["uses"].startswith("actions/cache/restore@"))
                self.assertEqual(save["with"]["path"], restore["with"]["path"])
                self.assertEqual(save["with"]["key"], "${{ steps.lean.outputs.cache-primary-key }}")
                # One leg per platform, and only when main does not hold this state of the sources.
                self.assertIn("matrix.units", save["if"])
                self.assertIn("steps.lean.outputs.cache-hit != 'true'", save["if"])
                self.assertLess(steps.index(restore), steps.index(save))

    def test_warm_run_prunes_superseded_zig_caches_with_isolated_permissions(self) -> None:
        workflow = self.workflows["ci.yml"]
        self.assertEqual(workflow["permissions"]["actions"], "read")
        jobs = workflow["jobs"]
        prune = jobs["prune-warm-caches"]
        self.assertEqual(prune["permissions"], {"contents": "read", "actions": "write"})
        self.assertEqual(prune["runs-on"], "ubuntu-latest")
        self.assertIs(prune["steps"][0]["with"]["persist-credentials"], False)
        self.assertEqual(
            prune["if"],
            "${{ always() && !cancelled() && github.ref == 'refs/heads/main' && "
            "(github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') }}",
        )
        warm_savers = {
            job_id
            for job_id, job in jobs.items()
            if not job_id.endswith("-vm")
            and any(
                step["with"]["key"].endswith(RUN_SUFFIX)
                for step in zig_cache_steps(job.get("steps", []), "actions/cache/save@")
            )
        }
        self.assertEqual(set(prune["needs"]), warm_savers)
        for result in ("gates-linux-result", "gates-macos-result", "gates-windows-result", "full-pr-evidence"):
            self.assertNotIn("prune-warm-caches", jobs[result]["needs"])
        self.assertEqual(ci_scope.JOB_LEGS["prune-warm-caches"], ())
        self.assertIn(
            'python3 scripts/ci_cache_prune.py --repository "$GITHUB_REPOSITORY" '
            '--run-id "$GITHUB_RUN_ID" --ref "$GITHUB_REF" --best-effort',
            prune["steps"][-1]["run"],
        )


class RustTuiTest(unittest.TestCase):
    """apps/cli/tui-rs/ is not the Zig cli package: no Zig suite of ci.yml
    builds it, the TUI (Rust, ...) jobs of ci.yml test it, and the checks
    leg's lint reads its scripts."""

    RUST = "apps/cli/tui-rs/src/main.rs"
    ZIG = "apps/cli/src/main.zig"

    def setUp(self) -> None:
        self.layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))

    def decide(self, changes):
        return ci_scope.decide("pull_request", "HEAD^1", "HEAD", lambda base, candidate: changes,
                               layout=lambda: self.layout,
                               requirement=lambda found: ci_scope.ci_requirement(found, lambda path: "", lambda path: ""))

    def test_the_tui_rs_tree_is_its_own_kind(self) -> None:
        for path in (self.RUST, "apps/cli/tui-rs/Cargo.lock", "apps/cli/tui-rs/scripts/release-build.sh",
                     "apps/cli/tui-rs/tests/snapshots/a.snap"):
            with self.subTest(path=path):
                self.assertEqual(ci_scope.path_kind(path, self.layout), "rust-tui")
        self.assertEqual(ci_scope.path_kind(self.ZIG, self.layout), "package")
        self.assertEqual(ci_scope.path_kind("apps/cli/src/tui_handoff.zig", self.layout), "package")

    def test_a_rust_only_change_runs_the_checks_and_the_linux_cli_pty_job_and_no_zig_suite_or_sdk(self) -> None:
        for changes in ([("M", self.RUST)], [("A", "apps/cli/tui-rs/src/new.rs"), ("D", "apps/cli/tui-rs/src/old.rs")],
                        [("M", self.RUST), ("M", "doc/TUI_RS.md")]):
            with self.subTest(changes=changes):
                scope, reason = self.decide(changes)
                self.assertEqual(scope, "tests", reason)
                self.assertIn("only the Rust TUI changed", reason)
                self.assertIn("TUI (Rust)", reason)
                chosen = ci_scope.select(scope, changes, self.layout)
                self.assertTrue(chosen.suites)
                self.assertFalse(chosen.units or chosen.integration or chosen.product or chosen.release
                                 or chosen.offline_eval or chosen.sdk, chosen)
                self.assertTrue(chosen.tui_kernel and chosen.tui_rs)
                self.assertEqual((chosen.packages, chosen.package_tests, chosen.script_tests), ((), (), ()))
                self.assertEqual(ci_scope.local_commands(scope, chosen, "zig"), [["zig", "build", "test:contract"]])
                outputs = ci_scope.scope_outputs(scope, chosen)
                self.assertEqual((outputs["suites"], outputs["units"], outputs["product"]),
                                 ("true", "false", "false"))
                self.assertEqual(outputs["tui_kernel"], "true")

    def test_the_screen_model_runs_the_suites_and_the_tui_kernel_job(self) -> None:
        for path in ci_scope.TTY_SCREEN_MODEL:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), path)
                self.assertTrue(path.startswith(ci_scope.RUST_TUI_PREFIX), path)
                self.assertEqual(ci_scope.path_kind(path, self.layout), "suite-test")
                changes = [("M", path)]
                scope, reason = self.decide(changes)
                self.assertEqual(scope, "tests", reason)
                chosen = ci_scope.select(scope, changes, self.layout)
                self.assertTrue(chosen.units and chosen.tui_kernel and chosen.tui_rs, chosen)

    def test_a_workflow_of_its_own_for_the_rust_tui_takes_the_full_scope(self) -> None:
        self.assertFalse((ROOT / REMOVED_TUI_WORKFLOW).exists())
        self.assertFalse(ci_scope.is_ci(REMOVED_TUI_WORKFLOW))
        for status in ("A", "M", "D"):
            with self.subTest(status=status):
                scope, reason = self.decide([(status, REMOVED_TUI_WORKFLOW)])
                self.assertEqual(scope, "full", reason)

    def test_a_mixed_zig_and_rust_change_selects_what_the_zig_part_selects(self) -> None:
        zig = [("M", self.ZIG)]
        mixed = zig + [("M", self.RUST), ("M", "apps/cli/tui-rs/Cargo.toml")]
        zig_scope, _ = self.decide(zig)
        scope, reason = self.decide(mixed)
        self.assertEqual((zig_scope, scope), ("packages", "packages"), reason)
        chosen = ci_scope.select(scope, mixed, self.layout)
        self.assertEqual(chosen, ci_scope.select(zig_scope, zig, self.layout))
        self.assertEqual((chosen.packages, chosen.package_tests), (("cli", "launcher"), ("test:cli", "test:launcher")))
        self.assertTrue(chosen.integration and chosen.product and chosen.release)
        with_tests = [("M", "tests/cli_pty/cases/test_mcp_login.py"), ("M", self.RUST)]
        scope, reason = self.decide(with_tests)
        self.assertEqual(scope, "tests", reason)
        self.assertIn("only tests and the Rust TUI changed", reason)
        tests_only = ci_scope.select(scope, with_tests[:1], self.layout)
        self.assertFalse(tests_only.tui_kernel)
        self.assertFalse(tests_only.tui_rs)
        self.assertFalse(tests_only.tui_macos)
        self.assertEqual(ci_scope.select(scope, with_tests, self.layout),
                         dataclasses.replace(tests_only, tui_kernel=True, tui_rs=True, tui_macos=True))

    def test_a_mixed_change_keeps_its_inline_and_suite_narrowing(self) -> None:
        layout = inline_layout()
        zig = [("M", "packages/low/src/util/a.zig")]
        mixed = zig + [("M", self.RUST)]
        self.assertEqual(ci_scope.classify([path for _, path in mixed], layout=layout)[0], "packages")
        narrowed = ci_scope.select("packages", zig, layout, graph=inline_graph())
        chosen = ci_scope.select("packages", mixed, layout, graph=inline_graph())
        self.assertEqual(chosen.test_selection, "low=b,root,util.a top=uses_a cli=main")
        self.assertFalse(narrowed.tui_rs)
        self.assertFalse(narrowed.tui_macos)
        self.assertEqual(chosen, dataclasses.replace(narrowed, tui_rs=True, tui_macos=True))


ZIG_TUI_SCAN_ROOTS = ("apps/cli/tests", "tests", "packages", "apps/cli/src", "apps/metacodes", "src")


def _normalize_zig_path_literal(raw: str) -> str:
    normalized = raw.replace("\\\\", "/").replace("\\", "/")
    normalized = re.sub(r"/+", "/", normalized)
    while normalized.startswith("./"):
        normalized = normalized[2:]
    return normalized


def _is_full_tui_rs_path(normalized: str) -> bool:
    clean = normalized.rstrip("/")
    return clean == "apps/cli/tui-rs" or clean.startswith("apps/cli/tui-rs/")


def _emit_tuple_tui_rs_paths(parts: list[str], found: list[str]) -> None:
    if len(parts) < 2:
        return
    for start in range(len(parts)):
        segments = []
        for offset, norm in enumerate(parts[start:]):
            piece = norm
            if offset == 0:
                while piece.startswith("./"):
                    piece = piece[2:]
            stripped = piece.strip("/")
            if stripped:
                segments.append(stripped)
        if not segments:
            continue
        joined = re.sub(r"/+", "/", "/".join(segments))
        if _is_full_tui_rs_path(joined):
            if parts[-1].endswith("/") and not joined.endswith("/"):
                joined += "/"
            found.append(joined)
            return


def extract_zig_tui_rs_paths(text: str) -> tuple[str, ...]:
    if "tui-rs" not in text:
        return ()
    tokens = ci_scope.zig_closure.tokenize(text)
    found: list[str] = []
    for kind, token in tokens:
        if kind == "string":
            norm = _normalize_zig_path_literal(token[1:-1])
            if _is_full_tui_rs_path(norm):
                found.append(norm)
    stack: list[object] = []
    for index, (kind, token) in enumerate(tokens):
        if token in ("{", "(", "["):
            if stack and isinstance(stack[-1], list):
                _emit_tuple_tui_rs_paths(stack[-1][0], found)
                stack[-1][0] = []
                stack[-1][1] = True
            if token == "{" and index > 0 and tokens[index - 1][1] == ".":
                stack.append([[], False])
            else:
                stack.append(None)
            continue
        if token in ("}", ")", "]"):
            if stack:
                top = stack.pop()
                if isinstance(top, list):
                    _emit_tuple_tui_rs_paths(top[0], found)
            continue
        if not stack or not isinstance(stack[-1], list):
            continue
        frame = stack[-1]
        if not frame[1] and kind == "string":
            norm = _normalize_zig_path_literal(token[1:-1])
            if _is_full_tui_rs_path(norm):
                _emit_tuple_tui_rs_paths(frame[0], found)
                frame[0] = []
            else:
                frame[0].append(norm)
            frame[1] = True
        elif frame[1] and token == ",":
            frame[1] = False
        else:
            _emit_tuple_tui_rs_paths(frame[0], found)
            frame[0] = []
            frame[1] = token != ","
    return tuple(dict.fromkeys(found))


def uncovered_zig_tui_rs_paths(sources: dict[str, str], root: Path = ROOT) -> list[tuple[str, str]]:
    uncovered: list[tuple[str, str]] = []
    for rel_path, text in sorted(sources.items()):
        for ref in extract_zig_tui_rs_paths(text):
            clean = ref.rstrip("/")
            if ref.endswith("/") or (root / clean).is_dir():
                prefix = clean + "/"
                covered = any(prefix == d or prefix.startswith(d) for d, _ in ci_scope.TUI_CLI_TEST_INPUT_DIRS)
            else:
                covered = ci_scope.is_tui_cli_test_input(clean) or clean in ci_scope.TTY_SCREEN_MODEL
            if not covered:
                uncovered.append((rel_path, ref))
    return uncovered


class TuiCliTestInputTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        files, read = ci_scope.tree_sources(ROOT, None)
        cls.graph = ci_scope.suite_graph(files, read, cls.layout)

    def decide_and_select(self, changes):
        scope, reason = ci_scope.decide(
            "pull_request",
            "HEAD^1",
            "HEAD",
            lambda base, candidate: changes,
            layout=lambda: self.layout,
            requirement=lambda found: ci_scope.ci_requirement(found, lambda path: "", lambda path: ""),
        )
        chosen = ci_scope.select(scope, changes, self.layout, graph=self.graph)
        return scope, reason, chosen

    def assert_runs_the_readers_on_linux_and_preserves_tui(self, changes) -> None:
        scope, reason, chosen = self.decide_and_select(changes)
        self.assertEqual(scope, "tests", reason)
        self.assertIn("test:cli on Linux", reason)
        self.assertEqual(chosen.package_tests, ("test:cli",))
        self.assertTrue(chosen.suites and chosen.units)
        self.assertFalse(chosen.integration or chosen.product or chosen.release or chosen.offline_eval
                         or chosen.sdk or chosen.platform_gates, chosen)
        self.assertTrue(chosen.tui_kernel and chosen.tui_rs)
        ran = set(self.graph.suites) - set(chosen.skip_tests)
        self.assertLessEqual(set(ci_scope.TUI_CLI_TEST_INPUT_READERS), ran)
        self.assertEqual(ran, ci_scope.zig_closure.reaching(self.graph.suites, ci_scope.TUI_CLI_TEST_INPUT_READERS))
        self.assertEqual(ci_scope.local_commands(scope, chosen), [["zig", "build", "test:cli", "test:contract"]])
        self.assertIn("apps/cli/tests/suite.zig", ci_scope.suites_run(chosen))
        outputs = ci_scope.scope_outputs(scope, chosen, reason=reason)
        workflow = load_workflow()
        step = "Offline test suite (affected packages and integration)"
        self.assertIn(step, selected_steps(workflow["jobs"]["gates-linux"], {"leg": "units", "units": True},
                                           "Linux", outputs))

    def test_tui_commands_rs_runs_its_readers_on_linux_and_keeps_tui_jobs(self) -> None:
        for changes in (
            [("M", "apps/cli/tui-rs/src/commands/x.rs")],
            [("A", "apps/cli/tui-rs/src/commands/new_cmd.rs")],
            [("D", "apps/cli/tui-rs/src/commands/mod.rs")],
            [("M", "apps/cli/tui-rs/src/commands/x.rs"), ("M", "apps/cli/tui-rs/src/view/mod.rs")],
        ):
            with self.subTest(changes=changes):
                self.assert_runs_the_readers_on_linux_and_preserves_tui(changes)

    def test_tui_l10n_en_json_runs_its_readers_on_linux_and_keeps_tui_jobs(self) -> None:
        for status in ("A", "M", "D"):
            with self.subTest(status=status):
                self.assert_runs_the_readers_on_linux_and_preserves_tui([(status, "apps/cli/tui-rs/l10n/en.json")])

    def test_a_cli_change_beside_a_tui_input_still_selects_every_cli_suite(self) -> None:
        cli = [("M", "apps/cli/src/main.zig")]
        scope, reason, chosen = self.decide_and_select(cli + [("M", "apps/cli/tui-rs/l10n/en.json")])
        self.assertEqual(scope, "packages", reason)
        self.assertEqual(chosen.package_tests, ("test:cli", "test:launcher"))
        self.assertTrue(chosen.integration and chosen.product and chosen.release and chosen.platform_gates)
        self.assertNotIn(ci_scope.TUI_CLI_TEST_INPUT_READERS[0], chosen.skip_tests)
        beside_tests = [("M", "tests/component/auth_test.zig"), ("M", "apps/cli/tui-rs/l10n/en.json")]
        scope, reason, chosen = self.decide_and_select(beside_tests)
        self.assertEqual((scope, chosen.package_tests), ("tests", ()), reason)
        self.assertTrue(chosen.units and chosen.integration and chosen.product and chosen.platform_gates)

    def test_without_the_cli_test_step_every_platform_runs_the_unit_suite(self) -> None:
        layout = dataclasses.replace(self.layout, test_steps=self.layout.test_steps - {ci_scope.TUI_CLI_TEST_STEP})
        chosen = ci_scope.select("tests", [("M", "apps/cli/tui-rs/l10n/en.json")], layout)
        self.assertEqual(chosen.package_tests, ())
        self.assertTrue(chosen.units and chosen.platform_gates)

    def test_the_readers_are_every_zig_file_that_reads_a_tui_input(self) -> None:
        readers = set()
        for rel_root in ZIG_TUI_SCAN_ROOTS:
            for path in sorted((ROOT / rel_root).rglob("*.zig")):
                if extract_zig_tui_rs_paths(path.read_text(encoding="utf-8", errors="replace")):
                    readers.add(path.relative_to(ROOT).as_posix())
        self.assertEqual(readers, set(ci_scope.TUI_CLI_TEST_INPUT_READERS))
        self.assertLessEqual(readers, set(self.graph.suites))
        for reader in readers:
            self.assertEqual(self.layout.package(reader), "cli")

    def test_other_tui_rs_files_keep_baseline_selection_without_cli(self) -> None:
        changes = [("M", "apps/cli/tui-rs/src/view/mod.rs")]
        scope, reason, chosen = self.decide_and_select(changes)
        self.assertEqual(scope, "tests", reason)
        self.assertTrue(chosen.suites and chosen.tui_kernel and chosen.tui_rs)
        self.assertFalse(chosen.units or chosen.integration or chosen.product or chosen.release
                         or chosen.offline_eval or chosen.sdk, chosen)
        self.assertEqual((chosen.packages, chosen.package_tests, chosen.script_tests), ((), (), ()))
        self.assertEqual(ci_scope.suites_run(chosen), ())

    def test_every_zig_test_tui_rs_path_is_covered_by_ci_scope(self) -> None:
        sources: dict[str, str] = {}
        for rel_root in ZIG_TUI_SCAN_ROOTS:
            base = ROOT / rel_root
            if not base.exists():
                continue
            for path in sorted(base.rglob("*.zig")):
                rel = path.relative_to(ROOT).as_posix()
                sources[rel] = path.read_text(encoding="utf-8", errors="replace")
        parity = "apps/cli/tests/component/session_api_parity_test.zig"
        parity_paths = extract_zig_tui_rs_paths(sources[parity])
        self.assertIn("apps/cli/tui-rs/src/commands", parity_paths)
        self.assertEqual(uncovered_zig_tui_rs_paths({parity: sources[parity]}), [])
        self.assertEqual(extract_zig_tui_rs_paths(sources["apps/cli/tests/component/vterm.zig"]), ())
        self.assertEqual(extract_zig_tui_rs_paths(sources["apps/cli/tests/component/vterm_test.zig"]), ())
        self.assertEqual(uncovered_zig_tui_rs_paths(sources), [])

    def test_guard_rejects_unregistered_zig_tui_rs_paths(self) -> None:
        fake_literal = {
            "apps/cli/tests/component/fake_test.zig": 'const p = "apps/cli/tui-rs/src/foo.rs";\n',
        }
        self.assertEqual(
            uncovered_zig_tui_rs_paths(fake_literal),
            [("apps/cli/tests/component/fake_test.zig", "apps/cli/tui-rs/src/foo.rs")],
        )
        fake_join = {
            "apps/cli/tests/component/fake_join_test.zig": (
                'const p = try std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "src", "foo.rs" });\n'
            ),
        }
        self.assertEqual(
            uncovered_zig_tui_rs_paths(fake_join),
            [("apps/cli/tests/component/fake_join_test.zig", "apps/cli/tui-rs/src/foo.rs")],
        )
        fake_dir = {
            "apps/cli/tests/component/fake_dir_test.zig": (
                'const d = try std.fs.path.join(a, &.{ root, "apps", "cli", "tui-rs", "src", "view" });\n'
            ),
        }
        self.assertEqual(
            uncovered_zig_tui_rs_paths(fake_dir),
            [("apps/cli/tests/component/fake_dir_test.zig", "apps/cli/tui-rs/src/view")],
        )
        registered = {
            "apps/cli/tests/component/ok_test.zig": (
                'const a = "apps/cli/tui-rs/l10n/en.json";\n'
                'const b = &.{ "apps", "cli", "tui-rs", "src", "commands" };\n'
                '//! apps/cli/tui-rs/src/ignored_comment.rs\n'
            ),
        }
        self.assertEqual(uncovered_zig_tui_rs_paths(registered), [])

    def test_guard_handles_sibling_strings_arrays_non_rs_and_windows_slashes(self) -> None:
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/cmd_json_lit.zig": 'const p = "apps/cli/tui-rs/src/commands/foo.json";\n',
                "apps/cli/tests/component/cmd_json_join.zig": (
                    'const p = try std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "src", "commands", "foo.json" });\n'
                ),
            }),
            [
                ("apps/cli/tests/component/cmd_json_join.zig", "apps/cli/tui-rs/src/commands/foo.json"),
                ("apps/cli/tests/component/cmd_json_lit.zig", "apps/cli/tui-rs/src/commands/foo.json"),
            ],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/zh_lit.zig": 'const p = "apps/cli/tui-rs/l10n/zh-CN.json";\n',
                "apps/cli/tests/component/zh_join.zig": (
                    'const p = try std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "l10n", "zh-CN.json" });\n'
                ),
            }),
            [
                ("apps/cli/tests/component/zh_join.zig", "apps/cli/tui-rs/l10n/zh-CN.json"),
                ("apps/cli/tests/component/zh_lit.zig", "apps/cli/tui-rs/l10n/zh-CN.json"),
            ],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/call_arg.zig": 'try checkLocale("apps/cli/tui-rs/l10n/en.json", "en");\n',
            }),
            [],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/arr_two_paths.zig": (
                    'const xs = [_][]const u8{ "apps/cli/tui-rs/src/commands/mod.rs", "apps/cli/tui-rs/src/foo.rs" };\n'
                ),
            }),
            [("apps/cli/tests/component/arr_two_paths.zig", "apps/cli/tui-rs/src/foo.rs")],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/arr_json_and_rs.zig": (
                    'const xs = [_][]const u8{ "apps/cli/tui-rs/src/commands/foo.json", "bar.rs" };\n'
                ),
            }),
            [("apps/cli/tests/component/arr_json_and_rs.zig", "apps/cli/tui-rs/src/commands/foo.json")],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/win_slashes.zig": 'const p = "apps\\\\cli\\\\tui-rs\\\\src\\\\foo.rs";\n',
            }),
            [("apps/cli/tests/component/win_slashes.zig", "apps/cli/tui-rs/src/foo.rs")],
        )
        self.assertEqual(
            uncovered_zig_tui_rs_paths({
                "apps/cli/tests/component/nested_tuple.zig": (
                    'const cfg = .{ .p = try std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "src", "nested.rs" }) };\n'
                    'const pair = .{ "apps/cli/tui-rs/src/commands/foo.json", "bar.rs" };\n'
                ),
            }),
            [
                ("apps/cli/tests/component/nested_tuple.zig", "apps/cli/tui-rs/src/commands/foo.json"),
                ("apps/cli/tests/component/nested_tuple.zig", "apps/cli/tui-rs/src/nested.rs"),
            ],
        )


class TuiKernelTest(unittest.TestCase):
    JOB = "tui-kernel"
    SWITCH = "env.TUI_KERNEL != 'false'"

    def setUp(self) -> None:
        self.layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        self.workflow_text = WORKFLOW.read_text(encoding="utf-8")

    def chosen(self, changes, after=None):
        before = {ci_scope.CI_WORKFLOW_PATH: self.workflow_text}
        requirement = ci_scope.ci_requirement(changes, lambda path: before.get(path, ""),
                                              lambda path: (after or before).get(path, ""))
        scope, reason = ci_scope.decide("pull_request", "HEAD^1", "HEAD", lambda base, candidate: changes,
                                        layout=lambda: self.layout, requirement=lambda found: requirement)
        return scope, reason, ci_scope.select(scope, changes, self.layout, requirement=requirement)

    def test_a_documentation_only_change_does_not_run_it(self) -> None:
        for changes in ([("M", "doc/CI_DESIGN.md")], [("M", "README.md"), ("A", "doc/NEW.md")],
                        [("M", "CHANGELOG.md")], [("D", "doc/TUI_RS.md")]):
            with self.subTest(changes=changes):
                scope, reason, chosen = self.chosen(changes)
                self.assertEqual(scope, "docs", reason)
                self.assertFalse(chosen.tui_kernel)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_kernel"], "false")

    def test_a_rust_tui_change_runs_it(self) -> None:
        for path in ("apps/cli/tui-rs/src/kernel/real.rs", "apps/cli/tui-rs/Cargo.lock",
                     "apps/cli/tui-rs/agentcore-sys/build.rs", "apps/cli/tui-rs/tests/launcher_smoke.rs",
                     "apps/cli/tui-rs/agentcore-lock/x86_64-linux-gnu.json", "apps/cli/tui-rs/README.md"):
            for changes in ([("M", path)], [("D", path)], [("M", path), ("M", "doc/API.md")]):
                with self.subTest(changes=changes):
                    scope, reason, chosen = self.chosen(changes)
                    self.assertEqual(scope, "tests", reason)
                    self.assertTrue(chosen.tui_kernel)
                    self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_kernel"], "true")
                    self.assertFalse(chosen.units or chosen.sdk, chosen)

    def test_a_change_to_the_kernel_it_links_runs_it(self) -> None:
        for path in ("sdk/metask/agentcore.h", "packages/agentcore/abi_v1.zig", "sdk/rust/src/lib.rs",
                     "packages/coding/src/core/agent_loop.zig", "packages/session/src/root.zig",
                     "packages/lsp/src/root.zig", "packages/base/src/version.zig"):
            with self.subTest(path=path):
                scope, reason, chosen = self.chosen([("M", path)])
                self.assertIn(scope, ("packages", "products"), reason)
                self.assertIn("agentcore", chosen.packages)
                self.assertTrue(chosen.tui_kernel)

    def test_a_change_to_the_launcher_that_hands_over_runs_it(self) -> None:
        for path in ("apps/metacodes/main.zig", "apps/cli/src/main.zig", "apps/cli/src/tui_handoff.zig",
                     "packages/runner/src/startup.zig",
                     "packages/runner/src/arguments.zig", "src/internal.zig"):
            with self.subTest(path=path):
                scope, reason, chosen = self.chosen([("M", path)])
                self.assertEqual(scope, "packages", reason)
                self.assertNotIn("agentcore", chosen.packages)
                self.assertTrue(chosen.tui_kernel)

    def test_what_neither_the_tui_the_kernel_nor_the_hand_over_reads_does_not_run_it(self) -> None:
        for path, expected in (("apps/cli/src/session_service.zig", "packages"), ("apps/cli/src/web/server.zig", "packages"),
                               ("apps/cli/src/app/update_notice.zig", "packages"),
                               ("apps/cli/tests/component/tui_handoff_test.zig", "packages"),
                               ("tests/cli_pty/cases/test_mcp_login.py", "tests"), ("tests/cli_pty/pty_cli.py", "tests"),
                               ("scripts/tests/test_lint.py", "tests"), ("scripts/eval/run.py", "eval"),
                               (ci_scope.CI_SCOPE_SCRIPT, "ci"),
                               ("build/checks.zig", "ci"), ("build/eval.zig", "ci")):
            with self.subTest(path=path):
                scope, reason, chosen = self.chosen([("M", path)])
                self.assertEqual(scope, expected, reason)
                self.assertFalse(chosen.tui_kernel)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_kernel"], "false")

    def test_the_full_products_and_failed_scopes_run_it(self) -> None:
        self.assertTrue(ci_scope.select("full").tui_kernel)
        self.assertTrue(ci_scope.select("products", layout=self.layout).tui_kernel)
        self.assertEqual(ci_scope.scope_outputs("full", ci_scope.select("full"))["tui_kernel"], "true")
        scope, reason, chosen = self.chosen([("M", "build.zig")])
        self.assertEqual(scope, "full", reason)
        self.assertTrue(chosen.tui_kernel)
        self.assertFalse(ci_scope.select("eval").tui_kernel)

    def test_a_changed_step_of_the_job_and_the_build_domain_it_runs_select_it(self) -> None:
        after = {ci_scope.CI_WORKFLOW_PATH: edited("run: scripts/ci_tui_kernel.sh ${{ matrix.target }}",
                                                   "run: scripts/ci_tui_kernel.sh ${{ matrix.target }} again",
                                                   self.workflow_text)}
        scope, reason, chosen = self.chosen([("M", ci_scope.CI_WORKFLOW_PATH)], after)
        self.assertEqual(scope, "ci", reason)
        self.assertIn("tui_kernel", reason)
        self.assertTrue(chosen.tui_kernel)
        self.assertFalse(chosen.units or chosen.product or chosen.release or chosen.sdk, chosen)
        for path in ("build/agentcore.zig", "build/agentcore_bundle_sources.zig", "build/spawn_serial.zig"):
            with self.subTest(path=path):
                self.assertIn("tui_kernel", ci_scope.BUILD_DOMAINS[path])
                self.assertTrue(self.chosen([("M", path)])[2].tui_kernel)

    def test_the_summary_reports_the_decision(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for changes, kernel_dec, macos_dec in (
                ([("M", "doc/API.md")], "Skip", "Skip"),
                ([("M", "sdk/metask/agentcore.h")], "Run", "Skip"),
                ([("M", "apps/cli/tui-rs/src/main.rs")], "Run", "Run"),
            ):
                destination = Path(tmp) / f"{kernel_dec}-{macos_dec}.md"
                scope, reason, chosen = self.chosen(changes)
                ci_scope.write_summary(str(destination), "pull_request", "base", "HEAD", scope, reason, changes,
                                       selection=chosen, layout=self.layout)
                summary = destination.read_text(encoding="utf-8")
                self.assertIn(f"| Rust TUI on this tree's kernel | {kernel_dec} |", summary)
                self.assertIn(f"| Rust TUI on macOS | {macos_dec} |", summary)

    def test_the_job_reads_the_switch_and_reports_under_its_own_name(self) -> None:
        workflow = load_workflow()
        job = workflow["jobs"][self.JOB]
        self.assertEqual(workflow["jobs"]["scope"]["outputs"]["tui_kernel"], "${{ steps.decide.outputs.tui_kernel }}")
        self.assertEqual(workflow["jobs"]["scope"]["outputs"]["tui_macos"], "${{ steps.decide.outputs.tui_macos }}")
        self.assertEqual(job["needs"], "scope")
        self.assertEqual(job["if"], "${{ !cancelled() }}")
        self.assertEqual(job["name"], "TUI kernel (${{ matrix.os }})")
        self.assertEqual(job["env"]["TUI_KERNEL"], "${{ needs.scope.outputs.tui_kernel }}")
        self.assertEqual(job["env"]["TUI_MACOS"], "${{ needs.scope.outputs.tui_macos }}")
        gated = [step for step in job["steps"] if step_label(step) != "Change scope"]
        self.assertEqual([step_label(step) for step in job["steps"] if self.SWITCH not in step.get("if", "")],
                         ["Change scope"])
        rows = job["strategy"]["matrix"]["include"]
        self.assertEqual({(row["os"], row["runner"], row["target"]) for row in rows},
                         {("Linux", "ubuntu-latest", "x86_64-linux-gnu"), ("macOS", "macos-latest", "aarch64-macos"),
                          ("Windows", "windows-latest", "x86_64-windows-msvc")})
        for row in rows:
            for switch, tui_macos in itertools.product(("false", "true", ""), ("false", "true", "")):
                skipped = switch == "false" or (row["os"] == "macOS" and tui_macos == "false")
                expected = "ubuntu-latest" if skipped else row["runner"]
                with self.subTest(os=row["os"], switch=switch, tui_macos=tui_macos):
                    values = {
                        "needs.scope.outputs.tui_kernel": switch,
                        "needs.scope.outputs.tui_macos": tui_macos,
                        **{f"matrix.{k}": v for k, v in row.items()},
                    }
                    self.assertEqual(runner_selected(job["runs-on"], values), expected)
                    for step in gated:
                        self.assertEqual(
                            gate_step_selected(step, row, row["os"], TUI_KERNEL=switch, TUI_MACOS=tui_macos),
                            not skipped,
                            step_label(step),
                        )

    def test_macos_runs_only_for_direct_tui_changes_or_runs_without_diff(self) -> None:
        self.assertTrue(ci_scope.select("full").tui_macos)
        self.assertTrue(ci_scope.select("products", layout=self.layout).tui_macos)
        self.assertTrue(ci_scope.select("ci", [("M", ci_scope.CI_SCOPE_SCRIPT)]).tui_macos)
        self.assertTrue(ci_scope.select("packages", [("M", "packages/base/src/version.zig")], layout=None).tui_macos)
        for path in ("apps/cli/tui-rs/src/main.rs", "apps/cli/src/main.zig", "apps/metacodes/main.zig",
                     "apps/cli/src/tui_handoff.zig", "scripts/ci_tui_kernel.sh", "scripts/ci_tui_rs.sh"):
            with self.subTest(direct=path):
                scope, _, chosen = self.chosen([("M", path)])
                self.assertTrue(chosen.tui_macos)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_macos"], "true")
        for path in ("packages/agentcore/abi_v1.zig", "packages/base/src/version.zig",
                     "packages/coding/src/core/agent_loop.zig", "build.zig", ".github/workflows/release.yml",
                     "build/agentcore.zig", "build/spawn_serial.zig"):
            with self.subTest(indirect=path):
                scope, _, chosen = self.chosen([("M", path)])
                self.assertTrue(chosen.tui_kernel)
                self.assertFalse(chosen.tui_macos)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_macos"], "false")
        _, _, mixed_build = self.chosen([("M", "build/agentcore.zig"), ("M", "build.zig")])
        self.assertFalse(mixed_build.tui_macos)
        cli_pty_after = {ci_scope.CI_WORKFLOW_PATH: edited("run: scripts/ci_cli_pty.sh",
                                                           "run: scripts/ci_cli_pty.sh again",
                                                           self.workflow_text)}
        _, _, cli_pty_chosen = self.chosen([("M", ci_scope.CI_WORKFLOW_PATH)], cli_pty_after)
        self.assertTrue(cli_pty_chosen.tui_kernel)
        self.assertFalse(cli_pty_chosen.tui_macos)
        tui_kernel_after = {ci_scope.CI_WORKFLOW_PATH: edited("run: scripts/ci_tui_kernel.sh ${{ matrix.target }}",
                                                              "run: scripts/ci_tui_kernel.sh ${{ matrix.target }} again",
                                                              self.workflow_text)}
        _, _, tui_kernel_chosen = self.chosen([("M", ci_scope.CI_WORKFLOW_PATH)], tui_kernel_after)
        self.assertTrue(tui_kernel_chosen.tui_kernel and tui_kernel_chosen.tui_macos)

    def test_main_outputs_tui_macos_for_events_migration_and_decide_errors(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()

            def run_git(*argv: str) -> None:
                subprocess.run(["git", *argv], cwd=str(repo), check=True, capture_output=True)

            run_git("init", "-q")
            run_git("config", "user.email", "test@example.com")
            run_git("config", "user.name", "Test")
            (repo / "build.zig").write_text(FIXTURE_BUILD, encoding="utf-8")
            (repo / "build.zig.zon").write_text('.{ .version = "1.2.3-dev" }\n', encoding="utf-8")
            (repo / ci_scope.LAYERS).write_text(FIXTURE_LAYERS, encoding="utf-8")
            (repo / ci_scope.LAYER_BASELINE).write_text(FIXTURE_BASELINE, encoding="utf-8")
            (repo / "README.md").write_text("readme\n", encoding="utf-8")
            (repo / "release").mkdir()
            (repo / "release/documents.json").write_text(json.dumps({
                "schema": "metacodes.release-documents/v1",
                "files": [{"source": "README.md", "destination": "share/doc/README.md"}],
            }), encoding="utf-8")
            (repo / ci_scope.PROTOCOL).parent.mkdir(parents=True, exist_ok=True)
            (repo / ci_scope.PROTOCOL).write_text(
                json.dumps({"implementation_paths": ["build.zig"], "budget": 0}), encoding="utf-8"
            )
            (repo / "src/mid").mkdir(parents=True)
            (repo / "src/mid/a.zig").write_text("x\n", encoding="utf-8")
            run_git("add", ".")
            run_git("commit", "-q", "-m", "base")
            (repo / "src/mid/a.zig").write_text("pub const a = 1;\n", encoding="utf-8")
            run_git("add", ".")
            run_git("commit", "-q", "-m", "indirect")

            def run_main(event: str, base: str, labels: str = "") -> dict:
                out = Path(tmp) / f"out-{event}-{labels or 'none'}.txt"
                if out.exists():
                    out.unlink()
                with redirect_stdout(io.StringIO()):
                    rc = ci_scope.main([
                        "--repo-root", str(repo),
                        "--event", event,
                        "--base", base,
                        "--candidate", "HEAD",
                        "--labels", labels,
                        "--github-output", str(out),
                    ])
                self.assertEqual(rc, 0)
                return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())

            self.assertEqual(run_main("schedule", "")["tui_macos"], "true")
            self.assertEqual(run_main("workflow_dispatch", "")["tui_macos"], "true")
            pr = run_main("pull_request", "HEAD^1")
            self.assertEqual((pr["scope"], pr["tui_macos"]), ("packages", "false"))
            mig = run_main("pull_request", "HEAD^1", labels="migration")
            self.assertEqual((mig["scope"], mig["tui_macos"]), ("full", "false"))

            (repo / ci_scope.LAYERS).write_text("BROKEN ZON\n", encoding="utf-8")
            run_git("add", ci_scope.LAYERS)
            run_git("commit", "-q", "-m", "broken")
            failed = run_main("pull_request", "HEAD^1")
            self.assertEqual(failed["scope"], "full")
            self.assertTrue(failed["reason"].startswith(ci_scope.SCOPE_CHECK_FAILED), failed["reason"])
            self.assertEqual(failed["tui_macos"], "true")

    def test_no_other_job_waits_for_it(self) -> None:
        for name, job in load_workflow()["jobs"].items():
            needs = job.get("needs", [])
            with self.subTest(job=name):
                self.assertNotIn(self.JOB, [needs] if isinstance(needs, str) else needs)

    def test_it_builds_the_kernel_and_the_launcher_from_the_tree_and_runs_the_smoke(self) -> None:
        job = load_workflow()["jobs"][self.JOB]
        runs = [step["run"] for step in job["steps"] if "ci_tui_kernel.sh" in step.get("run", "")]
        self.assertEqual(runs, ["scripts/ci_tui_kernel.sh ${{ matrix.target }}"])
        self.assertNotIn("agentcore-lock", json.dumps(job))
        script = TUI_KERNEL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('zig build agentcore:rust -Dtarget="$target" -Doptimize=ReleaseSafe', script)
        self.assertIn("zig build dev", script)
        self.assertIn("cargo test --locked --no-fail-fast --features kernel", script)
        self.assertIn('export PATH="$bundle/bin:$PATH"\nrg --version', script)
        self.assertIn("METACODES_TUI_SKIP_LOG=", script)
        self.assertIn("grep -v $'^environment\\t' \"$skips\"", script)
        self.assertNotIn("agentcore-lock", script)
        self.assertNotIn("fetch-bundle", script)
        smoke = re.search(r"^smoke=(\w+)$", script, re.MULTILINE).group(1)
        test = (ROOT / "apps/cli/tui-rs/tests/launcher_smoke.rs").read_text(encoding="utf-8")
        self.assertIn(f"fn {smoke}()", test)
        self.assertIn('--test launcher_smoke -- --ignored --exact "$smoke"', script)
        self.assertIn("METACODES_TEST_CLI_BIN=", script)
        self.assertIn('const LAUNCHER_ENV: &str = "METACODES_TEST_CLI_BIN";', test)
        support = (ROOT / "apps/cli/tui-rs/tests/kernel_support/mod.rs").read_text(encoding="utf-8")
        self.assertIn('pub const SKIP_LOG_ENV: &str = "METACODES_TUI_SKIP_LOG";', support)

    def session_peer_step(self) -> str:
        script = TUI_KERNEL_SCRIPT.read_text(encoding="utf-8")
        start = script.index('echo "::group::Build session_peer')
        end = script.index('echo "::endgroup::"', start)
        self.assertLess(script.index("zig build agentcore:rust"), start)
        self.assertLess(end, script.index("cargo test --locked --no-fail-fast --features kernel"))
        return script[start:end]

    def run_session_peer_step(self, windows: str, zig: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as temp:
            setup = (f"set -euo pipefail\nwindows={windows}\ntarget=any\ntemp=.\nnative_path() {{ echo \"native:$1\"; }}\n"
                     f"zig() {{ mkdir -p tui-kernel-peer/bin; {zig}; }}\n")
            return subprocess.run(["bash", "-c", setup + self.session_peer_step() + '\necho "peer=$METACODES_SESSION_PEER"\n'],
                                  cwd=temp, capture_output=True, text=True, timeout=60)

    def test_the_kernel_tests_get_the_session_peer_built_from_this_tree(self) -> None:
        step = self.session_peer_step()
        self.assertIn('zig build session-peer -Dtarget="$target" --prefix', step)
        self.assertNotIn("-Doptimize=", step)
        share = (ROOT / "apps/cli/tui-rs/tests/kernel_share.rs").read_text(encoding="utf-8")
        self.assertIn('const PEER_ENV: &str = "METACODES_SESSION_PEER";', share)
        for windows, name in (("0", "session_peer"), ("1", "session_peer.exe")):
            with self.subTest(windows=windows):
                ran = self.run_session_peer_step(windows, f": > tui-kernel-peer/bin/{name}")
                self.assertEqual(ran.returncode, 0, ran.stderr)
                self.assertIn(f"peer=native:./tui-kernel-peer/bin/{name}\n", ran.stdout)

    def test_no_session_peer_fails_the_job_before_the_tests(self) -> None:
        for windows in ("0", "1"):
            for zig in ("return 1", ":"):
                with self.subTest(windows=windows, zig=zig):
                    ran = self.run_session_peer_step(windows, zig)
                    self.assertNotEqual(ran.returncode, 0)
                    self.assertNotIn("peer=", ran.stdout)

    def test_windows_runs_the_tests_without_the_unix_launcher_smoke(self) -> None:
        script = TUI_KERNEL_SCRIPT.read_text(encoding="utf-8")
        self.assertIn('*-windows-*) windows=1 ;;', script)
        branch = script[script.index('if [ "$windows" = 1 ]; then\n  echo'):script.index('echo "::group::Rust TUI tests')]
        self.assertIn("zig build dev", branch.split("else", 1)[1])
        self.assertIn("--test launcher_smoke", branch.split("else", 1)[1])
        self.assertNotIn("zig build dev", branch.split("else", 1)[0])
        self.assertIn("cargo test --locked --no-fail-fast --features kernel", script[script.index('echo "::group::Rust TUI tests'):])


class TuiRsTest(unittest.TestCase):
    REQUIRED = "tui-rs-linux"
    OTHERS = "tui-rs"
    SWITCH = "env.TUI_RS != 'false'"
    FAST = "env.FAST_PATH != 'true'"
    REQUIRED_NAME = "TUI (Rust, Linux)"

    def setUp(self) -> None:
        self.layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None), ci_scope.build_parts(ROOT, None))
        self.workflow_text = WORKFLOW.read_text(encoding="utf-8")

    def chosen(self, changes, after=None):
        before = {ci_scope.CI_WORKFLOW_PATH: self.workflow_text}
        requirement = ci_scope.ci_requirement(changes, lambda path: before.get(path, ""),
                                              lambda path: (after or before).get(path, ""))
        scope, reason = ci_scope.decide("pull_request", "HEAD^1", "HEAD", lambda base, candidate: changes,
                                        layout=lambda: self.layout, requirement=lambda found: requirement)
        return scope, reason, ci_scope.select(scope, changes, self.layout, requirement=requirement)

    def test_a_rust_tui_change_runs_it_and_no_zig_suite(self) -> None:
        for path in ("apps/cli/tui-rs/src/main.rs", "apps/cli/tui-rs/Cargo.lock",
                     "apps/cli/tui-rs/tests/installed_first_frame.rs", "apps/cli/tui-rs/scripts/first-frame.sh",
                     "apps/cli/tui-rs/agentcore-lock/aarch64-macos.json", "apps/cli/tui-rs/README.md",
                     "apps/cli/tui-rs/third_party/crossterm/src/event/source/unix/mio.rs",
                     "apps/cli/tui-rs/third_party/crossterm/Cargo.toml"):
            for changes in ([("M", path)], [("A", path)], [("M", path), ("M", "doc/API.md")]):
                with self.subTest(changes=changes):
                    scope, reason, chosen = self.chosen(changes)
                    self.assertEqual(scope, "tests", reason)
                    self.assertTrue(chosen.tui_rs)
                    self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_rs"], "true")
                    self.assertFalse(chosen.units or chosen.integration or chosen.product or chosen.release
                                     or chosen.sdk, chosen)

    def test_every_file_outside_the_tree_its_tests_or_the_hand_over_read_runs_it(self) -> None:
        self.assertIn("apps/cli/src/main.zig", ci_scope.TUI_KERNEL_FILES)
        for path in ci_scope.TUI_KERNEL_FILES:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), path)
                _, reason, chosen = self.chosen([("M", path)])
                self.assertTrue(chosen.tui_rs and chosen.tui_kernel, reason)

    def test_shared_http_proxy_vectors_selects_zig_units_and_rust_tui(self) -> None:
        path = "tests/fixtures/http_proxy_vectors.json"
        self.assertIn(path, ci_scope.TUI_KERNEL_FILES)
        scope, reason, chosen = self.chosen([("M", path)])
        self.assertEqual(scope, "tests", reason)
        self.assertTrue(chosen.suites and chosen.units, chosen)
        self.assertEqual(chosen.package_tests, ())
        self.assertEqual(chosen.test_selection, "")
        self.assertTrue(chosen.tui_rs and chosen.tui_kernel and chosen.tui_macos, chosen)
        outputs = ci_scope.scope_outputs(scope, chosen, reason=reason)
        self.assertEqual(outputs["units"], "true")
        self.assertEqual(outputs["package_tests"], "")
        self.assertEqual(outputs["tui_rs"], "true")
        self.assertEqual(outputs["tui_kernel"], "true")
        self.assertEqual(outputs["tui_macos"], "true")

    def test_the_kernel_of_this_tree_alone_leaves_it_to_the_tui_kernel_job(self) -> None:
        for path in ("sdk/metask/agentcore.h", "packages/agentcore/abi_v1.zig", "packages/runner/src/startup.zig"):
            with self.subTest(path=path):
                scope, reason, chosen = self.chosen([("M", path)])
                self.assertEqual(scope, "packages", reason)
                self.assertTrue(chosen.tui_kernel)
                self.assertFalse(chosen.tui_rs)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_rs"], "false")

    def test_documentation_tests_and_the_rest_of_cli_do_not_run_it(self) -> None:
        for path, expected in (("doc/CI_DESIGN.md", "docs"), ("apps/cli/src/web/server.zig", "packages"),
                               ("tests/cli_pty/cases/test_mcp_login.py", "tests"), ("scripts/eval/run.py", "eval"),
                               ("scripts/tests/test_lint.py", "tests"), ("build/checks.zig", "ci")):
            with self.subTest(path=path):
                scope, reason, chosen = self.chosen([("M", path)])
                self.assertEqual(scope, expected, reason)
                self.assertFalse(chosen.tui_rs)
                self.assertEqual(ci_scope.scope_outputs(scope, chosen)["tui_rs"], "false")

    def test_the_full_products_and_failed_scopes_run_it(self) -> None:
        self.assertTrue(ci_scope.select("full").tui_rs)
        self.assertTrue(ci_scope.select("products", layout=self.layout).tui_rs)
        self.assertEqual(ci_scope.scope_outputs("full", ci_scope.select("full"))["tui_rs"], "true")
        scope, reason, chosen = self.chosen([("M", "packages/base/src/version.zig")])
        self.assertEqual(scope, "products", reason)
        self.assertTrue(chosen.tui_rs)
        self.assertFalse(ci_scope.select("eval").tui_rs)
        self.assertFalse(ci_scope.select("docs").tui_rs)

    def test_a_changed_step_of_the_shared_steps_selects_it_and_nothing_else(self) -> None:
        after = {ci_scope.CI_WORKFLOW_PATH: edited("run: scripts/ci_tui_rs.sh ${{ matrix.target }}",
                                                   "run: scripts/ci_tui_rs.sh ${{ matrix.target }} again",
                                                   self.workflow_text)}
        scope, reason, chosen = self.chosen([("M", ci_scope.CI_WORKFLOW_PATH)], after)
        self.assertEqual(scope, "ci", reason)
        self.assertTrue(chosen.tui_rs and chosen.tui_macos)
        self.assertFalse(chosen.tui_kernel or chosen.units or chosen.product or chosen.release
                         or chosen.sdk, chosen)
        self.assertEqual(ci_scope.JOB_LEGS[self.REQUIRED], ("tui_rs", "tui_macos"))
        self.assertEqual(ci_scope.JOB_LEGS[self.OTHERS], ("tui_rs", "tui_macos"))

    def test_the_summary_reports_the_decision(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for changes, decision in (([("M", "doc/API.md")], "Skip"), ([("M", "apps/cli/tui-rs/src/main.rs")], "Run")):
                destination = Path(tmp) / f"{decision}.md"
                scope, reason, chosen = self.chosen(changes)
                ci_scope.write_summary(str(destination), "pull_request", "base", "HEAD", scope, reason, changes,
                                       selection=chosen, layout=self.layout)
                self.assertIn(f"| Rust TUI on its released kernel | {decision} |",
                              destination.read_text(encoding="utf-8"))

    def test_the_jobs_read_the_switch_on_every_platform_and_report_under_their_own_names(self) -> None:
        workflow = load_workflow()
        self.assertEqual(workflow["jobs"]["scope"]["outputs"]["tui_rs"], "${{ steps.decide.outputs.tui_rs }}")
        self.assertEqual(workflow["jobs"]["scope"]["outputs"]["tui_macos"], "${{ steps.decide.outputs.tui_macos }}")
        platforms = {}
        for job_id in (self.REQUIRED, self.OTHERS):
            job = workflow["jobs"][job_id]
            with self.subTest(job=job_id):
                self.assertEqual(job["needs"], ["release-fast-path", "scope"])
                self.assertEqual(job["if"], "${{ !cancelled() }}")
                self.assertEqual(job["name"], "TUI (Rust, ${{ matrix.os }})")
                self.assertEqual(job["env"]["TUI_RS"], "${{ needs.scope.outputs.tui_rs }}")
                self.assertEqual(job["env"]["TUI_MACOS"], "${{ needs.scope.outputs.tui_macos }}")
                self.assertEqual(job["env"]["FAST_PATH"], "${{ needs.release-fast-path.outputs.fast }}")
                self.assertEqual(job["steps"], workflow["jobs"][self.REQUIRED]["steps"])
                gated = [step for step in job["steps"] if step_label(step) != "Change scope"]
                self.assertTrue(gated)
                for step in gated:
                    self.assertTrue(step["if"].startswith(f"{self.SWITCH} && {self.FAST}"), step_label(step))
            for row in job["strategy"]["matrix"]["include"]:
                platforms[(row["os"], row["runner"], row["target"])] = job_id
                for fast, switch, tui_macos in itertools.product(("true", "false", ""), ("true", "false", ""),
                                                                 ("true", "false", "")):
                    skipped = fast == "true" or switch == "false" or (row["os"] == "macOS" and tui_macos == "false")
                    expected = "ubuntu-latest" if skipped else row["runner"]
                    with self.subTest(os=row["os"], fast=fast, switch=switch, tui_macos=tui_macos):
                        values = {
                            "needs.scope.outputs.tui_rs": switch,
                            "needs.scope.outputs.tui_macos": tui_macos,
                            "needs.release-fast-path.outputs.fast": fast,
                            **{f"matrix.{k}": v for k, v in row.items()},
                        }
                        self.assertEqual(runner_selected(job["runs-on"], values), expected)
                        for step in gated:
                            runs = gate_step_selected(step, row, row["os"], TUI_RS=switch, TUI_MACOS=tui_macos,
                                                      FAST_PATH=fast)
                            if step_label(step) in ("Check out the bundle reader and release ledger",
                                                    "Fetch the locked AgentCore bundle"):
                                expected_run = not skipped and row["os"] != "Windows"
                            else:
                                expected_run = not skipped
                            self.assertEqual(runs, expected_run, step_label(step))
        self.assertEqual(platforms, {("Linux", "ubuntu-latest", "x86_64-linux-gnu"): self.REQUIRED,
                                     ("macOS", "macos-latest", "aarch64-macos"): self.OTHERS,
                                     ("Windows", "windows-latest", "x86_64-windows-msvc"): self.OTHERS})

    def test_the_check_to_require_is_linux_alone_and_nothing_waits_for_the_others(self) -> None:
        jobs = load_workflow()["jobs"]
        required = jobs[self.REQUIRED]
        self.assertEqual([row["os"] for row in required["strategy"]["matrix"]["include"]], ["Linux"])
        self.assertEqual(required["name"].replace("${{ matrix.os }}", "Linux"), self.REQUIRED_NAME)
        self.assertIn(self.REQUIRED, jobs["full-pr-evidence"]["needs"])
        for name, job in jobs.items():
            needs = job.get("needs", [])
            with self.subTest(job=name):
                self.assertNotIn(self.OTHERS, [needs] if isinstance(needs, str) else needs)

    def test_linux_and_macos_test_the_locked_bundle_and_windows_its_own_selection(self) -> None:
        job = load_workflow()["jobs"][self.REQUIRED]
        fetch = next(step for step in job["steps"] if step.get("name") == "Fetch the locked AgentCore bundle")
        self.assertIn('fetch-bundle --lock "apps/cli/tui-rs/agentcore-lock/$TARGET.json"', fetch["run"])
        self.assertIn("METASK_AGENTCORE_BUNDLE_DIR=$bundle", fetch["run"])
        self.assertIn("matrix.os != 'Windows'", fetch["if"])
        runs = [step["run"] for step in job["steps"] if "ci_tui_rs.sh" in step.get("run", "")]
        self.assertEqual(runs, ["scripts/ci_tui_rs.sh ${{ matrix.target }}"])
        self.assertFalse(any("zig build" in step.get("run", "") for step in job["steps"]))
        for target in ("x86_64-linux-gnu", "aarch64-macos"):
            self.assertTrue((ROOT / f"apps/cli/tui-rs/agentcore-lock/{target}.json").is_file(), target)
        script = TUI_RS_SCRIPT.read_text(encoding="utf-8")
        for command in ("cargo fmt --check", "cargo clippy --locked --all-targets -- -D warnings",
                        "cargo clippy --locked --all-targets --features kernel -- -D warnings",
                        "cargo test --locked --no-fail-fast", "cargo test --locked --no-fail-fast --features kernel",
                        "--manifest-path third_party/crossterm/Cargo.toml", "scripts/first-frame.sh",
                        "--manifest-path third_party/crossterm/Cargo.toml --lib event::",
                        "--manifest-path third_party/crossterm/Cargo.toml --lib alt_code",
                        'echo "::error::$title failed"'):
            with self.subTest(command=command):
                self.assertIn(command, script)
        self.assertNotIn("zig build", script)
        windows = script.split("*-windows-*)", 1)[1].split(";;", 1)[0]
        for command in ('run "Clippy" cargo clippy --locked --all-targets -- -D warnings\n',
                        'run "Tests" cargo test --locked --no-fail-fast\n'):
            with self.subTest(windows=command):
                self.assertIn(command, windows)
        self.assertNotIn("--test ", windows)
        released = script.split("\n  *)\n", 1)[1].split(";;", 1)[0]
        self.assertIn('export PATH="$METASK_AGENTCORE_BUNDLE_DIR/bin:$PATH"', released)
        self.assertIn('export METACODES_TUI_SKIP_LOG="$skips"', released)
        self.assertLess(released.index("METACODES_TUI_SKIP_LOG"), released.index('run "Tests (kernel)"'))

    def test_the_first_frame_script_runs_the_test_it_names_against_the_binary_it_is_given(self) -> None:
        script = FIRST_FRAME_SCRIPT.read_text(encoding="utf-8")
        name = re.search(r"^name=(\w+)$", script, re.MULTILINE).group(1)
        test = (ROOT / "apps/cli/tui-rs/tests/installed_first_frame.rs").read_text(encoding="utf-8")
        self.assertIn(f"fn {name}()", test)
        self.assertIn('const INSTALLED_ENV: &str = "METACODES_TUI_INSTALLED";', test)
        self.assertIn('METACODES_TUI_INSTALLED="$tui"', script)
        self.assertIn("TTY_SKIP_MODEL=1", script)
        self.assertIn('--test installed_first_frame -- --exact "$name"', script)

    def test_no_workflow_but_ci_runs_the_rust_tui_checks_on_a_pull_request(self) -> None:
        import yaml
        for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            if path == WORKFLOW:
                continue
            with self.subTest(workflow=path.name):
                text = path.read_text(encoding="utf-8")
                triggers = yaml.safe_load(text)
                triggers = triggers.get("on", triggers.get(True)) or {}
                if "pull_request" in triggers:
                    self.assertNotIn("apps/cli/tui-rs", text)


INLINE_LAYERS = """.{
    .packages = .{
        .{ .name = "low", .paths = .{"packages/low/"}, .allowed_dependencies = .{}, .root = "packages/low/src/root.zig" },
        .{ .name = "top", .paths = .{"packages/top/"}, .allowed_dependencies = .{"low"}, .root = "packages/top/src/root.zig" },
        .{ .name = "side", .paths = .{"packages/side/"}, .allowed_dependencies = .{"low"}, .root = "packages/side/src/root.zig" },
        .{ .name = "cli", .paths = .{"apps/cli/"}, .allowed_dependencies = .{ "low", "top" } },
        .{ .name = "extra", .paths = .{"packages/extra/"}, .allowed_dependencies = .{} },
        .{ .name = "tests", .paths = .{ "tests/", "apps/cli/tests/" }, .allowed_dependencies = .{ "low", "top", "cli" } },
    },
}
"""
INLINE_BUILD = 'b.step("test:low", ""); b.step("test:top", ""); b.step("test:side", ""); b.step("test:cli", ""); b.step("test:extra", "");\n'
INLINE_SOURCES = {
    "packages/low/src/root.zig": (
        'pub const util = struct { pub const a = @import("util/a.zig"); };\n'
        'pub const b = @import("b.zig");\npub const c = @import("c.zig");\n'
        'test { _ = util.a; _ = b; _ = c; }\n'
    ),
    "packages/low/src/util/a.zig": 'pub fn f() u8 { return 1; }\ntest "a" {}\n',
    "packages/low/src/b.zig": 'const a = @import("util/a.zig");\ntest "b" { _ = a.f(); }\n',
    "packages/low/src/c.zig": 'test "c" {}\n',
    "packages/low/README.md": "low\n",
    "packages/top/src/root.zig": 'pub const uses_a = @import("uses_a.zig");\npub const plain = @import("plain.zig");\n',
    "packages/top/src/uses_a.zig": 'const f = @import("metacodes-low").util.a.f;\ntest "uses a" { _ = f(); }\n',
    "packages/top/src/plain.zig": 'const c = @import("metacodes-low").c;\ntest "plain" { _ = c; }\n',
    "packages/side/src/root.zig": 'pub const only = @import("only.zig");\n',
    "packages/side/src/only.zig": 'const a = @import("metacodes-low").util.a;\ntest "only" { _ = a.f(); }\n',
    "apps/cli/src/main.zig": (
        'const uses_a = @import("metacodes-top").uses_a;\n'
        'test "main" { _ = uses_a; }\n'
        'test { _ = @import("view.zig"); _ = @import("prompts.zig"); _ = @import("other.zig"); }\n'
    ),
    "apps/cli/src/view.zig": 'const plain = @import("metacodes-top").plain;\ntest "view" { _ = plain; }\n',
    "apps/cli/src/prompts.zig": 'const text = @embedFile("prompt.md");\ntest "prompts" {}\n',
    "apps/cli/src/prompt.md": "prompt\n",
    "apps/cli/src/other.zig": 'test "other" {}\n',
}


def inline_layout() -> "ci_scope.Layout":
    files = {ci_scope.LAYERS: INLINE_LAYERS, ci_scope.LAYER_BASELINE: ".{}\n", ci_scope.BUILD: INLINE_BUILD}
    return ci_scope.load_layout(files.__getitem__)


def inline_graph(sources=INLINE_SOURCES) -> "ci_scope.SuiteGraph":
    return ci_scope.suite_graph({path: path for path in sources}, sources.__getitem__, inline_layout())


INLINE_USES = {
    "packages/low/src/root.zig": {"packages/low/src/util/a.zig", "packages/low/src/b.zig", "packages/low/src/c.zig"},
    "packages/low/src/b.zig": {"packages/low/src/util/a.zig"},
    "packages/top/src/root.zig": {"packages/top/src/uses_a.zig", "packages/top/src/plain.zig"},
    "packages/top/src/uses_a.zig": {"packages/low/src/util/a.zig"},
    "packages/top/src/plain.zig": {"packages/low/src/c.zig"},
    "packages/side/src/root.zig": {"packages/side/src/only.zig"},
    "packages/side/src/only.zig": {"packages/low/src/util/a.zig"},
    "apps/cli/src/main.zig": {"packages/top/src/uses_a.zig", "apps/cli/src/view.zig", "apps/cli/src/prompts.zig",
                              "apps/cli/src/other.zig"},
    "apps/cli/src/view.zig": {"packages/top/src/plain.zig"},
    "apps/cli/src/prompts.zig": {"apps/cli/src/prompt.md"},
}
INLINE_THROUGH = {
    "packages/top/src/uses_a.zig": {"packages/low/src/root.zig"},
    "packages/top/src/plain.zig": {"packages/low/src/root.zig"},
    "packages/side/src/only.zig": {"packages/low/src/root.zig"},
    "apps/cli/src/main.zig": {"packages/top/src/root.zig"},
    "apps/cli/src/view.zig": {"packages/top/src/root.zig"},
}


class InlineTestsTest(unittest.TestCase):
    def chosen(self, *paths: str, sources=INLINE_SOURCES) -> "ci_scope.Selection":
        layout = inline_layout()
        changes = [("M", path) for path in paths]
        scope, reason = ci_scope.classify(list(paths), layout=layout)
        self.assertEqual(scope, "packages", reason)
        return ci_scope.select(scope, changes, layout, graph=inline_graph(sources))

    def test_a_change_selects_the_files_that_reach_it_in_every_affected_package(self) -> None:
        chosen = self.chosen("packages/low/src/util/a.zig")
        self.assertEqual(chosen.package_tests, ("test:low", "test:top", "test:side", "test:cli"))
        self.assertEqual(chosen.inline_tests, (("low", ("b", "root", "util.a")), ("top", ("uses_a",)), ("cli", ("main",))))
        self.assertEqual(chosen.test_selection, "low=b,root,util.a top=uses_a cli=main")
        self.assertFalse(chosen.complete)
        self.assertIn("low (3 files)", chosen.inline_note)

    def test_a_package_whose_every_tested_file_reaches_the_change_runs_whole(self) -> None:
        self.assertNotIn("side", dict(self.chosen("packages/low/src/util/a.zig").inline_tests))

    def test_a_package_none_of_whose_files_reach_the_change_runs_none(self) -> None:
        chosen = self.chosen("packages/low/src/c.zig")
        self.assertEqual(chosen.inline_tests, (("low", ("c", "root")), ("top", ("plain",)), ("side", ()), ("cli", ("main", "view"))))
        self.assertEqual(chosen.test_selection, "low=c,root top=plain side= cli=main,view")

    def test_a_changed_package_root_runs_whole_packages(self) -> None:
        chosen = self.chosen("packages/low/src/root.zig")
        self.assertEqual((chosen.inline_tests, chosen.test_selection), ((), ""))
        self.assertIn("package root packages/low/src/root.zig", chosen.inline_note)

    def test_a_file_a_change_imports_is_selected(self) -> None:
        orphan = 'test "orphan" { try @import("std").testing.expect(false); }\n'
        sources = {**INLINE_SOURCES, "apps/cli/src/orphan.zig": orphan,
                   "apps/cli/src/other.zig": 'test "other" {}\ntest { _ = @import("orphan.zig"); }\n'}
        chosen = self.chosen("apps/cli/src/other.zig", sources=sources)
        self.assertEqual(chosen.inline_tests, (("cli", ("main", "orphan", "other")),))

    def test_a_first_call_into_an_existing_import_selects_its_tests(self) -> None:
        sources = {**INLINE_SOURCES,
                   "apps/cli/src/other.zig": 'fn include() void { _ = @import("late.zig"); }\ntest "entry" { include(); }\n',
                   "apps/cli/src/late.zig": 'test "newly reachable" {}\n'}
        self.assertEqual(self.chosen("apps/cli/src/other.zig", sources=sources).inline_tests,
                         (("cli", ("late", "main", "other")),))

    def test_a_file_the_root_always_analyses_is_not_selected_for_being_imported(self) -> None:
        sources = {**INLINE_SOURCES, "apps/cli/src/other.zig": 'const v = @import("view.zig");\ntest "other" { _ = v; }\n'}
        self.assertEqual(self.chosen("apps/cli/src/other.zig", sources=sources).inline_tests,
                         (("cli", ("main", "other")),))
        changed_root = self.chosen("apps/cli/src/main.zig")
        self.assertEqual(changed_root.inline_tests, ())

    def test_a_nested_test_an_import_can_reach_keeps_its_file_selectable(self) -> None:
        sources = {**INLINE_SOURCES,
                   "apps/cli/src/view.zig": 'pub const Inner = struct { test "inner" {} };\ntest "view" {}\n',
                   "apps/cli/src/other.zig": 'const v = @import("view.zig");\ntest "other" { _ = v.Inner; }\n'}
        self.assertEqual(self.chosen("apps/cli/src/other.zig", sources=sources).inline_tests,
                         (("cli", ("main", "other", "view")),))

    def test_a_ci_file_that_requires_the_unit_leg_clears_the_selection(self) -> None:
        chosen = self.chosen("packages/low/src/util/a.zig")
        self.assertTrue(chosen.inline_tests)
        widened = ci_scope.with_requirement(chosen, frozenset({"units"}))
        self.assertEqual((widened.package_tests, widened.inline_tests, widened.test_selection), ((), (), ""))
        self.assertEqual(ci_scope.with_requirement(chosen, frozenset({"sdk"})).inline_tests, chosen.inline_tests)

    def test_an_incomplete_closure_of_a_changed_file_runs_its_package_whole(self) -> None:
        sources = {**INLINE_SOURCES, "apps/cli/src/other.zig": 'const m = @import("mystery");\ntest "other" { _ = m; }\n'}
        self.assertNotIn("cli", dict(self.chosen("apps/cli/src/other.zig", sources=sources).inline_tests))

    def test_without_closures_every_inline_test_runs(self) -> None:
        graph = ci_scope.replace(inline_graph(), closure=None)
        chosen = ci_scope.select("packages", [("M", "packages/low/src/b.zig")], inline_layout(), graph=graph)
        self.assertEqual(chosen.inline_tests, ())
        self.assertIn("closures are unknown", chosen.inline_note)

    def test_an_embedded_file_selects_the_files_that_embed_it(self) -> None:
        self.assertEqual(self.chosen("apps/cli/src/prompt.md").inline_tests, (("cli", ("main", "prompts")),))

    def test_a_test_inside_the_package_directory_selects_no_inline_test(self) -> None:
        self.assertEqual(self.chosen("apps/cli/tests/component/x_test.zig").inline_tests, (("cli", ()),))

    def test_every_dependent_s_tests_are_selected(self) -> None:
        layout = inline_layout()
        graph = inline_graph()
        roots = dict(ci_scope.inline_roots(layout))

        def reaches(path: str) -> set:
            followed, stack = {path}, [path]
            while stack:
                for target in INLINE_USES.get(stack.pop(), ()):
                    if target not in followed:
                        followed.add(target)
                        stack.append(target)
            return followed.union(*(INLINE_THROUGH.get(source, set()) for source in followed))

        checked = 0
        for changed in sorted(set(INLINE_SOURCES) - {"packages/low/README.md"}):
            chosen = self.chosen(changed)
            groups = dict(chosen.inline_tests)
            for module in graph.inline:
                if module.package not in chosen.packages:
                    continue
                for path in module.tests:
                    if changed in reaches(path):
                        checked += 1
                        namespace = ci_scope.module_namespace(roots[module.package], path)
                        with self.subTest(changed=changed, dependent=path):
                            self.assertTrue(module.package not in groups
                                            or ci_scope.in_namespaces(groups[module.package], namespace))
        self.assertGreater(checked, 15)

    def test_a_file_whose_closure_is_incomplete_is_always_selected(self) -> None:
        broken = {**INLINE_SOURCES, "packages/top/src/plain.zig": 'const c = @import("mystery");\ntest "plain" { _ = c; }\n'}
        chosen = self.chosen("packages/low/src/util/a.zig", sources=broken)
        self.assertNotIn("top", dict(chosen.inline_tests))
        self.assertEqual(dict(chosen.inline_tests)["cli"], ("main", "view"))

    def test_a_file_no_zig_source_reads_runs_whole_packages(self) -> None:
        chosen = self.chosen("apps/cli/src/other.zig", "packages/low/README.md")
        self.assertEqual((chosen.inline_tests, chosen.test_selection), ((), ""))
        self.assertTrue(chosen.inline_note.startswith("whole packages"))
        self.assertIn("packages/low/README.md", chosen.inline_note)

    def test_without_a_graph_every_inline_test_runs(self) -> None:
        chosen = ci_scope.select("packages", [("M", "packages/low/src/b.zig")], inline_layout())
        self.assertEqual((chosen.package_tests[:1], chosen.inline_tests, chosen.test_selection), (("test:low",), (), ""))

    def test_a_scope_that_runs_test_units_selects_no_files(self) -> None:
        changes = [("M", "packages/low/src/b.zig"), ("M", "scripts/eval/x.py")]
        chosen = ci_scope.select("packages", changes, inline_layout(), graph=inline_graph())
        self.assertEqual((chosen.package_tests, chosen.inline_tests), ((), ()))

    def test_the_counts_follow_the_runner_s_prefix_match(self) -> None:
        self.assertEqual(ci_scope.inline_test_counts(inline_graph(), self.chosen("packages/low/src/util/a.zig")), (12, 7))
        self.assertTrue(ci_scope.in_namespaces(("core.a",), "core.a.Inner"))
        self.assertFalse(ci_scope.in_namespaces(("core.a",), "core.ab"))
        self.assertEqual(ci_scope.module_namespace("apps/cli/src/main.zig", "apps/cli/src/web/server.zig"), "web.server")

    def test_the_local_run_passes_the_selection_to_zig_build(self) -> None:
        seen = []

        def run(command, cwd, env, check):
            seen.append(env.get(ci_scope.TEST_SELECTION_ENV))
            return subprocess.CompletedProcess(command, 0)

        chosen = self.chosen("packages/low/src/util/a.zig")
        with mock.patch.dict(os.environ, {ci_scope.TEST_SELECTION_ENV: "stale=x"}), \
                mock.patch.object(ci_scope.subprocess, "run", run), redirect_stdout(io.StringIO()):
            self.assertEqual(ci_scope.run_local(ROOT, "packages", chosen, "zig"), 0)
        self.assertEqual(set(seen), {"low=b,root,util.a top=uses_a cli=main"})

    def test_build_zig_hands_each_group_to_its_inline_binary_only(self) -> None:
        build = (ROOT / ci_scope.BUILD).read_text(encoding="utf-8")
        self.assertIn(f'environ_map.get("{ci_scope.TEST_SELECTION_ENV}")', build)
        self.assertEqual(re.findall(r'selectInlineTests\(b, (\w+), ("cli"|name)\)', build),
                         [("test_run", '"cli"'), ("package_test_run", "name")])
        runner = (ROOT / "scripts/recording_test_runner.zig").read_text(encoding="utf-8")
        self.assertIn('"METACODES_TEST_NAMESPACES"', runner)
        self.assertIn('"METACODES_TEST_NAMESPACES"', build)


class InlineTestsMainTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name)
        self.git("init", "-q")
        self.git("config", "user.email", "ci@example.invalid")
        self.git("config", "user.name", "ci")
        files = {
            ".gitignore": "github-output\nsummary.md\n",
            "README.md": "readme\n",
            "build.zig.zon": '.{ .version = "1.2.3-dev" }\n',
            "release/documents.json": json.dumps({"schema": "metacodes.release-documents/v1", "files": [
                {"source": "README.md", "destination": "share/doc/README.md"}]}),
            ci_scope.PROTOCOL: json.dumps({"implementation_paths": ["build.zig"]}),
            ci_scope.LAYERS: INLINE_LAYERS,
            ci_scope.LAYER_BASELINE: ".{}\n",
            ci_scope.BUILD: INLINE_BUILD,
            **INLINE_SOURCES,
        }
        for path, text in files.items():
            (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
            (self.repo / path).write_text(text, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "base")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def git(self, *argv: str) -> str:
        return subprocess.run(["git", *argv], cwd=str(self.repo), check=True, capture_output=True, text=True).stdout

    def run_main(self, *argv: str) -> dict:
        out = self.repo / "github-output"
        out.write_text("", encoding="utf-8")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(ci_scope.main([*argv, "--github-output", str(out), "--repo-root", str(self.repo),
                                            "--github-summary", str(self.repo / "summary.md")]), 0)
        return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines())

    def test_main_writes_the_selection_of_the_candidate_and_of_the_working_tree(self) -> None:
        path = self.repo / "packages/low/src/util/a.zig"
        path.write_text(path.read_text(encoding="utf-8") + 'test "a2" {}\n', encoding="utf-8")
        self.git("commit", "-q", "-am", "a (#5)")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual((got["scope"], got["test_selection"], got["complete"]),
                         ("packages", "low=b,root,util.a top=uses_a cli=main", "false"), got["reason"])
        self.assertIn("inline tests by file: low (3 files), top (1 files), cli (1 files)",
                      (self.repo / "summary.md").read_text(encoding="utf-8"))
        self.git("branch", "base", "HEAD^1")
        (self.repo / "apps/cli/src/other.zig").write_text('test "other" {}\ntest "more" {}\n', encoding="utf-8")
        local = self.run_main("--event", "local", "--base", "base", "--candidate", "")
        self.assertEqual(local["test_selection"], "low=b,root,util.a top=uses_a cli=main,other")
        head = [self.git("rev-parse", "HEAD").strip()]
        narrowed = ci_scope.replay_tests(self.repo, head, None, True)
        self.assertEqual([(row.inline_tests, row.inline_total) for row in narrowed], [(8, 13)])
        self.assertIn("| Inline tests of the affected packages | 8 of 13 (62%) |",
                      ci_scope.replay_tests_report(narrowed, "Tests"))
        whole = ci_scope.replay_tests(self.repo, head, None, False)
        self.assertEqual([(row.inline_tests, row.inline_total) for row in whole], [(13, 13)])

    def test_a_full_scope_writes_no_selection(self) -> None:
        (self.repo / ci_scope.BUILD).write_text(INLINE_BUILD + "\n", encoding="utf-8")
        self.git("commit", "-q", "-am", "build")
        got = self.run_main("--event", "pull_request", "--base", "HEAD^1")
        self.assertEqual((got["scope"], got["test_selection"]), ("full", ""))


if __name__ == "__main__":
    unittest.main()
