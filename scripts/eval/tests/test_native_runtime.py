import json
import os
import shlex
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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


RUNS = REPO_ROOT / "tests" / "e2e" / "runs"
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


def _run_dirs():
    return {path.resolve() for path in RUNS.iterdir() if path.is_dir()} if RUNS.exists() else set()


def _credential_home(directory):
    home = Path(directory) / "host-home"
    home.mkdir()
    auth = home / "auth.json"
    auth.write_text(json.dumps({"api_key": "test-key"}) + "\n", encoding="utf-8")
    return home, auth


def _run_harness(binary, scenario, server_url, directory):
    home, auth = _credential_home(directory)
    before = _run_dirs()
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
            "E2E_TIMEOUT": "60",
            "METACODES_KG_AUTOSTART": "0",
        },
        timeout=180,
        check=False,
    )
    created = sorted(_run_dirs() - before)
    return completed, created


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
        before = _run_dirs()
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
                    with mock.patch.dict(os.environ, {"HOME": str(home)}):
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
            for run_dir in sorted(_run_dirs() - before):
                shutil.rmtree(run_dir, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()
