import base64
import json
import os
import select
import shutil
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/ci/with-git-bash-anchor.ps1"
WORKFLOW = ROOT / ".github/workflows/ci.yml"


class GitBashAnchorWiringTest(unittest.TestCase):
    def test_only_windows_units_and_integration_use_the_wrapper(self):
        script = SCRIPT.read_text()
        self.assertIn("NoNewWindow = $true", script)
        self.assertIn("$anchor.MainModule.FileName", script)
        self.assertNotIn("exec /usr/bin/sleep", script)
        workflow = yaml.safe_load(WORKFLOW.read_text())
        jobs = workflow["jobs"]
        steps = jobs["windows-gates"]["steps"]
        self.assertEqual(steps, jobs["windows-gates-vm"]["steps"])
        expected = {
            "Offline test suite (units)": "zig build test:units -j%ZIG_BUILD_JOBS% --test-timeout 5m -Dlean-kernels=on --summary all",
            "Offline test suite (affected packages)": "zig build %PACKAGE_TESTS% -j%ZIG_BUILD_JOBS% --test-timeout 5m -Dlean-kernels=on --summary all",
            "Offline test suite (integration)": "zig build test:integration -j%ZIG_BUILD_JOBS% --test-timeout 5m -Dlean-kernels=on --summary all",
        }
        wrapped = [step for job in jobs.values() for step in job.get("steps", []) if isinstance(step, dict) and "with-git-bash-anchor.ps1" in step.get("run", "")]
        self.assertEqual(len(wrapped), 6)
        for step in steps:
            if step.get("name") not in expected:
                self.assertNotIn("with-git-bash-anchor.ps1", step.get("run", ""))
                continue
            self.assertEqual(step["shell"], "pwsh")
            self.assertEqual(
                step["run"],
                f"./scripts/ci/with-git-bash-anchor.ps1 -TestCommand @'\n{expected[step['name']]}\n'@",
            )
            self.assertIn("--test-timeout 5m", step["run"])
        units = next(step for step in steps if step.get("name") == "Offline test suite (units)")
        events = next(step for step in steps if step.get("name") == "Test runner events")
        self.assertEqual(units["id"], "windows_units")
        self.assertIn("steps.windows_units.outcome == 'failure'", events["if"])


@unittest.skipUnless(shutil.which("pwsh"), "pwsh is unavailable; PowerShell behavior tests need pwsh")
@unittest.skipIf(os.name == "nt", "POSIX shebang substitutes cannot be started directly on Windows")
class GitBashAnchorBehaviorTest(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.install = self.root / "Git Folder"
        (self.install / "bin").mkdir(parents=True)
        (self.install / "usr" / "bin").mkdir(parents=True)
        self.bash = self.install / "bin" / "bash.exe"
        self.direct_bash = self.install / "usr" / "bin" / "bash.exe"
        self.anchor = self.install / "usr" / "bin" / "sleep.exe"
        self.runner = self.root / "fake cmd"
        bash_source = (
            "#!/usr/bin/env python3\n"
            "import json, os, sys\n"
            "from pathlib import Path\n"
            "Path(os.environ['FAKE_PROBE_ARGS_PATH']).write_text(json.dumps({'argv': sys.argv[1:], 'path': sys.argv[0]}))\n"
            "print('ready', flush=True)\n"
        )
        self.bash.write_text(bash_source)
        self.direct_bash.write_text(bash_source)
        self.anchor.write_text(
            "#!/usr/bin/env python3\n"
            "import os, sys, time\n"
            "from pathlib import Path\n"
            "Path(os.environ['FAKE_ANCHOR_PID_PATH']).write_text(str(os.getpid()))\n"
            "lease = Path(os.environ['FAKE_ANCHOR_LEASE'])\n"
            "trigger = os.environ.get('FAKE_EXIT_ON_TRIGGER')\n"
            "deadline = time.monotonic() + 60\n"
            "while lease.exists() and time.monotonic() < deadline:\n"
            "    if trigger:\n"
            "        if Path(trigger).exists():\n"
            "            Path(os.environ['FAKE_ANCHOR_EXIT_MARKER']).write_text('exiting')\n"
            "            sys.exit(19)\n"
            "    time.sleep(0.02)\n"
        )
        self.runner.write_text(
            "#!/usr/bin/env python3\n"
            "import json, os, sys, time\n"
            "from pathlib import Path\n"
            "with open(os.environ['FAKE_ARGS_PATH'], 'w') as output: json.dump(sys.argv[1:], output)\n"
            "if os.environ.get('FAKE_RAW_OUTPUT'):\n"
            "    sys.stdout.buffer.write(b'<<RAW-BEGIN>>\\n' + '中文\\n'.encode() + b'invalid:\\xff\\xfe\\n' + b'x' * (3 * 1024 * 1024) + b'\\n')\n"
            "    sys.stdout.buffer.flush()\n"
            "    sys.stderr.buffer.write(b'stderr:\\xfe\\n')\n"
            "    sys.stderr.buffer.flush()\n"
            "    sys.stdout.buffer.write(b'<<RAW-END>>\\n')\n"
            "    sys.stdout.buffer.flush()\n"
            "    sys.exit(int(os.environ.get('FAKE_TEST_EXIT', '0')))\n"
            "print('test output line', flush=True)\n"
            "trigger = os.environ.get('FAKE_EXIT_ON_TRIGGER')\n"
            "if trigger:\n"
            "    Path(trigger).touch()\n"
            "    pid = int(Path(os.environ['FAKE_ANCHOR_PID_PATH']).read_text())\n"
            "    marker = Path(os.environ['FAKE_ANCHOR_EXIT_MARKER'])\n"
            "    deadline = time.monotonic() + 30\n"
            "    while True:\n"
            "        if marker.exists():\n"
            "            try: os.kill(pid, 0)\n"
            "            except ProcessLookupError: break\n"
            "        if time.monotonic() >= deadline: sys.exit(99)\n"
            "        time.sleep(0.02)\n"
            "release = os.environ.get('FAKE_STREAM_RELEASE')\n"
            "if release:\n"
            "    deadline = time.monotonic() + 30\n"
            "    while not Path(release).exists():\n"
            "        if time.monotonic() >= deadline: sys.exit(97)\n"
            "        time.sleep(0.02)\n"
            "sys.exit(int(os.environ.get('FAKE_TEST_EXIT', '0')))\n"
        )
        self.bash.chmod(0o755)
        self.direct_bash.chmod(0o755)
        self.anchor.chmod(0o755)
        self.runner.chmod(0o755)

    def run_wrapper(self, case, command="zig build test:units", native_errors=False, signal_exit=False, direct_bash=False, binary=False, github=False, **settings):
        case_root = self.root / case
        case_root.mkdir()
        home = case_root / "home"
        home.mkdir()
        lease = case_root / "anchor.lease"
        lease.touch()
        environment = os.environ.copy()
        environment.update(
            HOME=str(home),
            METACODES_HOME=str(home / "metacodes"),
            GITHUB_STEP_SUMMARY=str(case_root / "summary.md"),
            METACODES_GIT_BASH_PATH=str(self.direct_bash if direct_bash else self.bash),
            ComSpec=str(self.runner),
            FAKE_ARGS_PATH=str(case_root / "args.json"),
            FAKE_PROBE_ARGS_PATH=str(case_root / "probe.json"),
            FAKE_ANCHOR_LEASE=str(lease),
            FAKE_ANCHOR_PID_PATH=str(case_root / "anchor.pid"),
        )
        if signal_exit:
            environment.update(
                FAKE_EXIT_ON_TRIGGER=str(case_root / "trigger"),
                FAKE_ANCHOR_EXIT_MARKER=str(case_root / "anchor.exiting"),
            )
        environment.update(settings)
        invocation = ["pwsh", "-NoProfile", "-NonInteractive"]
        if github:
            workflow = yaml.safe_load(WORKFLOW.read_text())
            steps = workflow["jobs"]["windows-gates"]["steps"]
            run = next(step["run"] for step in steps if step.get("name") == "Offline test suite (units)")
            step_file = case_root / "step.ps1"
            step_file.write_text(run + "\nif ((Test-Path -LiteralPath variable:\\LASTEXITCODE)) { exit $LASTEXITCODE }\n")
            invocation = ["pwsh", "-command", f". '{str(step_file).replace(chr(39), chr(39) * 2)}'"]
        elif native_errors:
            quoted_script = str(SCRIPT).replace("'", "''")
            quoted_command = command.replace("'", "''")
            invocation += ["-Command", f"$PSNativeCommandUseErrorActionPreference = $true; & '{quoted_script}' -TestCommand '{quoted_command}'; exit $LASTEXITCODE"]
        else:
            invocation += ["-File", str(SCRIPT), "-TestCommand", command]
        try:
            result = subprocess.run(
                invocation,
                cwd=ROOT,
                env=environment,
                text=not binary,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=60,
                check=False,
            )
        finally:
            lease.unlink(missing_ok=True)
        return result, case_root

    def test_behavior_scenarios(self):
        command = "zig build %PACKAGE_TESTS% -j%ZIG_BUILD_JOBS% --test-timeout 5m"
        with ThreadPoolExecutor(max_workers=4) as executor:
            futures = {
                "success": executor.submit(self.run_wrapper, "success"),
                "fail": executor.submit(self.run_wrapper, "fail", FAKE_TEST_EXIT="7"),
                "fail_one": executor.submit(self.run_wrapper, "fail_one", FAKE_TEST_EXIT="1"),
                "missing": executor.submit(self.run_wrapper, "missing", METACODES_GIT_BASH_PATH=str(self.root / "missing-bash")),
                "mid": executor.submit(self.run_wrapper, "mid", signal_exit=True),
                "mid_fail": executor.submit(self.run_wrapper, "mid_fail", signal_exit=True, FAKE_TEST_EXIT="7"),
                "args": executor.submit(self.run_wrapper, "args", command),
                "direct": executor.submit(self.run_wrapper, "direct", direct_bash=True),
                "native_errors": executor.submit(self.run_wrapper, "native_errors", native_errors=True, FAKE_TEST_EXIT="7"),
            }
            results = {name: future.result() for name, future in futures.items()}

        result, _ = results["success"]
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("test output line", result.stdout)
        self.assertIn("Git Bash anchor still running after tests: pid", result.stdout)
        self.assertIn(str(self.anchor), result.stdout)
        self.assertEqual((results["success"][1] / "anchor.pid").read_text().strip(), result.stdout.split("Git Bash anchor ready: pid ", 1)[1].split(",", 1)[0])
        self.assertEqual(json.loads((results["success"][1] / "probe.json").read_text()), {"argv": ["-c", "echo ready"], "path": str(self.bash)})
        self.assertNotIn("::error::", result.stdout)

        result, _ = results["fail"]
        self.assertEqual(result.returncode, 7, result.stdout)
        self.assertIn("Git Bash anchor still running after tests: pid", result.stdout)

        result, _ = results["fail_one"]
        self.assertEqual(result.returncode, 1, result.stdout)

        result, _ = results["missing"]
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("::warning::Git Bash anchor unavailable", result.stdout)
        self.assertIn("test output line", result.stdout)

        result, case_root = results["mid"]
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("::error::Git Bash anchor exited during tests", result.stdout)
        self.assertIn("code 19", result.stdout)
        self.assertIn("after ", result.stdout)
        self.assertIn("code 19", (case_root / "summary.md").read_text())

        result, _ = results["mid_fail"]
        self.assertEqual(result.returncode, 7, result.stdout)
        self.assertIn("::error::Git Bash anchor exited during tests", result.stdout)

        result, case_root = results["args"]
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(json.loads((case_root / "args.json").read_text()), ["/d", "/e:on", "/v:off", "/s", "/c", command])

        result, _ = results["direct"]
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn(str(self.anchor), result.stdout)
        self.assertEqual(json.loads((results["direct"][1] / "probe.json").read_text())["path"], str(self.direct_bash))

        result, _ = results["native_errors"]
        self.assertEqual(result.returncode, 7, result.stdout)
        self.assertIn("Git Bash anchor still running after tests: pid", result.stdout)

    def test_github_shell_exit_codes(self):
        for code in (0, 1, 7):
            with self.subTest(code=code):
                result, _ = self.run_wrapper(f"github_{code}", github=True, FAKE_TEST_EXIT=str(code))
                self.assertEqual(result.returncode, code, result.stdout)

    def test_raw_test_output_is_unchanged(self):
        result, _ = self.run_wrapper("raw", binary=True, FAKE_RAW_OUTPUT="1")
        self.assertEqual(result.returncode, 0, result.stdout[-1000:])
        begin = b"<<RAW-BEGIN>>\n"
        end = b"<<RAW-END>>\n"
        self.assertIn(begin, result.stdout)
        self.assertIn(end, result.stdout)
        actual = result.stdout.split(begin, 1)[1].split(end, 1)[0]
        expected = "中文\n".encode() + b"invalid:\xff\xfe\n" + b"x" * (3 * 1024 * 1024) + b"\nstderr:\xfe\n"
        self.assertTrue(actual == expected, f"output changed: received {len(actual)} bytes, expected {len(expected)} bytes")

    def test_here_string_passes_exact_command(self):
        workflow = yaml.safe_load(WORKFLOW.read_text())
        steps = workflow["jobs"]["windows-gates"]["steps"]
        run = next(step["run"] for step in steps if step.get("name") == "Offline test suite (units)")
        here_string = run.split("-TestCommand ", 1)[1]
        code = "$value = " + here_string + "\n[Console]::Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($value)))"
        home = self.root / "here-home"
        home.mkdir()
        environment = os.environ.copy()
        environment.update(HOME=str(home), METACODES_HOME=str(home / "metacodes"))
        result = subprocess.run(
            ["pwsh", "-NoProfile", "-NonInteractive", "-Command", code],
            cwd=ROOT,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=60,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(base64.b64decode(result.stdout).decode(), "zig build test:units -j%ZIG_BUILD_JOBS% --test-timeout 5m -Dlean-kernels=on --summary all")

    def test_test_output_arrives_before_test_exits(self):
        case_root = self.root / "stream"
        case_root.mkdir()
        home = case_root / "home"
        home.mkdir()
        lease = case_root / "anchor.lease"
        lease.touch()
        release = case_root / "stream.release"
        environment = os.environ.copy()
        environment.update(
            HOME=str(home),
            METACODES_HOME=str(home / "metacodes"),
            GITHUB_STEP_SUMMARY=str(case_root / "summary.md"),
            METACODES_GIT_BASH_PATH=str(self.bash),
            ComSpec=str(self.runner),
            FAKE_ARGS_PATH=str(case_root / "args.json"),
            FAKE_PROBE_ARGS_PATH=str(case_root / "probe.json"),
            FAKE_ANCHOR_LEASE=str(lease),
            FAKE_ANCHOR_PID_PATH=str(case_root / "anchor.pid"),
            FAKE_STREAM_RELEASE=str(release),
        )
        process = subprocess.Popen(
            ["pwsh", "-NoProfile", "-NonInteractive", "-File", str(SCRIPT), "-TestCommand", "zig build test:units"],
            cwd=ROOT,
            env=environment,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        try:
            lines = []
            while "test output line" not in lines:
                readable, _, _ = select.select([process.stdout], [], [], 60)
                self.assertTrue(readable, lines)
                lines.append(process.stdout.readline().strip())
            self.assertIsNone(process.poll(), lines)
            release.touch()
            self.assertEqual(process.wait(timeout=60), 0)
        finally:
            release.touch()
            lease.unlink(missing_ok=True)
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdout.close()


if __name__ == "__main__":
    unittest.main()
