import json
import os
import shlex
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

from scripts.eval import paired_runner
from scripts.eval.e2e_adapter import (
    finalize_evaluation_fd,
    import_run,
    prepare_runtime_metadata,
)
from scripts.eval.kgd_processes import temporary_directory_without_kgd
from scripts.eval.model import load_json
from scripts.eval.paired_runner import run_paired
from tests.cli_pty.slow_mock_server import SlowMockServer, simple_text, slow_text_then_tooluse


REPO_ROOT = Path(__file__).resolve().parents[3]
BIN = os.environ.get("METACODES_NATIVE_E2E_BIN")


def _host_env():
    """The caller's environment minus what a temporary HOME does not isolate:
    an absolute CODEX_HOME would load the host's Codex Skills and MCP servers."""
    return {key: value for key, value in os.environ.items() if key != "CODEX_HOME"}


MULTI_SEGMENT_REFUSAL = (
    "multi-segment scenarios need -p --session to resume and a cross-process "
    "eval channel; not yet supported"
)


def _write_turns():
    tool_input = json.dumps(
        {"file_path": "hello-test/hello.txt", "content": "hello from cc-zig e2e\n"},
        separators=(",", ":"),
    )
    return [
        slow_text_then_tooluse(n_chunks=0, delay=0, tool="Write", tool_input=tool_input),
        simple_text("done"),
    ]


def _first_user_texts(raw_request):
    content = json.loads(raw_request)["messages"][0]["content"]
    if isinstance(content, str):
        return [content]
    return [block.get("text", "") for block in content if isinstance(block, dict)]


def _run_dirs(runs_dir):
    return (
        {path.resolve() for path in runs_dir.iterdir() if path.is_dir()}
        if runs_dir.exists()
        else set()
    )


def _credential_home(directory):
    home = Path(directory) / "host-home"
    home.mkdir()
    auth = home / "auth.json"
    auth.write_text(json.dumps({"api_key": "test-key"}) + "\n", encoding="utf-8")
    return home, auth


def _run_harness(binary, scenario, server_url, directory, *, runs_dir=None):
    home, auth = _credential_home(directory)
    if runs_dir is None:
        runs_dir = Path(directory) / "runs"
    before = _run_dirs(runs_dir)
    completed = subprocess.run(
        ["bash", str(REPO_ROOT / "tests" / "e2e" / "run_e2e.sh"), scenario],
        stdin=subprocess.DEVNULL,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        cwd=REPO_ROOT,
        env={
            **_host_env(),
            "HOME": str(home),
            "E2E_BIN_PATH": str(binary),
            "E2E_BASE_URL": server_url,
            "E2E_AUTH_FILE": str(auth),
            "E2E_KEEP": "all",
            "E2E_RUN_LABEL": "native-runtime-harness",
            "E2E_RUNS_DIR": str(runs_dir),
            "E2E_TIMEOUT": "60",
            "METACODES_KG_AUTOSTART": "0",
        },
        timeout=180,
        check=False,
    )
    created = sorted(_run_dirs(runs_dir) - before)
    return completed, created


def _write_barrier_binary(path, ready_file, go_file):
    path.write_text(
        "#!/bin/sh\n"
        f": > {shlex.quote(str(ready_file))}\n"
        f"while [ ! -f {shlex.quote(str(go_file))} ]; do sleep 0.05; done\n"
        "exit 0\n",
        encoding="utf-8",
    )
    path.chmod(0o700)


def _wait_for_file(path, timeout=15.0):
    deadline = time.monotonic() + timeout
    while not path.exists():
        if time.monotonic() >= deadline:
            raise TimeoutError(f"timed out waiting for {path}")
        time.sleep(0.02)


@unittest.skipUnless(BIN, "set METACODES_NATIVE_E2E_BIN to run the native runtime smoke test")
class NativeRuntimeTest(unittest.TestCase):
    def test_real_repl_evaluation_tool_policy_filters_provider_schema(self):
        binary = Path(BIN).resolve()
        suite = load_json(REPO_ROOT / "evals/suites/core-e2e.json")
        with temporary_directory_without_kgd() as directory:
            workspace = Path(directory) / "workspace"
            home = workspace / ".home"
            home.mkdir(parents=True)
            events = workspace / "events.jsonl"
            metadata_path = workspace / "eval-metadata.json"
            prepare_runtime_metadata(
                suite,
                REPO_ROOT,
                "00_smoke",
                output=metadata_path,
                events_path=str(events),
                run_id="native-runtime:tool-policy:0",
                trial=0,
                model_provider="anthropic",
                model_id="claude-sonnet-4-20250514",
                harness_config_id="native-runtime-tool-policy-test",
                harness_revision="test",
                permission_mode="bypass_permissions",
                binary_path=binary,
            )
            metadata = json.loads(metadata_path.read_text(encoding="utf-8"))
            metadata["allowed_tools"] = ["Read"]
            metadata_path.write_text(
                json.dumps(metadata, sort_keys=True, separators=(",", ":")) + "\n",
                encoding="utf-8",
            )
            metadata_fd = os.open(metadata_path, os.O_RDONLY)
            metadata_path.unlink()
            events_file = tempfile.TemporaryFile()
            forbidden_write = workspace / "must-not-exist.txt"
            with SlowMockServer(
                turns=[
                    slow_text_then_tooluse(
                        n_chunks=0,
                        delay=0,
                        tool="Write",
                        tool_input=json.dumps(
                            {
                                "file_path": str(forbidden_write),
                                "content": "policy bypass",
                            }
                        ),
                    ),
                    simple_text("done"),
                ]
            ) as server:
                completed = subprocess.run(
                    [
                        str(binary),
                        "--api-key",
                        "test-key",
                        "--base-url",
                        server.url,
                        "--model",
                        "claude-sonnet-4-20250514",
                        "--permission",
                        "bypassPermissions",
                        "--no-theme",
                        "-p",
                        "inspect only",
                        "--json",
                    ],
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    cwd=workspace,
                    env={
                        **_host_env(),
                        "HOME": str(home),
                        "METACODES_KG_AUTOSTART": "0",
                        "METACODES_EVAL_METADATA_FD": str(metadata_fd),
                        "METACODES_EVAL_FD": str(events_file.fileno()),
                    },
                    timeout=10,
                    check=False,
                    pass_fds=(metadata_fd, events_file.fileno()),
                )
            os.close(metadata_fd)
            events_file.close()

            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertEqual(len(server.requests), 2)
            requests = [json.loads(raw) for raw in server.requests]
            for request in requests:
                self.assertEqual([tool["name"] for tool in request["tools"]], ["Read"])
                self.assertNotIn("Task", {tool["name"] for tool in request["tools"]})
                self.assertNotIn("Write", {tool["name"] for tool in request["tools"]})
            self.assertFalse(forbidden_write.exists())
            tool_results = [
                item
                for message in requests[1]["messages"]
                if isinstance(message, dict)
                for item in (
                    message.get("content")
                    if isinstance(message.get("content"), list)
                    else []
                )
                if isinstance(item, dict) and item.get("type") == "tool_result"
            ]
            self.assertEqual(len(tool_results), 1)
            self.assertTrue(tool_results[0].get("is_error"), tool_results[0])

    def test_real_repl_rejects_budget_that_cannot_cover_one_request(self):
        binary = Path(BIN).resolve()
        suite = load_json(REPO_ROOT / "evals/suites/core-e2e.json")
        with temporary_directory_without_kgd() as directory:
            workspace = Path(directory) / "workspace"
            home = workspace / ".home"
            home.mkdir(parents=True)
            events = workspace / "events.jsonl"
            metadata_path = workspace / "eval-metadata.json"
            metadata = prepare_runtime_metadata(
                suite,
                REPO_ROOT,
                "00_smoke",
                output=metadata_path,
                events_path=str(events),
                run_id="native-runtime:budget:0",
                trial=0,
                model_provider="anthropic",
                model_id="claude-sonnet-4-20250514",
                harness_config_id="native-runtime-budget-test",
                harness_revision="test",
                permission_mode="bypass_permissions",
                binary_path=binary,
                max_metered_tokens=1,
                max_cost_usd=0.000001,
            )
            self.assertIsNotNone(metadata)
            metadata_fd = os.open(metadata_path, os.O_RDONLY)
            metadata_path.unlink()
            events_file = tempfile.TemporaryFile()
            completed = subprocess.run(
                [
                    str(binary),
                    "--api-key",
                    "test-key",
                    "--base-url",
                    "http://127.0.0.1:1",
                    "--model",
                    "claude-sonnet-4-20250514",
                    "--permission",
                    "bypassPermissions",
                    "-p",
                    "do not reach the network",
                ],
                stdin=subprocess.DEVNULL,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                cwd=workspace,
                env={
                    **_host_env(),
                    "HOME": str(home),
                    "METACODES_KG_AUTOSTART": "0",
                    "METACODES_EVAL_METADATA_FD": str(metadata_fd),
                    "METACODES_EVAL_FD": str(events_file.fileno()),
                },
                timeout=10,
                check=False,
                pass_fds=(metadata_fd, events_file.fileno()),
            )
            os.close(metadata_fd)
            finalize_evaluation_fd(events_file.fileno(), events)
            events_file.close()

            self.assertNotEqual(completed.returncode, 0, completed.stdout)
            raw = events.read_text(encoding="utf-8")
            self.assertIn('"run_started"', raw)
            self.assertIn('"run_finished"', raw)
            self.assertIn('"stop_reason":"budget"', raw)
            self.assertNotIn('"model_request_finished"', raw)
            envelopes = [json.loads(line) for line in raw.splitlines() if line]
            started = next(
                envelope["event"]["run_started"] for envelope in envelopes
                if "run_started" in envelope["event"]
            )
            self.assertEqual(started["metadata"]["max_metered_tokens"], 1)
            self.assertAlmostEqual(started["metadata"]["max_cost_usd"], 0.000001)

    def test_real_repl_writes_execution_grounded_events(self):
        binary = Path(BIN).resolve()
        self.assertTrue(binary.is_file(), binary)
        suite = load_json(REPO_ROOT / "evals/suites/core-e2e.json")
        task = next(item for item in suite["tasks"] if item["id"] == "00_smoke")
        with temporary_directory_without_kgd() as directory:
            run = Path(directory) / "native-run"
            workspace = run / "00_smoke"
            home = workspace / ".home"
            home.mkdir(parents=True)
            debug_log = run / "00_smoke.debug.log"
            events = workspace / "events.jsonl"
            metadata_path = workspace / "eval-metadata.json"
            metadata = prepare_runtime_metadata(
                suite,
                REPO_ROOT,
                task["id"],
                output=metadata_path,
                events_path=str(events),
                run_id="native-runtime:00_smoke:0",
                trial=0,
                model_provider="anthropic",
                model_id="claude-sonnet-4-20250514",
                harness_config_id="native-runtime-test",
                harness_revision="test",
                permission_mode="bypass_permissions",
                binary_path=binary,
            )
            self.assertIsNotNone(metadata)
            metadata_fd = os.open(metadata_path, os.O_RDONLY)
            metadata_path.unlink()
            events_file = tempfile.TemporaryFile()
            tool_input = json.dumps(
                {
                    "file_path": "hello-test/hello.txt",
                    "content": "hello from cc-zig e2e\n",
                },
                separators=(",", ":"),
            )
            with SlowMockServer(
                turns=[
                    slow_text_then_tooluse(
                        n_chunks=0, delay=0, tool="Write", tool_input=tool_input
                    ),
                    simple_text("done"),
                ]
            ) as server:
                env = {
                    **_host_env(),
                    "HOME": str(home),
                    "METACODES_KG_AUTOSTART": "0",
                    "METACODES_EVAL_METADATA_FD": str(metadata_fd),
                    "METACODES_EVAL_FD": str(events_file.fileno()),
                    "METACODES_LOG": "agent:debug,permission:debug,*:info",
                    "METACODES_LOG_FILE": str(debug_log),
                }
                completed = subprocess.run(
                    [
                        str(binary),
                        "--api-key",
                        "test-key",
                        "--base-url",
                        server.url,
                        "--model",
                        "claude-sonnet-4-20250514",
                        "--permission",
                        "bypassPermissions",
                        "-p",
                        "create the requested file",
                    ],
                    stdin=subprocess.DEVNULL,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    cwd=workspace,
                    env=env,
                    timeout=30,
                    check=False,
                    pass_fds=(metadata_fd, events_file.fileno()),
                )
            os.close(metadata_fd)
            finalize_evaluation_fd(events_file.fileno(), events)
            events_file.close()
            (run / "00_smoke.log").write_text(completed.stdout, encoding="utf-8")
            (run / "REPORT.md").write_text(
                f"## 场景: 00_smoke\n\n- session 退出码: `{completed.returncode}`\n",
                encoding="utf-8",
            )
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertTrue(events.is_file(), completed.stdout)
            raw = events.read_text(encoding="utf-8")
            self.assertIn('"task_fingerprint_provenance":"recorded_at_execution"', raw)
            self.assertIn('"runtime_model_provider":"anthropic"', raw)
            self.assertIn('"policy_decision"', raw)
            self.assertIn('"estimated_cost_usd"', raw)
            self.assertIn('"model_request_finished"', raw)
            self.assertIn('"tool_stage_finished"', raw)
            rollout = import_run(suite, REPO_ROOT, run)[0]
            self.assertEqual(rollout["task_fingerprint_provenance"], "recorded_at_execution")
            self.assertEqual(rollout["metrics"]["policy_violations"], 0)
            self.assertEqual(rollout["metrics"]["model_request_count"], 2)
            self.assertIsNotNone(rollout["metrics"]["model_request_time_ms"])
            self.assertIsNotNone(rollout["metrics"]["tool_stage_time_ms"])
            self.assertIsNotNone(rollout["metrics"]["harness_time_ms"])
            self.assertEqual(
                rollout["metrics"]["wall_time_ms"],
                rollout["metrics"]["model_request_time_ms"]
                + rollout["metrics"]["tool_stage_time_ms"]
                + rollout["metrics"]["harness_time_ms"],
            )
            self.assertTrue(rollout["judgement"]["trustworthy_success"])

    def test_harness_runs_a_single_segment_scenario_in_print_mode(self):
        binary = Path(BIN).resolve()
        suite = load_json(REPO_ROOT / "evals/suites/core-e2e.json")
        prompt = (REPO_ROOT / "tests/e2e/scenarios/00_smoke.txt").read_text(encoding="utf-8").strip()
        created = []
        try:
            with temporary_directory_without_kgd() as directory:
                with SlowMockServer(turns=_write_turns()) as server:
                    completed, created = _run_harness(binary, "00_smoke", server.url, directory)
                self.assertEqual(completed.returncode, 0, completed.stdout)
                self.assertEqual(len(created), 1, completed.stdout)
                run_dir = created[0]
                self.assertEqual(len(server.requests), 2, completed.stdout)
                self.assertEqual(_first_user_texts(server.requests[0])[-1], prompt)
                report = (run_dir / "REPORT.md").read_text(encoding="utf-8")
                self.assertIn("session 退出码: `0`", report)
                self.assertTrue((run_dir / "00_smoke" / "events.jsonl").is_file())
                rollout = next(
                    item for item in import_run(suite, REPO_ROOT, run_dir)
                    if item["task_id"] == "00_smoke"
                )
                self.assertEqual(rollout["task_fingerprint_provenance"], "recorded_at_execution")
                self.assertEqual(rollout["metrics"]["model_request_count"], 2)
                self.assertTrue(rollout["judgement"]["trustworthy_success"])
        finally:
            for run_dir in created:
                shutil.rmtree(run_dir, ignore_errors=True)

    def test_harness_refuses_a_multi_segment_scenario_before_the_binary_starts(self):
        binary = Path(BIN).resolve()
        suite = load_json(REPO_ROOT / "evals/suites/core-e2e.json")
        created = []
        try:
            with temporary_directory_without_kgd() as directory:
                with SlowMockServer(turns=_write_turns()) as server:
                    completed, created = _run_harness(
                        binary, "04_modify_feature", server.url, directory
                    )
                self.assertEqual(completed.returncode, 0, completed.stdout)
                self.assertEqual(len(created), 1, completed.stdout)
                run_dir = created[0]
                self.assertEqual(server.requests, [])
                report = (run_dir / "REPORT.md").read_text(encoding="utf-8")
                self.assertIn("session 退出码: `92`", report)
                log = (run_dir / "04_modify_feature.log").read_text(encoding="utf-8")
                self.assertIn(MULTI_SEGMENT_REFUSAL, log)
                self.assertIn(MULTI_SEGMENT_REFUSAL, completed.stdout)
                rollout = next(
                    item for item in import_run(suite, REPO_ROOT, run_dir)
                    if item["task_id"] == "04_modify_feature"
                )
                self.assertEqual(rollout["execution"]["status"], "invalid")
                self.assertIn("nonzero_exit:92", rollout["execution"]["invalid_reasons"])
        finally:
            for run_dir in created:
                shutil.rmtree(run_dir, ignore_errors=True)

    def test_paired_runner_scores_a_single_segment_task_on_a_loopback_provider(self):
        binary = Path(BIN).resolve()
        suite_path = REPO_ROOT / "evals/suites/core-e2e.json"
        suite = load_json(suite_path)
        recorded_run_dirs = []
        real_run_once = paired_runner._run_once

        def tracking_run_once(*args, **kwargs):
            try:
                run_dir = real_run_once(*args, **kwargs)
            except paired_runner.InfrastructureRunError as exc:
                recorded_run_dirs.append(exc.run_dir)
                raise
            recorded_run_dirs.append(run_dir)
            return run_dir

        try:
            with temporary_directory_without_kgd() as directory:
                root = Path(directory)
                home, _auth = _credential_home(directory)
                (home / ".metacodes").mkdir()
                (home / ".metacodes" / "auth.json").write_text(
                    json.dumps({"api_key": "test-key"}) + "\n", encoding="utf-8"
                )
                with SlowMockServer(turns=_write_turns() + _write_turns()) as server:
                    wrappers = {}
                    for arm in ("baseline", "candidate"):
                        wrappers[arm] = root / f"{arm}-wrapper"
                        wrappers[arm].write_text(
                            "#!/bin/sh\n"
                            "METACODES_KG_AUTOSTART=0 "
                            f"exec {shlex.quote(str(binary))} --base-url "
                            f"{shlex.quote(server.url)} \"$@\"\n",
                            encoding="utf-8",
                        )
                        wrappers[arm].chmod(0o700)
                    with mock.patch.dict(os.environ, {"HOME": str(home)}), mock.patch(
                        "scripts.eval.paired_runner._run_once", side_effect=tracking_run_once
                    ):
                        baseline, candidate = run_paired(
                            suite,
                            REPO_ROOT,
                            wrappers["baseline"],
                            wrappers["candidate"],
                            trials=1,
                            scenario_glob="00_smoke",
                            model_provider="anthropic",
                            model_id="claude-sonnet-4-20250514",
                            baseline_output=root / "baseline.jsonl",
                            candidate_output=root / "candidate.jsonl",
                            baseline_revision="native-runtime-paired",
                            candidate_revision="native-runtime-paired",
                            suite_path=suite_path,
                        )
                self.assertEqual(len(server.requests), 4)
                for rollouts in (baseline, candidate):
                    self.assertEqual(len(rollouts), 1)
                    self.assertEqual(rollouts[0]["task_id"], "00_smoke")
                    self.assertEqual(
                        rollouts[0]["task_fingerprint_provenance"], "recorded_at_execution"
                    )
                    self.assertEqual(rollouts[0]["execution"]["status"], "completed")
                    self.assertEqual(rollouts[0]["execution"]["invalid_reasons"], [])
                    self.assertTrue(rollouts[0]["judgement"]["trustworthy_success"])
        finally:
            for run_dir in recorded_run_dirs:
                shutil.rmtree(run_dir, ignore_errors=True)


@unittest.skipUnless(os.name == "posix", "tests/e2e/run_e2e.sh is a bash harness")
class HarnessRunsIsolationTest(unittest.TestCase):
    def test_run_harness_ignores_concurrent_run_in_default_runs_dir(self):
        default_runs = (REPO_ROOT / "tests" / "e2e" / "runs").resolve()
        created_a = []
        result_a = {}
        result_b = {}
        with temporary_directory_without_kgd() as directory:
            root = Path(directory)
            dir_a = root / "a"
            dir_a.mkdir()
            dir_b = root / "b"
            dir_b.mkdir()
            home_b, auth_b = _credential_home(dir_b)
            sync = root / "sync"
            sync.mkdir()
            ready_a, go_a = sync / "ready_a", sync / "go_a"
            ready_b, go_b = sync / "ready_b", sync / "go_b"
            fake_a = root / "fake_a"
            fake_b = root / "fake_b"
            _write_barrier_binary(fake_a, ready_a, go_a)
            _write_barrier_binary(fake_b, ready_b, go_b)
            label_a = "native-runtime-harness"
            label_b = f"concurrent-default-{os.getpid()}"
            before_default = _run_dirs(default_runs)

            def run_a():
                try:
                    result_a["value"] = _run_harness(
                        fake_a, "00_smoke", "http://127.0.0.1:1", dir_a
                    )
                except BaseException as exc:
                    result_a["error"] = exc

            def run_b():
                env_b = {
                    **_host_env(),
                    "HOME": str(home_b),
                    "E2E_BIN_PATH": str(fake_b),
                    "E2E_BASE_URL": "http://127.0.0.1:1",
                    "E2E_AUTH_FILE": str(auth_b),
                    "E2E_KEEP": "0",
                    "E2E_RUN_LABEL": label_b,
                    "E2E_TIMEOUT": "60",
                    "METACODES_KG_AUTOSTART": "0",
                }
                env_b.pop("E2E_RUNS_DIR", None)
                try:
                    result_b["value"] = subprocess.run(
                        ["bash", str(REPO_ROOT / "tests" / "e2e" / "run_e2e.sh"), "00_smoke"],
                        stdin=subprocess.DEVNULL,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        cwd=REPO_ROOT,
                        env=env_b,
                        timeout=180,
                        check=False,
                    )
                except BaseException as exc:
                    result_b["error"] = exc

            thread_a = threading.Thread(target=run_a)
            thread_b = threading.Thread(target=run_b)
            thread_a.start()
            try:
                _wait_for_file(ready_a)
                thread_b.start()
                _wait_for_file(ready_b)
                go_a.touch()
                thread_a.join(timeout=60)
                go_b.touch()
                thread_b.join(timeout=60)
            finally:
                go_a.touch()
                go_b.touch()
                thread_a.join(timeout=60)
                if thread_b.is_alive():
                    thread_b.join(timeout=60)
                if "value" in result_a:
                    _, created_a = result_a["value"]
                for path in created_a:
                    if label_a in path.name:
                        shutil.rmtree(path, ignore_errors=True)
                for path in _run_dirs(default_runs) - before_default:
                    if label_a in path.name or label_b in path.name:
                        shutil.rmtree(path, ignore_errors=True)

            self.assertNotIn("error", result_a)
            self.assertNotIn("error", result_b)
            completed_a, created_a = result_a["value"]
            completed_b = result_b["value"]
            self.assertEqual(completed_a.returncode, 0, completed_a.stdout)
            self.assertEqual(completed_b.returncode, 0, completed_b.stdout)
            self.assertIn(str(default_runs), completed_b.stdout)
            self.assertEqual(len(created_a), 1, completed_a.stdout)
            self.assertEqual(created_a[0].parent, (dir_a / "runs").resolve())

    def test_run_once_isolates_concurrent_invocations(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            e2e = root / "tests" / "e2e"
            scenarios = e2e / "scenarios"
            scenarios.mkdir(parents=True)
            (scenarios / "00_smoke.txt").write_text("single segment\n", encoding="utf-8")
            sync = root / "sync"
            sync.mkdir()
            runner = e2e / "run_e2e.sh"
            runner.write_text(
                "#!/bin/bash\n"
                "set -eu\n"
                'e2e_dir="$(cd "$(dirname "$0")" && pwd)"\n'
                'runs_dir="${E2E_RUNS_DIR:-$e2e_dir/runs}"\n'
                'run_dir="$runs_dir/trial-${E2E_TRIAL}-$$"\n'
                'mkdir -p "$run_dir"\n'
                f'sync_dir={shlex.quote(str(sync))}\n'
                ': > "$sync_dir/ready-${E2E_TRIAL}"\n'
                'while [ ! -f "$sync_dir/go-${E2E_TRIAL}" ]; do sleep 0.05; done\n',
                encoding="utf-8",
            )
            runner.chmod(0o755)
            binary = root / "metacodes"
            binary.write_bytes(b"binary")
            binary.chmod(0o755)
            suite_path = root / "suite.json"
            suite_path.write_text("{}\n", encoding="utf-8")
            results = {}

            def invoke(trial):
                try:
                    results[trial] = paired_runner._run_once(
                        root,
                        binary,
                        "baseline",
                        trial,
                        "00_smoke",
                        "anthropic",
                        "claude-sonnet-4-20250514",
                        suite_path,
                        "concurrent-rev",
                    )
                except BaseException as exc:
                    results[f"error-{trial}"] = exc

            t1 = threading.Thread(target=invoke, args=(1,))
            t2 = threading.Thread(target=invoke, args=(2,))
            t1.start()
            t2.start()
            try:
                _wait_for_file(sync / "ready-1")
                _wait_for_file(sync / "ready-2")
                (sync / "go-1").touch()
                (sync / "go-2").touch()
                t1.join(timeout=30)
                t2.join(timeout=30)
            finally:
                (sync / "go-1").touch()
                (sync / "go-2").touch()
                t1.join(timeout=30)
                t2.join(timeout=30)

            self.assertNotIn("error-1", results)
            self.assertNotIn("error-2", results)
            runs = (root / "tests" / "e2e" / "runs").resolve()
            self.assertEqual(results[1].parent, runs)
            self.assertEqual(results[2].parent, runs)
            self.assertNotEqual(results[1], results[2])
            self.assertTrue(results[1].name.startswith("trial-1-"))
            self.assertTrue(results[2].name.startswith("trial-2-"))

    def test_run_e2e_prune_respects_e2e_runs_dir(self):
        default_runs = (REPO_ROOT / "tests" / "e2e" / "runs").resolve()
        before_default = _run_dirs(default_runs)
        label = f"prune-check-{os.getpid()}"
        with temporary_directory_without_kgd() as directory:
            root = Path(directory)
            runs_dir = root / "isolated-runs"
            home, auth = _credential_home(root)
            fake_bin = root / "fake-bin"
            fake_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_bin.chmod(0o700)
            env = {
                **_host_env(),
                "HOME": str(home),
                "E2E_BIN_PATH": str(fake_bin),
                "E2E_BASE_URL": "http://127.0.0.1:1",
                "E2E_AUTH_FILE": str(auth),
                "E2E_KEEP": "1",
                "E2E_RUN_LABEL": label,
                "E2E_RUNS_DIR": str(runs_dir),
                "E2E_TIMEOUT": "30",
                "METACODES_KG_AUTOSTART": "0",
            }
            try:
                for _ in range(2):
                    completed = subprocess.run(
                        ["bash", str(REPO_ROOT / "tests" / "e2e" / "run_e2e.sh"), "04_modify_feature"],
                        stdin=subprocess.DEVNULL,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        cwd=REPO_ROOT,
                        env=env,
                        timeout=60,
                        check=False,
                    )
                    self.assertEqual(completed.returncode, 0, completed.stdout)
                    self.assertIn(str(runs_dir), completed.stdout)
                    time.sleep(1.1)
                self.assertEqual(len(_run_dirs(runs_dir)), 1)
                leaked = [
                    path
                    for path in _run_dirs(default_runs) - before_default
                    if label in path.name
                ]
                self.assertEqual(leaked, [])
            finally:
                for path in _run_dirs(default_runs) - before_default:
                    if label in path.name:
                        shutil.rmtree(path, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
