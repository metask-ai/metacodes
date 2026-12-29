import os
import re
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from shutil import copyfile, which

import yaml


ROOT = Path(__file__).resolve().parents[2]


def build_source():
    paths = [ROOT / "build.zig", *sorted((ROOT / "build").glob("*.zig"))]
    return "".join(path.read_text(encoding="utf-8") for path in paths)


def checklist_commands():
    text = (ROOT / "AGENTS.md").read_text(encoding="utf-8")
    block = re.search(r"Before submitting:\s*\n\s*```sh\n(.*?)\n```", text, re.S)
    if not block:
        raise AssertionError("AGENTS.md has no Before submitting shell block")
    return [line.strip() for line in block.group(1).splitlines() if line.strip()]


def ci_commands():
    lines = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8").splitlines()
    commands = []
    index = 0
    while index < len(lines):
        line = lines[index]
        match = re.match(r"^\s*run:\s*(.*)$", line)
        if match:
            value = match.group(1)
            if value in ("|", ">-"):
                index += 1
                while index < len(lines) and (not lines[index].strip() or len(lines[index]) - len(lines[index].lstrip()) > len(line) - len(line.lstrip())):
                    if lines[index].strip():
                        commands.append(lines[index].strip())
                    index += 1
                continue
            commands.append(value.strip())
        index += 1
    return commands


def normalized_words(command):
    words = shlex.split(command)
    if words and words[0] in ("python", "python3"):
        words[0] = "python"
    return words


# CI runs `zig build test` as its three parts, spread over the gate legs
# (doc/CI_DESIGN.md §4); build.zig makes `test` exactly these three.
TEST_PARTS = ("test:units", "test:integration", "test:product")


def present(words, ci):
    return any(actual[: len(words)] == words for actual in ci)


def test_part_commands(ci):
    """(parts, options) of every `zig build <test parts...> <options>` command."""
    found = []
    for words in ci:
        if words[:2] != ["zig", "build"]:
            continue
        steps = []
        for word in words[2:]:
            if word.startswith("-"):
                break
            steps.append(word)
        if steps and all(step in TEST_PARTS for step in steps):
            # -jN only schedules the build runner (each job sets its own
            # ZIG_BUILD_JOBS); it does not change what runs.
            options = [word for word in words[2 + len(steps):] if not word.startswith("-j")]
            found.append((steps, options))
    return found


# The repository's script suites that no PR run executes, each with where it
# does run. A new suite under scripts/tests/ runs from ci.yml or from
# build.zig's `test` graph, or is listed here with a reason.
SCRIPT_SUITES_RUN_ELSEWHERE = {
    # Builds two complete artifacts per test; rule-control.yml (dispatch only)
    # runs it as the evidence of the artifact-reproducibility rule.
    "test_artifact_reproducibility": ".github/workflows/rule-control.yml",
}


class GateManifestTest(unittest.TestCase):
    @unittest.skipIf(os.name == "nt", "the pool cache cleanup runs under macOS Bash")
    def test_warm_pool_cleanup_removes_unreadable_cache_directories(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        steps = workflow["jobs"]["gates-macos"]["steps"]
        step = next(item for item in steps if item.get("name") == "Keep the caches on the pool host")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            checkout = root / "checkout"
            checkout.mkdir()
            (checkout / "tracked.txt").write_text("tracked", encoding="utf-8")
            for command in (["git", "init", "-q"], ["git", "add", "tracked.txt"],
                            ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                             "commit", "-qm", "fixture"]):
                subprocess.run(command, cwd=checkout, check=True, capture_output=True)
            blocked = checkout / ".zig-cache" / "tmp" / "fixture" / "metask"
            blocked.mkdir(parents=True)
            (blocked / "artifact").write_text("stale", encoding="utf-8")
            blocked.chmod(0)
            env = dict(os.environ, WARM_CACHE="true", HOME=str(root / "home"),
                       METACODES_HOME=str(root / "metacodes-home"))
            try:
                result = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", step["run"]],
                                        cwd=checkout, env=env, capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse((checkout / ".zig-cache").exists())
                self.assertEqual((checkout / "tracked.txt").read_text(encoding="utf-8"), "tracked")
            finally:
                if blocked.exists():
                    blocked.chmod(0o700)

    @unittest.skipIf(which("zig") is None, "zig is not installed")
    def test_artifact_consumer_runs_preserve_the_source_tree(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / ".gitignore").write_text(".zig-cache/\nzig-out/\n", encoding="utf-8")
            (root / "pinned payload.txt").write_text("pinned bytes", encoding="utf-8")
            copyfile(ROOT / "tests/agentcore_artifact_consumer/run.zig", root / "run.zig")
            (root / "build.zig").write_text(
                'const std = @import("std");\n'
                'const consumer = @import("run.zig");\n'
                'pub fn build(b: *std.Build) void {\n'
                '    const exe = b.addExecutable(.{ .name = "probe", .root_module = b.createModule(.{\n'
                '        .root_source_file = b.path("main.zig"), .target = b.graph.host,\n'
                '    }) });\n'
                '    const run = consumer.add(b, exe);\n'
                '    run.addFileArg(.{ .cwd_relative = "pinned payload.txt" });\n'
                '    if (b.args) |args| run.addArgs(args);\n'
                '    b.step("probe", "Run the fixture").dependOn(&run.step);\n'
                '}\n', encoding="utf-8",
            )
            (root / "main.zig").write_text(
                'const std = @import("std");\n'
                'pub fn main(init: std.process.Init) !void {\n'
                '    var file = try std.Io.Dir.cwd().createFile(init.io, "held.log", .{});\n'
                '    try file.writeStreamingAll(init.io, "consumer log");\n'
                '    const cwd = try std.process.currentPathAlloc(init.io, init.arena.allocator());\n'
                '    std.debug.print("workspace={s}\\n", .{cwd});\n'
                '    const args = try init.minimal.args.toSlice(init.arena.allocator());\n'
                '    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], init.arena.allocator(), .limited(1024));\n'
                '    if (!std.mem.eql(u8, bytes, "pinned bytes")) return error.WrongInput;\n'
                '    if (args.len > 2)\n'
                '        return error.ProbeFailed;\n'
                '}\n', encoding="utf-8",
            )
            for command in (
                ["git", "init", "-q"], ["git", "add", "."],
                ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "fixture"],
            ):
                subprocess.run(command, cwd=root, check=True, capture_output=True)
            for fail in (False, True):
                with self.subTest(fail=fail):
                    result = subprocess.run(
                        ["zig", "build", "probe", *(["--", "fail"] if fail else [])],
                        cwd=root, capture_output=True, text=True, timeout=120,
                    )
                    self.assertEqual(result.returncode == 0, not fail, result.stderr)
                    match = re.search(r"^workspace=(.+)$", result.stderr, re.M)
                    self.assertIsNotNone(match, result.stderr)
                    workspace = Path(match[1].strip())
                    self.assertNotEqual(workspace, root)
                    status = subprocess.check_output(
                        ["git", "status", "--porcelain=v1", "--untracked-files=normal"],
                        cwd=root, text=True,
                    )
                    self.assertEqual(status, "")

    @unittest.skipIf(os.name == "nt", "WorkBuddy provisioning runs on Linux and macOS")
    def test_workbuddy_provisioning_isolates_repeated_jobs_with_stale_runner_temp(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        steps = [
            step
            for job in workflow["jobs"].values()
            for step in job.get("steps", [])
            if step.get("name") == "Provision the pinned WorkBuddy-Bench checkout"
        ]
        self.assertGreater(len(steps), 0)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runner_temp = root / "runner temp"
            stale = runner_temp / "workbuddy-bench"
            stale.mkdir(parents=True)
            sentinel = stale / "prior-job"
            sentinel.write_text("preserve", encoding="utf-8")
            provision = root / "scripts/eval/workbuddy/provision_checkout.sh"
            provision.parent.mkdir(parents=True)
            provision.write_text(
                '#!/usr/bin/env bash\n'
                'set -euo pipefail\n'
                '[[ -d $1 && -z $(ls -A "$1") ]]\n'
                'touch "$1/provisioned"\n'
                'printf "%s\\n" "$1"\n',
                encoding="utf-8",
            )
            provision.chmod(0o755)
            github_env = root / "github-env"
            env = dict(os.environ, RUNNER_TEMP=str(runner_temp), GITHUB_ENV=str(github_env))
            for step in steps:
                for _ in range(2):
                    result = subprocess.run(
                        ["bash", "-e", "-o", "pipefail", "-c", step["run"]],
                        cwd=root, env=env, capture_output=True, text=True, check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
            paths = [
                Path(line.removeprefix("METACODES_WORKBUDDY_CHECKOUT="))
                for line in github_env.read_text(encoding="utf-8").splitlines()
            ]
            self.assertEqual(len(paths), len(steps) * 2)
            self.assertEqual(len(set(paths)), len(paths))
            for path in paths:
                self.assertEqual(path.parent, runner_temp)
                self.assertTrue((path / "provisioned").is_file())
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "preserve")

    def test_release_verification_isolates_repeated_jobs_with_stale_runner_temp(self):
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        release_step_names = {
            "Default install prefix",
            "Built project kernel provenance is accepted by doctor",
            "Stage Lean kernels for the release layout",
            "Release layout prefix",
            "Install the release unit with scripts/install.sh",
            "Install the release unit with scripts/install.ps1",
            "Release archive is reproducible",
            "macOS release executables need no more than their targets",
        }
        stale_fixed_paths = (
            "$RUNNER_TEMP/install-prefix",
            "$RUNNER_TEMP/release-prefix",
            "$RUNNER_TEMP/installed",
            "$RUNNER_TEMP/dist-1",
            "$RUNNER_TEMP/dist-2",
            "$RUNNER_TEMP/unpacked-1",
            "$RUNNER_TEMP/unpacked-2",
            "$RUNNER_TEMP/baseline-",
            r"%RUNNER_TEMP%\install-prefix",
            r"%RUNNER_TEMP%\release-prefix",
            r"%RUNNER_TEMP%\installed",
            r"%RUNNER_TEMP%\dist-1",
            r"%RUNNER_TEMP%\dist-2",
        )
        posix_create_steps = []
        posix_cleanup_steps = []
        for job_id in ("gates-linux", "gates-macos", "gates-macos-vm", "windows-gates", "windows-gates-vm"):
            steps = workflow["jobs"][job_id]["steps"]
            names = [step.get("name") for step in steps]
            create_idx = names.index("Create a private temporary directory for release verification")
            cleanup_idx = names.index("Clean up release verification directory")
            self.assertLess(create_idx, cleanup_idx, job_id)
            self.assertIn("always()", steps[cleanup_idx].get("if", ""), job_id)
            self.assertIn("env.RELEASE_WORK_DIR != ''", steps[cleanup_idx].get("if", ""), job_id)
            if not job_id.startswith("windows-"):
                posix_create_steps.append(steps[create_idx])
                posix_cleanup_steps.append(steps[cleanup_idx])
            for idx, step in enumerate(steps):
                if step.get("name") not in release_step_names:
                    continue
                self.assertGreater(idx, create_idx, (job_id, step["name"]))
                self.assertLess(idx, cleanup_idx, (job_id, step["name"]))
                run_text = step["run"]
                self.assertIn("RELEASE_WORK_DIR", run_text, (job_id, step["name"]))
                for forbidden in stale_fixed_paths:
                    self.assertNotIn(forbidden, run_text, (job_id, step["name"], forbidden))
        if os.name == "nt":
            return
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            runner_temp = root / "runner temp"
            stale = runner_temp / "installed"
            stale.mkdir(parents=True)
            sentinel = stale / "prior-job"
            sentinel.write_text("preserve", encoding="utf-8")
            github_env = root / "github-env"
            env = dict(os.environ, RUNNER_TEMP=str(runner_temp), GITHUB_ENV=str(github_env))
            for _ in range(2):
                result = subprocess.run(
                    ["bash", "-e", "-o", "pipefail", "-c", posix_create_steps[0]["run"]],
                    cwd=root, env=env, capture_output=True, text=True, check=False,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
            paths = [
                Path(line.removeprefix("RELEASE_WORK_DIR="))
                for line in github_env.read_text(encoding="utf-8").splitlines()
            ]
            self.assertEqual(len(paths), 2)
            self.assertEqual(len(set(paths)), 2)
            for path in paths:
                self.assertEqual(path.parent, runner_temp)
                self.assertTrue(path.is_dir())
                self.assertEqual(list(path.iterdir()), [])
                cleanup_result = subprocess.run(
                    ["bash", "-e", "-o", "pipefail", "-c", posix_cleanup_steps[0]["run"]],
                    cwd=root, env=dict(env, RELEASE_WORK_DIR=str(path)),
                    capture_output=True, text=True, check=False,
                )
                self.assertEqual(cleanup_result.returncode, 0, cleanup_result.stderr)
                self.assertFalse(path.exists())
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "preserve")

    def test_eval_preflight_reports_the_python_that_needs_repair(self):
        script = str(ROOT / "scripts/check_eval_python.py")
        good = subprocess.run([sys.executable, script], capture_output=True, text=True)
        self.assertEqual(good.returncode, 0, good.stderr)
        isolated = [sys.executable, "-I", "-S"]
        missing = subprocess.run([*isolated, script], capture_output=True, text=True)
        self.assertNotEqual(missing.returncode, 0)
        executable = subprocess.check_output(
            [*isolated, "-c", "import sys; print(sys.executable)"], text=True,
        ).rstrip("\r\n")
        args = [executable, "-m", "pip", "install", "-r", "requirements-dev.txt"]
        repair = subprocess.list2cmdline(args) if os.name == "nt" else shlex.join(args)
        self.assertIn(repair, missing.stderr)
        self.assertIn("-m venv .venv", missing.stderr)
        activate = r"call .venv\Scripts\activate.bat" if os.name == "nt" else ". .venv/bin/activate"
        self.assertIn(f"{activate}\npython -m pip install -r requirements-dev.txt\nzig build gate:pr", missing.stderr)

    def test_every_script_suite_runs_on_every_pull_request(self):
        """A suite nothing runs passes forever. Every scripts/tests module is
        named by a ci.yml step or a build.zig command (the `test` graph runs on
        every pull request), unless it is listed above."""
        workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        build = build_source()
        for path in sorted((ROOT / "scripts" / "tests").glob("test_*.py")):
            module = "scripts.tests." + path.stem
            with self.subTest(suite=path.stem):
                named = re.search(re.escape(module) + r"\b", workflow) or ('"%s"' % module) in build
                if path.stem in SCRIPT_SUITES_RUN_ELSEWHERE:
                    self.assertFalse(named, "%s runs on pull requests now; drop its exemption" % path.stem)
                    self.assertIn(module, (ROOT / SCRIPT_SUITES_RUN_ELSEWHERE[path.stem]).read_text(encoding="utf-8")
                                  + (ROOT / "control-plane" / "rules.json").read_text(encoding="utf-8"))
                else:
                    self.assertTrue(named, "%s runs in no pull request run: add a ci.yml step or a build.zig command" % module)

    def test_checklist_commands_are_present_in_ci(self):
        ci = [normalized_words(command) for command in ci_commands()]
        parts = test_part_commands(ci)
        for expected in checklist_commands():
            words = normalized_words(expected)
            if words[:2] == ["zig", "build"] and words[2:3] in (["test"], ["test:affected"]):
                # `test:affected` runs the parts CI selects for the change; CI
                # runs every part on a full run, with the checklist command's options.
                for part in TEST_PARTS:
                    self.assertTrue(
                        any(part in steps and options[: len(words) - 3] == words[3:] for steps, options in parts),
                        "missing checklist part: zig build %s" % part,
                    )
            else:
                self.assertTrue(present(words, ci), "missing checklist command: %s" % expected)

    def test_every_part_of_the_suite_runs_alike(self):
        """`zig build test` is its three parts (build.zig), and CI runs them on
        separate legs (doc/CI_DESIGN.md §4): every part must run, always with
        the same options, or the split drops or weakens part of the suite.
        Which legs of which platform run them: test_ci_scope.py."""
        parts = test_part_commands([normalized_words(command) for command in ci_commands()])
        self.assertEqual({step for steps, _ in parts for step in steps}, set(TEST_PARTS))
        self.assertEqual(len({tuple(options) for _, options in parts}), 1, parts)

    def test_the_source_level_guards_run_first(self):
        """`gate:static` holds the guards that only read the source, and the
        checklist runs it first: the build runner has no fail-fast, so inside
        `gate:pr` a failed guard surfaces only at the end (#587)."""
        self.assertEqual(checklist_commands()[0], "zig build gate:static")
        build = build_source()
        self.assertIn('const gate_static_step = b.step("gate:static",', build)
        deps = set(re.findall(r"\bgate_static_step\.dependOn\(&?([\w.]+?)(?:\.step)?\)", build))
        self.assertTrue({"gate_fmt", "http_status_gate_run", "subsystem_boundary_run", "layer_run", "gate_diff_check"} <= deps, deps)
        # Source-only: the boundary gates' full steps carry their self-tests,
        # test binaries that build and install the fs-helper.
        self.assertFalse(deps & {"http_status_gate_step", "subsystem_boundary_step", "layer_step"}, deps)
        scans = re.findall(r'const (\w+) = b\.addSystemCommand\(&\.\{[^}]*?"scripts\.tests\.test_\w+_discipline"', build, re.S)
        self.assertTrue(scans)
        for scan in scans:
            self.assertIn(scan, deps, "a discipline scan is missing from gate:static")
        self.assertIn("gate_pr_step.dependOn(gate_static_step);", build)

    def test_the_contract_snapshots_run_on_the_linux_checks_leg(self):
        """tests/contract pins the bytes other services depend on. Its one entry
        is `test:contract`; the Linux checks leg runs it, and the Zig API scan,
        which only reads the source, is also in `gate:static` and `test:units`."""
        lines = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8").splitlines()
        runs = [i for i, line in enumerate(lines) if line.strip() == "run: zig build test:contract --summary all"]
        self.assertEqual(len(runs), 1, "ci.yml runs zig build test:contract exactly once")
        condition = lines[runs[0] - 1].strip()
        self.assertTrue(condition.startswith("if: matrix.checks && runner.os == 'Linux'"), condition)
        build = build_source()
        self.assertIn('b.step("test:contract",', build)
        self.assertIn('b.option(bool, "update-contract",', build)
        for step in ("gate_static_step", "units_test_step", "contract_step"):
            self.assertIn("%s.dependOn(&zig_api_snapshot.step);" % step, build)
        self.assertIn("contract_step.dependOn(&contract_run.step);", build)

    def test_the_linux_legs_record_the_tests_they_run(self):
        lines = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8").splitlines()
        names = [line.strip() for line in lines if line.strip().startswith("- name: ")]
        record = names.index("- name: Record the executed test IDs")
        for suite in ("- name: Offline test suite (units and integration)", "- name: Offline test suite (product)",
                      "- name: ReleaseSafe core gate", "- name: Gate manifest unit tests"):
            self.assertLess(record, names.index(suite), suite)
        self.assertGreater(names.index("- name: Upload the executed test IDs"), names.index("- name: Diff whitespace check"))
        workflow = "\n".join(lines)
        self.assertIn("name: Test IDs (Linux)\n    needs: [release-fast-path, scope, gates-linux, migration-baseline, migration-replay]", workflow)
        self.assertIn("python3 scripts/test_ids.py collect --raw", workflow)
        self.assertIn("python3 scripts/test_ids.py ci-compare --head", workflow)
        build = build_source()
        self.assertIn("gate_static_step.dependOn(&test_ids_check_cmd.step);", build)
        self.assertIn("units_test_step.dependOn(&test_ids_test_cmd.step);", build)
        self.assertIn('@import("test_id_record.zig")', (ROOT / "scripts" / "sharded_test_runner.zig").read_text(encoding="utf-8"))
        self.assertIn('@import("test_id_record.zig")', (ROOT / "scripts" / "recording_test_runner.zig").read_text(encoding="utf-8"))
        self.assertEqual(build.count("b.addTest("), 6, "a new test binary goes through addRecordedTest")
        self.assertIn('recorded.test_runner = .{ .path = b.path("scripts/recording_test_runner.zig"), .mode = .server };', build,
                      "server mode keeps --test-timeout")
        self.assertIn("units_test_step.dependOn(&test_id_fixture_check.step);", build)
        self.assertIn("run: zig test --dep platform=root -Mroot=packages/base/src/platform/platform.zig -lc --test-runner scripts/recording_test_runner.zig --name native-platform", workflow)
        self.assertIn("  pull_request:\n    types: [opened, synchronize, reopened, labeled, unlabeled]\n", workflow)
        self.assertIn('run.setEnvironmentVariable("METACODES_TEST_ROOT",', build)
        self.assertIn("METACODES_TEST_ROOT: packages/base/src/platform", workflow)
        self.assertIn("test-ids", yaml.safe_load(workflow)["jobs"]["gates-linux-result"]["needs"])

    def test_the_checklist_runs_what_ci_selects(self):
        """The checklist's suite is `test:affected`: scripts/ci_scope.py's
        decision for the working tree against origin/main, run locally."""
        self.assertIn("zig build test:affected", checklist_commands())
        build = build_source()
        self.assertIn('b.step("test:affected",', build)
        command = re.search(r"const affected_cmd = b\.addSystemCommand\(&\.\{(.*?)\}\);", build, re.S).group(1)
        words = re.findall(r'"([^"]*)"', command)
        self.assertEqual(words[words.index("scripts/ci_scope.py"):],
                         ["scripts/ci_scope.py", "--event", "local", "--base", "affected-base",
                          "test:affected: the revision whose merge base with HEAD the change is measured from",
                          "origin/main", "--candidate", "", "--github-summary", "", "--run", "--zig"])
        self.assertIn("gate_pr_step.dependOn(test_step);", build)

    def test_the_test_step_is_exactly_its_three_parts(self):
        build = build_source()
        self.assertIn('const units_test_step = b.step("test:units",', build)
        self.assertIn('const integration_test_step = b.step("test:integration",', build)
        self.assertIn('const product_test_step = b.step("test:product",', build)
        self.assertEqual(re.findall(r"\btest_step\.dependOn\((\w+)\)", build),
                         ["units_test_step", "integration_test_step", "product_test_step"])
        self.assertEqual(len(re.findall(r"\btest_step\.dependOn\(", build)), 3)

    def test_agentcore_test_is_exactly_package_unit_and_abi_contract(self):
        agentcore = (ROOT / "build" / "agentcore.zig").read_text(encoding="utf-8")
        self.assertIn('const agentcore_package_test_step = b.step("test:agentcore",', agentcore)
        self.assertIn('const agentcore_contract_step = b.step("agentcore:abi-contract",', agentcore)
        self.assertEqual(re.findall(r"\bagentcore_test_step\.dependOn\((\w+)\)", agentcore),
                         ["agentcore_package_test_step", "agentcore_contract_step"])
        self.assertEqual(len(re.findall(r"\bagentcore_test_step\.dependOn\(", agentcore)), 2)


if __name__ == "__main__":
    unittest.main()
