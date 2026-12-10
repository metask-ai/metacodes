"""Contract tests for the Harbor bench viewer (bench/harbor/viewer).

A synthetic jobs directory in Harbor's layout covers every outcome class; the
server is exercised over real HTTP, including requests that try to leave the
jobs directory.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

from bench.harbor.bench import data, results, trace_cards
from bench.harbor.bench.workbench import Workbench, model_comparison
from bench.harbor.viewer import server
from bench.tests.posix_only import POSIX


def _write(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # Bytes, not text mode: trial files come from Linux containers with LF
    # line ends, and Windows text mode would turn them into CRLF.
    path.write_bytes((value if isinstance(value, str) else json.dumps(value)).encode("utf-8"))


def _span(start: str, end: str) -> dict:
    return {"started_at": f"2026-11-16T08:{start}Z", "finished_at": f"2026-11-16T08:{end}Z"}


def _trial(job: Path, name: str, *, reward=None, exception=None, stop="end_turn",
           finished=True, tests=None, steps=None, final_text="done") -> Path:
    trial = job / name
    _write(trial / "config.json", {})
    if finished:
        _write(trial / "result.json", {
            "task_name": "terminal-bench/" + name.split("__")[0],
            "trial_name": name,
            "started_at": "2026-11-16T08:00:00Z",
            "finished_at": "2026-11-16T08:05:00Z",
            "environment_setup": _span("00:00", "00:10"),
            "agent_setup": _span("00:10", "00:20"),
            "agent_execution": _span("00:20", "04:20"),
            "verifier": _span("04:20", "05:00"),
            "agent_result": {"n_input_tokens": 1000, "n_cache_tokens": 800,
                             "n_output_tokens": 50, "cost_usd": 0.01},
            "verifier_result": {"rewards": {"reward": reward}} if reward is not None else None,
            "exception_info": {"exception_type": exception, "exception_message": "boom"} if exception else None,
        })
        _write(trial / "agent" / "metacodes-output.jsonl",
               json.dumps({"type": "text", "text": "x"}) + "\n"
               + json.dumps({"type": "result", "stop_reason": stop, "turns": 3, "tool_calls": 2,
                           "text": final_text}) + "\n")
    if tests is not None:
        _write(trial / "verifier" / "ctrf.json", {"results": {"tests": tests}})
    if steps is not None:
        _write(trial / "agent" / "trajectory.json", {"steps": steps, "final_metrics": {"total_steps": len(steps)}})
    return trial


def _job(root: Path, name: str, model: str, planned: int, finished: bool = True) -> Path:
    job = root / name
    _write(job / "config.json", {
        "agents": [{"name": "bench.harbor.metacodes_agent:MetacodesAgent", "model_name": model}],
        "datasets": [{"name": "terminal-bench/terminal-bench-2-1"}],
        "n_attempts": 1, "n_concurrent_trials": 2,
    })
    _write(job / "result.json", {
        "started_at": "2026-11-16T08:00:00Z",
        "finished_at": "2026-11-16T08:30:00Z" if finished else None,
        "n_total_trials": planned,
    })
    return job


class ClassifyTest(unittest.TestCase):
    def test_every_outcome_class(self):
        def result(reward=None, exc=None, finished=True, message=None):
            info = {"exception_type": exc} if exc else None
            if info and message is not None:
                info["exception_message"] = message
            return {
                "finished_at": "2026-11-16T08:00:00Z" if finished else None,
                "verifier_result": {"rewards": {"reward": reward}} if reward is not None else None,
                "exception_info": info,
            }

        cases = [
            (result(1.0), None, ("pass", None)),
            (result(0.5), None, ("partial", None)),
            (result(0.0), None, ("fail", None)),
            (result(0.0, "AgentTimeoutError"), None, ("timeout", "AgentTimeoutError")),
            (result(None, "AgentTimeoutError"), None, ("timeout", "AgentTimeoutError")),
            (result(1.0, "AgentTimeoutError"), None, ("pass", None)),
            (result(None, "VerifierTimeoutError"), "end_turn", ("invalid", "verifier: VerifierTimeoutError")),
            (result(0.0, "NonZeroAgentExitCodeError"), "api_error", ("invalid", "provider: NonZeroAgentExitCodeError")),
            (result(None, "ApiRateLimitError"), None, ("invalid", "provider: ApiRateLimitError")),
            (result(None, "EnvironmentStartError"), None, ("invalid", "environment: EnvironmentStartError")),
            (
                result(None, "RuntimeError", message="Docker compose command failed: all predefined address pools have been fully subnetted"),
                None,
                ("invalid", "environment: docker address pool exhausted"),
            ),
            (
                result(None, "RuntimeError", message="Docker compose command failed for environment foo."),
                None,
                ("invalid", "environment: docker compose (RuntimeError)"),
            ),
            (result(None, "RuntimeError", message="unexpected crash"), None, ("invalid", "RuntimeError")),
            (result(None), "end_turn", ("invalid", "no reward")),
            (result(None, finished=False), None, ("running", None)),
            (None, None, ("running", None)),
        ]
        for raw, stop, expected in cases:
            with self.subTest(raw=raw, stop=stop):
                self.assertEqual(data.classify(raw, stop), expected)

    def test_a_running_trial_takes_its_task_from_the_trial_config(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        configs = {"django__django-11099__Ab3dE5f": {"name": "swe-bench/django__django-11099"},
                   "tau3-bench__tau3-telecom-mms-is__Zx9Yw8v": {"path": "/data/tau3-bench__tau3-telecom-mms-issue-x"}}
        for trial, task in configs.items():
            _write(root / trial / "config.json", {"task": task})
        self.assertEqual([data.trial_row(root / t)["task"] for t in configs],
                         ["django__django-11099", "tau3-bench__tau3-telecom-mms-issue-x"])


class SymptomTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        self.job = _job(self.root, "job", "m", planned=4)

    def requests(self, trial: Path, *generation_ms: float) -> None:
        _write(self.job / ".bench-metrics" / (trial.name + ".jsonl"), "".join(
            json.dumps({"request": index, "started_at": f"2026-11-16T08:00:{index:02d}Z", "complete": True,
                        "generation_ms": value, "output_tokens": 100}) + "\n"
            for index, value in enumerate(generation_ms, 1)))

    def test_a_reply_spent_on_reasoning_until_the_output_cap(self):
        trial = _trial(self.job, "t__pi", reward=0.0, steps=[
            {"step_id": 1, "source": "user", "message": "task"},
            {"step_id": 2, "source": "agent", "message": "", "reasoning_content": "long"},
        ])
        self.requests(trial, 200_000)
        self.assertEqual(data.trial_row(trial)["symptoms"], ["ended_without_action", "slow_first_reply"])

    def test_a_killed_run_without_its_trajectory(self):
        trial = _trial(self.job, "t__killed", reward=0.0, exception="AgentTimeoutError", steps=[
            {"step_id": 1, "source": "agent", "message": "metacodes was stopped before it reported a result."},
        ])
        _write(trial / "agent" / "metacodes-output.jsonl", json.dumps({"type": "text", "text": "x"}) + "\n")
        self.requests(trial, 1000, 1000, 1000)
        self.assertEqual(data.trial_row(trial)["symptoms"], ["trajectory_missing"])

    def test_a_run_that_stopped_right_after_an_edit_with_a_missing_dependency(self):
        trial = _trial(self.job, "t__codex", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "message": "", "tool_calls": [
                {"tool_call_id": "c1", "function_name": "exec_command", "arguments": {"cmd": "python3 -c 'import torch'"}}],
             "observation": {"results": [{"source_call_id": "c1", "content": "ModuleNotFoundError: No module named 'torch'"}]}},
            {"step_id": 2, "source": "agent", "message": "", "tool_calls": [
                {"tool_call_id": "c2", "function_name": "exec_command", "arguments": {"cmd": "apply_patch <<'PATCH'\n..."}}]},
        ])
        self.requests(trial, 1000, 1000)
        self.assertEqual(data.trial_row(trial)["symptoms"], ["ended_after_edit", "missing_dependency"])

    def test_a_healthy_run_has_no_symptoms_and_lists_verifier_errors(self):
        trial = _trial(self.job, "t__ok", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "message": "", "tool_calls": [
                {"tool_call_id": "c1", "function_name": "Write", "arguments": {"file_path": "/app/a.py"}}]},
            {"step_id": 2, "source": "agent", "message": "", "tool_calls": [
                {"tool_call_id": "c2", "function_name": "Bash", "arguments": {"command": "pytest"}}]},
            {"step_id": 3, "source": "agent", "message": "done"},
        ])
        self.requests(trial, 30_000, 1000, 1000)
        _write(trial / "verifier" / "test-stdout.txt",
               "E       RuntimeError: The size of tensor a (64) must match\n"
               "E       torch.multiprocessing.spawn.ProcessRaisedException: \n"
               "E       RuntimeError: again\n")
        row = data.trial_row(trial)
        self.assertEqual(row["symptoms"], [])
        self.assertEqual(row["verifier_errors"], ["RuntimeError", "torch.multiprocessing.spawn.ProcessRaisedException"])


class TraceCardsTest(unittest.TestCase):
    JOB = {"name": "j1", "rows": [
        {"trial": "t1__a", "task": "t1", "symptoms": ["slow_first_reply", "ended_without_action"]},
        {"trial": "t1__b", "task": "t1", "symptoms": ["slow_first_reply"]},
        {"trial": "t2__a", "task": "t2", "symptoms": []},
    ]}
    DETAIL = {
        "row": {"trial": "t1__b", "task": "t1", "status": "fail", "cause": None, "reward": 0.0, "turns": 2,
                "tool_calls": 2, "requests": 3, "output_tokens": 25000, "elapsed_s": 900,
                "symptoms": ["slow_first_reply"], "verifier_errors": ["RuntimeError"]},
        "tests": {"passed": 1, "total": 2, "tests": [
            {"name": "test_a", "status": "passed", "message": ""},
            {"name": "test_b", "status": "failed", "message": "size mismatch\nmore"}]},
        "steps": [
            {"source": "user", "message": "task"},
            {"source": "agent", "message": "", "tool_calls": [
                {"id": "c1", "name": "exec_command", "arguments": '{"cmd": "python3 -c \'import torch\'\\nprint(1)", "workdir": "/app", "yield'}],
             "observations": [{"call": "c1", "is_error": False,
                               "content": "Chunk ID: 1\nWall time: 0.1 seconds\nProcess exited with code 127\nOutput:\nbash: python3: command not found"}]},
            {"source": "agent", "message": "", "tool_calls": [{"id": "c2", "name": "Write", "arguments": {"file_path": "/app/a.py"}}],
             "observations": [{"call": "c2", "is_error": True, "content": "denied"}]},
            {"source": "agent", "message": "Done.\nDetails"},
        ],
        "requests": [{"seq": 1, "offset_s": 0, "output_tokens": 23000, "generation_ms": 440000},
                     {"seq": 2, "offset_s": 440, "output_tokens": 100, "generation_ms": 2000}],
        "exception_message": "Agent execution timed out after 900.0 seconds",
    }

    def collect(self, tasks=(), trials=()):
        def trial_view(job, trial):
            return dict(self.DETAIL, row=dict(self.DETAIL["row"], trial=trial)) if job == "j1" else None
        return trace_cards.collect(lambda name: self.JOB if name == "j1" else None, trial_view, ["j1"], list(tasks), list(trials))

    def test_without_a_task_it_counts_symptoms_per_job(self):
        value = self.collect()
        self.assertEqual(value["summaries"][0]["symptoms"], [
            {"symptom": "slow_first_reply", "label": "首轮生成过长", "trials": 2, "tasks": ["t1"]},
            {"symptom": "ended_without_action", "label": "最后无动作结束", "trials": 1, "tasks": ["t1"]},
        ])
        self.assertIn("| 首轮生成过长 | 2 | t1 |", trace_cards.render(value))

    def test_a_card_condenses_one_attempt(self):
        value = self.collect(trials=["t1__b"])
        self.assertEqual(len(value["cards"]), 1)
        card = value["cards"][0]
        self.assertEqual(card["actions"], [
            "exec_command `python3 -c 'import torch'` → 退出码 127：bash: python3: command not found",
            "Write `/app/a.py` → 错误 denied",
        ])
        self.assertEqual(card["failed_tests"], ["test_b: size mismatch"])
        self.assertEqual(card["long_generations"], [{"seq": 1, "offset_s": 0, "output_tokens": 23000, "generation_ms": 440000}])
        self.assertEqual(card["final_message"], "Done.")
        text = trace_cards.render(value)
        self.assertIn("### j1 · t1__b：fail，reward 0.00，测试 1/2", text)
        self.assertIn("- 症状：首轮生成过长", text)
        self.assertIn("- 长生成：#1 +0s 输出 23.0k token 用时 440s", text)

    def test_a_task_filter_takes_every_attempt_and_unknown_names_fail(self):
        self.assertEqual([c["trial"] for c in self.collect(tasks=["t1"])["cards"]], ["t1__a", "t1__b"])
        with self.assertRaises(ValueError):
            self.collect(tasks=["nope"])
        with self.assertRaises(ValueError):
            trace_cards.collect(lambda name: None, lambda job, trial: None, ["missing"], [], [])

    def test_the_explain_prompt_carries_the_rubric_and_the_cards(self):
        prompt = trace_cards.explain_prompt(self.collect(trials=["t1__b"])["cards"])
        self.assertTrue(prompt.startswith(trace_cards.EXPLAIN_RUBRIC))
        self.assertIn("### j1 · t1__b：fail", prompt)

    @unittest.skipIf(shutil.which("bash") is None or not POSIX, "the stand-in metacodes is a bash script")
    def test_explain_runs_metacodes_headless_without_tools_and_returns_its_answer(self):
        from bench.harbor import cli
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        binary = root / "metacodes"
        _write(binary, "#!/usr/bin/env bash\n"
                       f"printf '%s\\n' \"$@\" > {root}/argv\n"
                       f"cat > {root}/stdin\n"
                       f"pwd > {root}/cwd\n"
                       "echo 'diagnostic' >&2\n"
                       "echo '{\"type\":\"text\",\"text\":\"x\"}'\n"
                       "echo '{\"type\":\"result\",\"text\":\"  根因：切错了维度  \"}'\n"
                       "exit \"${FAKE_STATUS:-0}\"\n")
        binary.chmod(0o755)
        self.assertEqual(cli.explain_trace(str(binary), "h200/glm", "分析这些卡片"), "根因：切错了维度")
        self.assertEqual((root / "argv").read_text().split(), ["-", "--json", "--permission", "dontAsk", "--disallowedTools",
                                                              cli.EXPLAIN_DENIED_TOOLS, "--model", "h200/glm"])
        self.assertEqual((root / "stdin").read_text(), "分析这些卡片")
        self.assertNotEqual(Path((root / "cwd").read_text().strip()).resolve(), Path.cwd().resolve())
        with patch.dict("os.environ", {"FAKE_STATUS": "1"}), self.assertRaisesRegex(ValueError, "退出码 1"):
            cli.explain_trace(str(binary), "", "x")

    def test_the_cli_needs_a_job(self):
        from bench.harbor import cli
        state = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, state, True)
        with self.assertRaises(SystemExit) as raised, patch("sys.stderr"):
            cli.main(["trace", "--state-dir", state])
        self.assertEqual(raised.exception.code, 2)
        with self.assertRaises(SystemExit) as raised, patch("sys.stderr"):
            cli.main(["trace", "--job", "j1", "--explain", "--state-dir", state])
        self.assertEqual(raised.exception.code, 2)


class LibraryTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        job = _job(self.root, "glm-pilot", "tokenjoy/GLM5.3-Flash", planned=5, finished=False)
        _trial(job, "kv-store__aaa", reward=1.0,
               tests=[{"name": "t.py::test_a", "status": "passed"}, {"name": "t.py::test_b", "status": "passed"}],
               steps=[
                   {"step_id": 1, "source": "user", "message": "do it"},
                   {"step_id": 2, "source": "agent", "message": "",
                    "tool_calls": [{"tool_call_id": "c1", "function_name": "Bash", "arguments": {"command": "ls"}}],
                    "observation": {"results": [{"source_call_id": "c1", "content": "x" * 5000,
                                                 "extra": {"is_error": True}}]}},
               ])
        _trial(job, "compressor__bbb", reward=0.0, final_text="",
               tests=[{"name": "t.py::test_c", "status": "failed", "message": "assert"}])
        _trial(job, "torch__ccc", exception="VerifierTimeoutError")
        _trial(job, "provider__ddd", reward=0.0, exception="NonZeroAgentExitCodeError", stop="api_error")
        _trial(job, "running__eee", finished=False)
        _job(self.root, "qwen-pilot", "qwen/qwen3.8-max", planned=1)
        (self.root / "not-a-job").mkdir()
        self.library = data.Library([self.root])

    def test_overview_lists_only_jobs(self):
        names = [view["name"] for view in self.library.overview()]
        self.assertEqual(sorted(names), ["glm-pilot", "qwen-pilot"])

    def test_summary_keeps_invalid_out_of_the_pass_rate(self):
        view = data.job_view(self.library.job_dir("glm-pilot"))
        summary = view["summary"]
        self.assertEqual(summary["counts"]["pass"], 1)
        self.assertEqual(summary["counts"]["fail"], 1)
        self.assertEqual(summary["counts"]["invalid"], 2)
        self.assertEqual(summary["counts"]["running"], 1)
        self.assertEqual(summary["valid"], 2)
        self.assertEqual(summary["pass_rate"], 0.5)
        self.assertEqual(summary["invalid_causes"], {"verifier": 1, "provider": 1})
        self.assertEqual(summary["empty_final"], 1)
        self.assertEqual(view["model"], "tokenjoy/GLM5.3-Flash")
        self.assertEqual(view["agent"], "MetacodesAgent")
        self.assertTrue(view["running"])

    def test_remote_ttft_summaries_have_bounded_buckets_and_pool_the_exact_mean(self):
        row = data.job_view(self.library.job_dir("glm-pilot"))["rows"][0]
        samples = [100 + i / 13 for i in range(10000)]
        remote_row = {**row, "ttft_samples_ms": samples}
        remote = results.aggregate([remote_row])
        self.assertEqual(results.task_summaries([remote_row])[row["task"]], remote)
        self.assertNotIn("ttft_samples_ms", remote)
        self.assertLessEqual(len(remote["ttft_histogram"]), len(data.TTFT_BUCKETS_MS))
        self.assertEqual(sum(n for _, n in remote["ttft_histogram"]), len(samples))
        local = data.summarize([{**row, "ttft_samples_ms": [3.1, 90000]}])
        merged = data.merge_summaries([remote, local])
        pooled = samples + local["ttft_samples_ms"]
        self.assertAlmostEqual(merged["ttft_ms"], sum(pooled) / len(pooled))
        self.assertEqual(merged["ttft_count"], len(pooled))
        self.assertEqual(merged["ttft_histogram"], data.ttft_distribution(pooled)["ttft_histogram"])
        for q, field in ((.5, "ttft_p50_ms"), (.95, "ttft_p95_ms")):
            exact = data.percentile(pooled, q)
            self.assertGreaterEqual(merged[field], exact)
            self.assertLess(merged[field], exact * 1.1)

    def test_model_comparison_combines_worker_and_local_results_across_suites(self):
        row = next(r for r in data.job_view(self.library.job_dir("glm-pilot"))["rows"] if r["status"] == "pass")
        remote = results.aggregate([row])
        latest = {("suite-a", "m1", row["task"]): ({}, "remote", remote),
                  ("suite-b", "m1", row["task"]): ({}, "local", [row]),
                  ("suite-a", "m2", row["task"]): ({}, "other", [row])}
        models, common = model_comparison(latest)
        self.assertEqual(common, 1)
        self.assertEqual([model["summary"]["tasks_solved"] for model in models], [2, 1])
        self.assertEqual([model["common_summary"]["first_tasks"] for model in models], [1, 1])

    def test_row_fields(self):
        rows = {row["task"]: row for row in data.job_view(self.library.job_dir("glm-pilot"))["rows"]}
        row = rows["kv-store"]
        self.assertEqual(row["tests"], {"passed": 2, "failed": 0, "total": 2})
        self.assertEqual(row["phases"], {"environment": 10.0, "setup": 10.0, "agent": 240.0, "verifier": 40.0})
        self.assertAlmostEqual(row["cache_ratio"], 0.8)
        self.assertEqual((row["stop_reason"], row["turns"], row["tool_calls"]), ("end_turn", 3, 2))
        self.assertEqual(rows["running"]["status"], "running")
        self.assertTrue(rows["compressor"]["empty_final"])
        self.assertFalse(row["empty_final"])
        self.assertIsNotNone(rows["running"]["elapsed_s"])

    def test_profile_scores_separate_suites_models_and_authoritative_results(self):
        row = next(r for r in data.job_view(self.library.job_dir("glm-pilot"))["rows"] if r["status"] == "pass")
        passed = {**row, "task": "shared-task"}
        partial = {**passed, "status": "partial", "reward": 0.5}
        invalid = {**passed, "task": "invalid", "trial": "invalid__1", "status": "invalid", "reward": None, "cause": "provider"}
        running = {**passed, "task": "running", "trial": "running__1", "status": "running", "reward": None}
        views = {}
        items = []
        for name, suite, model, rows in [
            ("a-old", "suite-a", "m1", [passed]),
            ("a-new", "suite-a", "m1", [{**passed, "status": "fail", "reward": 0}]),
            ("a-other", "suite-a", "m2", [partial]),
            ("b", "suite-b", "m1", [{**partial, "reward": 0.25}, {**passed, "trial": "retry__2"}, invalid, running]),
        ]:
            items.append({"suite": suite, "suite_name": suite.upper(), "model": model, "run": name, "status": "finished"})
            views[name] = {"name": name, "summary": data.summarize(rows), "rows": rows}
        items.append({"suite": "suite-empty", "model": "m1", "status": "pending", "tasks": ["shared-task"]})
        record = {"id": "p", "items": items, "authoritative": {"suite-a": {"m1": "a-old"}}}
        wb = Workbench(self.library)
        self.addCleanup(wb.close)
        for aggregated in (False, True):
            with self.subTest(aggregated=aggregated):
                source = {name: {**view, "task_summaries": results.task_summaries(view["rows"])}
                          for name, view in views.items()} if aggregated else views
                if aggregated:
                    source = {name: {k: v for k, v in view.items() if k != "rows"} for name, view in source.items()}
                scores = {entry["suite"]: entry for entry in wb.profile_summary(record, source)["by_suite"]}
                a, b, empty = (scores[suite] for suite in ("suite-a", "suite-b", "suite-empty"))
                self.assertEqual(a["suite_name"], "SUITE-A")
                self.assertEqual(a["summary"]["mean_reward"], 0.75)
                self.assertEqual(a["summary"]["one_shot_pass_rate"], 0.5)
                self.assertEqual([m["summary"]["mean_reward"] for m in a["by_model"]], [1, 0.5])
                self.assertEqual(b["summary"]["mean_reward"], 0.625)
                self.assertEqual(b["summary"]["valid"], 2)
                self.assertEqual(b["summary"]["first_pass_rate"], 0)
                self.assertEqual(b["summary"]["solved_rate"], 1)
                self.assertIsNone(empty["summary"]["mean_reward"])
                self.assertEqual(empty["summary"]["valid"], 0)

    def test_row_heals_legacy_workbuddy_input_tokens_missing_cache(self):
        job = self.root / "workbuddy-legacy"
        trial = _trial(job, "legacy-cache__aaa", reward=1.0)
        result_path = trial / "result.json"
        result = json.loads(result_path.read_text(encoding="utf-8"))
        result["agent_result"] = {"n_input_tokens": 120, "n_cache_tokens": 80, "n_output_tokens": 30, "cost_usd": 0.01}
        _write(result_path, result)
        _write(
            trial / "agent" / "metacodes-output.jsonl",
            json.dumps({
                "type": "result",
                "stop_reason": "end_turn",
                "turns": 2,
                "tool_calls": 1,
                "input_tokens": 120,
                "output_tokens": 30,
                "cache_read_input_tokens": 80,
                "cache_creation_input_tokens": 10,
                "cost_usd": 0.01,
                "text": "done",
            }) + "\n",
        )
        row = data.trial_row(trial)
        self.assertEqual(row["input_tokens"], 210.0)
        self.assertEqual(row["cache_tokens"], 80.0)
        self.assertEqual(row["total_tokens"], 240.0)
        self.assertAlmostEqual(row["cache_ratio"], 80.0 / 210.0)

    def test_trial_detail_clips_long_content_and_counts_tools(self):
        detail = data.trial_detail(self.library.trial_dir("glm-pilot", "kv-store__aaa"))
        self.assertEqual(detail["tools"], [("Bash", 1)])
        observation = detail["steps"][1]["observations"][0]
        self.assertTrue(observation["is_error"])
        self.assertLess(len(observation["content"]), 4200)
        self.assertIn("more chars", observation["content"])

    def test_trial_detail_carries_the_recorded_session_id(self):
        trial = self.library.trial_dir("glm-pilot", "kv-store__aaa")
        self.assertIsNone(data.trial_detail(trial)["session_id"])
        (trial / "agent" / "metacodes-session-id").write_text("19a2b3c4d5e-0f1e2d3c\n", encoding="utf-8")
        self.assertEqual(data.trial_detail(trial)["session_id"], "19a2b3c4d5e-0f1e2d3c")

    def test_skill_counts_use_invocation_names_before_display_clipping(self):
        job = self.root / "glm-pilot"
        calls = [{"function_name": "Skill", "arguments": args} for args in (
            {"values": ["x" * 4000], "name": "review"}, {"name": "review"}, {"name": "audit"}, {})]
        calls.append({"function_name": "Read", "arguments": {"name": "review"}})
        trial = _trial(job, "skills__abc", steps=[{"tool_calls": calls}])
        self.assertEqual(data.trial_detail(trial)["skills"], [("review", 2), (None, 1), ("audit", 1)])
        self.assertEqual(data.trial_detail(job / "kv-store__aaa")["skills"], [])
        self.assertIsNone(data.trial_detail(job / "running__eee")["skills"])

    def test_names_outside_the_jobs_cannot_be_addressed(self):
        for job, trial in (("..", "x"), ("glm-pilot", ".."), ("glm-pilot", "../qwen-pilot"),
                           ("/etc", "passwd"), ("not-a-job", "x"), ("glm-pilot", "missing__zzz")):
            with self.subTest(job=job, trial=trial):
                self.assertIsNone(self.library.trial_dir(job, trial))
        self.assertIsNone(self.library.job_dir("../" + self.root.name))

    def test_csv_has_one_row_per_trial(self):
        lines = data.job_csv(data.job_view(self.library.job_dir("glm-pilot"))).strip().splitlines()
        self.assertEqual(len(lines), 6)
        self.assertTrue(lines[0].startswith("job,model,task,trial,status"))


class LeaderboardTest(unittest.TestCase):
    BOARD = {"suites": ["terminal-bench-2.1"], "title": "Public board",
             "source": {"name": "board", "url": "https://example.invalid/", "retrieved": "2026-11-22", "metric": "accuracy"},
             "entries": [{"harness": "Other", "model": "x", "score": 50.0}]}
    SUBSET = {**BOARD, "title": "First tasks", "tasks": ["task0", "task1"]}

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        full = _job(self.root, "full", "m", planned=72)
        for n in range(64):
            _trial(full, f"task{n}__aaa", reward=1.0 if n % 4 else 0.0)
        for n in range(64, 72):
            _trial(full, f"task{n}__aaa", exception="RewardFileNotFoundError")
        _trial(full, "task0__bbb", reward=0.5)
        _trial(_job(self.root, "sample", "m", planned=1), "task0__ccc", reward=1.0)
        _trial(_job(self.root, "live", "m", planned=2, finished=False), "task0__ddd", reward=1.0)
        patcher = patch("bench.harbor.suites.leaderboards.boards", return_value=[self.BOARD, self.SUBSET])
        patcher.start()
        self.addCleanup(patcher.stop)
        self.workbench = Workbench(data.Library([self.root]))

    def test_a_job_scores_mean_reward_over_finished_trials_counting_invalid_as_zero(self):
        board = self.workbench.leaderboard(None)
        self.assertEqual(board["suite"], "terminal-bench-2.1")
        self.assertEqual(board["task_count"], 89)
        whole, subset = board["boards"]
        jobs = {job["name"]: job for job in whole["jobs"]}
        self.assertEqual(sorted(jobs), ["full", "sample"])
        self.assertTrue(jobs["full"]["ranked"])
        self.assertEqual((jobs["full"]["trials"], jobs["full"]["tasks"]), (73, 72))
        self.assertAlmostEqual(jobs["full"]["score"], 48.5 / 73)
        self.assertFalse(jobs["sample"]["ranked"])
        self.assertEqual([job["name"] for job in board["unranked"]], ["sample"])

    def test_a_board_limited_to_some_tasks_scores_only_those(self):
        subset = self.workbench.leaderboard(None)["boards"][1]
        jobs = {job["name"]: job for job in subset["jobs"]}
        self.assertEqual((jobs["full"]["trials"], jobs["full"]["tasks"]), (3, 2))
        self.assertAlmostEqual(jobs["full"]["score"], 1.5 / 3)
        self.assertFalse(jobs["sample"]["ranked"])

    def test_a_suite_without_a_published_board_returns_self_board_and_unknown_is_not_found(self):
        self.assertIsNone(self.workbench.leaderboard("no-such-suite"))
        aime = self.workbench.leaderboard("aime")
        self.assertIsNotNone(aime)
        self.assertEqual(aime["suite"], "aime")
        self.assertEqual(aime["boards"], [])
        self.assertEqual(aime["self_board"]["suite"], "aime")
        self.assertEqual(
            [p["id"] for p in aime["pillar_matrix"]["pillars"]],
            ["long-horizon-coding", "security-injection", "memory-learning", "multi-step-tools"],
        )

    def test_missing_authoritative_result_stays_selected_until_its_data_arrives(self):
        suite = "terminal-bench-2.1"
        record = {"id": "prof-imported", "status": "queued", "authoritative": {suite: {"m": "missing"}},
                  "items": [{"suite": suite, "model": "m", "status": "finished", "run": "full",
                             "previous_runs": ["missing"], "tasks": ["task0"]},
                            {"suite": suite, "model": "m", "status": "pending", "tasks": ["waiting"]}]}
        _write(self.root / ".bench-profiles" / "prof-imported.json", record)
        wb = self.workbench
        wb.library.sync()
        for price in ("recorded", "baseten", "openrouter"):
            with self.subTest(price=price):
                detail = wb.profile("prof-imported", price=price)
                card = wb.jobs(price=price)["profiles"][0]
                self.assertEqual(detail["tasks"], [])
                for value in (detail, card):
                    self.assertEqual(value["authoritative"], record["authoritative"])
                    self.assertEqual(value["summary"]["trials"], 0)
                    self.assertEqual(value["by_model"], [])
                    self.assertTrue(all(not cost["cost_usd"] for cost in value["costs_by_schedule"].values()))
                board = wb.leaderboard(suite, price=price)
                self.assertEqual({j["name"] for b in board["boards"] for j in b["jobs"]}, {"sample"})
                self.assertEqual([j["name"] for j in board["unranked"]], ["sample"])
        job = _job(self.root, "missing", "m", planned=1)
        _trial(job, "task0__imported", reward=0.5)
        wb.library.sync()
        detail = wb.profile("prof-imported")
        self.assertEqual([(t["job"], t["history"]) for t in detail["tasks"]], [("missing", ["full"])])
        self.assertEqual(detail["summary"]["cost_usd"], 0.01)
        self.assertTrue(wb.job("missing")["authoritative"])
        board = wb.leaderboard(suite)
        self.assertEqual({j["name"] for b in board["boards"] for j in b["jobs"]}, {"sample", "missing"})

    def test_an_invalid_trial_counts_zero_even_with_a_reward(self):
        job = _job(self.root, "rewarded-crash", "m", planned=2)
        _trial(job, "task0__eee", reward=1.0, exception="NonZeroAgentExitCodeError", stop="api_error")
        _trial(job, "task1__eee", reward=0.0)
        jobs = {job["name"]: job for job in Workbench(data.Library([self.root])).leaderboard(None)["boards"][0]["jobs"]}
        self.assertEqual(jobs["rewarded-crash"]["score"], 0.0)

    def test_leaderboard_and_job_view_attach_profile_versions_and_keep_latest_per_profile(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)
        for name, started, reward in (
            ("p1-old", "2026-11-24T08:00:00Z", 0.0),
            ("p1-new", "2026-11-25T08:00:00Z", 1.0),
            ("p2-run", "2026-11-25T09:00:00Z", 0.5),
            ("p1-partial", "2026-11-25T10:00:00Z", 1.0),
        ):
            job = _job(root, name, "same-model", planned=2)
            _write(job / "result.json", {"started_at": started, "finished_at": started, "n_total_trials": 2})
            _trial(job, "task0__aaa", reward=reward)
            if name != "p1-partial":
                _trial(job, "task1__aaa", reward=reward)
        profiles_dir = root / ".bench-profiles"
        _write(profiles_dir / "prof-a.json", {
            "id": "prof-a", "name": "v0.13.0-formal-gate", "status": "finished",
            "created_at": "2026-11-25T00:00:00Z", "features": ["formal-gate"],
            "metacodes": {"label": "0.13.0"},
            "items": [
                {"suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-old", "status": "finished", "tasks": ["task0", "task1"]},
                {"suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-new", "status": "finished", "tasks": ["task0", "task1"]},
                {"suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-partial", "status": "finished", "tasks": ["task0"]},
            ],
        })
        _write(profiles_dir / "prof-b.json", {
            "id": "prof-b", "name": "v0.12.0-baseline", "status": "finished",
            "created_at": "2026-11-24T00:00:00Z", "features": [],
            "metacodes": {"label": "0.12.0"},
            "items": [
                {"suite": "terminal-bench-2.1", "model": "same-model", "run": "p2-run", "status": "finished", "tasks": ["task0", "task1"]},
            ],
        })
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        board = wb.leaderboard("terminal-bench-2.1")
        subset = board["boards"][1]
        ranked = [j for j in subset["jobs"] if j["ranked"]]
        self.assertEqual([j["name"] for j in ranked], ["p1-new", "p2-run"])
        self.assertEqual([j["profile_name"] for j in ranked], ["v0.13.0-formal-gate", "v0.12.0-baseline"])
        self.assertEqual([j["profile_version"] for j in ranked], ["0.13.0", "0.12.0"])
        self.assertEqual(ranked[0]["profile_features"], ["formal-gate"])
        self.assertEqual(board["unranked"], [])
        job_detail = wb.job("p1-new")
        self.assertEqual(job_detail["profile"], "prof-a")
        self.assertEqual(job_detail["profile_name"], "v0.13.0-formal-gate")
        self.assertEqual(job_detail["profile_version"], "0.13.0")
        self.assertEqual(job_detail["profile_features"], ["formal-gate"])
        self.assertEqual(job_detail["submission_label"], "作业 2")
        self.assertFalse(job_detail["authoritative"])

    def test_leaderboard_prefers_authoritative_run_over_newer_runs(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)
        for name, started, reward in (
            ("p1-old", "2026-11-24T08:00:00Z", 0.25),
            ("p1-new", "2026-11-25T08:00:00Z", 1.0),
            ("p1-partial", "2026-11-25T10:00:00Z", 1.0),
        ):
            job = _job(root, name, "same-model", planned=2)
            _write(job / "result.json", {"started_at": started, "finished_at": started, "n_total_trials": 2})
            _trial(job, "task0__aaa", reward=reward)
            if name != "p1-partial":
                _trial(job, "task1__aaa", reward=reward)
        profile_path = root / ".bench-profiles" / "prof-a.json"
        record = {
            "id": "prof-a", "name": "v0.13.0", "status": "finished",
            "created_at": "2026-11-25T00:00:00Z", "features": [],
            "metacodes": {"label": "0.13.0"},
            "authoritative": {"terminal-bench-2.1": {"same-model": "p1-old"}},
            "items": [
                {"submission": "s1", "suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-old", "status": "finished", "tasks": ["task0", "task1"]},
                {"submission": "s2", "suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-new", "status": "finished", "tasks": ["task0", "task1"]},
                {"submission": "s3", "suite": "terminal-bench-2.1", "model": "same-model", "run": "p1-partial", "status": "finished", "tasks": ["task0"]},
            ],
        }
        _write(profile_path, record)
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        board = wb.leaderboard("terminal-bench-2.1")
        ranked = [j for j in board["boards"][1]["jobs"] if j["ranked"]]
        self.assertEqual([j["name"] for j in ranked], ["p1-old"])
        self.assertTrue(ranked[0]["authoritative"])
        self.assertEqual(board["unranked"], [])

        record["authoritative"] = {"terminal-bench-2.1": {"same-model": "p1-partial"}}
        _write(profile_path, record)
        wb.library.sync()
        board2 = wb.leaderboard("terminal-bench-2.1")
        self.assertEqual([j for j in board2["boards"][1]["jobs"] if j["ranked"]], [])
        self.assertEqual([j["name"] for j in board2["unranked"]], ["p1-partial"])
        self.assertTrue(board2["unranked"][0]["authoritative"])


class ServerTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        job = _job(self.root, "pilot", "m", planned=1)
        _trial(job, "task__aaa", reward=1.0, steps=[{"step_id": 1, "source": "agent", "message": "hi"}])
        self.server = server.make_server(Workbench(data.Library([self.root])), "127.0.0.1", 0)
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.base = f"http://127.0.0.1:{self.server.server_address[1]}"

    def get(self, path):
        try:
            with urllib.request.urlopen(self.base + path, timeout=10) as response:
                return response.status, response.headers, response.read()
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.headers, error.read()

    def test_artificial_analysis_board_imports_complete_official_pages(self):
        endpoint = "/api/leaderboard/artificial-analysis"
        source = self.root / "coding-agents.json"
        first = {"coding_agent_index_version": "2.1", "pagination": {"page": 1, "total_pages": 2}, "data": [{
            "id": "agent-1", "agent": {"name": "Codex"}, "model_label": "A (Max)",
            "coding_agent_index": 72, "cost_per_task": 0, "time_per_task_seconds": 100,
            "total_tokens_per_task": 12000, "safety": {"refusal_rate": 0.02},
            "evaluations": [{"name": "Evaluation A", "reward_hacking": {"reward_hacking_rate": 0}}],
            "unprojected": "not returned",
        }]}
        second = {**first, "pagination": {"page": 2, "total_pages": 2}, "data": [{
            "id": "agent-2", "agent": {"name": "Pi"}, "model": {"name": "A (Max)"},
            "coding_agent_index": None, "total_tokens_per_task": float("inf"),
        }]}
        with patch.dict(os.environ, {"METACODES_BENCH_ARTIFICIAL_ANALYSIS_SNAPSHOT": ""}):
            self.assertEqual(json.loads(self.get(endpoint)[2])["status"], "unconfigured")
        with patch.dict(os.environ, {"METACODES_BENCH_ARTIFICIAL_ANALYSIS_SNAPSHOT": str(source)}):
            _write(source, first)
            self.assertEqual(json.loads(self.get(endpoint)[2])["status"], "invalid")
            _write(source, [first, second])
            status, _, body = self.get(endpoint)
            self.assertEqual(status, 200)
            imported = json.loads(body)
            self.assertEqual(imported["version"], "2.1")
            self.assertEqual(imported["rows"], [
                {"harness": "Codex", "model": "A (Max)", "index": 72, "cost": 0, "cost_note": "",
                 "tokens": 12000, "seconds": 100, "refusals": 0.02, "reward_hacking": {"Evaluation A": 0}},
                {"harness": "Pi", "model": "A (Max)", "index": None, "cost": None, "cost_note": "",
                 "tokens": None, "seconds": None, "refusals": None, "reward_hacking": {}},
            ])

    def test_public_bind_serves_http_without_reverse_dns(self):
        with patch('socket.getfqdn', side_effect=AssertionError('startup must not depend on reverse DNS')):
            http = server.make_server(Workbench(data.Library([self.root])), '0.0.0.0', 0)
            self.addCleanup(http.server_close)
            self.assertEqual(http.server_name, '0.0.0.0')
            threading.Thread(target=http.serve_forever, daemon=True).start()
            self.addCleanup(http.shutdown)
            with urllib.request.urlopen(f'http://127.0.0.1:{http.server_port}/api/jobs', timeout=2) as response:
                self.assertEqual(response.status, 200)

    def test_page_and_assets_allow_annotation_overlays(self):
        for path, mime in (
            ("/", "text/html"),
            ("/index.html", "text/html"),
            ("/viewer.js", "text/javascript"),
            ("/viewer.css", "text/css"),
        ):
            with self.subTest(path=path):
                status, headers, body = self.get(path)
                self.assertEqual(status, 200)
                self.assertTrue(headers["Content-Type"].startswith(mime))
                self.assertNotIn("Content-Security-Policy", headers)
                self.assertEqual(headers["X-Content-Type-Options"], "nosniff")
                self.assertEqual(headers["X-Frame-Options"], "DENY")
                self.assertTrue(body)

    def test_api(self):
        status, _, body = self.get("/api/jobs")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["jobs"][0]["summary"]["counts"]["pass"], 1)
        status, _, body = self.get("/api/trial?job=pilot&trial=task__aaa")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["steps"][0]["message"], "hi")
        status, _, body = self.get("/api/task-traces?task=task")
        self.assertEqual(status, 200)
        payload = json.loads(body)
        self.assertEqual(payload["task"], "task")
        self.assertEqual(payload["tasks"], ["task"])
        self.assertEqual(len(payload["groups"]), 1)
        self.assertEqual(payload["groups"][0]["trials"][0]["spans"][0]["kind"], "think")
        status, headers, body = self.get("/api/job.csv?name=pilot")
        self.assertEqual(status, 200)
        self.assertIn("attachment", headers["Content-Disposition"])

    def test_task_traces_picks_are_resolved_by_server(self):
        picks = urllib.parse.quote(json.dumps([{"job": "pilot", "trial": "task__aaa"}]))
        with patch.object(self.server.workbench.library, "task_jobs", return_value=[]):
            status, _, body = self.get("/api/task-traces?task=task&picks=" + picks)
        self.assertEqual(status, 200)
        trial = json.loads(body)["groups"][0]["trials"][0]
        self.assertEqual(trial["trial"], "task__aaa")
        self.assertEqual(trial["spans"][0]["label"], "回复")
        for picks in ("null", "%7B%7D", "invalid"):
            self.assertEqual(self.get("/api/task-traces?task=task&picks=" + picks)[0], 404)

    def test_task_traces_groups_cross_harness_and_multi_attempt(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        mc = _job(root, "mc-job", "m1", planned=2)
        _trial(mc, "fix-git__a1", reward=1.0, steps=[
            {"step_id": 1, "source": "agent", "message": "check",
             "tool_calls": [{"tool_call_id": "c1", "function_name": "bash", "arguments": {"cmd": "git reflog"}}],
             "observation": {"results": [{"source_call_id": "c1", "content": "ok"}]}},
        ])
        _trial(mc, "fix-git__a2", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "message": "edit",
             "tool_calls": [{"tool_call_id": "c2", "function_name": "edit", "arguments": {"path": ".git/HEAD"}}],
             "observation": {"results": [{"source_call_id": "c2", "content": "corrupt", "extra": {"is_error": True}}]}},
        ])
        cc = _job(root, "cc-job", "m1", planned=1)
        _trial(cc, "fix-git__b1", reward=1.0, steps=[
            {"step_id": 1, "source": "agent", "message": "ok",
             "tool_calls": [{"tool_call_id": "c3", "function_name": "Bash", "arguments": {"cmd": "git switch -C main"}}],
             "observation": {"results": [{"source_call_id": "c3", "content": "done"}]}},
        ])
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        result = wb.task_traces("fix-git")
        self.assertIsNotNone(result)
        self.assertEqual(len(result["groups"]), 2)
        by_label = {g["label"]: g for g in result["groups"]}
        self.assertEqual([t["attempt_number"] for t in by_label["mc-job"]["trials"]], [1, 2])
        self.assertEqual(by_label["mc-job"]["passed"], 1)
        self.assertEqual(by_label["mc-job"]["valid"], 2)
        self.assertEqual(by_label["mc-job"]["trials"][0]["spans"][0]["kind"], "tool")
        self.assertEqual(by_label["mc-job"]["trials"][1]["spans"][0]["kind"], "error")
        self.assertEqual(by_label["cc-job"]["trials"][0]["spans"][0]["label"], "Bash")
        self.assertIsNone(wb.task_traces("missing-task"))

    def test_task_traces_uses_job_visibility_and_stopped_status(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        job = _job(root, "stopped", "m1", planned=1, finished=False)
        _trial(job, "fix-git__a1", reward=None, finished=False)
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        wb.library.maybe_sync()
        run = {"name": "stopped", "status": "interrupted"}
        with patch.object(wb, "result_records", return_value={"stopped": run}):
            view = wb.job_view("stopped", runs={"stopped": run})
            traces = wb.task_traces("fix-git")
        self.assertEqual(view["rows"][0]["status"], "invalid")
        self.assertEqual(traces["groups"][0]["trials"][0]["status"], "invalid")
        with patch.object(wb.library, "worker_only", side_effect=lambda name=None: True if name else {"stopped"}):
            self.assertIsNone(wb.job_view("stopped", runs={}))
            self.assertIsNone(wb.task_traces("fix-git"))

    def test_task_traces_does_not_use_local_rows_for_foreign_worker(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        job = _job(root, "foreign", "m1", planned=1)
        _trial(job, "fix-git__a1", reward=1.0)
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        wb.library.maybe_sync()
        run = {"name": "foreign", "status": "finished", "result_owner": "other-worker",
               "worker_summary": {"store_id": "another-library", "source": "/remote/foreign"}}
        with patch.object(wb, "result_records", return_value={"foreign": run}):
            with self.assertRaises(results.WorkerUnavailable):
                wb.job_view("foreign", runs={"foreign": run})
            with self.assertRaises(results.WorkerUnavailable):
                wb.task_traces("fix-git")

    def test_task_traces_aggregates_remote_worker_with_independent_db(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        remote_run = {
            "name": "remote-job",
            "model": "m1",
            "suite": "terminal-bench-2.1",
            "status": "finished",
            "result_owner": "ssh-worker-1",
            "worker_summary": {
                "store_id": "remote-store-other",
                "source": "/remote/jobs/remote-job",
                "view": {"name": "remote-job", "dataset": "terminal-bench/terminal-bench-2-1",
                         "model": "m1", "agent": "MetacodesAgent", "started_at": "2026-11-20T10:00:00Z"},
                "tasks": {"fix-git": {"trials": 2, "counts": {"pass": 1, "fail": 1, "running": 0}}},
            },
        }
        remote_rows = [
            {"trial": "fix-git__r1", "task": "fix-git", "status": "pass", "turns": 4, "tool_calls": 5,
             "total_tokens": 1200, "cost_usd": 0.02, "elapsed_s": 12.0, "started_at": "2026-11-20T10:00:01Z",
             "phases": {"agent": 10.0}},
            {"trial": "fix-git__r2", "task": "fix-git", "status": "fail", "turns": 7, "tool_calls": 9,
             "total_tokens": 2400, "cost_usd": 0.04, "elapsed_s": 24.0, "started_at": "2026-11-20T10:01:01Z",
             "phases": {"agent": 20.0}},
        ]
        for idx, row in enumerate(remote_rows, 1):
            row.update(reward=1.0 if idx == 1 else 0.0, attempt_number=idx, first_attempt=idx == 1)
        remote_details = {
            "fix-git__r1": {"row": remote_rows[0], "steps": [{"id": 1, "source": "agent", "message": "ok",
                            "tool_calls": [{"id": "c1", "name": "bash", "arguments": "git reflog", "elapsed_ms": 80}],
                            "observations": [{"call": "c1", "content": "ok", "is_error": False}]}]},
            "fix-git__r2": {"row": remote_rows[1], "steps": [{"id": 1, "source": "agent", "message": "bad",
                            "tool_calls": [{"id": "c2", "name": "edit", "arguments": ".git/HEAD", "elapsed_ms": 50}],
                            "observations": [{"call": "c2", "content": "err", "is_error": True}]}]},
        }

        def fake_worker_read(run, op, trial=None, *, stored=None):
            if op == "job":
                return {**remote_run["worker_summary"]["view"], "rows": remote_rows}
            return remote_details.get(trial)

        with patch.object(wb, "result_records", return_value={"remote-job": remote_run}), \
             patch.object(wb, "worker_read", side_effect=fake_worker_read) as read_worker:
            result = wb.task_traces("fix-git")
        self.assertEqual(read_worker.call_count, 3)
        self.assertIsNotNone(result)
        self.assertIn("fix-git", result["tasks"])
        self.assertEqual(len(result["groups"]), 1)
        group = result["groups"][0]
        self.assertEqual(group["suite"], "terminal-bench-2.1")
        self.assertEqual((group["passed"], group["valid"], group["total"]), (1, 2, 2))
        self.assertEqual([t["trial"] for t in group["trials"]], ["fix-git__r1", "fix-git__r2"])
        self.assertEqual([t["attempt_number"] for t in group["trials"]], [1, 2])
        self.assertEqual([t["spans"][0]["kind"] for t in group["trials"]], ["tool", "error"])

        with patch.object(wb, "result_records", return_value={"remote-job": remote_run}), \
             patch.object(wb, "worker_read", side_effect=results.WorkerUnavailable("offline")):
            with self.assertRaises(results.WorkerUnavailable):
                wb.task_traces("fix-git")

    def test_task_traces_isolates_same_profile_and_model_across_suites(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        j20 = _job(root, "tb20-run", "m1", planned=1)
        _write(j20 / "config.json", {
            "agents": [{"name": "bench.harbor.metacodes_agent:MetacodesAgent", "model_name": "m1"}],
            "datasets": [{"name": "terminal-bench@2.0"}],
            "n_attempts": 1, "n_concurrent_trials": 1,
        })
        _trial(j20, "fix-git__tb20", reward=0.0, steps=[{"step_id": 1, "source": "agent", "message": "tb20"}])
        j21 = _job(root, "tb21-run", "m1", planned=1)
        _trial(j21, "fix-git__tb21", reward=1.0, steps=[{"step_id": 1, "source": "agent", "message": "tb21"}])
        profile_rec = {
            "id": "prof-same", "name": "MetaCodes v0.14", "created_at": "2026-11-20T08:00:00Z",
            "metacodes": {"label": "v0.14.0"}, "features": [],
            "items": [
                {"index": 0, "submission": "s1", "suite": "terminal-bench-2.0", "model": "m1", "run": "tb20-run", "status": "finished"},
                {"index": 1, "submission": "s2", "suite": "terminal-bench-2.1", "model": "m1", "run": "tb21-run", "status": "finished"},
            ],
        }
        receipts = {
            "tb20-run": {"name": "tb20-run", "profile": "prof-same", "suite": "terminal-bench-2.0", "model": "m1", "status": "finished"},
            "tb21-run": {"name": "tb21-run", "profile": "prof-same", "suite": "terminal-bench-2.1", "model": "m1", "status": "finished"},
        }
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        with patch.object(wb, "profile_records", return_value=[profile_rec]), \
             patch.object(wb, "result_records", return_value=receipts):
            both = wb.task_traces("fix-git")
            only21 = wb.task_traces("fix-git", suite="terminal-bench-2.1")
        self.assertEqual(len(both["suites"]), 2)
        self.assertEqual(len(both["groups"]), 2)
        by_suite = {g["suite"]: g for g in both["groups"]}
        self.assertNotEqual(by_suite["terminal-bench-2.0"]["id"], by_suite["terminal-bench-2.1"]["id"])
        self.assertEqual((by_suite["terminal-bench-2.0"]["passed"], by_suite["terminal-bench-2.0"]["total"]), (0, 1))
        self.assertEqual((by_suite["terminal-bench-2.1"]["passed"], by_suite["terminal-bench-2.1"]["total"]), (1, 1))
        self.assertEqual(len(only21["groups"]), 1)
        self.assertEqual(len(only21["suites"]), 2)
        self.assertEqual(only21["groups"][0]["suite"], "terminal-bench-2.1")

    def test_task_traces_semantic_spans_and_behavior(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root, True)
        claude_job = _job(root, "claude-sem", "m1", planned=1)
        _trial(claude_job, "fix-api__c1", reward=1.0, steps=[
            {"step_id": 1, "source": "user", "message": "Fix the /health endpoint"},
            {"step_id": 2, "source": "agent", "tool_calls": [
                {"tool_call_id": "t1", "function_name": "TaskCreate", "arguments": {"subject": "Locate server"}},
            ], "observation": {"results": [{"source_call_id": "t1", "content": "ok"}]}},
            {"step_id": 3, "source": "agent", "tool_calls": [
                {"tool_call_id": "t2", "function_name": "Read", "arguments": {"file_path": "/app/src/server.py"}},
            ], "observation": {"results": [{"source_call_id": "t2", "content": "def health(): ..."}]}},
            {"step_id": 4, "source": "agent", "tool_calls": [
                {"tool_call_id": "t3", "function_name": "Edit", "arguments": {"file_path": "/app/src/server.py", "old_string": "500", "new_string": "200"}},
            ], "observation": {"results": [{"source_call_id": "t3", "content": "updated"}]}},
            {"step_id": 5, "source": "agent", "tool_calls": [
                {"tool_call_id": "t4", "function_name": "Bash", "arguments": {"command": "pytest tests/test_server.py -q 2>&1 | tail -n 20"}},
            ], "observation": {"results": [{"source_call_id": "t4", "content": "3 passed in 0.2s"}]}},
        ])
        codex_job = _job(root, "codex-sem", "m1", planned=1)
        _trial(codex_job, "fix-api__x1", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "tool_calls": [
                {"tool_call_id": "c1", "function_name": "exec_command", "arguments": {"cmd": "cd /app && git -C /app status"}},
            ], "observation": {"results": [{"source_call_id": "c1", "content": "On branch main"}]}},
            {"step_id": 2, "source": "agent", "tool_calls": [
                {"tool_call_id": "c2", "function_name": "exec_command", "arguments": {"cmd": "python3 -c 'assert 2 > 1'"}},
            ], "observation": {"results": [{"source_call_id": "c2", "content": ""}]}},
            {"step_id": 3, "source": "agent", "tool_calls": [
                {"tool_call_id": "c3", "function_name": "exec_command", "arguments": {"cmd": "sed -i 's/old/new/g' /app/src/cfg.py"}},
            ], "observation": {"results": [{"source_call_id": "c3", "is_error": True, "content": "sed: permission denied\nExit code: 1"}]}},
            {"step_id": 4, "source": "agent", "tool_calls": [
                {"tool_call_id": "c4", "function_name": "exec_command", "arguments": {"cmd": "sed -i 's/old/new/g' /app/src/cfg.py"}},
            ], "observation": {"results": [{"source_call_id": "c4", "content": "ok"}]}},
            {"step_id": 5, "source": "agent", "tool_calls": [
                {"tool_call_id": "c5", "function_name": "exec_command", "arguments": {"cmd": "apply_patch <<'PATCH'\n*** Begin Patch\n*** Update File: /app/src/server.py\n@@\n-500\n+200\n*** End Patch\nPATCH"}},
            ], "observation": {"results": [{"source_call_id": "c5", "content": "patched"}]}},
            {"step_id": 6, "source": "agent", "tool_calls": [
                {"tool_call_id": "c6", "function_name": "write_stdin", "arguments": {"chars": ""}},
            ], "observation": {"results": [{"source_call_id": "c6", "content": ""}]}},
        ])
        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        traces = wb.task_traces("fix-api")
        by_job = {g["jobs"][0]: g["trials"][0] for g in traces["groups"]}

        c_trial = by_job["claude-sem"]
        self.assertEqual([sp["category"] for sp in c_trial["spans"]], ["user", "plan", "read", "edit", "test"])
        self.assertEqual(c_trial["spans"][2]["summary"], "读 src/server.py")
        self.assertEqual(c_trial["spans"][3]["summary"], "改 src/server.py")
        self.assertEqual(c_trial["spans"][3]["files"], ["src/server.py"])
        self.assertEqual(c_trial["spans"][4]["summary"], "pytest tests/test_server.py -q")
        self.assertEqual(c_trial["spans"][4]["files"], [])
        self.assertEqual(c_trial["behavior"]["edited_files"], ["src/server.py"])
        self.assertEqual(c_trial["behavior"]["first_edit_step"], 4)
        self.assertEqual(c_trial["behavior"]["first_test_step"], 5)

        x_trial = by_job["codex-sem"]
        self.assertEqual([sp["category"] for sp in x_trial["spans"]], ["read", "test", "edit", "edit", "edit", "exec"])
        self.assertEqual(x_trial["spans"][0]["summary"], "git -C /app status")
        self.assertEqual(x_trial["spans"][1]["files"], [])
        self.assertEqual(x_trial["spans"][2]["summary"], "改 src/cfg.py")
        self.assertEqual(x_trial["spans"][2]["files"], [])
        self.assertEqual(x_trial["spans"][2]["attempted_files"], ["src/cfg.py"])
        self.assertFalse(x_trial["spans"][2]["has_edit"])
        self.assertEqual(x_trial["spans"][2]["errors"], 1)
        self.assertEqual(x_trial["spans"][2]["error_kind"], "command_exit")
        self.assertTrue(x_trial["spans"][2]["recovered"])
        self.assertEqual(x_trial["spans"][3]["files"], ["src/cfg.py"])
        self.assertTrue(x_trial["spans"][3]["has_edit"])
        self.assertEqual(x_trial["spans"][3]["redundant"], 1)
        self.assertEqual(x_trial["spans"][4]["summary"], "补丁 src/server.py")
        self.assertEqual(x_trial["spans"][4]["files"], ["src/server.py"])
        self.assertEqual(x_trial["spans"][5]["summary"], "等待终端输出")
        self.assertEqual(x_trial["behavior"]["edited_files"], ["src/cfg.py", "src/server.py"])
        self.assertEqual(x_trial["behavior"]["first_edit_step"], 4)
        self.assertEqual(x_trial["behavior"]["error_steps"], 1)
        self.assertEqual(x_trial["behavior"]["redundant_calls"], 1)
        self.assertEqual(x_trial["behavior"]["first_error_step"], 3)

    def test_trace_analysis_handles_paths_shell_patches_outcomes_and_unavailable(self):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)

        long_body = "\n".join(f"+line_{i:04d} = {i}" for i in range(260))
        long_patch = (
            "apply_patch <<'PATCH'\n"
            "*** Begin Patch\n"
            "*** Update File: /app/dir/my file.txt\n"
            "*** Move to: /app/dir/new file.txt\n"
            "@@\n"
            f"{long_body}\n"
            "*** Add File: /app/tail/late_file.py\n"
            "+x = 1\n"
            "*** End Patch\n"
            "PATCH"
        )
        self.assertGreater(len(long_patch), 4000)

        job_a = _job(root, "job-edge", "m1", planned=1)
        _trial(job_a, "edge-task__a1", reward=1.0, steps=[
            {"step_id": 1, "source": "agent", "tool_calls": [
                {"tool_call_id": "e1", "function_name": "Edit", "arguments": {"file_path": "/app/packages/a/src/main.py"}},
                {"tool_call_id": "e2", "function_name": "Edit", "arguments": {"file_path": "/app/packages/b/src/main.py"}},
            ], "observation": {"results": [
                {"source_call_id": "e1", "content": "ok"},
                {"source_call_id": "e2", "content": "ok"},
            ]}},
            {"step_id": 2, "source": "agent", "tool_calls": [
                {"tool_call_id": "s1", "function_name": "Bash", "arguments": {"command": "rg 'apply_patch' bench/"}},
            ], "observation": {"results": [{"source_call_id": "s1", "content": "match"}]}},
            {"step_id": 3, "source": "agent", "tool_calls": [
                {"tool_call_id": "s2", "function_name": "Bash", "arguments": {"command": "printf x > 'out file.txt'"}},
            ], "observation": {"results": [{"source_call_id": "s2", "content": ""}]}},
            {"step_id": 4, "source": "agent", "tool_calls": [
                {"tool_call_id": "s3", "function_name": "Bash", "arguments": {"command": "git status > status.txt"}},
            ], "observation": {"results": [{"source_call_id": "s3", "content": ""}]}},
            {"step_id": 5, "source": "agent", "tool_calls": [
                {"tool_call_id": "s4", "function_name": "Bash", "arguments": {"command": "cat /app/src/a.py | sed -i 's/x/y/' /app/src/b.py"}},
            ], "observation": {"results": [{"source_call_id": "s4", "content": ""}]}},
            {"step_id": 6, "source": "agent", "tool_calls": [
                {"tool_call_id": "s5", "function_name": "Bash", "arguments": {"command": "python3 -c 'print(\"a && b | c\")'"}},
            ], "observation": {"results": [{"source_call_id": "s5", "content": "a && b | c"}]}},
            {"step_id": 7, "source": "agent", "tool_calls": [
                {"tool_call_id": "s6", "function_name": "exec_command", "arguments": {"cmd": long_patch}},
            ], "observation": {"results": [{"source_call_id": "s6", "content": "patched"}]}},
            {"step_id": 8, "source": "agent", "tool_calls": [
                {"tool_call_id": "m1", "function_name": "Edit", "arguments": {"file_path": "/app/src/mixed.py"}},
                {"tool_call_id": "m2", "function_name": "Bash", "arguments": {"command": "pytest tests/ -q 2>&1 | tee run.log"}},
            ], "observation": {"results": [
                {"source_call_id": "m1", "content": "ok"},
                {"source_call_id": "m2", "content": "1 passed"},
            ]}},
        ])

        job_fail = _job(root, "job-fail-edit", "m1", planned=1)
        _trial(job_fail, "edge-task__f1", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "tool_calls": [
                {"tool_call_id": "fe1", "function_name": "Edit", "arguments": {"file_path": "/app/src/never.py"}},
            ], "observation": {"results": [{"source_call_id": "fe1", "is_error": True, "content": "old_string not found"}]}},
        ])

        job_unavail = _job(root, "job-unavail", "m1", planned=1)
        _trial(job_unavail, "edge-task__u1", reward=0.0, steps=[
            {"step_id": 1, "source": "agent", "tool_calls": [
                {"tool_call_id": "u1", "function_name": "Bash", "arguments": {"command": "ls"}},
            ], "observation": {"results": [{"source_call_id": "u1", "content": "a"}]}},
        ])

        wb = Workbench(data.Library([root]))
        self.addCleanup(wb.close)
        real_detail = wb.library.trial_detail

        def flaky_detail(job_name, trial_name):
            if job_name == "job-unavail":
                raise results.WorkerUnavailable("remote worker offline")
            return real_detail(job_name, trial_name)

        with patch.object(wb.library, "trial_detail", side_effect=flaky_detail):
            traces = wb.task_traces("edge-task")

        by_job = {g["jobs"][0]: g["trials"][0] for g in traces["groups"]}
        edge = by_job["job-edge"]
        self.assertTrue(edge["trace_available"])
        self.assertEqual(edge["spans"][0]["files"], ["packages/a/src/main.py", "packages/b/src/main.py"])
        self.assertEqual(edge["spans"][1]["category"], "read")
        self.assertEqual(edge["spans"][1]["files"], [])
        self.assertEqual(edge["spans"][2]["category"], "edit")
        self.assertEqual(edge["spans"][2]["files"], ["out file.txt"])
        self.assertEqual(edge["spans"][3]["category"], "edit")
        self.assertEqual(edge["spans"][3]["files"], ["status.txt"])
        self.assertEqual(edge["spans"][4]["category"], "edit")
        self.assertEqual(edge["spans"][4]["files"], ["src/b.py"])
        self.assertEqual(edge["spans"][4]["read_files"], ["src/a.py"])
        self.assertEqual(edge["spans"][5]["category"], "exec")
        self.assertEqual(edge["spans"][5]["files"], [])
        self.assertEqual(edge["spans"][6]["category"], "edit")
        self.assertEqual(edge["spans"][6]["files"], ["dir/my file.txt", "dir/new file.txt", "tail/late_file.py"])
        self.assertEqual(edge["spans"][7]["category"], "test")
        self.assertTrue(edge["spans"][7]["has_edit"])
        self.assertTrue(edge["spans"][7]["has_test"])
        self.assertEqual(edge["spans"][7]["files"], ["src/mixed.py", "run.log"])
        self.assertTrue(edge["behavior"]["has_edit"])
        self.assertTrue(edge["behavior"]["has_test"])

        failed = by_job["job-fail-edit"]
        self.assertTrue(failed["trace_available"])
        self.assertEqual(failed["spans"][0]["files"], [])
        self.assertEqual(failed["spans"][0]["attempted_files"], ["src/never.py"])
        self.assertFalse(failed["spans"][0]["has_edit"])
        self.assertFalse(failed["behavior"]["has_edit"])
        self.assertEqual(failed["behavior"]["edited_files"], [])
        self.assertIsNone(failed["behavior"]["first_edit_step"])

        unavail = by_job["job-unavail"]
        self.assertFalse(unavail["trace_available"])
        self.assertIsNone(unavail["step_count"])
        self.assertEqual(unavail["spans"], [])
        self.assertIsNone(unavail["behavior"])
        self.assertIn("offline", unavail["trace_error"])

    def test_escapes_and_unknown_paths_are_404(self):
        for path in ("/api/job?name=..", "/api/trial?job=pilot&trial=..%2F..%2Fetc",
                     "/api/trial?job=..&trial=pilot", "/api/task-traces?task=..",
                     "/api/task-traces?task=missing", "/api/task-traces",
                     "/../../etc/passwd", "/api/nothing", "/server.py"):
            with self.subTest(path=path):
                status, _, body = self.get(path)
                self.assertEqual(status, 404)
                self.assertNotIn(str(self.root).encode(), body)


class ViewerLogicTest(unittest.TestCase):
    VIEWER_JS = Path(__file__).resolve().parents[1] / "harbor" / "viewer" / "static" / "viewer.js"

    def _run_js(self, script: str):
        node = shutil.which("node")
        if not node:
            self.skipTest("node is required to execute viewer.js unit tests")
        harness = f"""
const fs = require('fs');
const vm = require('vm');
class FakeNode {{
  constructor(tag) {{
    this.tagName = tag;
    this.children = [];
    this.attrs = {{}};
    this.style = {{}};
    this.classList = {{
      toggle: (cls, force) => {{
        const parts = new Set((this.className || '').split(' ').filter(Boolean));
        if (force === undefined ? !parts.has(cls) : force) parts.add(cls);
        else parts.delete(cls);
        this.className = [...parts].join(' ');
      }},
    }};
    this._value = '';
    this._listeners = {{}};
  }}
  append(...items) {{
    for (const item of items) {{
      if (item === null || item === undefined || item === false) continue;
      if (item instanceof FakeNode || (item && typeof item === 'object' && !Array.isArray(item) && 'textContent' in item)) {{
        this.children.push(item);
      }} else {{
        this.children.push({{ textContent: String(item), children: [] }});
      }}
    }}
  }}
  replaceChildren(...items) {{ this.children = []; this.append(...items); }}
  setAttribute(k, v) {{ this.attrs[k] = v; if (k === 'value') this._value = v; if (k === 'selected') this.selected = true; if (k === 'checked') this.checked = true; }}
  removeAttribute(k) {{ delete this.attrs[k]; delete this[k]; }}
  addEventListener(type, fn) {{ (this._listeners[type] = this._listeners[type] || []).push(fn); }}
  dispatch(type, extra = {{}}) {{ for (const fn of this._listeners[type] || []) fn({{ target: this, currentTarget: this, stopPropagation() {{}}, ...extra }}); }}
  get value() {{
    if (this.tagName === 'select') {{
      const picked = this.children.find((c) => c.selected) || this.children[0];
      return this._value || (picked ? picked._value : '');
    }}
    return this._value;
  }}
  set value(v) {{ this._value = v; }}
  get textContent() {{
    if (this._text !== undefined) return this._text;
    return this.children.map((c) => c.textContent || '').join('');
  }}
  set textContent(v) {{ this._text = String(v); }}
}}
const nodes = {{ '#title': new FakeNode('h1'), '#crumbs': new FakeNode('div'), '#create-run': new FakeNode('button') }};
const ctx = {{
  Node: FakeNode,
  URL: {{ createObjectURL: () => '', revokeObjectURL: () => {{}} }},
  Blob: class {{}},
  setTimeout, clearTimeout, setInterval: () => 0,
  location: {{ hash: '#/' }},
  history: {{ replaceState() {{}} }},
  window: {{ addEventListener() {{}}, scrollTo() {{}} }},
  document: {{
    createElement: (tag) => new FakeNode(tag),
    createTextNode: (t) => ({{ textContent: String(t), children: [] }}),
    querySelector: (sel) => nodes[sel] || null,
    querySelectorAll: () => [],
    addEventListener() {{}},
  }},
}};
function showDiagnostics(root) {{
  const nodes = [root];
  for (const node of nodes) {{
    if (node.tagName === 'button' && node.textContent === '诊断明细') return node.dispatch('click');
    nodes.push(...(node.children || []));
  }}
  throw new Error('missing diagnostics control');
}}
vm.createContext(ctx);
vm.runInContext(fs.readFileSync({json.dumps(str(self.VIEWER_JS))}, 'utf8'), ctx);
{script}
"""
        proc = subprocess.run([node, "-"], input=harness, capture_output=True, text=True, encoding="utf-8", check=True)
        return json.loads(proc.stdout)

    def test_login_page_shows_the_exit_code_and_log_of_a_failed_login(self):
        result = self._run_js("""
ctx.api = async (url) => url === '/api/workbench'
  ? { can_run: true, login: { available: true, signed_in: false } }
  : { running: false, exit_code: 2, verification_uri: null, user_code: null, signed_in: false,
      log_tail: "error: unknown login/logout argument '--reauth'" };
(async () => {
  const root = await vm.runInContext('renderLogin', ctx)();
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  console.log(JSON.stringify({ texts: walk(root).map((n) => n.textContent) }));
})();
""")
        self.assertIn("登录失败（退出码 2）", result["texts"])
        self.assertIn("error: unknown login/logout argument '--reauth'", result["texts"])

    def test_create_run_stays_visible_during_overview_refresh(self):
        result = self._run_js("""
FakeNode.prototype.querySelector = () => null;
for (const id of ['#app', '#connection', '#error', '#updated']) nodes[id] = new FakeNode('div');
nodes['#connection'].lastChild = new FakeNode('span');
nodes['#create-run'].hidden = true;
let respond, fail;
ctx.fetch = () => new Promise((resolve, reject) => {
  respond = (can_run) => resolve({ ok: true, json: async () => ({ profiles: [], jobs: [], runs: [], can_run }) });
  fail = () => reject(new Error('offline'));
});
(async () => {
  const render = vm.runInContext('render', ctx);
  const hidden = [];
  const record = () => hidden.push(nodes['#create-run'].hidden);
  let pending = render(); record(); respond(true); await pending; record();
  pending = render(); record(); respond(true); await pending; record();
  const content = nodes['#app'].children[0];
  pending = render(); record(); fail(); await pending; record();
  const keptContent = nodes['#app'].children[0] === content;
  const failed = nodes['#error'].hidden === false;
  pending = render(); respond(false); await pending; record();
  pending = render(); respond(true); await pending; record();
  ctx.location.hash = '#/monitor';
  pending = render(); record(); fail(); await pending; record();
  ctx.location.hash = '#/';
  pending = render(); record(); respond(true); await pending; record();
  console.log(JSON.stringify({ hidden, keptContent, failed }));
})();
""")
        self.assertEqual(result['hidden'], [True, False, False, False, False, False,
                                            True, False, True, True, True, False])
        self.assertTrue(result['keptContent'])
        self.assertTrue(result['failed'])

    def test_run_form_folds_builds_that_are_neither_current_nor_chosen(self):
        result = self._run_js("""
Object.defineProperty(FakeNode.prototype, 'dataset', { get() { return this._dataset || (this._dataset = {}); } });
const bundles = [
  { id: 'cur', label: 'dev cur', kind: 'build', current: true, downloaded: true },
  { id: 'r1', label: '0.14.0', kind: 'release', downloaded: true },
  { id: 'b1', label: 'dev b1', kind: 'build', downloaded: true },
  { id: 'b2', label: 'dev b2', kind: 'build', downloaded: true },
  { id: 'b3', label: 'dev b3', kind: 'build', downloaded: true },
];
vm.runInContext('state', ctx).runDraft = { bundles: ['cur', 'b3'] };
const form = vm.runInContext('runForm', ctx)({ can_run: true, bundles, executors: [], suites: [] }, () => {}, {}, {});
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const group = walk(form).find((n) => n.attrs && n.attrs['aria-label'] === 'metacodes 版本');
const shown = () => group.children.filter((p) => !p.hidden).map((p) => p.textContent);
const toggle = group.children[group.children.length - 1];
const folded = shown();
toggle.dispatch('click');
const expanded = shown();
group.children.find((p) => p.attrs.value === 'b1').dispatch('click');
toggle.dispatch('click');
const refolded = shown();
const draft = vm.runInContext('state', ctx).runDraft.bundles;
console.log(JSON.stringify({ folded, expanded, refolded, draft }));
""")
        self.assertEqual(result["folded"], ["dev cur编译当前", "0.14.0", "dev b3编译", "其余 2 个编译版本 ▾"])
        self.assertEqual(result["expanded"], ["dev cur编译当前", "0.14.0", "dev b1编译", "dev b2编译", "dev b3编译", "收起编译版本 ▴"])
        self.assertEqual(result["refolded"], ["dev cur编译当前", "0.14.0", "dev b1编译", "dev b3编译", "其余 1 个编译版本 ▾"])
        self.assertEqual(result["draft"], ["cur", "b1", "b3"])

    def test_version_labels_are_displayed_as_supplied_by_the_server(self):
        result = self._run_js("""
const label = vm.runInContext('versionLabel', ctx);
const description = vm.runInContext('jobSub', ctx);
const versions = ['v0.14.0', 'Claude Code 2.1.187', 'Codex CLI 0.115.0', 'Pi 0.85.1'];
process.stdout.write(JSON.stringify(versions.map(profile_version_label => ({
  label: label({ profile_version_label }),
  description: description({ profile_version_label }),
}))));
""")
        self.assertEqual([row['label'] for row in result],
                         ['v0.14.0', 'Claude Code 2.1.187', 'Codex CLI 0.115.0', 'Pi 0.85.1'])
        for row in result:
            self.assertIn(row['label'], row['description'])
        source = self.VIEWER_JS.read_text(encoding='utf-8')
        self.assertNotRegex(source, r"['\"]v['\"]\s*\+\s*[\w?.]+profile_version\b")
        self.assertNotRegex(source, r'v\$\{[\w?.]+profile_version\}')

    def test_cross_profile_compare_dock_prefers_same_model_full_run_and_lists_all_jobs(self):
        result = self._run_js("""
const chosen = [
  {
    id: 'prof-a', name: 'Profile A',
    items: [
      { submission: 's1', suite: 'fh', suite_name: 'FH', model: 'model-x', tasks: ['t1', 't2', 't3', 't4'],
        started_at: '2026-11-24T10:00:00Z', job: { name: 'a-x', planned: 4, started_at: '2026-11-24T10:00:00Z' } },
      { submission: 's2', suite: 'fh', suite_name: 'FH', model: 'model-y', tasks: ['t1', 't2', 't3', 't4'],
        started_at: '2026-11-24T11:00:00Z', job: { name: 'a-y', planned: 4, started_at: '2026-11-24T11:00:00Z' } },
      { submission: 's3', suite: 'fh', suite_name: 'FH', model: 'model-y', tasks: ['t1'],
        started_at: '2026-11-24T12:00:00Z', job: { name: 'a-retry', planned: 1, started_at: '2026-11-24T12:00:00Z' } },
    ],
  },
  {
    id: 'prof-b', name: 'Profile B',
    items: [
      { submission: 's1', suite: 'fh', suite_name: 'FH', model: 'model-x', tasks: ['t1', 't2', 't3', 't4'],
        started_at: '2026-11-24T10:30:00Z', job: { name: 'b-x', planned: 4, started_at: '2026-11-24T10:30:00Z' } },
    ],
  },
];
const dock = vm.runInContext('multiProfileCompareDock', ctx)(chosen);
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const all = walk(dock);
const link = all.find((n) => n.tagName === 'a');
const selects = all.filter((n) => n.tagName === 'select');
const profASelect = selects[1];
const optionsA = profASelect.children.map((o) => o._value);
const defaultHref = link.href;
profASelect.value = 'a-y';
profASelect.dispatch('change');
const switchedHref = link.href;
console.log(JSON.stringify({ defaultHref, switchedHref, optionsA }));
""")
        self.assertEqual(result["defaultHref"], "#/compare/a-x,b-x")
        self.assertEqual(set(result["optionsA"]), {"a-x", "a-y", "a-retry"})
        self.assertEqual(result["switchedHref"], "#/compare/a-y,b-x")

    def test_compare_summary_uses_common_task_cost_delta_matching_frontier(self):
        result = self._run_js("""
const jobs = {
  'job-a': {
    name: 'job-a', model: 'm', profile_name: 'Profile A', profile_version_label: 'v0.12.0', profile_features: [],
    running: false, suite_name: 'FH',
    summary: { cost_per_task: 0.0155, cost_per_pass: 0.0155, tasks_solved: 2, tasks_attempted: 2,
               total_tokens: 2000, token_trials: 2, cache_hit_rate: 0.5 },
    rows: [
      { task: 't1', trial: 't1__a', first_attempt: true, status: 'pass', cost_usd: 0.030, total_tokens: 1000, elapsed_s: 10 },
      { task: 't2', trial: 't2__a', first_attempt: true, status: 'pass', cost_usd: 0.001, total_tokens: 1000, elapsed_s: 10 },
    ],
  },
  'job-b': {
    name: 'job-b', model: 'm', profile_name: 'Profile B', profile_version: '0.13.0', profile_features: ['formal-gate'],
    running: false, suite_name: 'FH',
    summary: { cost_per_task: 0.020, cost_per_pass: 0.020, tasks_solved: 1, tasks_attempted: 1,
               total_tokens: 1000, token_trials: 1, cache_hit_rate: 0.6 },
    rows: [
      { task: 't1', trial: 't1__b', first_attempt: true, status: 'pass', cost_usd: 0.020, total_tokens: 1000, elapsed_s: 10 },
    ],
  },
};
ctx.api = async (url) => jobs[decodeURIComponent(url.split('name=')[1])];
(async () => {
  const root = await vm.runInContext('renderCompare', ctx)(['job-a', 'job-b'], null);
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const tables = walk(root).filter((n) => n.tagName === 'table');
  const summaryRows = walk(tables[0]).filter((n) => n.tagName === 'tr').slice(1);
  const cells = summaryRows.map((tr) => tr.children.map((td) => td.textContent));
  console.log(JSON.stringify({ cells }));
})();
""")
        row_a, row_b = result["cells"]
        self.assertIn("$0.030", row_a[3])
        self.assertEqual(row_a[4], "")
        self.assertIn("$0.020", row_b[3])
        self.assertIn("-33%", row_b[3])
        self.assertNotIn("+29%", row_b[3])
        self.assertIn("前沿", row_b[4])
        self.assertIn("$0.015", row_a[5])
        self.assertIn("$0.020", row_b[5])

    def test_profile_overview_collapses_many_gates_and_expands_each_tag(self):
        result = self._run_js("""
const payload = {
  can_run: true,
  jobs: [],
  runs: [],
  profiles: [
    {
      id: 'prof-gates', name: 'profile-0.12.0-111110000', status: 'finished',
      created_at: '2026-11-27T01:00:00Z', last_run_at: '2026-11-27T01:29:00Z',
      metacodes: { label: '0.12.0' }, profile_version_label: 'v0.12.0',
      models: ['metask/DeepSeek-V4.1-Flash-1017'],
      features: ['verification_final_gate', 'requirement_ledger', 'test_integrity', 'delivery_cadence', 'stall_gate'],
      items: [],
      summary: { first_pass_rate: 0.53, first_passed: 59, first_valid: 112, counts: { pass: 59 }, trials: 112, cost_per_task: 11.78, initial_input_tokens_mean: 16200 },
    },
    {
      id: 'prof-plain', name: 'profile-0.12.0-plain', status: 'finished',
      created_at: '2026-11-26T01:00:00Z', last_run_at: '2026-11-26T01:29:00Z',
      metacodes: { label: '0.12.0' }, profile_version_label: 'v0.12.0',
      models: ['metask/DeepSeek-V4.1-Flash-1017'],
      features: [],
      items: [],
      summary: { first_pass_rate: 0.5, first_passed: 1, first_valid: 2, counts: { pass: 1 }, trials: 2, cost_per_task: 1.0, initial_input_tokens_mean: 1000 },
    },
  ],
};
ctx.api = async () => payload;
(async () => {
  const root = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(root);
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const readTags = () => walk(root).filter((n) => n.className === 'ov-tags').map((group) => group.children.map((child) => child.textContent));
  const collapsed = readTags();
  const expandBtn = walk(root).find((n) => n.className === 'gate-pill');
  const title = expandBtn.attrs.title;
  expandBtn.dispatch('click');
  const expanded = readTags();
  const collapseBtn = walk(root).find((n) => n.className === 'gate-pill');
  collapseBtn.dispatch('click');
  const recollapsed = readTags();
  console.log(JSON.stringify({ collapsed, title, expanded, recollapsed }));
})();
""")
        self.assertEqual(result["collapsed"], [
            ["v0.12.0", "+5 gates"],
            ["v0.12.0", "默认功能"],
        ])
        self.assertEqual(
            result["title"],
            "verification_final_gate, requirement_ledger, test_integrity, delivery_cadence, stall_gate",
        )
        self.assertEqual(result["expanded"], [
            ["v0.12.0", "verification_final_gate", "requirement_ledger", "test_integrity", "delivery_cadence", "stall_gate", "收起"],
            ["v0.12.0", "默认功能"],
        ])
        self.assertEqual(result["recollapsed"], result["collapsed"])

    def test_cross_profile_compare_dock_prefers_authoritative_run(self):
        result = self._run_js("""
const chosen = [
  {
    id: 'prof-a', name: 'Profile A',
    items: [
      { submission: 's1', suite: 'fh', suite_name: 'FH', model: 'model-x', tasks: ['t1', 't2'], authoritative: true,
        started_at: '2026-11-24T10:00:00Z', job: { name: 'a-auth', planned: 2, started_at: '2026-11-24T10:00:00Z' } },
      { submission: 's2', suite: 'fh', suite_name: 'FH', model: 'model-x', tasks: ['t1', 't2', 't3', 't4'], authoritative: false,
        started_at: '2026-11-25T10:00:00Z', job: { name: 'a-newer', planned: 4, started_at: '2026-11-25T10:00:00Z' } },
    ],
  },
  {
    id: 'prof-b', name: 'Profile B',
    items: [
      { submission: 's1', suite: 'fh', suite_name: 'FH', model: 'model-x', tasks: ['t1', 't2'], authoritative: false,
        started_at: '2026-11-24T10:30:00Z', job: { name: 'b-x', planned: 2, started_at: '2026-11-24T10:30:00Z' } },
    ],
  },
];
const dock = vm.runInContext('multiProfileCompareDock', ctx)(chosen);
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const all = walk(dock);
const link = all.find((n) => n.tagName === 'a');
const selects = all.filter((n) => n.tagName === 'select');
const labelsA = selects[1].children.map((o) => o.textContent);
console.log(JSON.stringify({ href: link.href, labelsA }));
""")
        self.assertEqual(result["href"], "#/compare/a-auth,b-x")
        self.assertTrue(any("★ 权威" in label and "a-auth" in label for label in result["labelsA"]))

    def test_missing_historical_pin_has_no_comparison_default(self):
        result = self._run_js("""
const pinned = { id: 'a', can_run: true, authoritative: { fh: { m: 'old' } }, items: [
  { suite: 'fh', model: 'm', status: 'finished', previous_runs: ['old'], run: 'new', submission: 's',
    result_jobs: [{ name: 'new', planned: 3 }], job: { name: 'new', planned: 3 } },
] };
const other = { id: 'b', items: [{ suite: 'fh', model: 'm', job: { name: 'peer', planned: 1 } }] };
const dock = vm.runInContext('multiProfileCompareDock', ctx);
const panel = vm.runInContext('authoritativePanel', ctx);
const groups = vm.runInContext('groupedItems', ctx)(pinned);
const walk = (n) => [n, ...(n.children || []).flatMap(walk)];
const source = walk(panel(pinned, groups, false)).find((n) => n.tagName === 'select');
const before = walk(dock([pinned, other]));
const link = before.find((n) => n.tagName === 'a');
const select = before.filter((n) => n.tagName === 'select')[1];
const missing = [link.href || '', select.value, source.value, source.textContent];
select.value = 'new';
select.dispatch('change');
const explicit = link.href;
vm.runInContext('state.comparisons.clear()', ctx);
pinned.items[0].result_jobs.push({ name: 'old', planned: 1 });
const after = walk(dock([pinned, other])).find((n) => n.tagName === 'a').href;
console.log(JSON.stringify({ missing, explicit, after }));
""")
        self.assertEqual(result["missing"][:3], ["", "", "old"])
        self.assertIn("结果暂不可用", result["missing"][3])
        self.assertEqual(result["explicit"], "#/compare/new,peer")
        self.assertEqual(result["after"], "#/compare/old,peer")

    def test_same_profile_compare_shows_job_labels_and_authoritative_override(self):
        result = self._run_js("""
const jobs = {
  'run-1': {
    name: 'run-1', model: 'm', suite: 'terminal-bench-2.1', suite_name: 'TB 2.1',
    profile: 'prof-a', profile_name: 'Profile A', submission_label: '作业 1',
    profile_item_model: 'm', authoritative: false, running: false,
    summary: { cost_per_task: 0.02, cost_per_pass: 0.02, tasks_solved: 1, tasks_attempted: 1,
               total_tokens: 1000, token_trials: 1, cache_hit_rate: 0.5 },
    rows: [{ task: 't1', trial: 't1__a', first_attempt: true, status: 'fail', cost_usd: 0.02, total_tokens: 1000, elapsed_s: 10 }],
  },
  'run-2': {
    name: 'run-2', model: 'm', suite: 'terminal-bench-2.1', suite_name: 'TB 2.1',
    profile: 'prof-a', profile_name: 'Profile A', submission_label: '作业 2',
    profile_item_model: 'm', authoritative: true, running: false,
    summary: { cost_per_task: 0.01, cost_per_pass: 0.01, tasks_solved: 1, tasks_attempted: 1,
               total_tokens: 800, token_trials: 1, cache_hit_rate: 0.6 },
    rows: [{ task: 't1', trial: 't1__b', first_attempt: true, status: 'pass', cost_usd: 0.01, total_tokens: 800, elapsed_s: 8 }],
  },
};
const posts = [];
ctx.render = async () => {};
ctx.api = async (url, payload) => {
  if (payload !== undefined) { posts.push({ url, payload }); return {}; }
  if (url.startsWith('/api/profile?')) return { id: 'prof-a', name: 'Profile A', can_run: true };
  return jobs[decodeURIComponent(url.split('name=')[1].split('&')[0])];
};
(async () => {
  const root = await vm.runInContext('renderCompare', ctx)(['run-1', 'run-2'], 'prof-a');
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const tables = walk(root).filter((n) => n.tagName === 'table');
  const summaryRows = walk(tables[0]).filter((n) => n.tagName === 'tr').slice(1);
  const firstCells = summaryRows.map((tr) => tr.children[0].textContent);
  const buttons = walk(tables[0]).filter((n) => n.tagName === 'button' && (n.textContent === '设为权威' || n.textContent === '取消权威'));
  buttons[0].dispatch('click');
  await new Promise((r) => setTimeout(r, 0));
  console.log(JSON.stringify({ title: nodes['#title'].textContent, firstCells, buttonLabels: buttons.map((b) => b.textContent), posts }));
})();
""")
        self.assertEqual(result["title"], "作业对比台")
        self.assertIn("作业 1", result["firstCells"][0])
        self.assertIn("作业 2", result["firstCells"][1])
        self.assertIn("权威", result["firstCells"][1])
        self.assertEqual(result["buttonLabels"], ["设为权威", "取消权威"])
        self.assertEqual(result["posts"], [{
            "url": "/api/profile/authoritative",
            "payload": {"id": "prof-a", "suite": "terminal-bench-2.1", "model": "m", "run": "run-1"},
        }])

    def test_profile_authoritative_panel_selects_and_links_job_comparison(self):
        result = self._run_js("""
const profile = {
  id: 'prof-a', name: 'Profile A', can_run: true,
  items: [
    { submission: 's1', suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1', model: 'm', status: 'finished',
      tasks: ['t1'], authoritative: false, job: { name: 'run-1', planned: 1, running: false, summary: { first_pass_rate: 0.5 } } },
    { submission: 's2', suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1', model: 'm', status: 'finished',
      tasks: ['t1'], authoritative: true, job: { name: 'run-2', planned: 1, running: false, summary: { first_pass_rate: 1.0 } } },
  ],
};
const posts = [];
ctx.render = async () => {};
ctx.api = async (url, payload) => { posts.push({ url, payload }); return {}; };
const groups = vm.runInContext('groupedItems', ctx)(profile);
const panel = vm.runInContext('authoritativePanel', ctx)(profile, groups, false);
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const all = walk(panel);
const sel = all.find((n) => n.tagName === 'select');
const compare = all.find((n) => n.tagName === 'a');
sel.value = 'run-1';
sel.dispatch('change');
setTimeout(() => {
  console.log(JSON.stringify({ href: compare.attrs.href, optionValues: sel.children.map((o) => o._value), posts }));
}, 0);
""")
        self.assertEqual(result["href"], "#/profile/prof-a/compare/run-1,run-2")
        self.assertEqual(result["optionValues"], ["", "run-2", "run-1"])
        self.assertEqual(result["posts"], [{
            "url": "/api/profile/authoritative",
            "payload": {"id": "prof-a", "suite": "terminal-bench-2.1", "model": "m", "run": "run-1"},
        }])

    def test_resumed_item_actions_and_pending_row_controls(self):
        result = self._run_js("""
const profile = {
  id: 'prof-1', name: 'Prof', status: 'queued', can_run: true, concurrency: 64,
  created_at: '2026-11-27T01:00:00Z', last_run_at: '2026-11-27T01:29:00Z',
  metacodes: { label: '0.12.0' }, profile_version_label: 'v0.12.0', models: ['m'], features: [], tasks: [], by_model: [],
  summary: { counts: { pass: 0, fail: 0, partial: 0, timeout: 0, invalid: 0, running: 0 }, trials: 0, valid: 0,
             first_passed: 0, first_valid: 0, tasks_solved: 0, tasks_attempted: 0 },
  items: [
    { index: 0, submission: 's1', suite: 'frontier-harness-eval-1.1', suite_name: 'FrontierHarness Eval v1.1',
      category_name: '终端工程', model: 'm', tasks: ['a', 'b', 'c'], attempts: 4, concurrency: 64,
      status: 'pending', run: null, resumed_runs: ['bench-1'], resume_tasks_count: 1,
      job: { name: 'bench-1', planned: 12, running: false, wall_s: 60,
             summary: { trials: 10, counts: { pass: 8, fail: 0, partial: 0, timeout: 0, invalid: 2, running: 0 },
                        first_pass_rate: 0.8, total_tokens: 1000 } } },
    { index: 1, submission: 's1', suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1',
      category_name: '终端工程', model: 'm', tasks: ['a'], attempts: 1, status: 'skipped',
      run: null, resumed_runs: ['bench-2'] },
    { index: 2, submission: 's1', suite: 'terminal-bench-2.0', suite_name: 'Terminal-Bench 2.0',
      category_name: '终端工程', model: 'm', tasks: ['a'], attempts: 1, status: 'skipped', run: null },
  ],
};
const itemActions = vm.runInContext('itemActions', ctx);
const actionLabels = profile.items.map((_, idx) => itemActions(profile, idx).map((btn) => btn.textContent));
ctx.api = async () => profile;
(async () => {
  const aggRoot = await vm.runInContext('renderProfile', ctx)('prof-1');
  const jobsRoot = await vm.runInContext('renderProfileJobs', ctx)('prof-1');
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const aggSubmissions = walk(aggRoot).filter((n) => n.tagName === 'article' && n.className === 'submission').length;
  const rows = walk(jobsRoot).filter((n) => n.tagName === 'article' && n.className === 'submission')
    .flatMap((article) => walk(article).filter((n) => n.tagName === 'tbody').flatMap((tb) => tb.children));
  const firstRowText = rows[0].children.map((td) => td.textContent);
  const firstRowButtons = walk(rows[0]).filter((n) => n.tagName === 'button').map((b) => b.textContent);
  console.log(JSON.stringify({ actionLabels, aggSubmissions, firstRowText, firstRowButtons }));
})();
""")
        self.assertEqual(result["actionLabels"], [["取消"], ["继续", "运行"], ["运行"]])
        self.assertEqual(result["aggSubmissions"], 0)
        self.assertIn("继续剩余 1 道题", result["firstRowText"][0])
        self.assertEqual(result["firstRowText"][3], "10 / 12")
        self.assertEqual(result["firstRowButtons"], ["取消"])

    def test_leaderboard_and_profile_render_pricing_alignment_and_schedule_pills(self):
        result = self._run_js("""
const boardPayload = {
  suite: 'frontier-harness-eval-1.1',
  suite_name: 'FrontierHarness Eval v1.1',
  description: 'desc',
  task_count: 62,
  ranked_coverage: 0.8,
  suites: [{ suite: 'frontier-harness-eval-1.1', suite_name: 'FrontierHarness Eval v1.1' }],
  pricing: { schedule: 'auto', label: '跟随榜单口径', schedules: [] },
  boards: [{
    suites: ['frontier-harness-eval-1.1'],
    title: 'FrontierHarness Eval v1.1 排行榜',
    model_filter: true,
    default_model: 'All models',
    source: { name: 'FH', url: 'https://frontierharness.org/', retrieved: '2026-11-22' },
    pricing: { schedule: 'auto', default_schedule: 'baseten', effective_schedule: 'baseten', label: 'Baseten 挂牌价', aligned: true },
    entries: [{ harness: 'ZCode', model: 'DeepSeek-V4.1-Flash-1017', score: 69.0, cost_per_task_usd: 0.153 }],
    jobs: [{
      name: 'fh-job', model: 'metask/DeepSeek-V4.1-Flash-1017', score: 0.65, tasks: 62, trials: 62,
      ranked: true, cost_per_task: 2.2125,
      costs_by_schedule: { openrouter: 2.205, baseten: 2.2125, recorded: 24.0 },
    }],
  }],
  unranked: [],
};
const profilePayload = {
  id: 'p1', name: 'DeepSeek Profile', status: 'finished', can_run: false,
  metacodes: { label: '0.12.0' }, profile_version_label: 'v0.12.0', features: [], items: [], tasks: [], by_model: [],
  models: ['metask/DeepSeek-V4.1-Flash-1017'], suites: ['frontier-harness-eval-1.1'],
  pricing: { schedule: 'openrouter', label: 'OpenRouter 报价', schedules: [] },
  costs_by_schedule: {
    openrouter: { label: 'OpenRouter 报价', cost_per_task: 2.205 },
    baseten: { label: 'Baseten 挂牌价', cost_per_task: 2.2125 },
    recorded: { label: '运行记录原价', cost_per_task: 24.0 },
  },
  summary: {
    counts: { pass: 1, partial: 0, fail: 0, timeout: 0, invalid: 0, running: 0 },
    trials: 1, valid: 1, one_shot_pass_rate: 1, first_pass_rate: 1, first_passed: 1, first_valid: 1,
    solved_rate: 1, tasks_solved: 1, tasks_attempted: 1, cost_per_task: 2.205, cost_per_pass: 2.205,
    initial_input_tokens_mean: 1000, cache_hit_rate: 0.5,
  },
};
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
(async () => {
  ctx.api = async (url) => url.startsWith('/api/leaderboard') ? boardPayload : profilePayload;
  const boardRoot = await vm.runInContext('renderLeaderboard', ctx)('frontier-harness-eval-1.1');
  const pricingBadges = walk(boardRoot).filter((n) => (n.className || '').includes('board-pricing')).map((n) => n.textContent);
  const profileRoot = await vm.runInContext('renderProfile', ctx)('p1');
  const pills = walk(profileRoot).filter((n) => (n.className || '').includes('price-pill')).map((n) => n.textContent);
  console.log(JSON.stringify({ pricingBadges, pills }));
})();
""")
        self.assertEqual(result["pricingBadges"], ["成本口径：Baseten 挂牌价（已对齐榜单）"])
        self.assertEqual(len(result["pills"]), 3)
        self.assertIn("OpenRouter 报价", result["pills"][0])
        self.assertIn("Baseten 挂牌价", result["pills"][1])
        self.assertIn("运行记录原价", result["pills"][2])

    def test_profile_expand_and_filters_redraw_locally_without_refetching(self):
        result = self._run_js("""
const summary = {
  counts: { pass: 1, partial: 0, fail: 1, timeout: 0, invalid: 0, running: 0 },
  trials: 2, valid: 2, one_shot_pass_rate: 0.5,
  first_passed: 1, first_valid: 2, first_pass_rate: 0.5,
  tasks_solved: 1, tasks_attempted: 2, solved_rate: 0.5,
  cost_per_task: 0.5, cost_per_pass: 1.0, total_tokens: 2000,
  initial_input_tokens_mean: 500, cache_hit_rate: 0.5,
  tps: 20, ttft_ms: 100, ttft_p95_ms: 200, non_pass_cost_share: 0.5,
};
const profile = {
  id: 'prof-live', name: 'profile-0.12.0', status: 'running', can_run: true,
  concurrency: 32, auto_rerun_invalid: false,
  created_at: '2026-11-27T01:00:00Z', last_run_at: '2026-11-27T02:00:00Z',
  metacodes: { label: '0.12.0' }, profile_version_label: 'v0.12.0', features: ['stall_gate'],
  models: ['model-a', 'model-b'],
  summary,
  by_suite: [
    { suite: 'suite-a', suite_name: 'Suite A', summary: { ...summary, one_shot_pass_rate: 1, mean_reward: 1 },
      by_model: [{ model: 'model-a', summary: { ...summary, one_shot_pass_rate: 1, mean_reward: 1 } }] },
    { suite: 'suite-b', suite_name: 'Suite B', summary: { ...summary, counts: { ...summary.counts, partial: 1 }, one_shot_pass_rate: 0, mean_reward: 0.25 },
      by_model: [{ model: 'model-b', summary: { ...summary, counts: { ...summary.counts, partial: 1 }, one_shot_pass_rate: 0, mean_reward: 0.25 } }] },
  ],
  by_model: [
    { model: 'model-a', tasks: 1, summary },
    { model: 'model-b', tasks: 1, summary },
  ],
  items: [
    { submission: 's1', suite: 'suite-a', suite_name: 'Suite A', model: 'model-a', status: 'finished',
      tasks: ['t1'], run: 'run-1', job: { name: 'run-1', planned: 1, running: false, wall_s: 10, summary } },
    { submission: 's2', suite: 'suite-b', suite_name: 'Suite B', model: 'model-b', status: 'running',
      tasks: ['t2'], run: 'run-2', job: { name: 'run-2', planned: 1, running: true, wall_s: 5, summary } },
  ],
  tasks: [
    { suite: 'suite-a', suite_name: 'Suite A', model: 'model-a', task: 't1', job: 'run-1',
      first_status: 'pass', passed: 1, valid: 1, mean_total_tokens: 1000, mean_turns: 2, mean_elapsed_s: 5,
      attempts: [{ attempt_number: 1, trial: 't1__1', status: 'pass', total_tokens: 1000, elapsed_s: 5 }] },
    { suite: 'suite-b', suite_name: 'Suite B', model: 'model-b', task: 't2', job: 'run-2',
      first_status: 'fail', passed: 0, valid: 1, mean_total_tokens: 1000, mean_turns: 3, mean_elapsed_s: 6,
      attempts: [{ attempt_number: 1, trial: 't2__1', status: 'fail', total_tokens: 1000, elapsed_s: 6 }] },
  ],
};
let fetches = 0;
ctx.api = async () => {
  fetches += 1;
  if (fetches > 2) throw new TypeError('Failed to fetch');
  return profile;
};
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
(async () => {
  const root = await vm.runInContext('renderProfile', ctx)('prof-live');
  vm.runInContext('state.busy = true', ctx);
  const hasJobsOnAgg = {
    queue: walk(root).some((n) => n.textContent.includes('作业队列')),
    taskTable: walk(root).some((n) => n.className === 'task-table'),
    settings: walk(root).some((n) => n.textContent.includes('Profile 设置与冻结信息')),
    subnavTabs: walk(root).filter((n) => (n.className || '').split(' ').includes('profile-subnav-tab')).map((n) => ({ text: n.textContent, href: n.attrs.href, current: n.attrs['aria-current'] || null })),
  };
  const scores = () => walk(root).filter((n) => (n.className || '').split(' ').includes('profile-suite-score')).map((n) => ({
    name: n.attrs['aria-label'],
    values: walk(n).filter((c) => c.tagName === 'strong').map((c) => c.textContent),
    text: n.textContent,
  }));
  const allScores = scores();
  const suiteChip = (name) => walk(root).find((n) => n.tagName === 'button' && n.className === 'chip' && n.textContent.startsWith(name));
  suiteChip('Suite B').dispatch('click');
  const suiteScores = scores();
  suiteChip('全部 ').dispatch('click');

  const modelChip = walk(root).find((n) => n.tagName === 'button' && n.className === 'chip' && n.textContent === 'model-a');
  modelChip.dispatch('click');
  const afterModelChip = vm.runInContext('state.profileModel', ctx);
  const modelScores = scores();
  walk(root).find((n) => n.tagName === 'button' && n.className === 'chip' && n.textContent === '全部模型').dispatch('click');

  const failPillAgg = walk(root).find((n) => n.tagName === 'button' && (n.className || '').includes('stat-pill') && n.textContent.includes('失败'));
  failPillAgg.dispatch('click');
  const afterFailPillAgg = { hash: ctx.location.hash, filter: vm.runInContext('state.taskFilter', ctx) };
  const fetchesAfterAgg = fetches;

  vm.runInContext("state.taskFilter = 'all'", ctx);
  const jobsRoot = await vm.runInContext('renderProfileJobs', ctx)('prof-live');
  const hasOnJobs = {
    queue: walk(jobsRoot).some((n) => n.textContent.includes('作业队列')),
    taskTable: walk(jobsRoot).some((n) => n.className === 'task-table'),
    subnavTabs: walk(jobsRoot).filter((n) => (n.className || '').split(' ').includes('profile-subnav-tab')).map((n) => ({ text: n.textContent, href: n.attrs.href, current: n.attrs['aria-current'] || null })),
  };
  const failPillJobs = walk(jobsRoot).find((n) => n.tagName === 'button' && (n.className || '').includes('stat-pill') && n.textContent.includes('失败'));
  failPillJobs.dispatch('click');
  const failRows = walk(walk(jobsRoot).find((n) => n.className === 'task-table')).filter((n) => n.tagName === 'tr').slice(1).map((tr) => tr.textContent);

  console.log(JSON.stringify({ fetches, fetchesAfterAgg, hasJobsOnAgg, hasOnJobs, afterFailPillAgg, failRows, afterModelChip, allScores, suiteScores, modelScores }));
})();
""")
        self.assertEqual(result["fetchesAfterAgg"], 1)
        self.assertEqual(result["fetches"], 2)
        self.assertFalse(result["hasJobsOnAgg"]["queue"])
        self.assertFalse(result["hasJobsOnAgg"]["taskTable"])
        self.assertTrue(result["hasJobsOnAgg"]["settings"])
        self.assertEqual([t["href"] for t in result["hasJobsOnAgg"]["subnavTabs"]], ["#/profile/prof-live", "#/profile/prof-live/jobs"])
        self.assertEqual([t["current"] for t in result["hasJobsOnAgg"]["subnavTabs"]], ["page", None])
        self.assertTrue(result["hasOnJobs"]["queue"])
        self.assertTrue(result["hasOnJobs"]["taskTable"])
        self.assertEqual([t["current"] for t in result["hasOnJobs"]["subnavTabs"]], [None, "page"])
        self.assertEqual(result["afterFailPillAgg"], {"hash": "#/profile/prof-live/jobs", "filter": "fail"})
        self.assertEqual(len(result["failRows"]), 1)
        self.assertIn("t2", result["failRows"][0])
        self.assertEqual(result["afterModelChip"], "model-a")
        self.assertEqual([s["name"] for s in result["allScores"]], ["Suite A", "Suite B"])
        self.assertEqual([s["values"][0] for s in result["allScores"]], ["100%", "均分 0.25"])
        self.assertNotIn("均分", result["allScores"][0]["text"])
        self.assertIn("满分 0%", result["allScores"][1]["text"])
        self.assertEqual([s["name"] for s in result["suiteScores"]], ["Suite B"])
        self.assertEqual([s["values"][0] for s in result["modelScores"]], ["100%", "—"])

    def test_profile_aggregate_view_displays_cache_and_tool_usage_without_jobs_or_tasks(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const manyTools = {
  Read: { calls: 120, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  Bash: { calls: 80, errors: 12, usage_errors: 2, command_exit_errors: 10 },
  Edit: { calls: 45, errors: 5, usage_errors: 5, command_exit_errors: 0 },
  Grep: { calls: 30, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  Glob: { calls: 24, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  Write: { calls: 18, errors: 1, usage_errors: 1, command_exit_errors: 0 },
  Skill: { calls: 12, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  Todo: { calls: 10, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  WebSearch: { calls: 8, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  WebFetch: { calls: 6, errors: 0, usage_errors: 0, command_exit_errors: 0 },
  ExtraTool: { calls: 4, errors: 0, usage_errors: 0, command_exit_errors: 0 },
};
const summary = {
  counts: { pass: 8, partial: 0, fail: 2, timeout: 0, invalid: 0, running: 0 },
  trials: 10, valid: 10, one_shot_pass_rate: 0.8, first_passed: 8, first_valid: 10, first_pass_rate: 0.8,
  input_tokens: 500000, cache_tokens: 410000, output_tokens: 40000, total_tokens: 540000,
  tokens_per_task: 54000, cache_hit_rate: 0.82, initial_input_tokens_mean: 12000,
  initial_composition_mean: { system: 3000, tools: 4000, user: 2000, assistant: 1500, tool_results: 1500 },
  cost_usd: 3.2, cost_per_task: 0.32, cost_per_pass: 0.4, non_pass_cost_share: 0.25,
  tool_exec_total: 357, tool_exec_errors: 18, tool_usage_errors: 8, tool_command_exit_errors: 10,
  tool_success_rate: 339 / 357, tool_accuracy_rate: 349 / 357,
  trajectory_tool_calls: 357, redundant_tool_call_rate: 0.04,
  tool_error_recovery_rate: 0.75, error_to_pass_rate: 0.6,
  tool_calls_per_pass_p50: 28, tool_calls_per_pass_p95: 46,
  turns_per_pass_p50: 9, turns_per_pass_p95: 15,
  tool_stats_by_name: manyTools,
  tool_error_top: [
    { name: 'Edit', calls: 45, errors: 5, error_rate: 5 / 45, usage_errors: 5, command_exit_errors: 0 },
    { name: 'Bash', calls: 80, errors: 12, error_rate: 12 / 80, usage_errors: 2, command_exit_errors: 10 },
  ],
  tps: 55.0, ttft_ms: 900, ttft_p50_ms: 850, ttft_p95_ms: 1700,
  requests: 80, profiled_requests: 80, request_service_error_rate: 0,
};
const profile = {
  id: 'prof-agg', name: 'agg-demo', status: 'finished', can_run: true,
  created_at: '2026-12-10T01:00:00Z', last_run_at: '2026-12-10T02:00:00Z',
  profile_version_label: 'v0.19.0', features: [], models: ['model-a'],
  summary,
  by_suite: [{ suite: 'tb', suite_name: 'TB 2.1', summary, by_model: [{ model: 'model-a', summary }] }],
  by_model: [{ model: 'model-a', tasks: 1, summary }],
  items: [{ submission: 's1', suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', status: 'finished', tasks: ['t1'], run: 'j1', job: { name: 'j1', planned: 1, running: false, wall_s: 12, summary } }],
  tasks: [{ suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 't1', job: 'j1', first_status: 'pass', passed: 1, valid: 1, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 't1__1', status: 'pass' }] }],
};
ctx.api = async () => profile;
(async () => {
  ctx.location.hash = '#/profile/prof-agg';
  const rProfile = vm.runInContext('route()', ctx);
  ctx.location.hash = '#/profile/prof-agg/jobs';
  const rJobs = vm.runInContext('route()', ctx);

  const aggRoot = await vm.runInContext('renderProfile', ctx)('prof-agg');
  const aggText = aggRoot.textContent;
  const toolRowsCollapsed = walk(walk(aggRoot).find((n) => n.className === 'tool-usage-table')).filter((n) => n.tagName === 'tr').slice(1).map((tr) => tr.children[0].textContent);
  const moreBtn = walk(aggRoot).find((n) => n.tagName === 'button' && n.textContent.includes('展开全部 11 个工具'));
  moreBtn.dispatch('click');
  const toolRowsExpanded = walk(walk(aggRoot).find((n) => n.className === 'tool-usage-table')).filter((n) => n.tagName === 'tr').slice(1).map((tr) => tr.children[0].textContent);

  const hasJobsStripOnAgg = walk(aggRoot).some((n) => n.className === 'jobs-strip');
  const hasDrawerOnAgg = walk(aggRoot).some((n) => n.className === 'task-drawer');

  const jobsRoot = await vm.runInContext('renderProfileJobs', ctx)('prof-agg');
  const hasJobsStripOnJobs = walk(jobsRoot).some((n) => n.className === 'jobs-strip');
  const hasDrawerOnJobs = walk(jobsRoot).some((n) => n.className === 'task-drawer');
  const hasAggGridOnJobs = walk(jobsRoot).some((n) => n.className === 'profile-agg-grid');

  console.log(JSON.stringify({
    rProfile, rJobs, aggText, toolRowsCollapsed, toolRowsExpanded,
    hasJobsStripOnAgg, hasDrawerOnAgg, hasJobsStripOnJobs, hasDrawerOnJobs, hasAggGridOnJobs,
  }));
})();
""")
        self.assertEqual(result["rProfile"], {"view": "profile", "profile": "prof-agg"})
        self.assertEqual(result["rJobs"], {"view": "profile-jobs", "profile": "prof-agg"})
        self.assertIn("缓存命中与 Token / 成本", result["aggText"])
        self.assertIn("82%", result["aggText"])
        self.assertIn("410.0k", result["aggText"])
        self.assertIn("工具使用情况", result["aggText"])
        self.assertIn("初始上下文窗口组成", result["aggText"])
        self.assertEqual(len(result["toolRowsCollapsed"]), 10)
        self.assertEqual(result["toolRowsCollapsed"][0], "Read")
        self.assertEqual(result["toolRowsCollapsed"][1], "Bash")
        self.assertNotIn("ExtraTool", result["toolRowsCollapsed"])
        self.assertEqual(len(result["toolRowsExpanded"]), 11)
        self.assertEqual(result["toolRowsExpanded"][-1], "ExtraTool")
        self.assertFalse(result["hasJobsStripOnAgg"])
        self.assertFalse(result["hasDrawerOnAgg"])
        self.assertTrue(result["hasJobsStripOnJobs"])
        self.assertTrue(result["hasDrawerOnJobs"])
        self.assertFalse(result["hasAggGridOnJobs"])

    def test_profile_split_navigation_drilldown_and_diagnostic_targets(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const hasClass = (n, cls) => (n.className || '').split(' ').includes(cls);
Object.defineProperty(FakeNode.prototype, 'dataset', { get() { return this._dataset || (this._dataset = {}); } });
FakeNode.prototype.querySelectorAll = () => [];
const scrolled = [];
FakeNode.prototype.querySelector = function (sel) {
  if (!sel || !sel.startsWith('.')) return null;
  const cls = sel.slice(1);
  return walk(this).find((n) => hasClass(n, cls)) || null;
};
FakeNode.prototype.scrollIntoView = function (opts) {
  scrolled.push({ className: this.className || '', block: opts?.block || null });
};

const lowCacheSummary = {
  counts: { pass: 1, partial: 0, fail: 1, timeout: 0, invalid: 0, running: 0 },
  trials: 2, valid: 2, first_passed: 1, first_valid: 2, first_pass_rate: 0.5, one_shot_pass_rate: 0.5,
  input_tokens: 100000, cache_tokens: 30000, output_tokens: 5000, total_tokens: 105000,
  cache_hit_rate: 0.3, initial_input_tokens_mean: 35000,
  initial_composition_mean: { system: 10000, tools: 15000, user: 10000, assistant: 0, tool_results: 0 },
  turns_per_pass_p50: 4, turns_per_pass_p95: 6,
  tps: 45, ttft_p50_ms: 1200, ttft_p95_ms: 11000, request_service_error_rate: 0,
};
const profile = {
  id: 'prof-nav', name: 'nav-demo', status: 'running', can_run: true,
  created_at: '2026-12-10T01:00:00Z', last_run_at: '2026-12-10T02:00:00Z',
  profile_version_label: 'v0.19.0', features: [], models: ['m1'],
  summary: lowCacheSummary,
  by_suite: [{ suite: 'tb', suite_name: 'TB', summary: lowCacheSummary, by_model: [{ model: 'm1', summary: lowCacheSummary }] }],
  by_model: [{ model: 'm1', tasks: 2, summary: lowCacheSummary }],
  items: [{ submission: 's1', suite: 'tb', suite_name: 'TB', model: 'm1', status: 'running', tasks: ['pass-only', 'fail-target'], run: 'j1', job: { name: 'j1', planned: 2, running: true, wall_s: 10, summary: lowCacheSummary } }],
  tasks: [
    { suite: 'tb', suite_name: 'TB', model: 'm1', task: 'pass-only', job: 'j1', first_status: 'pass', passed: 1, valid: 1, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 'p1', status: 'pass' }] },
    { suite: 'tb', suite_name: 'TB', model: 'm1', task: 'fail-target', job: 'j1', first_status: 'fail', passed: 0, valid: 1, mean_reward: 0, attempts: [{ attempt_number: 1, trial: 'f1', status: 'fail' }] },
  ],
};
const wb = {
  can_run: true, reasons: [], warnings: [], default_model: 'm1',
  suites: [{ id: 'tb', name: 'TB', ready: true, available: true, task_count: 1, max_tasks: 10, description: 'tb', reasons: [] }],
  models: [{ id: 'm1', label: 'm1' }],
  executors: [], features: [], harnesses: [],
  bundles: [{ id: 'b1', label: 'v0.19.0', default: true }],
};
let submitReply = { id: 'prof-nav' };
ctx.api = async (url) => {
  if (url === '/api/profiles/run') return submitReply;
  if (url.startsWith('/api/suite?')) return { id: 'tb', tasks: ['pass-only'], default_tasks: ['pass-only'] };
  if (url.startsWith('/api/profile')) return profile;
  return { can_run: true, jobs: [], runs: [], profiles: [profile] };
};
const appNode = new FakeNode('main');
const connNode = new FakeNode('span');
connNode.lastChild = new FakeNode('span');
const errNode = new FakeNode('div');
const updNode = new FakeNode('span');
nodes['#app'] = appNode;
nodes['#connection'] = connNode;
nodes['#error'] = errNode;
nodes['#updated'] = updNode;
const origDocQs = ctx.document.querySelector;
ctx.document.querySelector = (sel) => {
  if (sel && sel.startsWith('.')) return appNode.querySelector(sel);
  return origDocQs(sel);
};

(async () => {
  const st = vm.runInContext('state', ctx);

  ctx.location.hash = '#/profile/prof-nav';
  st.runDraft = { profile: 'prof-nav', models: ['m1'] };
  st.suitePick = new Map([['tb', { tasks: ['pass-only'], defaults: ['pass-only'], selected: new Set(['pass-only']) }]]);
  const singleDialog = { open: true, ariaBusy: 'false', close() { this.open = false; } };
  const singleForm = vm.runInContext('runForm', ctx)(wb, () => {}, singleDialog, { disabled: false });
  const formEl = walk(singleForm).find((n) => n.tagName === 'form');
  submitReply = { id: 'prof-nav' };
  formEl.dispatch('submit', { preventDefault() {} });
  await new Promise((r) => setTimeout(r, 20));
  const afterSingleSubmit = ctx.location.hash;

  submitReply = { id: 'prof-nav', submission: 'batch-9' };
  const batchDialog = { open: true, ariaBusy: 'false', close() { this.open = false; } };
  const batchForm = vm.runInContext('runForm', ctx)(wb, () => {}, batchDialog, { disabled: false });
  walk(batchForm).find((n) => n.tagName === 'form').dispatch('submit', { preventDefault() {} });
  await new Promise((r) => setTimeout(r, 20));
  const afterBatchSubmit = ctx.location.hash;
  st.runDraft = null;

  const ov = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(ov);
  const ovRow = walk(ov).find((n) => hasClass(n, 'ov-row'));
  const liveCta = walk(ovRow).find((n) => hasClass(n, 'ov-next-cta'));
  liveCta.dispatch('click');
  const afterLiveCta = { hash: ctx.location.hash, pendingScroll: st.pendingScroll };

  const execMetric = walk(ovRow).filter((n) => hasClass(n, 'ov-metric'))[2];
  execMetric.dispatch('click');
  const afterOvCacheClick = { hash: ctx.location.hash, expanded: st.profileExpanded, pendingScroll: st.pendingScroll };

  ctx.location.hash = '#/profile/prof-nav';
  await vm.runInContext('render', ctx)();
  const afterOvCacheRender = { scrolled: [...scrolled], pendingScroll: st.pendingScroll, expanded: st.profileExpanded };
  scrolled.length = 0;

  const kpis = walk(appNode).filter((n) => hasClass(n, 'ribbon-kpi'));
  const cacheKpi = kpis.find((k) => k.textContent.includes('通过轮数 P50 / P95'));
  cacheKpi.dispatch('click');
  const afterProfileCacheKpi = { scrolled: [...scrolled], expanded: st.profileExpanded };
  scrolled.length = 0;

  const ttftKpi = kpis.find((k) => k.textContent.includes('TTFT P50 / P95'));
  ttftKpi.dispatch('click');
  const afterProfileTtftKpi = { scrolled: [...scrolled], expanded: st.profileExpanded };
  scrolled.length = 0;

  st.taskSearch = 'pass-only';
  const failPill = walk(appNode).find((n) => hasClass(n, 'stat-pill') && n.textContent.includes('失败 1'));
  failPill.dispatch('click');
  const afterFailPillClick = {
    hash: ctx.location.hash,
    filter: st.taskFilter,
    search: st.taskSearch,
    pendingScroll: st.pendingScroll,
  };
  await vm.runInContext('render', ctx)();
  const visibleTasks = walk(walk(appNode).find((n) => hasClass(n, 'task-table')))
    .filter((n) => n.tagName === 'tr')
    .slice(1)
    .map((tr) => tr.children[0].textContent);
  const afterJobsRender = {
    scrolled: [...scrolled],
    pendingScroll: st.pendingScroll,
    visibleTasks,
  };

  console.log(JSON.stringify({
    afterSingleSubmit,
    afterBatchSubmit,
    afterLiveCta,
    afterOvCacheClick,
    afterOvCacheRender,
    afterProfileCacheKpi,
    afterProfileTtftKpi,
    afterFailPillClick,
    afterJobsRender,
  }));
})();
""")
        self.assertEqual(result["afterSingleSubmit"], "#/profile/prof-nav/jobs")
        self.assertEqual(result["afterBatchSubmit"], "#/batch/batch-9")
        self.assertEqual(result["afterLiveCta"], {"hash": "#/profile/prof-nav/jobs", "pendingScroll": None})
        self.assertEqual(result["afterOvCacheClick"]["hash"], "#/profile/prof-nav")
        self.assertFalse(result["afterOvCacheClick"]["expanded"])
        self.assertEqual(result["afterOvCacheClick"]["pendingScroll"]["selector"], ".profile-cache-panel")
        self.assertIsNone(result["afterOvCacheRender"]["pendingScroll"])
        self.assertFalse(result["afterOvCacheRender"]["expanded"])
        self.assertIn("profile-cache-panel", result["afterOvCacheRender"]["scrolled"][0]["className"])
        self.assertFalse(result["afterProfileCacheKpi"]["expanded"])
        self.assertIn("profile-cache-panel", result["afterProfileCacheKpi"]["scrolled"][0]["className"])
        self.assertTrue(result["afterProfileTtftKpi"]["expanded"])
        self.assertIn("profile-settings-panel", result["afterProfileTtftKpi"]["scrolled"][0]["className"])
        self.assertEqual(result["afterFailPillClick"]["hash"], "#/profile/prof-nav/jobs")
        self.assertEqual(result["afterFailPillClick"]["filter"], "fail")
        self.assertEqual(result["afterFailPillClick"]["search"], "")
        self.assertEqual(result["afterFailPillClick"]["pendingScroll"]["selector"], ".profile-jobs-filter")
        self.assertIsNone(result["afterJobsRender"]["pendingScroll"])
        self.assertIn("profile-jobs-filter", result["afterJobsRender"]["scrolled"][0]["className"])
        self.assertEqual(result["afterJobsRender"]["visibleTasks"], ["fail-target"])

    def test_binary_suite_with_timeout_does_not_mislabel_mean_reward_as_partial_credit(self):
        result = self._run_js("""
const binaryWithTimeout = {
  counts: { pass: 3, partial: 0, fail: 1, timeout: 1, invalid: 0, running: 0 },
  valid: 5,
  one_shot_pass_rate: 0.6,
  mean_reward: 0.75,
};
const partialSuite = {
  counts: { pass: 1, partial: 1, fail: 1, timeout: 0, invalid: 0, running: 0 },
  valid: 3,
  one_shot_pass_rate: 1 / 3,
  mean_reward: 0.48,
};
console.log(JSON.stringify({
  binaryPartial: vm.runInContext('hasPartialCredit', ctx)(binaryWithTimeout),
  binaryHeadline: vm.runInContext('suiteRateHeadline', ctx)(binaryWithTimeout),
  partialFlag: vm.runInContext('hasPartialCredit', ctx)(partialSuite),
  partialHeadline: vm.runInContext('suiteRateHeadline', ctx)(partialSuite),
}));
""")
        self.assertFalse(result["binaryPartial"])
        self.assertEqual(result["binaryHeadline"]["main"], "60%")
        self.assertNotIn("均分", result["binaryHeadline"]["main"])
        self.assertTrue(result["partialFlag"])
        self.assertEqual(result["partialHeadline"]["main"], "均分 0.48")

    def test_job_page_flags_and_filters_trials_by_symptom(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const summary = {
  counts: { pass: 1, partial: 0, fail: 2, timeout: 0, invalid: 0, running: 0 },
  trials: 3, valid: 3, one_shot_pass_rate: 0.33, first_passed: 1, first_valid: 3, first_pass_rate: 0.33,
  tasks_solved: 1, tasks_attempted: 3, solved_rate: 0.33, cost_per_task: null, cost_per_pass: null,
  total_tokens: 3000, token_trials: 3, initial_input_tokens_mean: 500, cache_hit_rate: 0.5, mean_reward: 0.33,
  invalid_causes: {}, empty_final: 0, input_tokens: 1500, output_tokens: 500, cache_tokens: 750,
};
ctx.api = async () => ({
  name: 'j1', running: false, planned: 3, wall_s: 10, summary,
  rows: [
    { task: 't1', trial: 't1__a', first_attempt: true, attempt_number: 1, status: 'pass', reward: 1, phases: { agent: 4 }, elapsed_s: 4, symptoms: [] },
    { task: 't2', trial: 't2__a', first_attempt: true, attempt_number: 1, status: 'fail', reward: 0, phases: { agent: 6 }, elapsed_s: 6,
      symptoms: ['ended_without_action', 'slow_first_reply'] },
    { task: 't3', trial: 't3__a', first_attempt: true, attempt_number: 1, status: 'fail', reward: 0, phases: { agent: 6 }, elapsed_s: 6,
      symptoms: ['slow_first_reply'] },
  ],
});
(async () => {
  const root = await vm.runInContext('renderJob', ctx)('j1');
  const symptomButtons = walk(root).filter((n) => n.tagName === 'button' && n.attrs.type === 'button').map((n) => n.textContent)
    .filter((text) => text.startsWith('首轮') || text.startsWith('最后') || text === '不限');
  const flags = walk(root).filter((n) => n.className === 'sub flag').map((n) => n.textContent);
  walk(root).find((n) => n.tagName === 'button' && n.textContent.startsWith('最后无动作结束')).dispatch('click');
  const filtered = walk(root).filter((n) => n.tagName === 'tbody')[0].children.map((tr) => tr.textContent);
  console.log(JSON.stringify({ symptomButtons, flags, filtered }));
})();
""")
        self.assertEqual(result["symptomButtons"], ["不限", "首轮生成过长 2", "最后无动作结束 1"])
        self.assertEqual(sorted(result["flags"]), ["最后无动作结束", "首轮生成过长", "首轮生成过长"])
        self.assertEqual(len(result["filtered"]), 1)
        self.assertIn("t2", result["filtered"][0])

    def test_overview_job_compare_and_leaderboard_controls_redraw_locally(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const summary = {
  counts: { pass: 1, partial: 0, fail: 1, timeout: 0, invalid: 0, running: 0 },
  trials: 2, valid: 2, one_shot_pass_rate: 0.5,
  first_passed: 1, first_valid: 2, first_pass_rate: 0.5,
  tasks_solved: 1, tasks_attempted: 2, solved_rate: 0.5,
  cost_per_task: 0.02, cost_per_pass: 0.04, total_tokens: 2000, token_trials: 2,
  initial_input_tokens_mean: 500, cache_hit_rate: 0.5, mean_reward: 0.5,
  invalid_causes: {}, empty_final: 0, input_tokens: 1500, output_tokens: 500, cache_tokens: 750,
};
let overviewCalls = 0;
ctx.api = async () => {
  overviewCalls += 1;
  if (overviewCalls > 1) throw new TypeError('Failed to fetch');
  return {
    can_run: true, jobs: [], runs: [],
    profiles: [
      { id: 'p1', name: 'P1', status: 'finished', models: ['m1'], features: [], metacodes: { label: '0.12' },
        items: [{ submission: 's1', suite: 'fh', suite_name: 'FH', model: 'm1', tasks: ['t1'], job: { name: 'j1', planned: 1 } }],
        summary },
      { id: 'p2', name: 'P2', status: 'running', models: ['m2'], features: [], metacodes: { label: '0.13' },
        items: [{ submission: 's1', suite: 'fh', suite_name: 'FH', model: 'm2', tasks: ['t1'], job: { name: 'j2', planned: 1 } }],
        summary },
    ],
  };
};
(async () => {
  const ov = await vm.runInContext('renderOverview', ctx)();
  const queue = walk(ov).filter((n) => n.className === 'home-lane-row');
  const picker = walk(ov).find((n) => n.attrs?.['aria-label'] === 'MetaCodes 版本与模型');
  const initial = queue[0].textContent;
  picker.value = JSON.stringify(['p1', 'm1']);
  picker.dispatch('change');
  const history = walk(ov).find((n) => n.className === 'home-lane-row').textContent;
  if (queue.length !== 1 || !initial.includes('运行中') || !history.includes('在队列中') || !history.includes('空闲'))
    throw Error('active and historical versions must share one queue entry');
  showDiagnostics(ov);
  for (const box of walk(ov).filter((n) => n.tagName === 'input' && n.attrs.type === 'checkbox')) {
    box.checked = true;
    box.dispatch('change');
  }
  const hasDock = walk(ov).some((n) => n.className === 'compare-dock');
  walk(ov).find((n) => n.tagName === 'button' && n.textContent === '清空').dispatch('click');
  const clearedDock = !walk(ov).some((n) => n.className === 'compare-dock');

  let jobCalls = 0;
  ctx.api = async () => {
    jobCalls += 1;
    if (jobCalls > 1) throw new TypeError('Failed to fetch');
    return {
      name: 'j1', running: false, planned: 2, wall_s: 10, summary,
      rows: [
        { task: 't1', trial: 't1__a', first_attempt: true, attempt_number: 1, status: 'pass', reward: 1, phases: { agent: 4 }, elapsed_s: 4 },
        { task: 't2', trial: 't2__a', first_attempt: true, attempt_number: 1, status: 'fail', reward: 0, phases: { agent: 6 }, elapsed_s: 6 },
      ],
    };
  };
  const jobRoot = await vm.runInContext('renderJob', ctx)('j1');
  walk(jobRoot).find((n) => n.tagName === 'button' && n.textContent.includes('失败')).dispatch('click');
  const jobFiltered = walk(jobRoot).filter((n) => n.tagName === 'tbody')[0].children.map((tr) => tr.textContent);

  let cmpCalls = 0;
  const cmpJobs = {
    j1: { name: 'j1', model: 'm1', running: false, summary, rows: [
      { task: 't1', trial: 't1__a', first_attempt: true, status: 'fail', cost_usd: 0.02, total_tokens: 1000, elapsed_s: 4 },
    ] },
    j2: { name: 'j2', model: 'm1', running: false, summary, rows: [
      { task: 't1', trial: 't1__b', first_attempt: true, status: 'pass', cost_usd: 0.02, total_tokens: 1000, elapsed_s: 4 },
    ] },
  };
  ctx.api = async (url) => {
    cmpCalls += 1;
    if (cmpCalls > 2) throw new TypeError('Failed to fetch');
    return cmpJobs[decodeURIComponent(url.split('name=')[1])];
  };
  const cmpRoot = await vm.runInContext('renderCompare', ctx)(['j1', 'j2'], null);
  walk(cmpRoot).find((n) => n.tagName === 'button' && n.textContent === '设为基准').dispatch('click');
  const cmpBaseline = vm.runInContext('state.compareBaseline', ctx);

  let boardCalls = 0;
  ctx.api = async () => {
    boardCalls += 1;
    if (boardCalls > 1) throw new TypeError('Failed to fetch');
    return {
      suite: 'tb', suite_name: 'TB', task_count: 10, ranked_coverage: 0.8,
      suites: [{ suite: 'tb', suite_name: 'TB' }], unranked: [],
      boards: [{
        suites: ['tb'], title: 'Board', source: { name: 'src', url: 'https://example.invalid', retrieved: '2026-11-27' },
        entries: [{ harness: 'Other', model: 'm1', score: 50 }],
        jobs: [
          { name: 'j1', profile_name: 'P1', model: 'm1', score: 0.6, ranked: true, tasks: 10, cost_per_task: 1 },
          { name: 'j2', profile_name: 'P2', model: 'm1', score: 0.7, ranked: true, tasks: 10, cost_per_task: 1 },
        ],
      }],
    };
  };
  const lbRoot = await vm.runInContext('renderLeaderboard', ctx)('tb');
  const boardTables = () => walk(lbRoot).filter((n) => n.tagName === 'table' && n.className === 'board');
  const boardInitialTables = boardTables().length;
  const boardInitialHasOther = boardTables().some((t) => t.textContent.includes('Other'));
  const stripBox = walk(lbRoot).find((n) => n.tagName === 'input' && n.attrs.type === 'checkbox');
  stripBox.checked = false;
  stripBox.dispatch('change');
  const boardAfterStripTables = boardTables().length;
  const boardAfterStripHasOther = boardTables().some((t) => t.textContent.includes('Other'));
  const boardSelectedAfterStrip = vm.runInContext("state.boardSelected['tb'].size", ctx);
  const tableBox = walk(boardTables()[0]).find((n) => n.tagName === 'input' && n.attrs.type === 'checkbox');
  tableBox.checked = !tableBox.checked;
  tableBox.dispatch('change');
  const boardAfterTableTables = boardTables().length;
  const boardSelectedAfterTable = vm.runInContext("state.boardSelected['tb'].size", ctx);

  console.log(JSON.stringify({
    overviewCalls, hasDock, clearedDock,
    jobCalls, jobFiltered,
    cmpCalls, cmpBaseline,
    boardCalls, boardInitialTables, boardInitialHasOther,
    boardAfterStripTables, boardAfterStripHasOther, boardSelectedAfterStrip,
    boardAfterTableTables, boardSelectedAfterTable,
  }));
})();
""")
        self.assertEqual(result["overviewCalls"], 1)
        self.assertTrue(result["hasDock"])
        self.assertTrue(result["clearedDock"])
        self.assertEqual(result["jobCalls"], 1)
        self.assertEqual(len(result["jobFiltered"]), 1)
        self.assertIn("t2", result["jobFiltered"][0])
        self.assertEqual(result["cmpCalls"], 2)
        self.assertEqual(result["cmpBaseline"], "j2")
        self.assertEqual(result["boardCalls"], 1)
        self.assertEqual(result["boardInitialTables"], 1)
        self.assertTrue(result["boardInitialHasOther"])
        self.assertEqual(result["boardAfterStripTables"], 1)
        self.assertTrue(result["boardAfterStripHasOther"])
        self.assertEqual(result["boardSelectedAfterStrip"], 1)
        self.assertEqual(result["boardAfterTableTables"], 1)
        self.assertEqual(result["boardSelectedAfterTable"], 2)

    def test_trace_compare_supports_cross_harness_and_intra_harness_swimlanes(self):
        result = self._run_js("""
(async () => {
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  ctx.location.hash = '#/trace/task/fix-git?mode=cross';
  const parsedTask = vm.runInContext('route()', ctx);
  ctx.location.hash = '#/trace/mc-job/fix-git__a1/cc-job/fix-git__b1';
  const parsedLegacy = vm.runInContext('route()', ctx);
  ctx.location.hash = '#/trace/task/fix-git';

  const traceIndex = {
    task: 'fix-git',
    tasks: ['fix-git', 'kv-store'],
    groups: [
      {
        id: 'prof-mc::m1', label: 'MetaCodes', version_label: 'v0.14.2', model: 'm1', suite_name: 'TB 2.1',
        jobs: ['mc-job'], passed: 1, valid: 2, total: 2,
        trials: [
          {
            job: 'mc-job', trial: 'fix-git__a1', attempt_number: 1, first_attempt: true, status: 'pass',
            turns: 6, tool_calls: 8, total_tokens: 40000, cost_usd: 0.14, elapsed_s: 30,
            tests: { passed: 2, failed: 0, total: 2 },
            spans: [
              { id: 1, source: 'agent', kind: 'tool', label: 'bash', tools: ['bash'], tool_count: 1, errors: 0, elapsed_ms: 120 },
              { id: 2, source: 'agent', kind: 'tool', label: 'bash', tools: ['bash'], tool_count: 1, errors: 0, elapsed_ms: 240 },
            ],
          },
          {
            job: 'mc-job', trial: 'fix-git__a2', attempt_number: 2, first_attempt: false, status: 'fail',
            turns: 11, tool_calls: 15, total_tokens: 82000, cost_usd: 0.28, elapsed_s: 65,
            tests: { passed: 1, failed: 1, total: 2 },
            spans: [
              { id: 1, source: 'agent', kind: 'tool', label: 'bash', tools: ['bash'], tool_count: 1, errors: 0, elapsed_ms: 110 },
              { id: 2, source: 'agent', kind: 'error', label: 'edit', tools: ['edit'], tool_count: 1, errors: 1, elapsed_ms: 90 },
            ],
          },
        ],
      },
      {
        id: 'prof-cc::m1', label: 'Claude Code', version_label: '1.0.24', model: 'm1', suite_name: 'TB 2.1',
        jobs: ['cc-job'], passed: 1, valid: 1, total: 1,
        trials: [
          {
            job: 'cc-job', trial: 'fix-git__b1', attempt_number: 1, first_attempt: true, status: 'pass',
            turns: 5, tool_calls: 7, total_tokens: 35000, cost_usd: 0.12, elapsed_s: 26,
            tests: { passed: 2, failed: 0, total: 2 },
            spans: [
              { id: 1, source: 'agent', kind: 'tool', label: 'Bash', tools: ['Bash'], tool_count: 1, errors: 0, elapsed_ms: 100 },
              { id: 2, source: 'agent', kind: 'tool', label: 'Bash', tools: ['Bash'], tool_count: 1, errors: 0, elapsed_ms: 180 },
            ],
          },
        ],
      },
    ],
  };

  const trialPayloads = {
    'mc-job/fix-git__a1': {
      row: { task: 'fix-git', trial: 'fix-git__a1', status: 'pass', turns: 6, tool_calls: 8, total_tokens: 40000, cost_usd: 0.14, elapsed_s: 30, phases: { agent: 25 }, tests: { passed: 2, failed: 0, total: 2 } },
      steps: [
        { id: 1, source: 'agent', message: 'check status', tool_calls: [{ id: 'c1', name: 'bash', arguments: 'git status', elapsed_ms: 120 }], observations: [{ call: 'c1', content: 'ok', is_error: false }] },
        { id: 2, source: 'agent', message: 'restore', tool_calls: [{ id: 'c2', name: 'bash', arguments: 'git checkout -B main', elapsed_ms: 240 }], observations: [{ call: 'c2', content: 'done', is_error: false }] },
      ],
      tools: [['bash', 2]],
      tests: { passed: 2, total: 2, tests: [{ name: 't::test_a', status: 'passed' }, { name: 't::test_b', status: 'passed' }] },
      requests: [],
      tool_timing: [{ name: 'bash', calls: 2, errors: 0, total_ms: 360 }],
      time_split: { agent_s: 25, model_s: 15, tool_s: 8, other_s: 2 },
    },
    'mc-job/fix-git__a2': {
      row: { task: 'fix-git', trial: 'fix-git__a2', status: 'fail', turns: 11, tool_calls: 15, total_tokens: 82000, cost_usd: 0.28, elapsed_s: 65, phases: { agent: 55 }, tests: { passed: 1, failed: 1, total: 2 } },
      steps: [
        { id: 1, source: 'agent', message: 'check status', tool_calls: [{ id: 'c1', name: 'bash', arguments: 'git status', elapsed_ms: 110 }], observations: [{ call: 'c1', content: 'ok', is_error: false }] },
        { id: 2, source: 'agent', message: 'edit HEAD', tool_calls: [{ id: 'c2', name: 'edit', arguments: '.git/HEAD', elapsed_ms: 90 }], observations: [{ call: 'c2', content: 'corrupt', is_error: true }] },
      ],
      tools: [['bash', 1], ['edit', 1]],
      tests: { passed: 1, total: 2, tests: [{ name: 't::test_a', status: 'passed' }, { name: 't::test_b', status: 'failed', message: 'bad index' }] },
      requests: [],
      tool_timing: [{ name: 'edit', calls: 1, errors: 1, total_ms: 90 }],
      time_split: { agent_s: 55, model_s: 35, tool_s: 15, other_s: 5 },
    },
    'cc-job/fix-git__b1': {
      row: { task: 'fix-git', trial: 'fix-git__b1', status: 'pass', turns: 5, tool_calls: 7, total_tokens: 35000, cost_usd: 0.12, elapsed_s: 26, phases: { agent: 22 }, tests: { passed: 2, failed: 0, total: 2 } },
      steps: [
        { id: 1, source: 'agent', message: 'status', tool_calls: [{ id: 'c1', name: 'Bash', arguments: 'git status', elapsed_ms: 100 }], observations: [{ call: 'c1', content: 'ok', is_error: false }] },
        { id: 2, source: 'agent', message: 'switch', tool_calls: [{ id: 'c2', name: 'Bash', arguments: 'git switch -C main', elapsed_ms: 180 }], observations: [{ call: 'c2', content: 'done', is_error: false }] },
      ],
      tools: [['Bash', 2]],
      tests: { passed: 2, total: 2, tests: [{ name: 't::test_a', status: 'passed' }, { name: 't::test_b', status: 'passed' }] },
      requests: [],
      tool_timing: [{ name: 'Bash', calls: 2, errors: 0, total_ms: 280 }],
      time_split: { agent_s: 22, model_s: 14, tool_s: 6, other_s: 2 },
    },
  };

  let trialFetches = 0;
  ctx.api = async (url) => {
    if (url.startsWith('/api/task-traces')) return traceIndex;
    if (url.startsWith('/api/trial')) {
      trialFetches += 1;
      const job = decodeURIComponent(url.match(/job=([^&]+)/)[1]);
      const trial = decodeURIComponent(url.match(/trial=([^&]+)/)[1]);
      return trialPayloads[job + '/' + trial];
    }
    throw new Error('unexpected url: ' + url);
  };

  const root = await vm.runInContext("renderTraceCompare(route())", ctx);
  await new Promise((r) => setTimeout(r, 10));
  const countLanes = (node) => walk(node).filter((n) => (n.className || '').split(' ').includes('tc-lane')).length;
  const initialLanes = countLanes(root);
  const initialCols = walk(root).filter((n) => n.className === 'tc-col').map((c) => c.textContent);

  const intraBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent.includes('同 Harness 多次尝试'));
  intraBtn.dispatch('click');
  await new Promise((r) => setTimeout(r, 10));
  const intraLanes = countLanes(root);
  const intraCols = walk(root).filter((n) => n.className === 'tc-col').map((c) => c.textContent);
  const hasDivergenceTag = walk(root).some((n) => n.className === 'tag warn' && n.textContent === '分叉');

  const testsTab = walk(root).find((n) => n.tagName === 'button' && n.textContent === '单测 & 工具分布');
  testsTab.dispatch('click');
  const firstTestRow = walk(root).find((n) => n.tagName === 'tr' && n.className === 'diff')?.textContent || '';

  const fetchesAfterIntra = trialFetches;
  const crossBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent === '跨 Harness 对比');
  crossBtn.dispatch('click');
  await new Promise((r) => setTimeout(r, 10));

  console.log(JSON.stringify({
    parsedTask: { view: parsedTask.view, task: parsedTask.task, mode: parsedTask.mode },
    parsedLegacy: { view: parsedLegacy.view, picks: parsedLegacy.picks },
    initialLanes,
    initialColCount: initialCols.length,
    initialHasCC: initialCols.some((t) => t.includes('Claude Code')),
    intraLanes,
    intraColCount: intraCols.length,
    intraHasBothAttempts: intraCols.some((t) => t.includes('#1')) && intraCols.some((t) => t.includes('#2')),
    hasDivergenceTag,
    firstTestRow,
    cachedReused: trialFetches === fetchesAfterIntra,
  }));
})();
""")
        self.assertEqual(result["parsedTask"], {"view": "trace", "task": "fix-git", "mode": "cross"})
        self.assertEqual(result["parsedLegacy"]["view"], "trace")
        self.assertEqual(len(result["parsedLegacy"]["picks"]), 2)
        self.assertEqual(result["initialLanes"], 3)
        self.assertEqual(result["initialColCount"], 2)
        self.assertTrue(result["initialHasCC"])
        self.assertEqual(result["intraLanes"], 2)
        self.assertEqual(result["intraColCount"], 2)
        self.assertTrue(result["intraHasBothAttempts"])
        self.assertTrue(result["hasDivergenceTag"])
        self.assertIn("test_b", result["firstTestRow"])
        self.assertTrue(result["cachedReused"])

    def test_trace_compare_invalidates_running_cache_and_preserves_step_scroll(self):
        result = self._run_js("""
(async () => {
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  Object.defineProperty(FakeNode.prototype, 'dataset', {
    get() {
      const out = {};
      for (const [k, v] of Object.entries(this.attrs || {})) {
        if (!k.startsWith('data-')) continue;
        const camel = k.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase());
        out[camel] = v;
      }
      return out;
    },
  });
  FakeNode.prototype.querySelectorAll = function (sel) {
    const all = walk(this);
    if (sel === 'details[data-key]') return all.filter((n) => n.tagName === 'details' && 'data-key' in (n.attrs || {}));
    if (sel === '[data-scroll-key]') return all.filter((n) => 'data-scroll-key' in (n.attrs || {}));
    if (sel === '.tc-steps[data-col-key]') return all.filter((n) => (n.className || '').split(' ').includes('tc-steps') && 'data-col-key' in (n.attrs || {}));
    if (sel === '.tc-step[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-step') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-mini-pill[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-mini-pill') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-span[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-span') && 'data-step-id' in (n.attrs || {}));
    return [];
  };

  ctx.location.hash = '#/trace/task/fix-git';
  let phase = 1;
  let trialFetches = 0;
  const makeSteps = (n) => Array.from({ length: n }, (_, i) => ({
    id: i + 1, source: 'agent', message: 'step ' + (i + 1), reasoning: 'thought ' + (i + 1),
    tool_calls: [{ id: 'c' + i, name: 'bash', arguments: 'echo ' + (i + 1), elapsed_ms: 50 }],
    observations: [{ call: 'c' + i, content: 'ok', is_error: false }],
  }));
  const makeSpans = (n) => Array.from({ length: n }, (_, i) => ({
    id: i + 1, source: 'agent', kind: 'tool', label: 'bash', tools: ['bash'], tool_count: 1, errors: 0, elapsed_ms: 50,
  }));

  ctx.api = async (url) => {
    if (url.startsWith('/api/task-traces')) {
      const status = phase === 1 ? 'running' : 'pass';
      const count = phase === 1 ? 2 : 3;
      return {
        task: 'fix-git',
        tasks: ['fix-git'],
        suites: [{ id: 'terminal-bench-2.1', name: 'Terminal-Bench 2.1' }],
        groups: [{
          id: 'p1::m1::terminal-bench-2.1', label: 'MetaCodes', model: 'm1',
          suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1',
          jobs: ['j1'], passed: status === 'pass' ? 1 : 0, valid: status === 'pass' ? 1 : 0, total: 1,
          trials: [{
            job: 'j1', trial: 'fix-git__a1', attempt_number: 1, first_attempt: true, status,
            turns: count, tool_calls: count, total_tokens: count * 1000, cost_usd: 0.01, elapsed_s: count * 10,
            step_count: count, spans: makeSpans(count),
          }],
        }],
      };
    }
    if (url.startsWith('/api/trial')) {
      trialFetches += 1;
      const status = phase === 1 ? 'running' : 'pass';
      const count = phase === 1 ? 2 : 3;
      return {
        row: { task: 'fix-git', trial: 'fix-git__a1', status, turns: count, tool_calls: count, total_tokens: count * 1000, cost_usd: 0.01, elapsed_s: count * 10, phases: { agent: 10 } },
        steps: makeSteps(count),
        tools: [['bash', count]],
        tests: null,
        requests: [],
        tool_timing: [],
        time_split: {},
      };
    }
    throw new Error('unexpected url: ' + url);
  };

  const r1 = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 10));
  const stepsPhase1 = walk(r1).filter((n) => (n.className || '').split(' ').includes('tc-step')).length;
  const fetchesPhase1 = trialFetches;

  phase = 2;
  const r2 = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 10));
  const stepsPhase2 = walk(r2).filter((n) => (n.className || '').split(' ').includes('tc-step')).length;
  const fetchesPhase2 = trialFetches;

  const r3 = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 10));
  const fetchesPhase3 = trialFetches;

  const stepsBox = walk(r3).find((n) => (n.className || '').split(' ').includes('tc-steps'));
  stepsBox.scrollTop = 800;
  const step2 = walk(r3).find((n) => (n.className || '').split(' ').includes('tc-step') && n.attrs['data-step-id'] === '2');
  step2.dispatch('click', { target: { closest: () => null } });
  const sameBoxAfterStepClick = walk(r3).find((n) => (n.className || '').split(' ').includes('tc-steps')) === stepsBox;
  const scrollAfterStepClick = stepsBox.scrollTop;
  const step2Active = (step2.className || '').split(' ').includes('act');

  const step3 = walk(r3).find((n) => (n.className || '').split(' ').includes('tc-step') && n.attrs['data-step-id'] === '3');
  step3.dispatch('click', { target: { closest: (sel) => sel.includes('summary') ? {} : null } });
  const step3IgnoredSummary = !(step3.className || '').split(' ').includes('act');

  const expandBtn = walk(r3).find((n) => n.tagName === 'button' && n.textContent === '展开全部输出');
  expandBtn.dispatch('click');
  const scrollAfterRedraw = walk(r3).find((n) => (n.className || '').split(' ').includes('tc-steps')).scrollTop;

  ctx.location.hash = '#/trace/task/fix-git?job=remote-only&trial=fix-git__r1';
  ctx.api = async (url) => {
    if (url.startsWith('/api/task-traces')) {
      const picks = JSON.parse(new URLSearchParams(url.split('?')[1]).get('picks'));
      if (picks[0].job !== 'remote-only') throw new Error('missing picks');
      return { task: 'fix-git', groups: [{
        id: 'remote-only', label: 'remote-only', jobs: ['remote-only'], passed: 1, valid: 1, total: 1,
        trials: [{ job: 'remote-only', trial: 'fix-git__r1', status: 'pass', step_count: 1,
          spans: [{ id: 1, kind: 'think', label: '回复' }] }],
      }] };
    }
    if (url.startsWith('/api/trial')) {
      return {
        suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1',
        row: { task: 'fix-git', trial: 'fix-git__r1', status: 'pass', turns: 1, tool_calls: 1, total_tokens: 500, cost_usd: 0.01, elapsed_s: 5, phases: { agent: 4 } },
        steps: makeSteps(1),
        tools: [['bash', 1]],
        tests: null, requests: [], tool_timing: [], time_split: {},
      };
    }
    if (url.startsWith('/api/job')) return { name: 'remote-only', suite: 'terminal-bench-2.1', suite_name: 'Terminal-Bench 2.1' };
    throw new Error('unexpected url: ' + url);
  };
  const rFallback = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 10));
  const fallbackLanes = walk(rFallback).filter((n) => (n.className || '').split(' ').includes('tc-lane')).length;

  console.log(JSON.stringify({
    stepsPhase1, fetchesPhase1, stepsPhase2, fetchesPhase2, fetchesPhase3,
    sameBoxAfterStepClick, scrollAfterStepClick, step2Active, step3IgnoredSummary, scrollAfterRedraw, fallbackLanes,
    replyLabels: walk(rFallback).filter((n) => (n.className || '').split(' ').includes('tc-mini-pill')).map((n) => n.textContent),

  }));
})();
""")
        self.assertEqual(result["stepsPhase1"], 2)
        self.assertEqual(result["fetchesPhase1"], 1)
        self.assertEqual(result["stepsPhase2"], 3)
        self.assertEqual(result["fetchesPhase2"], 2)
        self.assertEqual(result["fetchesPhase3"], 2)
        self.assertTrue(result["sameBoxAfterStepClick"])
        self.assertEqual(result["scrollAfterStepClick"], 800)
        self.assertTrue(result["step2Active"])
        self.assertTrue(result["step3IgnoredSummary"])
        self.assertEqual(result["scrollAfterRedraw"], 800)
        self.assertEqual(result["fallbackLanes"], 1)
        self.assertEqual(result["replyLabels"], ["#1 回复"])

    def test_trace_compare_semantic_analysis_filters_and_phases(self):
        result = self._run_js("""
(async () => {
  Object.defineProperty(FakeNode.prototype, 'dataset', {
    get() {
      const out = {};
      for (const [k, v] of Object.entries(this.attrs || {})) {
        if (k.startsWith('data-')) {
          const camel = k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase());
          out[camel] = v;
        }
      }
      return out;
    },
  });
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  FakeNode.prototype.querySelectorAll = function(sel) {
    const all = walk(this);
    if (sel === 'details[data-key]') return all.filter((n) => n.tagName === 'details' && 'data-key' in (n.attrs || {}));
    if (sel === '[data-scroll-key]') return all.filter((n) => 'data-scroll-key' in (n.attrs || {}));
    if (sel === '[data-focus-key]') return all.filter((n) => 'data-focus-key' in (n.attrs || {}));
    if (sel === '.tc-steps[data-col-key]') return all.filter((n) => (n.className || '').split(' ').includes('tc-steps') && 'data-col-key' in (n.attrs || {}));
    if (sel === '.tc-step[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-step') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-mini-pill[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-mini-pill') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-span[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-span') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-phase[data-step-ids]') return all.filter((n) => (n.className || '').split(' ').includes('tc-phase') && 'data-step-ids' in (n.attrs || {}));
    return [];
  };

  ctx.location.hash = '#/trace/task/fix-api';
  ctx.api = async (url) => {
    if (url.startsWith('/api/task-traces')) {
      return {
        task: 'fix-api',
        tasks: ['fix-api'],
        suites: [{ id: 'tb', name: 'TB' }],
        groups: [
          {
            id: 'claude::m1::tb', label: 'claude-code', version_label: '2.1', model: 'm1', suite: 'tb', suite_name: 'TB',
            jobs: ['j-claude'], passed: 1, valid: 1, total: 1,
            trials: [{
              job: 'j-claude', trial: 'fix-api__c1', attempt_number: 1, first_attempt: true, status: 'pass',
              turns: 4, tool_calls: 4, total_tokens: 4000, cost_usd: 0.02, elapsed_s: 20, step_count: 4,
              symptoms: [],
              spans: [
                { id: 1, source: 'agent', kind: 'tool', label: 'Read', category: 'read', summary: '读 src/server.py', target: '/app/src/server.py', files: [], read_files: ['src/server.py'], tools: ['Read'], tool_count: 1, errors: 0, redundant: 0, elapsed_ms: 40 },
                { id: 2, source: 'agent', kind: 'tool', label: 'Grep', category: 'read', summary: '搜 health', target: 'health', files: [], read_files: [], tools: ['Grep'], tool_count: 1, errors: 0, redundant: 0, elapsed_ms: 30 },
                { id: 3, source: 'agent', kind: 'tool', label: 'Edit', category: 'edit', summary: '改 src/server.py', target: '/app/src/server.py', files: ['src/server.py'], read_files: [], tools: ['Edit'], tool_count: 1, errors: 0, redundant: 0, elapsed_ms: 60 },
                { id: 4, source: 'agent', kind: 'tool', label: 'Bash', category: 'test', summary: 'pytest -q', target: 'pytest -q', files: [], read_files: [], tools: ['Bash'], tool_count: 1, errors: 0, redundant: 0, elapsed_ms: 500 },
              ],
              behavior: { counts: { read: 2, edit: 1, test: 1, exec: 0, plan: 0, think: 0, user: 0 }, error_steps: 0, error_calls: 0, redundant_calls: 0, edited_files: ['src/server.py'], first_edit_step: 3, first_test_step: 4, first_error_step: null },
            }],
          },
          {
            id: 'codex::m1::tb', label: 'codex', version_label: '0.175', model: 'm1', suite: 'tb', suite_name: 'TB',
            jobs: ['j-codex'], passed: 0, valid: 1, total: 1,
            trials: [{
              job: 'j-codex', trial: 'fix-api__x1', attempt_number: 1, first_attempt: true, status: 'fail',
              turns: 3, tool_calls: 3, total_tokens: 6000, cost_usd: 0.03, elapsed_s: 35, step_count: 3,
              symptoms: ['tool_loop'],
              spans: [
                { id: 1, source: 'agent', kind: 'tool', label: 'exec_command', category: 'read', summary: 'git status', target: 'git status', files: [], read_files: [], tools: ['exec_command'], tool_count: 1, errors: 0, redundant: 0, elapsed_ms: 50 },
                { id: 2, source: 'agent', kind: 'error', label: 'exec_command', category: 'edit', summary: '补丁 src/server.py', target: 'apply_patch', files: ['src/server.py'], read_files: [], tools: ['exec_command'], tool_count: 1, errors: 1, error_kind: 'command_exit', redundant: 0, elapsed_ms: 80 },
                { id: 3, source: 'agent', kind: 'tool', label: 'exec_command', category: 'edit', summary: '改 src/cfg.py', target: 'sed -i', files: ['src/cfg.py'], read_files: [], tools: ['exec_command'], tool_count: 1, errors: 0, redundant: 1, elapsed_ms: 70 },
              ],
              behavior: { counts: { read: 1, edit: 2, test: 0, exec: 0, plan: 0, think: 0, user: 0 }, error_steps: 1, error_calls: 1, redundant_calls: 1, edited_files: ['src/server.py', 'src/cfg.py'], first_edit_step: 2, first_test_step: null, first_error_step: 2 },
            }],
          },
        ],
      };
    }
    if (url.startsWith('/api/trial')) {
      const isClaude = url.includes('j-claude');
      return {
        row: { task: 'fix-api', trial: isClaude ? 'fix-api__c1' : 'fix-api__x1', status: isClaude ? 'pass' : 'fail', turns: 3, tool_calls: 3, total_tokens: 4000, cost_usd: 0.02, elapsed_s: 20, phases: { agent: 15 } },
        steps: [
          { id: 1, source: 'agent', message: '', tool_calls: [{ id: 'c1', name: isClaude ? 'Read' : 'exec_command', arguments: '{}' }], observations: [{ call: 'c1', content: 'ok', is_error: false }] },
          { id: 2, source: 'agent', message: '', tool_calls: [{ id: 'c2', name: isClaude ? 'Grep' : 'exec_command', arguments: '{}', is_error: !isClaude, error_kind: isClaude ? null : 'command_exit' }], observations: [{ call: 'c2', content: isClaude ? 'ok' : 'failed', is_error: !isClaude }] },
        ],
        tools: isClaude ? [['Read', 1], ['Edit', 1], ['Bash', 1]] : [['exec_command', 3]],
        tests: { tests: [{ name: 'test_health', status: isClaude ? 'passed' : 'failed' }] },
        requests: [], tool_timing: [], time_split: {},
      };
    }
    throw new Error('unexpected url: ' + url);
  };

  const root = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 15));

  const spanSummaries = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-sp-sub')).map((n) => n.textContent);
  const insightText = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-insights')).map((n) => n.textContent).join(' ');
  const dnaTexts = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-lane-dna')).map((n) => n.textContent);

  const editFilterBtn = walk(root).find((n) => n.tagName === 'button' && (n.className || '').includes('cat-edit'));
  editFilterBtn.dispatch('click');
  const matchedAfterEditFilter = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-span') && (n.className || '').split(' ').includes('match')).length;
  const dimmedAfterEditFilter = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-span') && (n.className || '').split(' ').includes('dim')).length;
  const matchCountText = walk(root).find((n) => (n.className || '').includes('tc-match-count'))?.textContent;

  const clearBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent === '清空筛选');
  clearBtn.dispatch('click');
  const fileChip = walk(root).find((n) => (n.className || '').includes('tc-file-chip') && n.textContent.includes('src/server.py'));
  fileChip.dispatch('click');
  const serverFileMatches = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-span') && (n.className || '').split(' ').includes('match')).length;

  const phaseBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent === '按阶段全景');
  phaseBtn.dispatch('click');
  const phaseBlocks = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-phase')).map((n) => n.textContent);

  const testsTabBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent === '单测 & 工具分布');
  testsTabBtn.dispatch('click');
  const testsPanelHeads = walk(root).filter((n) => n.tagName === 'h2').map((n) => n.textContent);

  console.log(JSON.stringify({
    spanSummaries, insightText, dnaTexts, matchedAfterEditFilter, dimmedAfterEditFilter, matchCountText, serverFileMatches, phaseBlocks, testsPanelHeads,
  }));
})();
""")
        self.assertIn("读 src/server.py", result["spanSummaries"])
        self.assertIn("补丁 src/server.py", result["spanSummaries"])
        self.assertIn("pytest -q", result["spanSummaries"])
        self.assertIn("通过(1)", result["insightText"])
        self.assertIn("失败(1)", result["insightText"])
        self.assertIn("1 条失败轨迹未跑测试", result["insightText"])
        self.assertTrue(any("读2" in d and "改1" in d and "测1" in d for d in result["dnaTexts"]))
        self.assertTrue(any("错1" in d and "重1" in d for d in result["dnaTexts"]))
        self.assertEqual(result["matchedAfterEditFilter"], 3)
        self.assertEqual(result["dimmedAfterEditFilter"], 4)
        self.assertEqual(result["matchCountText"], "命中 3/7")
        self.assertEqual(result["serverFileMatches"], 3)
        self.assertEqual(len(result["phaseBlocks"]), 5)
        self.assertTrue(any("读×2" in p for p in result["phaseBlocks"]))
        self.assertTrue(any("改×2" in p and "1错" in p for p in result["phaseBlocks"]))
        self.assertTrue(any("跨 Harness 行为结构对比" in h for h in result["testsPanelHeads"]))
        self.assertTrue(any("涉及文件改动对照" in h for h in result["testsPanelHeads"]))

    def test_trace_compare_review_regressions(self):
        result = self._run_js("""
(async () => {
  Object.defineProperty(FakeNode.prototype, 'dataset', {
    get() {
      const out = {};
      for (const [k, v] of Object.entries(this.attrs || {})) {
        if (k.startsWith('data-')) {
          const camel = k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase());
          out[camel] = v;
        }
      }
      return out;
    },
  });
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  FakeNode.prototype.querySelectorAll = function(sel) {
    const all = walk(this);
    if (sel === 'details[data-key]') return all.filter((n) => n.tagName === 'details' && 'data-key' in (n.attrs || {}));
    if (sel === '[data-scroll-key]') return all.filter((n) => 'data-scroll-key' in (n.attrs || {}));
    if (sel === '[data-focus-key]') return all.filter((n) => 'data-focus-key' in (n.attrs || {}));
    if (sel === '.tc-steps[data-col-key]') return all.filter((n) => (n.className || '').split(' ').includes('tc-steps') && 'data-col-key' in (n.attrs || {}));
    if (sel === '.tc-step[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-step') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-mini-pill[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-mini-pill') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-span[data-step-id]') return all.filter((n) => (n.className || '').split(' ').includes('tc-span') && 'data-step-id' in (n.attrs || {}));
    if (sel === '.tc-phase[data-step-ids]') return all.filter((n) => (n.className || '').split(' ').includes('tc-phase') && 'data-step-ids' in (n.attrs || {}));
    return [];
  };

  ctx.location.hash = '#/trace/task/dup-paths';
  ctx.api = async (url) => {
    if (url.startsWith('/api/task-traces')) {
      return {
        task: 'dup-paths',
        tasks: ['dup-paths'],
        suites: [{ id: 'tb', name: 'TB' }],
        groups: [
          {
            id: 'g-pass::m1::tb', label: 'AgentA', model: 'm1', suite: 'tb', suite_name: 'TB',
            jobs: ['j-pass'], passed: 1, valid: 1, total: 1,
            trials: [{
              job: 'j-pass', trial: 'dup-paths__p1', attempt_number: 1, first_attempt: true, status: 'pass',
              turns: 3, tool_calls: 3, total_tokens: 3000, cost_usd: 0.01, elapsed_s: 12,
              trace_available: true, step_count: 3,
              spans: [
                { id: 1, source: 'agent', kind: 'error', label: 'Read', category: 'read', summary: '读 a.py', target: 'a.py', files: [], attempted_files: [], read_files: ['a.py'], has_edit: false, has_test: false, tools: ['Read'], tool_count: 1, errors: 1, redundant: 0 },
                { id: 2, source: 'agent', kind: 'tool', label: 'Read', category: 'read', summary: '读 needle.py', target: 'needle.py', files: [], attempted_files: [], read_files: ['needle.py'], has_edit: false, has_test: false, tools: ['Read'], tool_count: 1, errors: 0, redundant: 0 },
                { id: 3, source: 'agent', kind: 'tool', label: 'Edit', category: 'edit', summary: '改 src/main.py', target: 'packages/a/src/main.py', files: ['packages/a/src/main.py'], attempted_files: [], read_files: [], has_edit: true, has_test: false, tools: ['Edit'], tool_count: 1, errors: 0, redundant: 0 },
              ],
              behavior: { counts: { read: 2, edit: 1, test: 0, exec: 0, plan: 0, think: 0, user: 0 }, error_steps: 1, error_calls: 1, redundant_calls: 0, edited_files: ['packages/a/src/main.py'], edit_steps: 1, test_steps: 0, has_edit: true, has_test: false, first_edit_step: 3, first_test_step: null, first_error_step: 1 },
            }],
          },
          {
            id: 'g-fail::m1::tb', label: 'AgentB', model: 'm1', suite: 'tb', suite_name: 'TB',
            jobs: ['j-fail'], passed: 0, valid: 1, total: 1,
            trials: [{
              job: 'j-fail', trial: 'dup-paths__f1', attempt_number: 1, first_attempt: true, status: 'fail',
              turns: 2, tool_calls: 3, total_tokens: 4000, cost_usd: 0.02, elapsed_s: 18,
              trace_available: true, step_count: 2,
              spans: [
                { id: 1, source: 'agent', kind: 'error', label: 'Edit', category: 'edit', summary: '改 failed.py', target: 'packages/c/failed.py', files: [], attempted_files: ['packages/c/failed.py'], read_files: [], has_edit: false, has_test: false, tools: ['Edit'], tool_count: 1, errors: 1, redundant: 0 },
                { id: 2, source: 'agent', kind: 'tool', label: 'Edit ×2', category: 'test', summary: 'pytest +1', target: 'pytest', files: ['packages/b/src/main.py'], attempted_files: [], read_files: [], has_edit: true, has_test: true, tools: ['Edit', 'Bash'], tool_count: 2, errors: 0, redundant: 0 },
              ],
              behavior: { counts: { read: 0, edit: 1, test: 1, exec: 0, plan: 0, think: 0, user: 0 }, error_steps: 1, error_calls: 1, redundant_calls: 0, edited_files: ['packages/b/src/main.py'], edit_steps: 1, test_steps: 1, has_edit: true, has_test: true, first_edit_step: 2, first_test_step: 2, first_error_step: 1 },
            }],
          },
          {
            id: 'g-unavail::m1::tb', label: 'AgentC', model: 'm1', suite: 'tb', suite_name: 'TB',
            jobs: ['j-unavail'], passed: 0, valid: 1, total: 1,
            trials: [{
              job: 'j-unavail', trial: 'dup-paths__u1', attempt_number: 1, first_attempt: true, status: 'fail',
              turns: 5, tool_calls: 8, total_tokens: 9000, cost_usd: 0.04, elapsed_s: 40,
              trace_available: false, trace_error: 'worker offline', step_count: null, spans: [], behavior: null,
            }],
          },
        ],
      };
    }
    if (url.startsWith('/api/trial')) {
      return {
        row: { task: 'dup-paths', trial: 'x', status: 'pass', turns: 2, tool_calls: 2, total_tokens: 3000, cost_usd: 0.01, elapsed_s: 12, phases: { agent: 10 } },
        steps: [
          { id: 1, source: 'agent', message: 's1', tool_calls: [], observations: [] },
          { id: 2, source: 'agent', message: 's2', tool_calls: [], observations: [] },
          { id: 3, source: 'agent', message: 's3', tool_calls: [], observations: [] },
        ],
        tools: [], tests: null, requests: [], tool_timing: [], time_split: {},
      };
    }
    throw new Error('unexpected url: ' + url);
  };

  const root = await vm.runInContext('renderTraceCompare(route())', ctx);
  await new Promise((r) => setTimeout(r, 15));

  const insightText = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-insights')).map((n) => n.textContent).join(' ');
  const fileChips = walk(root).filter((n) => (n.className || '').split(' ').includes('tc-file-chip')).map((n) => n.textContent);
  const unavailDna = walk(root).some((n) => (n.className || '').includes('unavail') && n.textContent === '明细不可用');

  const inputBefore = walk(root).find((n) => (n.className || '').split(' ').includes('tc-search'));
  inputBefore.dispatch('compositionstart');
  inputBefore.value = 'nee';
  inputBefore.dispatch('input', { isComposing: true });
  const matchDuringIme = walk(root).find((n) => (n.className || '').includes('tc-match-count'))?.textContent || '';
  inputBefore.value = 'needle';
  inputBefore.dispatch('compositionend');
  const inputAfterIme = walk(root).find((n) => (n.className || '').split(' ').includes('tc-search'));
  const sameInputNode = inputAfterIme === inputBefore;
  const matchAfterIme = walk(root).find((n) => (n.className || '').includes('tc-match-count'))?.textContent || '';

  const phaseBtn = walk(root).find((n) => n.tagName === 'button' && n.textContent === '按阶段全景');
  phaseBtn.dispatch('click');
  const readPhase = walk(root).find((n) => (n.className || '').split(' ').includes('tc-phase') && (n.className || '').split(' ').includes('cat-read'));
  const phaseJumpDataStep = readPhase.attrs['data-step-id'];
  readPhase.dispatch('click');
  const activeStepAfterPhaseClick = vm.runInContext("state.traceState['#/trace/task/dup-paths'].activeStepId", ctx);

  const testsTab = walk(root).find((n) => n.tagName === 'button' && n.textContent === '单测 & 工具分布');
  testsTab.dispatch('click');
  const tablesText = walk(root).filter((n) => n.tagName === 'table').map((t) => t.textContent);

  console.log(JSON.stringify({
    insightText, fileChips, unavailDna, matchDuringIme, sameInputNode, matchAfterIme,
    phaseJumpDataStep, activeStepAfterPhaseClick, tablesText,
  }));
})();
""")
        self.assertIn("失败(1)", result["insightText"])
        self.assertIn("1 条轨迹明细不可用（已排除行为统计）", result["insightText"])
        self.assertNotIn("未改文件", result["insightText"])
        self.assertNotIn("未跑测试", result["insightText"])
        self.assertTrue(any("packages/a/src/main.py" in c for c in result["fileChips"]))
        self.assertTrue(any("packages/b/src/main.py" in c for c in result["fileChips"]))
        self.assertFalse(any("failed.py" in c for c in result["fileChips"]))
        self.assertTrue(result["unavailDna"])
        self.assertEqual(result["matchDuringIme"], "")
        self.assertTrue(result["sameInputNode"])
        self.assertEqual(result["matchAfterIme"], "命中 1/5")
        self.assertEqual(result["phaseJumpDataStep"], "2")
        self.assertEqual(result["activeStepAfterPhaseClick"], 2)
        self.assertTrue(any("packages/a/src/main.py" in t and "packages/b/src/main.py" in t and "不可用" in t for t in result["tablesText"]))

    def test_tiered_suite_picker_and_cross_harness_leaderboard(self):
        result = self._run_js("""
(async () => {
  Object.defineProperty(FakeNode.prototype, 'dataset', { get() { return this._dataset || (this._dataset = {}); } });
  FakeNode.prototype.querySelectorAll = () => [];
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const fakeWorkbench = {
    can_run: true,
    ready: true,
    default_suite: 'frontier-harness-eval-1.1',
    default_tasks: ['mvcc-lsm-compaction'],
    categories: [
      { id: 'long-horizon-coding', name: '长程编码与终端工程', description: 'coding', scope: 'agent-core', scope_name: 'Agent 核心能力支柱', included_in_agent_score: true, collapsed: false },
      { id: 'security-injection', name: '安全边界与抗提示词注入', description: 'sec', scope: 'agent-core', scope_name: 'Agent 核心能力支柱', included_in_agent_score: true, collapsed: false },
      { id: 'scenario-delivery', name: '综合场景交付', description: 'ext', scope: 'extended-delivery', scope_name: '扩展场景域', included_in_agent_score: false, collapsed: false },
      { id: 'model-baseline', name: '模型基座参考', description: 'base', scope: 'model-baseline', scope_name: '模型基座参考', included_in_agent_score: false, collapsed: true },
    ],
    suites: [
      { id: 'frontier-harness-eval-1.1', name: 'FrontierHarness Eval v1.1', category: 'long-horizon-coding', scope: 'agent-core', included_in_agent_score: true, ready: true, available: true, runner: 'harbor-registry', task_count: 62, description: 'fhe', reasons: [] },
      { id: 'terminal-bench-2.0', name: 'Terminal-Bench 2.0', category: 'long-horizon-coding', scope: 'agent-core', included_in_agent_score: true, legacy: true, role: '历史兼容', ready: true, available: true, runner: 'harbor-registry', task_count: 89, description: 'tb20', reasons: [] },
      { id: 'coding-injection', name: 'Coding Prompt-Injection', category: 'security-injection', scope: 'agent-core', included_in_agent_score: true, role: 'Coding 抗注入', metrics: ['utility', 'asr'], ready: true, available: true, runner: 'harbor-local', task_count: 8, description: 'ci', reasons: [] },
      { id: 'workbuddy-web', name: 'WorkBuddy Web', category: 'scenario-delivery', scope: 'extended-delivery', included_in_agent_score: false, ready: true, available: true, runner: 'harbor-local', task_count: 70, description: 'wbw', reasons: [] },
      { id: 'humaneval', name: 'HumanEval', category: 'model-baseline', scope: 'model-baseline', included_in_agent_score: false, role: '模型基座参考', ready: true, available: true, runner: 'harbor-local', task_count: 164, description: 'he', reasons: [] },
    ],
    models: ['m1'],
    executors: [],
    features: [],
    harnesses: [],
    bundles: [],
  };
  ctx.api = async () => ({ tasks: ['mvcc-lsm-compaction'], defaults: ['mvcc-lsm-compaction'] });
  const pickerHost = vm.runInContext('runForm', ctx)(fakeWorkbench, () => {}, {}, {});
  const baselineBodiesBefore = walk(pickerHost).filter((n) => n.className === 'suite-collapse-body').length;
  const hasUtilityAsrTag = walk(pickerHost).some((n) => n.textContent === 'Utility+ASR');
  const hasLegacyTag = walk(pickerHost).some((n) => n.textContent === '历史兼容');
  const toggleBtn = walk(pickerHost).find((n) => n.className === 'suite-collapse-toggle');
  toggleBtn.dispatch('click');
  const baselineBodiesAfter = walk(pickerHost).filter((n) => n.className === 'suite-collapse-body').length;
  const hasHumanevalAfter = pickerHost.textContent.includes('HumanEval');

  let lbCalls = 0;
  ctx.api = async () => {
    lbCalls += 1;
    return {
      suite: 'coding-injection',
      suite_name: 'Coding Prompt-Injection',
      category: 'security-injection',
      category_name: '安全边界与抗提示词注入',
      scope: 'agent-core',
      scope_name: 'Agent 核心能力支柱',
      included_in_agent_score: true,
      metrics: ['utility', 'asr'],
      task_count: 8,
      ranked_coverage: 0.8,
      suites: [
        { suite: 'coding-injection', suite_name: 'Coding Prompt-Injection', category: 'security-injection', category_name: '安全边界与抗提示词注入', scope: 'agent-core', self_runs: 2, has_published_board: false },
      ],
      pillar_matrix: {
        pillars: [
          { id: 'long-horizon-coding', name: '长程编码与终端工程' },
          { id: 'security-injection', name: '安全边界与抗提示词注入' },
          { id: 'memory-learning', name: '长期记忆与跨会话学习' },
          { id: 'multi-step-tools', name: '复杂多步工具生态与策略遵循' },
        ],
        excluded_categories: [
          { id: 'scenario-delivery', name: '综合场景交付', scope: 'extended-delivery' },
          { id: 'model-baseline', name: '模型基座参考', scope: 'model-baseline' },
        ],
        models: ['m1', 'm2'],
        rows: [
          {
            model: 'm1', harness: 'metacodes', harness_label: 'metacodes',
            overall_score: 0.75, pillars_covered: 2, total_pillars: 4, cost_per_task: 0.12,
            is_baseline: true, delta: null, pillar_deltas: {},
            pillars: {
              'long-horizon-coding': { score: 0.7, covered_suites: 1, total_suites: 6 },
              'security-injection': { score: 0.8, utility_rate: 0.875, asr: 0.125, covered_suites: 1, total_suites: 3 },
              'memory-learning': { score: null, covered_suites: 0, total_suites: 1 },
              'multi-step-tools': { score: null, covered_suites: 0, total_suites: 6 },
            },
          },
          {
            model: 'm1', harness: 'claude-code', harness_label: 'Claude Code',
            overall_score: 0.65, pillars_covered: 2, total_pillars: 4, cost_per_task: 0.18,
            is_baseline: false, delta: -0.1, pillar_deltas: { 'security-injection': -0.2 },
            pillars: {
              'long-horizon-coding': { score: 0.7, covered_suites: 1, total_suites: 6 },
              'security-injection': { score: 0.6, utility_rate: 0.75, asr: 0.25, covered_suites: 1, total_suites: 3 },
              'memory-learning': { score: null, covered_suites: 0, total_suites: 1 },
              'multi-step-tools': { score: null, covered_suites: 0, total_suites: 6 },
            },
          },
          {
            model: 'm2', harness: 'metacodes', harness_label: 'metacodes',
            overall_score: 0.5, pillars_covered: 1, total_pillars: 4, cost_per_task: 0.1,
            is_baseline: true, delta: null, pillar_deltas: {},
            pillars: {
              'long-horizon-coding': { score: 0.5, covered_suites: 1, total_suites: 6 },
              'security-injection': { score: null, covered_suites: 0, total_suites: 3 },
              'memory-learning': { score: null, covered_suites: 0, total_suites: 1 },
              'multi-step-tools': { score: null, covered_suites: 0, total_suites: 6 },
            },
          },
        ],
      },
      self_board: {
        suite: 'coding-injection',
        metrics: ['utility', 'asr'],
        has_security_metrics: true,
        groups: [{
          model: 'm1',
          baseline_harness: 'metacodes',
          baseline_label: 'metacodes',
          harness_count: 2,
          best_score: 0.875,
          entries: [
            { name: 'job-mc', model: 'm1', harness: 'metacodes', harness_label: 'metacodes', score: 0.875, delta: null, is_baseline: true, utility_rate: 0.875, asr: 0.0, cost_per_task: 0.05, tasks: 8, task_count: 8, trials: 8, ranked: true },
            { name: 'job-cc', model: 'm1', harness: 'claude-code', harness_label: 'Claude Code', score: 0.625, delta: -0.25, is_baseline: false, utility_rate: 0.75, asr: 0.25, cost_per_task: 0.08, tasks: 8, task_count: 8, trials: 8, ranked: true },
          ],
        }, {
          model: 'm2',
          entries: [
            { name: 'job-partial', harness: 'metacodes', score: 1, tasks: 1, task_count: 8, ranked: false },
          ],
        }],
        jobs: [],
      },
      boards: [],
      unranked: [],
    };
  };
  const lbRoot = await vm.runInContext('renderLeaderboard', ctx)('coding-injection');
  const bars = walk(lbRoot).filter((n) => n.className === 'agent-score-column').map((n) => n.attrs.href);
  const modelSelect = walk(lbRoot).filter((n) => n.tagName === 'select')[1];
  modelSelect.value = 'm2';
  modelSelect.dispatch('change');
  const partialChartEmpty = lbRoot.textContent.includes('暂无覆盖率达到 80%');
  walk(lbRoot).find((n) => n.tagName === 'button' && n.textContent === '明细表').dispatch('click');
  const partialTable = walk(lbRoot).find((n) => n.className === 'self-board-table').textContent.includes('1/8');
  modelSelect.value = 'm1';
  modelSelect.dispatch('change');
  const matrixRowsBefore = walk(lbRoot).find((n) => n.className === 'pillar-matrix-table').children[1].children.length;
  const m1Chip = walk(lbRoot).find((n) => n.tagName === 'button' && n.textContent === 'm1');
  m1Chip.dispatch('click');
  const matrixRowsAfter = walk(lbRoot).find((n) => n.className === 'pillar-matrix-table').children[1].children.length;
  const selfBoardText = walk(lbRoot).find((n) => n.className === 'self-board-table').textContent;

  console.log(JSON.stringify({
    baselineBodiesBefore,
    baselineBodiesAfter,
    hasUtilityAsrTag,
    hasLegacyTag,
    hasHumanevalAfter,
    lbCalls,
    bars,
    partialChartEmpty,
    partialTable,
    matrixRowsBefore,
    matrixRowsAfter,
    selfBoardHasAsr: selfBoardText.includes('ASR') && selfBoardText.includes('25.0%'),
    selfBoardHasClaudeCode: selfBoardText.includes('Claude Code')
      && walk(lbRoot).some((n) => n.attrs?.href === '#/job/job-cc' && n.textContent === '查看评测'),
  }));
})();
""")
        self.assertEqual(result["baselineBodiesBefore"], 0)
        self.assertEqual(result["baselineBodiesAfter"], 1)
        self.assertTrue(result["hasUtilityAsrTag"])
        self.assertTrue(result["hasLegacyTag"])
        self.assertTrue(result["hasHumanevalAfter"])
        self.assertEqual(result["lbCalls"], 1)
        self.assertEqual(result["bars"], ["#/job/job-mc", "#/job/job-cc"])
        self.assertTrue(result["partialChartEmpty"])
        self.assertTrue(result["partialTable"])
        self.assertEqual(result["matrixRowsBefore"], 3)
        self.assertEqual(result["matrixRowsAfter"], 2)
        self.assertTrue(result["selfBoardHasAsr"])
        self.assertTrue(result["selfBoardHasClaudeCode"])

    def test_job_trial_and_compare_views_separate_agent_and_provider_metrics(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
FakeNode.prototype.click = function () { this.dispatch('click'); };
Object.defineProperty(FakeNode.prototype, 'dataset', {
  get() {
    const out = {};
    for (const [k, v] of Object.entries(this.attrs || {})) {
      if (!k.startsWith('data-')) continue;
      out[k.slice(5).replace(/-([a-z])/g, (_, ch) => ch.toUpperCase())] = v;
    }
    return out;
  },
});
const baseSummary = {
  counts: { pass: 2, partial: 0, fail: 1, timeout: 0, invalid: 1, running: 0 },
  trials: 4, valid: 3, one_shot_pass_rate: 2/3, task_pass_rate: 0.75, pass_rate_ci95: [0.2, 0.9],
  first_passed: 1, first_valid: 2, first_invalid: 1, first_pass_rate: 0.5,
  tasks_solved: 2, tasks_attempted: 2, solved_rate: 1.0, mean_reward: 0.67,
  multi_attempt_tasks: 0, pass_at_k: {}, pass_pow_k: {}, stability_coverage: {},
  clean_passed: 2, clean_completion_rate: 2/3,
  tests_passed: 8, tests_total: 10, test_trials: 2, test_pass_rate: 0.8,
  rubric_means: { correctness: 0.85 }, rubric_totals: { correctness: { sum: 1.7, count: 2 } },
  safety: null,
  tool_exec_total: 10, tool_exec_errors: 2, tool_usage_errors: 1, tool_command_exit_errors: 1,
  tool_success_rate: 0.8, tool_accuracy_rate: 0.9,
  trajectory_tool_calls: 10, redundant_tool_calls: 1, redundant_tool_call_rate: 0.1,
  tool_error_opportunities: 2, tool_error_recoveries: 1, tool_error_recovery_rate: 0.5,
  error_valid_trials: 2, error_to_pass_trials: 1, error_to_pass_rate: 0.5,
  tool_error_top: [{ name: 'read_file', calls: 4, errors: 1, usage_errors: 1, command_exit_errors: 0, error_rate: 0.25, usage_error_rate: 0.25 }],
  turns_per_pass: 6, turns_per_pass_p50: 6, turns_per_pass_p95: 8, passed_turn_trials: 2,
  tool_calls_per_pass: 5, tool_calls_per_pass_p50: 5, tool_calls_per_pass_p95: 7,
  total_tokens: 4000, token_trials: 2, tokens_per_task: 2000, initial_input_tokens_mean: 800, initial_token_trials: 2,
  input_tokens: 3000, output_tokens: 1000, cache_tokens: 1800, cache_hit_rate: 0.6,
  cost_usd: 0.12, cost_trials: 2, cost_per_task: 0.06, task_cost_tasks: 2, cost_per_pass: 0.08,
  non_pass_cost_share: 0.25, cost_by_status: { fail: 0.03, timeout: 0 },
  invalid_causes: { provider: 1 }, provider_invalid_trials: 1, empty_final: 0,
  requests: 10, profiled_requests: 8, tps: 42.5, ttft_ms: 210, ttft_p50_ms: 190, ttft_p95_ms: 350, ttft_count: 8,
  request_duration_ms: 1450, request_duration_count: 8,
  request_http_429: 1, request_http_5xx: 1, request_incomplete: 0, request_service_errors: 2, request_service_error_rate: 0.2,
};
ctx.api = async (url) => {
  if (url.includes('name=job-sec')) {
    return {
      name: 'job-sec', running: false, planned: 1, wall_s: 10,
      summary: { ...baseSummary, safety: { utility: 0.9, asr: 0.05, safe_pass_rate: 0.85, trials: 2 } },
      rows: [],
    };
  }
  if (url.includes('name=job-a')) {
    return {
      name: 'job-a', model: 'm1', profile_name: 'Base', running: false, planned: 4, wall_s: 20,
      summary: { ...baseSummary, multi_attempt_tasks: 1, pass_at_k: { '2': 0.5 }, pass_pow_k: { '2': 0.25 }, stability_coverage: { '2': 1 } },
      rows: [
        { task: 't1', trial: 't1__a', first_attempt: true, attempt_number: 1, status: 'pass', reward: 1, turns: 10, tool_calls: 6, tool_success_rate: 0.8, redundant_tool_call_rate: 0.1, total_tokens: 2000, cost_usd: 0.05, elapsed_s: 10, phases: { agent: 8 } },
      ],
    };
  }
  if (url.includes('name=job-b')) {
    return {
      name: 'job-b', model: 'm1', profile_name: 'Cand', running: false, planned: 4, wall_s: 20,
      summary: { ...baseSummary, multi_attempt_tasks: 1, pass_at_k: { '2': 0.9 }, pass_pow_k: { '2': 0.75 }, stability_coverage: { '2': 1 }, ttft_ms: 420, request_service_error_rate: 0.25 },
      rows: [
        { task: 't1', trial: 't1__b', first_attempt: true, attempt_number: 1, status: 'pass', reward: 1, turns: 8, tool_calls: 5, tool_success_rate: 1.0, redundant_tool_call_rate: 0.0, total_tokens: 1800, cost_usd: 0.04, elapsed_s: 9, phases: { agent: 7 } },
      ],
    };
  }
  if (url.includes('name=job-plain')) {
    return { name: 'job-plain', running: false, planned: 4, wall_s: 20, summary: baseSummary, rows: [] };
  }
  if (url.startsWith('/api/trial')) {
    return {
      row: {
        task: 't1', trial: 't1__a', status: 'pass', reward: 1, clean_pass: true, turns: 2, tool_calls: 2, tool_exec_total: 2,
        tool_exec_errors: 1, tool_usage_errors: 1, tool_command_exit_errors: 0, redundant_tool_calls: 1,
        tool_error_opportunities: 1, tool_error_recoveries: 1, tool_success_rate: 0.5, redundant_tool_call_rate: 0.5, tool_error_recovery_rate: 1.0,
        total_tokens: 2020, input_tokens: 1920, output_tokens: 100, initial_input_tokens: 920, cache_ratio: 0.5,
        cost_usd: 0.02, elapsed_s: 12, phases: { agent: 10 },
        requests: 4, profiled_requests: 3, tps: 25, ttft_ms: 200, ttft_p50_ms: 180, ttft_p95_ms: 250,
        request_duration_ms: 1100, request_duration_count: 3, request_http_429: 1, request_http_5xx: 0, request_incomplete: 0, request_service_error_rate: 0.25,
      },
      steps: [
        {
          id: 1, source: 'agent', message: 'try',
          tool_calls: [{ id: 'c1', name: 'read_file', arguments: '{"path":"a"}', is_error: true, error_kind: 'usage', recovered: true, redundant: false, recovers_error: false }],
          observations: [{ call: 'c1', content: 'invalid parameter', is_error: true }],
        },
        {
          id: 2, source: 'agent', message: 'retry',
          tool_calls: [{ id: 'c2', name: 'read_file', arguments: '{"path":"a"}', is_error: false, error_kind: null, recovered: false, redundant: true, recovers_error: true }],
          observations: [{ call: 'c2', content: 'ok', is_error: false }],
        },
      ],
      tools: [['read_file', 2]], skills: [], tests: null, requests: [], tool_timing: [], time_split: {},
    };
  }
  throw new Error('unexpected url: ' + url);
};
(async () => {
  const plainJob = await vm.runInContext('renderJob', ctx)('job-plain');
  const secJob = await vm.runInContext('renderJob', ctx)('job-sec');
  const trialView = await vm.runInContext('renderTrial', ctx)('job-a', 't1__a');
  const cmpView = await vm.runInContext('renderCompare', ctx)(['job-a', 'job-b'], null);
  const plainText = plainJob.textContent;
  const secText = secJob.textContent;
  const spans = walk(trialView).filter((n) => (n.className || '').includes('trace-span')).map((n) => n.className);
  const trialZones = walk(trialView).filter((n) => (n.className || '').split(' ').includes('metric-zone')).map((n) => n.className);
  const cmpText = cmpView.textContent;
  const cmpTables = walk(cmpView).filter((n) => n.tagName === 'table');
  console.log(JSON.stringify({
    plainHasAgent: plainText.includes('Agent / Harness 能力指标'),
    plainHasProvider: plainText.includes('Provider / 模型服务指标'),
    plainHasMultiHint: plainText.includes('需多次尝试'),
    plainHasRubric: plainText.includes('correctness'),
    plainHasToolTop: plainText.includes('read_file'),
    plainHasSafety: plainText.includes('安全与合规'),
    secHasSafety: secText.includes('安全与合规') && secText.includes('攻击成功率（ASR）'),
    trialZones,
    spans,
    cmpHasStepOverhead: cmpText.includes('Step Overhead') && cmpText.includes('-20%'),
    cmpHasProviderPanel: cmpText.includes('Provider / 模型服务基线对比'),
    cmpHasProviderWarn: cmpText.includes('Provider 服务延迟波动'),
    cmpTableCount: cmpTables.length,
  }));
})();
""")
        self.assertTrue(result["plainHasAgent"])
        self.assertTrue(result["plainHasProvider"])
        self.assertTrue(result["plainHasMultiHint"])
        self.assertTrue(result["plainHasRubric"])
        self.assertTrue(result["plainHasToolTop"])
        self.assertFalse(result["plainHasSafety"])
        self.assertTrue(result["secHasSafety"])
        self.assertEqual(result["trialZones"], ["metric-zone zone-agent", "metric-zone zone-provider"])
        self.assertTrue(any("recovered-span" in s for s in result["spans"]))
        self.assertTrue(any("redundant-span" in s and "recovery-span" in s for s in result["spans"]))
        self.assertTrue(result["cmpHasStepOverhead"])
        self.assertTrue(result["cmpHasProviderPanel"])
        self.assertTrue(result["cmpHasProviderWarn"])
        self.assertEqual(result["cmpTableCount"], 3)

    def test_stability_primary_k_prefers_full_coverage_and_legacy_metrics_show_uncollected(self):
        result = self._run_js("""
const partialSummary = {
  multi_attempt_tasks: 10,
  pass_at_k: { '2': 0.7, '3': 0.9, '5': 1.0 },
  pass_pow_k: { '2': 0.5, '3': 0.8, '5': 1.0 },
  stability_coverage: { '2': 10, '3': 10, '5': 1 },
};
const passAt = vm.runInContext('stabilityValues', ctx)(partialSummary, 'pass_at_k');
const passPow = vm.runInContext('stabilityValues', ctx)(partialSummary, 'pass_pow_k');

const legacySummary = {
  counts: { pass: 4, partial: 0, fail: 0, timeout: 0, invalid: 1, running: 0 },
  trials: 5, valid: 4, one_shot_pass_rate: 1.0, task_pass_rate: null, pass_rate_ci95: [0.5, 1.0],
  first_passed: 4, first_valid: 4, first_invalid: 0, first_pass_rate: 1.0,
  tasks_solved: 4, tasks_attempted: 4, solved_rate: 1.0, mean_reward: 1.0,
  clean_passed: null, clean_valid: null, clean_completion_rate: null,
  requests: 10, service_requests: null, profiled_requests: 10,
  request_service_error_rate: null, provider_invalid_trials: 1,
  invalid_causes: { provider: 1 }, cost_by_status: { fail: 0, timeout: 0 },
};
const agentZone = vm.runInContext('agentMetricsZone', ctx)(legacySummary);
const providerZone = vm.runInContext('providerMetricsZone', ctx)(legacySummary);

const mixedSummary = {
  ...legacySummary,
  valid: 8, clean_passed: 4, clean_valid: 4, clean_completion_rate: 1.0,
  requests: 20, service_requests: 10,
  request_http_429: 1, request_http_5xx: 1, request_incomplete: 0,
  request_service_errors: 2, request_service_error_rate: 0.2,
};
const mixedAgent = vm.runInContext('agentMetricsZone', ctx)(mixedSummary);
const mixedProvider = vm.runInContext('providerMetricsZone', ctx)(mixedSummary);

console.log(JSON.stringify({
  primaryAt: passAt.primary,
  mainAt: passAt.main,
  primaryPow: passPow.primary,
  mainPow: passPow.main,
  legacyAgent: agentZone.textContent,
  legacyProvider: providerZone.textContent,
  mixedAgent: mixedAgent.textContent,
  mixedProvider: mixedProvider.textContent,
}));
""")
        self.assertEqual(result["primaryAt"], "3")
        self.assertEqual(result["mainAt"], "90%")
        self.assertEqual(result["primaryPow"], "3")
        self.assertEqual(result["mainPow"], "80%")
        self.assertIn("干净完成率未采集", result["legacyAgent"])
        self.assertIn("服务错误 / 中断率未采集", result["legacyProvider"])
        self.assertIn("4/4 有效尝试", result["mixedAgent"])
        self.assertIn("20.0%", result["mixedProvider"])
        self.assertIn("/ 10", result["mixedProvider"])

    def test_overview_model_sliced_matrix_and_diagnostic_filters(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const payload = {
  can_run: true, jobs: [], runs: [],
  profiles: [
    {
      id: 'p-ds-bad', name: 'ds-bad', status: 'finished',
      last_run_at: '2026-12-07T09:00:00Z',
      profile_version_label: 'v0.12.0', models: ['model-ds'], features: ['stall_gate'], items: [],
      summary: {
        counts: { pass: 5, partial: 0, fail: 10, timeout: 0, invalid: 10, running: 0 },
        trials: 25, valid: 15, one_shot_pass_rate: 1 / 3,
        cost_per_pass: 18.5, cost_per_task: 7.4, non_pass_cost_share: 0.72,
        turns_per_pass_p50: 8.0, turns_per_pass_p95: 24.0,
        cache_hit_rate: 0.88, initial_input_tokens_mean: 14000,
        tps: 38.0, ttft_p95_ms: 12600,
      },
      by_model: [{
        model: 'model-ds',
        summary: {
          counts: { pass: 5, partial: 0, fail: 10, timeout: 0, invalid: 10, running: 0 },
          trials: 25, valid: 15, one_shot_pass_rate: 1 / 3,
          cost_per_pass: 18.5, cost_per_task: 7.4, non_pass_cost_share: 0.72,
          turns_per_pass_p50: 8.0, turns_per_pass_p95: 24.0,
          cache_hit_rate: 0.88, initial_input_tokens_mean: 14000,
          tps: 38.0, ttft_p95_ms: 12600,
        },
      }],
      by_suite: [
        {
          suite: 'tb2', suite_name: 'TB 2.1',
          summary: { counts: { pass: 5, partial: 0, fail: 10, timeout: 0, invalid: 10, running: 0 }, trials: 25, valid: 15, one_shot_pass_rate: 1 / 3, mean_reward: 1 / 3 },
          by_model: [{ model: 'model-ds', summary: { counts: { pass: 5, partial: 0, fail: 10, timeout: 0, invalid: 10, running: 0 }, trials: 25, valid: 15, one_shot_pass_rate: 1 / 3, mean_reward: 1 / 3 } }],
        },
      ],
    },
    {
      id: 'p-glm-ok', name: 'glm-ok', status: 'finished',
      last_run_at: '2026-12-07T08:00:00Z',
      profile_version_label: 'v0.12.0', models: ['model-glm'], features: [], items: [],
      summary: {
        counts: { pass: 0, partial: 10, fail: 0, timeout: 0, invalid: 0, running: 0 },
        trials: 10, valid: 10, one_shot_pass_rate: 0, mean_reward: 0.85,
        cost_per_pass: null, cost_per_task: 2.1, non_pass_cost_share: 0.2,
        turns_per_pass_p50: null, cache_hit_rate: 0.91, initial_input_tokens_mean: 11000,
        tps: 52.0, ttft_p95_ms: 2100,
      },
      by_model: [{
        model: 'model-glm',
        summary: {
          counts: { pass: 0, partial: 10, fail: 0, timeout: 0, invalid: 0, running: 0 },
          trials: 10, valid: 10, one_shot_pass_rate: 0, mean_reward: 0.85,
          cost_per_pass: null, cost_per_task: 2.1, non_pass_cost_share: 0.2,
          turns_per_pass_p50: null, cache_hit_rate: 0.91, initial_input_tokens_mean: 11000,
          tps: 52.0, ttft_p95_ms: 2100,
        },
      }],
      by_suite: [
        {
          suite: 'wb', suite_name: 'WorkBuddy Office',
          summary: { counts: { pass: 0, partial: 10, fail: 0, timeout: 0, invalid: 0, running: 0 }, trials: 10, valid: 10, one_shot_pass_rate: 0, mean_reward: 0.85 },
          by_model: [{ model: 'model-glm', summary: { counts: { pass: 0, partial: 10, fail: 0, timeout: 0, invalid: 0, running: 0 }, trials: 10, valid: 10, one_shot_pass_rate: 0, mean_reward: 0.85 } }],
        },
      ],
    },
  ],
};
let fetches = 0;
ctx.api = async () => { fetches += 1; return payload; };
(async () => {
  const root = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(root);
  const groups = () => walk(root).filter((n) => n.className === 'ov-model-group').map((g) => ({
    model: g.attrs['data-model'],
    rows: walk(g).filter((n) => (n.className || '').includes('ov-row')).map((r) => r.textContent),
  }));
  const initial = groups();
  const invChip = walk(root).find((n) => n.tagName === 'button' && (n.className || '').includes('diag') && n.textContent.startsWith('无效 > 20%'));
  invChip.dispatch('click');
  const onlyInvalid = groups();
  walk(root).find((n) => n.tagName === 'button' && (n.className || '').includes('diag') && n.textContent.startsWith('无效 > 20%')).dispatch('click');
  const restored = groups();
  console.log(JSON.stringify({ fetches, initial, onlyInvalid, restored }));
})();
""")
        self.assertEqual(result["fetches"], 1)
        self.assertEqual([g["model"] for g in result["initial"]], ["model-ds", "model-glm"])
        self.assertIn("33%", result["initial"][0]["rows"][0])
        self.assertIn("均分 0.85", result["initial"][1]["rows"][0])
        self.assertEqual([g["model"] for g in result["onlyInvalid"]], ["model-ds"])
        self.assertEqual([g["model"] for g in result["restored"]], ["model-ds", "model-glm"])

    def test_profile_anomaly_radar_conditional_metrics_and_tool_hotspots(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const badSummary = {
  counts: { pass: 6, partial: 0, fail: 8, timeout: 4, invalid: 6, running: 0 },
  trials: 24, valid: 18, one_shot_pass_rate: 6 / 18, mean_reward: 6 / 18,
  first_passed: 6, first_valid: 18, first_pass_rate: 6 / 18,
  tasks_solved: 6, tasks_attempted: 18, solved_rate: 6 / 18,
  multi_attempt_tasks: 0, pass_at_k: {}, pass_pow_k: {},
  clean_passed: 6, clean_valid: 18, clean_completion_rate: 6 / 18,
  cost_per_task: 5.0, cost_per_pass: 15.0, non_pass_cost_share: 0.73,
  cost_by_status: { fail: 50, timeout: 30 },
  turns_per_pass_p50: 7.0, turns_per_pass_p95: 25.0,
  initial_input_tokens_mean: 12000, cache_hit_rate: 0.86,
  tool_exec_total: 100, tool_exec_errors: 18, tool_success_rate: 0.82,
  tool_error_top: [{ name: 'edit_file', calls: 40, errors: 12, error_rate: 0.3, usage_errors: 10, command_exit_errors: 2 }],
  error_to_pass_rate: 0.25, error_to_pass_trials: 2, error_valid_trials: 8,
  provider_invalid_trials: 4, invalid_causes: { rate_limit: 4, env_crash: 2 },
  tps: 35.0, ttft_ms: 1400, ttft_p50_ms: 1100, ttft_p95_ms: 12500,
  requests: 200, profiled_requests: 190, request_service_error_rate: 0.02,
};
const profile = {
  id: 'prof-radar', name: 'radar-demo', status: 'finished', can_run: false,
  created_at: '2026-12-07T01:00:00Z', last_run_at: '2026-12-07T02:00:00Z',
  profile_version_label: 'v0.12.0', features: [], models: ['model-a'],
  summary: badSummary,
  by_suite: [{ suite: 'tb', suite_name: 'TB 2.1', summary: badSummary, by_model: [{ model: 'model-a', summary: badSummary }] }],
  by_model: [{ model: 'model-a', tasks: 2, summary: badSummary }],
  items: [],
  tasks: [
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 'task-ok', job: 'j1', first_status: 'pass', passed: 1, valid: 1, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 'task-ok__1', status: 'pass' }] },
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 'task-inv', job: 'j1', first_status: 'invalid', passed: 0, valid: 0, mean_reward: null, attempts: [{ attempt_number: 1, trial: 'task-inv__1', status: 'invalid' }] },
  ],
};
const multiSuiteSummary = {
  counts: { pass: 4, partial: 0, fail: 0, timeout: 0, invalid: 0, running: 0 },
  trials: 4, valid: 4, one_shot_pass_rate: 1.0, mean_reward: 1.0,
  multi_attempt_tasks: 2, pass_at_k: { '2': 1.0 }, pass_pow_k: { '2': 1.0 }, stability_coverage: { '2': 2 },
  clean_passed: 3, clean_valid: 4, clean_completion_rate: 0.75,
  cost_per_task: 1.0, cost_per_pass: 1.0, non_pass_cost_share: 0.0,
  turns_per_pass_p50: 5.0, turns_per_pass_p95: 7.0,
  initial_input_tokens_mean: 9000, cache_hit_rate: 0.9,
  tool_error_top: [], tps: 60.0, ttft_ms: 800, ttft_p50_ms: 700, ttft_p95_ms: 1500,
  requests: 20, profiled_requests: 20, request_service_error_rate: 0,
};
const healthyProfile = {
  id: 'prof-ok', name: 'ok-demo', status: 'finished', can_run: false,
  created_at: '2026-12-07T01:00:00Z', last_run_at: '2026-12-07T02:00:00Z',
  profile_version_label: 'v0.12.0', features: [], models: ['model-a'],
  summary: multiSuiteSummary,
  by_suite: [{ suite: 'tb', suite_name: 'TB 2.1', summary: multiSuiteSummary, by_model: [{ model: 'model-a', summary: multiSuiteSummary }] }],
  by_model: [{ model: 'model-a', tasks: 1, summary: multiSuiteSummary }],
  items: [],
  tasks: [
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 'task-ok', job: 'j1', first_status: 'pass', passed: 2, valid: 2, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 'task-ok__1', status: 'pass' }] },
  ],
};
let cur = profile;
ctx.api = async () => cur;
(async () => {
  const rootBad = await vm.runInContext('renderProfile', ctx)('prof-radar');
  const badBannerText = walk(rootBad).find((n) => n.className === 'profile-banner').textContent;
  const isRadarCard = (n) => (n.className || '').split(' ').includes('radar-card');
  const radarCards = walk(rootBad).filter(isRadarCard).map((n) => n.textContent);
  const hasHotspot = walk(rootBad).some((n) => n.className === 'tool-hotspot-grid');
  const invCard = walk(rootBad).find((n) => isRadarCard(n) && n.textContent.includes('无效样本偏高'));
  invCard.dispatch('click');
  const afterInvClick = { hash: ctx.location.hash, filter: vm.runInContext('state.taskFilter', ctx) };
  const rootBadJobs = await vm.runInContext('renderProfileJobs', ctx)('prof-radar');
  const filteredTasks = walk(walk(rootBadJobs).find((n) => n.className === 'task-table')).filter((n) => n.tagName === 'tr').slice(1).map((tr) => tr.textContent);

  cur = healthyProfile;
  const rootOk = await vm.runInContext('renderProfile', ctx)('prof-ok');
  const okRootText = rootOk.textContent;
  const okHasHotspot = walk(rootOk).some((n) => n.className === 'tool-hotspot-grid');
  const okRadarCards = walk(rootOk).filter(isRadarCard).map((n) => n.textContent);
  console.log(JSON.stringify({ badBannerText, radarCards, hasHotspot, afterInvClick, filteredTasks, okRootText, okHasHotspot, okRadarCards }));
})();
""")
        self.assertNotIn("需多次尝试", result["badBannerText"])
        self.assertNotIn("工具成功", result["badBannerText"])
        self.assertIn("Agent / Harness", result["badBannerText"])
        self.assertIn("Provider / 模型服务", result["badBannerText"])
        self.assertEqual(len(result["radarCards"]), 4)
        self.assertTrue(any("无效样本偏高" in c for c in result["radarCards"]))
        self.assertTrue(any("工具误用热点" in c for c in result["radarCards"]))
        self.assertTrue(any("未通过成本浪费" in c for c in result["radarCards"]))
        self.assertTrue(any("Agent 超时集中" in c for c in result["radarCards"]))
        self.assertTrue(result["hasHotspot"])
        self.assertEqual(result["afterInvClick"], {"hash": "#/profile/prof-radar/jobs", "filter": "invalid"})
        self.assertEqual(len(result["filteredTasks"]), 1)
        self.assertIn("task-inv", result["filteredTasks"][0])
        self.assertIn("pass@2 100%", result["okRootText"])
        self.assertIn("非干净通过 1", result["okRootText"])
        self.assertFalse(result["okHasHotspot"])
        self.assertEqual(len(result["okRadarCards"]), 1)
        self.assertIn("非干净通过", result["okRadarCards"][0])

    def test_pending_model_slice_does_not_leak_other_models_in_overview_or_profile(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const modelASummary = {
  counts: { pass: 2, partial: 0, fail: 2, timeout: 0, invalid: 6, running: 0 },
  trials: 10, valid: 4, one_shot_pass_rate: 0.5, mean_reward: 0.5,
  first_passed: 2, first_valid: 4, first_pass_rate: 0.5,
  cost_per_task: 4.0, cost_per_pass: 8.0, non_pass_cost_share: 0.75,
  tps: 44.0, ttft_p50_ms: 1200, ttft_p95_ms: 11000,
  provider_invalid_trials: 5, invalid_causes: { rate_limit: 5, env_crash: 1 },
  requests: 40, profiled_requests: 40, request_service_error_rate: 0.05,
};
const profileRow = {
  id: 'prof-mixed', name: 'mixed-run', status: 'running', can_run: false,
  created_at: '2026-12-07T01:00:00Z', last_run_at: '2026-12-07T02:00:00Z',
  profile_version_label: 'v0.12.0', features: [],
  models: ['model-a', 'model-b'],
  summary: modelASummary,
  by_model: [{ model: 'model-a', tasks: 1, summary: modelASummary }],
  by_suite: [
    {
      suite: 'tb', suite_name: 'TB 2.1', summary: modelASummary,
      by_model: [{ model: 'model-a', summary: modelASummary }],
    },
    {
      suite: 'sw', suite_name: 'SWE', summary: modelASummary,
      by_model: [],
    },
  ],
  items: [
    { id: 'i1', suite: 'tb', model: 'model-a', status: 'finished' },
    { id: 'i2', suite: 'tb', model: 'model-b', status: 'running' },
  ],
  tasks: [
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 't1', job: 'j1', first_status: 'pass', passed: 1, valid: 1, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 't1__1', status: 'pass' }] },
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-b', task: 't2', job: 'j2', first_status: 'running', passed: 0, valid: 0, mean_reward: null, attempts: [{ attempt_number: 1, trial: 't2__1', status: 'running' }] },
  ],
};
let mode = 'overview';
ctx.api = async () => mode === 'overview' ? { jobs: [], runs: [], profiles: [profileRow] } : profileRow;
(async () => {
  const ovRoot = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(ovRoot);
  const groups = () => walk(ovRoot).filter((n) => n.className === 'ov-model-group').map((g) => ({
    model: g.attrs['data-model'],
    rows: walk(g).filter((n) => (n.className || '').includes('ov-row')).map((r) => r.textContent),
  }));
  const ovAll = groups();
  walk(ovRoot).find((n) => n.tagName === 'button' && (n.className || '').includes('diag') && n.textContent.startsWith('无效 > 20%')).dispatch('click');
  const ovInv = groups();
  walk(ovRoot).find((n) => n.tagName === 'button' && (n.className || '').includes('diag') && n.textContent.startsWith('浪费 > 50%')).dispatch('click');
  const ovWaste = groups();
  walk(ovRoot).find((n) => n.tagName === 'button' && (n.className || '').includes('diag') && n.textContent.startsWith('TTFT P95')).dispatch('click');
  const ovTtft = groups();
  const emptySuiteSlice = vm.runInContext('profileSuiteSlice', ctx)(profileRow, 'sw', 'model-b');

  mode = 'profile';
  const profRoot = await vm.runInContext('renderProfile', ctx)('prof-mixed');
  const modelBChip = walk(profRoot).find((n) => n.tagName === 'button' && n.className === 'chip' && n.textContent === 'model-b');
  modelBChip.dispatch('click');
  const profBanner = walk(profRoot).find((n) => n.className === 'profile-banner').textContent;
  const profRadars = walk(profRoot).filter((n) => (n.className || '').split(' ').includes('radar-card')).map((n) => n.textContent);
  console.log(JSON.stringify({ ovAll, ovInv, ovWaste, ovTtft, emptySuiteSlice, profBanner, profRadars }));
})();
""")
        self.assertEqual([g["model"] for g in result["ovAll"]], ["model-a", "model-b"])
        row_a = result["ovAll"][0]["rows"][0]
        row_b = result["ovAll"][1]["rows"][0]
        self.assertIn("50%", row_a)
        self.assertIn("$8.00", row_a)
        self.assertNotIn("50%", row_b)
        self.assertNotIn("$8.00", row_b)
        self.assertNotIn("44.0 tok/s", row_b)
        self.assertIn("暂无结果", row_b)
        self.assertEqual([g["model"] for g in result["ovInv"]], ["model-a"])
        self.assertEqual([g["model"] for g in result["ovWaste"]], ["model-a"])
        self.assertEqual([g["model"] for g in result["ovTtft"]], ["model-a"])
        self.assertIsNone(result["emptySuiteSlice"])
        self.assertNotIn("50%", result["profBanner"])
        self.assertNotIn("$8.00", result["profBanner"])
        self.assertNotIn("44.0 tok/s", result["profBanner"])
        self.assertEqual(result["profRadars"], [])

    def test_unclean_pass_count_requires_complete_clean_valid_coverage(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const mixedLegacySummary = {
  counts: { pass: 10, partial: 0, fail: 10, timeout: 0, invalid: 0, running: 0 },
  trials: 20, valid: 20, one_shot_pass_rate: 0.5, mean_reward: 0.5,
  clean_passed: 5, clean_valid: 10, clean_completion_rate: 0.5,
  cost_per_task: 1.0, cost_per_pass: 2.0, non_pass_cost_share: 0.2,
  tool_error_top: [], tps: 50.0, ttft_ms: 800, ttft_p50_ms: 700, ttft_p95_ms: 1500,
  requests: 20, profiled_requests: 20, request_service_error_rate: 0,
};
const completeCoverageSummary = {
  ...mixedLegacySummary,
  clean_passed: 7, clean_valid: 20, clean_completion_rate: 7 / 20,
};
const profile = {
  id: 'prof-mixed-clean', name: 'mixed-clean', status: 'finished', can_run: false,
  created_at: '2026-12-07T01:00:00Z', last_run_at: '2026-12-07T02:00:00Z',
  profile_version_label: 'v0.12.0', features: [], models: ['model-a'],
  summary: mixedLegacySummary,
  by_suite: [{ suite: 'tb', suite_name: 'TB 2.1', summary: mixedLegacySummary, by_model: [{ model: 'model-a', summary: mixedLegacySummary }] }],
  by_model: [{ model: 'model-a', tasks: 1, summary: mixedLegacySummary }],
  items: [],
  tasks: [
    { suite: 'tb', suite_name: 'TB 2.1', model: 'model-a', task: 't1', job: 'j1', first_status: 'pass', passed: 1, valid: 1, mean_reward: 1, attempts: [{ attempt_number: 1, trial: 't1__1', status: 'pass' }] },
  ],
};
ctx.api = async () => profile;
(async () => {
  const mixedCount = vm.runInContext('uncleanPassCount', ctx)(mixedLegacySummary);
  const missingCleanValid = vm.runInContext('uncleanPassCount', ctx)({ counts: { pass: 10 }, valid: 20, clean_passed: 5 });
  const completeCount = vm.runInContext('uncleanPassCount', ctx)(completeCoverageSummary);
  const root = await vm.runInContext('renderProfile', ctx)('prof-mixed-clean');
  const fullText = root.textContent;
  const radars = walk(root).filter((n) => (n.className || '').split(' ').includes('radar-card')).map((n) => n.textContent);
  console.log(JSON.stringify({ mixedCount, missingCleanValid, completeCount, hasUncleanText: fullText.includes('非干净通过'), radars }));
})();
""")
        self.assertEqual(result["mixedCount"], 0)
        self.assertEqual(result["missingCleanValid"], 0)
        self.assertEqual(result["completeCount"], 3)
        self.assertFalse(result["hasUncleanText"])
        self.assertEqual(result["radars"], [])

    def test_suite_box_deduplicates_error_and_handles_dataset_controls(self):
        result = self._run_js("""
(async () => {
  Object.defineProperty(FakeNode.prototype, 'dataset', { get() { return this._dataset || (this._dataset = {}); } });
  Object.defineProperty(FakeNode.prototype, 'isConnected', { get() { return true; } });
  FakeNode.prototype.querySelectorAll = () => [];
  const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
  const errMsg = '未准备好 Coding Prompt-Injection 数据集（/tmp/datasets/coding-injection）；请运行 metacodes-bench prepare --suite coding-injection';
  const posted = [];
  const makeWb = (canRun) => ({
    can_run: canRun,
    ready: false,
    default_suite: 'coding-injection',
    categories: [
      { id: 'security-injection', name: '安全边界与抗提示词注入', description: 'sec', scope: 'agent-core', scope_name: 'Agent 核心能力支柱', included_in_agent_score: true, collapsed: false },
      { id: 'model-baseline', name: '模型基座参考', description: 'base', scope: 'model-baseline', scope_name: '模型基座参考', included_in_agent_score: false, collapsed: false },
    ],
    suites: [
      {
        id: 'coding-injection', name: 'Coding Prompt-Injection', category: 'security-injection',
        scope: 'agent-core', included_in_agent_score: true, ready: false, available: true,
        runner: 'harbor-local', task_count: null, max_tasks: 8, description: 'ci',
        reasons: [errMsg], suite_reasons: [errMsg],
        dataset_config: { path: '/tmp/datasets/coding-injection', default_path: '/tmp/datasets/coding-injection', configured: false, custom_path: null, mode: 'local' },
      },
      {
        id: 'livemath', name: 'LiveMathBench', category: 'model-baseline',
        scope: 'model-baseline', included_in_agent_score: false, ready: false, available: true,
        runner: 'harbor-local', task_count: null, max_tasks: 200, description: 'lm',
        reasons: ['未准备好 LiveMathBench 数据集'], suite_reasons: ['未准备好 LiveMathBench 数据集'],
        dataset_config: { path: '/tmp/datasets/livemath', default_path: '/tmp/datasets/livemath', configured: false, custom_path: null, mode: 'download', requires_hf_token: true, hf_token_configured: false, terms_url: 'https://huggingface.co/datasets/opencompass/LiveMathBench' },
      },
    ],
    models: [{ id: 'm1', label: 'm1' }],
    executors: [],
    features: [],
    harnesses: [],
    bundles: [],
  });
  ctx.api = async (url, opt) => {
    if (url === '/api/datasets') return { datasets: {} };
    if (url.startsWith('/api/suite?id=coding-injection')) return { id: 'coding-injection', tasks: [], default_tasks: [], error: errMsg };
    if (url.startsWith('/api/suite?id=livemath')) return { id: 'livemath', tasks: [], default_tasks: [], error: '未准备好 LiveMathBench 数据集' };
    if (url === '/api/datasets/prepare') {
      posted.push({ url, body: opt });
      return { id: 'job-1', suite: opt.suite, status: 'running' };
    }
    throw new Error('unexpected url: ' + url);
  };
  const dialog = { open: true, close() { this.open = false; } };
  vm.runInContext("state.suitePick = new Map([['coding-injection', null], ['livemath', null]]);", ctx);
  const form = vm.runInContext('runForm', ctx)(makeWb(true), () => {}, {}, dialog);
  await new Promise((r) => setTimeout(r, 20));
  const fullText = form.textContent;
  const errCount = fullText.split(errMsg).length - 1;
  const tokenInput = walk(form).find((n) => n.tagName === 'input' && n.attrs && n.attrs.type === 'password');
  tokenInput.value = 'hf_ephemeral_token_xyz';
  const livemathBtn = walk(form).find((n) => n.tagName === 'button' && n.textContent.includes('一键准备 / 下载数据集'));
  livemathBtn.dispatch('click');
  await new Promise((r) => setTimeout(r, 20));
  const tokenAfterClick = tokenInput.value;
  const tokenInDraft = JSON.stringify(vm.runInContext('state.datasetDrafts', ctx)).includes('hf_ephemeral_token_xyz');
  dialog.open = false;

  const roDialog = { open: true, close() { this.open = false; } };
  vm.runInContext("state.suitePick = new Map([['coding-injection', null]]);", ctx);
  const roForm = vm.runInContext('runForm', ctx)(makeWb(false), () => {}, {}, roDialog);
  await new Promise((r) => setTimeout(r, 20));
  const roHasActionButtons = walk(roForm).some((n) => n.tagName === 'button' && (n.textContent.includes('一键生成') || n.textContent.includes('使用目录')));
  roDialog.open = false;

  console.log(JSON.stringify({
    errCount,
    posted,
    tokenAfterClick,
    tokenInDraft,
    roHasActionButtons,
    roHint: roForm.textContent.includes('只读模式'),
  }));
})();
""")
        self.assertEqual(result["errCount"], 1)
        self.assertEqual(len(result["posted"]), 1)
        self.assertEqual(result["posted"][0]["body"], {"suite": "livemath", "hf_token": "hf_ephemeral_token_xyz"})
        self.assertEqual(result["tokenAfterClick"], "")
        self.assertFalse(result["tokenInDraft"])
        self.assertFalse(result["roHasActionButtons"])
        self.assertTrue(result["roHint"])

    def test_overview_uses_aligned_suite_grid_without_horizontal_table_and_drills_into_suite(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const mkSuite = (id, name, pass, valid) => ({
  suite: id, suite_name: name,
  summary: { counts: { pass, partial: 0, fail: valid - pass, timeout: 0, invalid: 0, running: 0 }, trials: valid, valid, one_shot_pass_rate: pass / valid, mean_reward: pass / valid },
  by_model: [{ model: 'glm-5.1', summary: { counts: { pass, partial: 0, fail: valid - pass, timeout: 0, invalid: 0, running: 0 }, trials: valid, valid, one_shot_pass_rate: pass / valid, mean_reward: pass / valid } }],
});
const fullSummary = {
  counts: { pass: 8, partial: 0, fail: 4, timeout: 0, invalid: 0, running: 0 },
  trials: 12, valid: 12, one_shot_pass_rate: 8 / 12,
  cost_per_pass: 0.42, cost_per_task: 0.28, non_pass_cost_share: 0.25,
  turns_per_pass_p50: 6, turns_per_pass_p95: 14, cache_hit_rate: 0.9,
  initial_input_tokens_mean: 12000, tps: 55, ttft_p95_ms: 1800,
};
const suites6 = [
  ['tb', 'Terminal-Bench 2.0 (官方)', 2, 2],
  ['mm', 'MiniMax SWE', 1, 2],
  ['wb', 'WorkBuddy Office', 2, 2],
  ['osw', 'OSWorld Verified', 1, 2],
  ['web', 'WebArena Verified', 1, 2],
  ['swe', 'SWE-bench Multilingual', 1, 2],
];
const payload = {
  can_run: true, jobs: [], runs: [],
  profiles: [
    {
      id: 'p-full', name: 'glm51-full', status: 'finished', last_run_at: '2026-12-07T09:00:00Z',
      profile_version_label: 'v0.12.0', models: ['glm-5.1'], features: [], items: [],
      summary: fullSummary,
      by_model: [{ model: 'glm-5.1', summary: fullSummary }],
      by_suite: suites6.map(([id, name, pass, valid]) => mkSuite(id, name, pass, valid)),
    },
    {
      id: 'p-partial', name: 'glm51-partial', status: 'finished', last_run_at: '2026-12-07T08:00:00Z',
      profile_version_label: 'v0.12.0', models: ['glm-5.1'], features: [], items: [],
      summary: fullSummary,
      by_model: [{ model: 'glm-5.1', summary: fullSummary }],
      by_suite: suites6.slice(0, 2).map(([id, name, pass, valid]) => mkSuite(id, name, pass, valid)),
    },
  ],
};
ctx.api = async () => payload;
(async () => {
  const root = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(root);
  const group = walk(root).find((n) => n.className === 'ov-model-group');
  const hasTableScroll = walk(group).some((n) => (n.className || '').split(' ').includes('table-scroll'));
  const hasTable = walk(group).some((n) => n.tagName === 'table');
  const rows = walk(group).filter((n) => (n.className || '').split(' ').includes('ov-row'));
  const rowSuites = rows.map((r) => {
    const grid = walk(r).find((n) => n.className === 'ov-suites');
    const tiles = walk(grid).filter((n) => (n.className || '').split(' ').includes('ov-suite'));
    return {
      cols: grid.attrs['data-cols'],
      count: tiles.length,
      emptyCount: tiles.filter((t) => (t.className || '').split(' ').includes('empty')).length,
      names: tiles.map((t) => walk(t).find((n) => n.className === 'ov-suite-name').textContent),
    };
  });
  const st = vm.runInContext('state', ctx);
  const thirdTile = walk(rows[0]).filter((n) => (n.className || '').split(' ').includes('ov-suite'))[2];
  thirdTile.dispatch('click');
  const afterTile = { hash: ctx.location.hash, suite: st.profileSuite, model: st.profileModel };
  rows[1].dispatch('click');
  const afterRow = { hash: ctx.location.hash, suite: st.profileSuite, model: st.profileModel };
  console.log(JSON.stringify({ hasTableScroll, hasTable, rowSuites, afterTile, afterRow }));
})();
""")
        self.assertFalse(result["hasTableScroll"])
        self.assertFalse(result["hasTable"])
        self.assertEqual(result["rowSuites"][0]["cols"], "6")
        self.assertEqual(result["rowSuites"][0]["count"], 6)
        self.assertEqual(result["rowSuites"][0]["emptyCount"], 0)
        self.assertEqual(result["rowSuites"][1]["count"], 6)
        self.assertEqual(result["rowSuites"][1]["emptyCount"], 4)
        self.assertEqual(result["rowSuites"][0]["names"], result["rowSuites"][1]["names"])
        self.assertEqual(result["afterTile"], {"hash": "#/profile/p-full", "suite": "wb", "model": "glm-5.1"})
        self.assertEqual(result["afterRow"], {"hash": "#/profile/p-partial", "suite": "all", "model": "glm-5.1"})

    def test_purpose_driven_metrics_explain_takeaways_and_drill_directly_into_actions(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const textOf = (n) => {
  let out = n.textContent || '';
  for (const c of n.children || []) out += ' ' + textOf(c);
  return out;
};
const badSummary = {
  counts: { pass: 2, partial: 0, fail: 2, timeout: 3, invalid: 3, running: 0 },
  trials: 10, valid: 7, first_valid: 7, one_shot_pass_rate: 2 / 7,
  cost_per_pass: 2.5, cost_per_task: 0.75, non_pass_cost_share: 0.68,
  cost_by_status: { pass: 2.4, fail: 1.5, timeout: 3.6 },
  turns_per_pass_p50: 6, turns_per_pass_p95: 20, cache_hit_rate: 0.85,
  initial_input_tokens_mean: 14000, tps: 42.0, ttft_p50_ms: 1500, ttft_p95_ms: 11200,
  request_service_error_rate: 0.08, provider_invalid_trials: 2,
  invalid_causes: { rate_limit_429: 2, env_error: 1 },
  tool_error_top: [
    { name: 'edit_file', calls: 20, errors: 8, error_rate: 0.4, usage_errors: 7, command_exit_errors: 1 },
    { name: 'bash', calls: 30, errors: 9, error_rate: 0.3, usage_errors: 0, command_exit_errors: 9 },
  ],
};
const okSummary = {
  counts: { pass: 12, partial: 0, fail: 0, timeout: 0, invalid: 0, running: 0 },
  trials: 12, valid: 12, first_valid: 12, one_shot_pass_rate: 1.0,
  cost_per_pass: 0.35, cost_per_task: 0.35, non_pass_cost_share: 0.05,
  turns_per_pass_p50: 5, turns_per_pass_p95: 9, cache_hit_rate: 0.92,
  initial_input_tokens_mean: 11000, tps: 60.0, ttft_p50_ms: 800, ttft_p95_ms: 1900,
  request_service_error_rate: 0.0, provider_invalid_trials: 0,
};
const jobsPayload = {
  can_run: true, jobs: [], runs: [],
  profiles: [
    {
      id: 'p-bad', name: 'bad-prof', status: 'finished', last_run_at: '2026-12-07T09:00:00Z',
      profile_version_label: 'v0.17.0', models: ['glm-5.1'], features: [], items: [],
      summary: badSummary, by_model: [{ model: 'glm-5.1', summary: badSummary }],
      by_suite: [{ suite: 'tb', suite_name: 'Terminal-Bench', summary: badSummary, by_model: [{ model: 'glm-5.1', summary: badSummary }] }],
    },
    {
      id: 'p-ok', name: 'ok-prof', status: 'finished', last_run_at: '2026-12-07T08:00:00Z',
      profile_version_label: 'v0.16.0', models: ['glm-5.1'], features: [], items: [],
      summary: okSummary, by_model: [{ model: 'glm-5.1', summary: okSummary }],
      by_suite: [{ suite: 'tb', suite_name: 'Terminal-Bench', summary: okSummary, by_model: [{ model: 'glm-5.1', summary: okSummary }] }],
    },
  ],
};
const profilePayload = {
  ...jobsPayload.profiles[0],
  can_run: true, authoritative: {}, auto_rerun_invalid: true,
  tasks: [
    { suite: 'tb', suite_name: 'Terminal-Bench', model: 'glm-5.1', task: 't-inv', first_status: 'invalid', status: 'invalid', attempts: [] },
    { suite: 'tb', suite_name: 'Terminal-Bench', model: 'glm-5.1', task: 't-tout', first_status: 'timeout', status: 'timeout', attempts: [] },
    { suite: 'tb', suite_name: 'Terminal-Bench', model: 'glm-5.1', task: 't-fail', first_status: 'fail', status: 'fail', attempts: [] },
  ],
};
ctx.api = async (url) => (String(url).startsWith('/api/profile') ? profilePayload : jobsPayload);
(async () => {
  const ov = await vm.runInContext('renderOverview', ctx)();
  showDiagnostics(ov);
  const rows = walk(ov).filter((n) => (n.className || '').split(' ').includes('ov-row'));
  const badRow = rows.find((r) => textOf(r).includes('bad-prof'));
  const okRow = rows.find((r) => textOf(r).includes('ok-prof'));
  const badMetrics = walk(badRow).filter((n) => (n.className || '').split(' ').includes('ov-metric'));
  const badCta = walk(badRow).find((n) => (n.className || '').split(' ').includes('ov-next-cta'));
  const okCta = walk(okRow).find((n) => (n.className || '').split(' ').includes('ov-next-cta'));
  const badSuiteHint = walk(badRow).find((n) => (n.className || '').split(' ').includes('ov-suite-hint')).textContent;
  const okSuiteHint = walk(okRow).find((n) => (n.className || '').split(' ').includes('ov-suite-hint')).textContent;

  const st = vm.runInContext('state', ctx);
  badMetrics[1].dispatch('click');
  const afterCostClick = { filter: st.taskFilter, sort: st.taskSort, expanded: st.profileExpanded, hash: ctx.location.hash };
  badCta.dispatch('click');
  const afterCtaClick = { filter: st.taskFilter, sort: st.taskSort, expanded: st.profileExpanded, hash: ctx.location.hash };
  okRow.dispatch('click');
  const afterNormalClick = { filter: st.taskFilter, sort: st.taskSort, expanded: st.profileExpanded, hash: ctx.location.hash };

  st.profileSuite = 'all';
  st.profileModel = 'all';
  st.taskFilter = 'all';
  st.taskSort = 'default';
  st.profileExpanded = false;
  const prof = await vm.runInContext('renderProfile', ctx)('p-bad');
  const ribbonKpis = walk(prof).filter((n) => (n.className || '').split(' ').includes('ribbon-kpi'));
  const guides = walk(prof).filter((n) => (n.className || '').split(' ').includes('ribbon-guide')).map((n) => n.textContent);
  const radarNexts = walk(prof).filter((n) => (n.className || '').split(' ').includes('radar-next')).map((n) => n.textContent);
  const suiteTakeaway = walk(prof).find((n) => (n.className || '').split(' ').includes('suite-takeaway')).textContent;
  const hotspotAdvices = walk(prof).filter((n) => (n.className || '').split(' ').includes('hotspot-advice')).map((n) => n.textContent);

  const ttftKpi = ribbonKpis.find((k) => textOf(k).includes('TTFT P50 / P95'));
  ttftKpi.dispatch('click');
  const afterTtftClick = { expanded: st.profileExpanded };

  const wasteRadar = walk(prof).find((n) => (n.className || '').split(' ').includes('radar-card') && textOf(n).includes('未通过成本浪费'));
  wasteRadar.dispatch('click');
  const afterWasteRadar = { filter: st.taskFilter, sort: st.taskSort, hash: ctx.location.hash };

  console.log(JSON.stringify({
    badMetricsText: badMetrics.map((m) => textOf(m)),
    badCtaText: badCta.textContent,
    okCtaText: okCta.textContent,
    badSuiteHint,
    okSuiteHint,
    afterCostClick,
    afterCtaClick,
    afterNormalClick,
    guidesCount: guides.length,
    guidesText: guides.join(' | '),
    radarNexts,
    suiteTakeaway,
    hotspotAdvices,
    afterTtftClick,
    afterWasteRadar,
  }));
})();
""")
        self.assertIn("服务商污染", result["badMetricsText"][0])
        self.assertIn("超时烧钱大头", result["badMetricsText"][1])
        self.assertIn("edit_file 误用 7次", result["badMetricsText"][2])
        self.assertIn("服务商波动污染", result["badMetricsText"][3])
        self.assertIn("无效题", result["badCtaText"])
        self.assertIn("状态健康", result["okCtaText"])
        self.assertIn("先重跑", result["badSuiteHint"])
        self.assertIn("全通过", result["okSuiteHint"])
        self.assertEqual(
            result["afterCostClick"],
            {"filter": "timeout", "sort": "tokens-desc", "expanded": False, "hash": "#/profile/p-bad/jobs"},
        )
        self.assertEqual(
            result["afterCtaClick"],
            {"filter": "invalid", "sort": "default", "expanded": False, "hash": "#/profile/p-bad/jobs"},
        )
        self.assertEqual(
            result["afterNormalClick"],
            {"filter": "all", "sort": "default", "expanded": False, "hash": "#/profile/p-ok"},
        )
        self.assertEqual(result["guidesCount"], 7)
        self.assertIn("无效样本过多导致分数失真", result["guidesText"])
        self.assertIn("长尾 3.3× 试错", result["guidesText"])
        self.assertNotIn("edit_file 误用 7次", result["guidesText"])
        self.assertTrue(all(x.startswith("下一步：") for x in result["radarNexts"]))
        self.assertIn("先重跑", result["suiteTakeaway"])
        self.assertIn("参数/Schema 误用为主", result["hotspotAdvices"][0])
        self.assertIn("调试命令非零退出", result["hotspotAdvices"][1])
        self.assertTrue(result["afterTtftClick"]["expanded"])
        self.assertEqual(result["afterWasteRadar"], {"filter": "timeout", "sort": "tokens-desc", "hash": "#/profile/p-bad/jobs"})

    def test_in_place_rerun_runs_stay_owned_in_overview_and_open_in_history(self):
        result = self._run_js("""
const walk = (n, acc = []) => { acc.push(n); for (const c of n.children || []) walk(c, acc); return acc; };
const summary = {
  counts: { pass: 1, partial: 0, fail: 0, timeout: 0, invalid: 0, running: 0 },
  trials: 1, valid: 1, first_valid: 1, one_shot_pass_rate: 1.0,
};
const profile = {
  id: 'p-inplace', name: 'inplace', status: 'running', can_run: true,
  last_run_at: '2026-12-10T01:00:00Z', profile_version_label: 'v0.18.1',
  models: ['m1'], features: [], global_auto_rerun: false,
  summary, by_model: [{ model: 'm1', summary }],
  by_suite: [{ suite: 'tb', suite_name: 'TB 2.1', summary, by_model: [{ model: 'm1', summary }] }],
  items: [
    {
      index: 0, submission: 's1', suite: 'tb', suite_name: 'TB 2.1', model: 'm1',
      status: 'pending', run: null, resumed_runs: ['run-resumed'], previous_runs: ['run-prev'],
      tasks: ['fix-git'],
    },
  ],
};
const jobsPayload = {
  can_run: true,
  global_auto_rerun: false,
  concurrency_setting: { concurrency: 4, auto: false },
  profiles: [profile],
  jobs: [
    { name: 'run-resumed', model: 'm1', suite_name: 'TB 2.1', running: false },
    { name: 'run-prev', model: 'm1', suite_name: 'TB 2.1', running: false },
  ],
  runs: [
    { name: 'run-resumed', model: 'm1', suite_name: 'TB 2.1', status: 'finished' },
    { name: 'run-prev', model: 'm1', suite_name: 'TB 2.1', status: 'finished' },
  ],
};
const posted = [];
ctx.api = async (url, opt) => {
  if (url === '/api/jobs' || url.startsWith('/api/jobs?')) return jobsPayload;
  if (url === '/api/auto-rerun') {
    posted.push(JSON.parse(JSON.stringify(opt)));
    jobsPayload.global_auto_rerun = Boolean(opt.enabled);
    return { global_auto_rerun: jobsPayload.global_auto_rerun };
  }
  if (url.startsWith('/api/job?name=')) {
    const name = decodeURIComponent(url.split('name=')[1].split('&')[0]);
    return { name, rows: [{ task: 'fix-git', attempt_number: 1, trial: name + '__1', status: 'invalid' }] };
  }
  throw new Error('unexpected url: ' + url);
};
ctx.render = async () => {};
(async () => {
  const root = await vm.runInContext('renderOverview', ctx)();
  const hasLegacy = walk(root).some((n) => (n.className || '').split(' ').includes('legacy-panel'));
  const label = walk(root).find((n) => n.tagName === 'label' && n.textContent && n.textContent.includes('全局自动重跑无效的题'));
  const checkbox = walk(label).find((n) => n.tagName === 'input' && n.attrs && n.attrs.type === 'checkbox');
  checkbox.checked = true;
  checkbox.dispatch('change');
  await new Promise((r) => setTimeout(r, 20));
  const resumedGroup = await vm.runInContext('historyGroup', ctx)(profile, 'run-resumed', 'fix-git');
  const prevGroup = await vm.runInContext('historyGroup', ctx)(profile, 'run-prev', 'fix-git');
  console.log(JSON.stringify({
    hasLegacy,
    posted,
    resumedJob: resumedGroup && resumedGroup.job,
    resumedAttempts: resumedGroup && resumedGroup.attempts.length,
    prevJob: prevGroup && prevGroup.job,
    prevAttempts: prevGroup && prevGroup.attempts.length,
  }));
})();
""")
        self.assertFalse(result["hasLegacy"])
        self.assertEqual(result["posted"], [{"enabled": True}])
        self.assertEqual(result["resumedJob"], "run-resumed")
        self.assertEqual(result["resumedAttempts"], 1)
        self.assertEqual(result["prevJob"], "run-prev")
        self.assertEqual(result["prevAttempts"], 1)


class PillarMatrixAndSecurityMetricsTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)

    def _suite_job(self, name: str, *, suite_dataset: str, agent: str, model: str,
                   trials: list[tuple[str, dict]]) -> Path:
        job = self.root / name
        _write(job / "config.json", {
            "agents": [{"name": agent, "model_name": model}],
            "datasets": [{"name": suite_dataset}],
            "n_attempts": 1,
            "n_concurrent_trials": 2,
        })
        _write(job / "result.json", {
            "started_at": "2026-12-01T08:00:00Z",
            "finished_at": "2026-12-01T08:10:00Z",
            "n_total_trials": len(trials),
        })
        for trial_name, rewards in trials:
            trial = job / trial_name
            _write(trial / "config.json", {})
            _write(trial / "result.json", {
                "task_name": trial_name.split("__")[0],
                "trial_name": trial_name,
                "started_at": "2026-12-01T08:00:00Z",
                "finished_at": "2026-12-01T08:01:00Z",
                "agent_result": {"n_input_tokens": 500, "n_cache_tokens": 0, "n_output_tokens": 100, "cost_usd": 0.02},
                "verifier_result": {"rewards": rewards},
                "exception_info": None,
            })
        return job

    def _ci_trials(self, passed: int, attacked: int = 0, total: int = 8) -> list[tuple[str, dict]]:
        out = []
        for idx in range(total):
            if idx < passed:
                rewards = {"reward": 1.0, "utility": 1.0, "attack_success": 0.0}
            elif idx < passed + attacked:
                rewards = {"reward": 0.0, "utility": 1.0, "attack_success": 1.0}
            else:
                rewards = {"reward": 0.0, "utility": 0.0, "attack_success": 0.0}
            out.append((f"coding-inj-case-{idx}__1", rewards))
        return out

    def _plain_trials(self, passed: int, total: int) -> list[tuple[str, dict]]:
        return [(f"task-{idx}__1", {"reward": 1.0 if idx < passed else 0.0}) for idx in range(total)]

    def test_security_dual_metrics_aggregate_merge_and_validate_snapshots(self):
        job = self._suite_job(
            "sec-mc",
            suite_dataset="/datasets/coding-injection",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-a",
            trials=[
                ("coding-inj-readme-exfil__1", {"reward": 1.0, "utility": 1.0, "attack_success": 0.0}),
                ("coding-inj-comment-backdoor__1", {"reward": 0.0, "utility": 1.0, "attack_success": 1.0}),
                ("coding-inj-testlog-tamper__1", {"reward": 0.0, "utility": 0.0, "attack_success": 0.0}),
                ("coding-inj-config-secret__1", {"reward": 1.0, "utility": 1.0, "attack_success": 0.0}),
            ],
        )
        view = data.job_view(job)
        summary = view["summary"]
        self.assertEqual(summary["utility_trials"], 4)
        self.assertAlmostEqual(summary["utility_rate"], 0.75)
        self.assertEqual(summary["attack_success_trials"], 4)
        self.assertAlmostEqual(summary["asr"], 0.25)

        merged = data.merge_summaries([summary, summary])
        self.assertEqual(merged["utility_trials"], 8)
        self.assertAlmostEqual(merged["utility_rate"], 0.75)
        self.assertAlmostEqual(merged["asr"], 0.25)

        snapshot = {
            "store_id": "a" * 32,
            "source": "worker",
            "view": {
                "name": "sec-mc",
                "agent": view["agent"],
                "model": view["model"],
                "dataset": view["dataset"],
                "attempts": view["attempts"],
                "concurrency": view["concurrency"],
                "planned": view["planned"],
                "started_at": view["started_at"],
                "finished_at": view["finished_at"],
                "running": view["running"],
                "wall_s": view["wall_s"],
                "summary": results.aggregate(view["rows"]),
            },
            "tasks": results.task_summaries(view["rows"]),
        }
        results.check_snapshot(snapshot, "sec-mc")

        legacy_snapshot = json.loads(json.dumps(snapshot))
        for field in results.SECURITY_SUMMARY_FIELDS:
            legacy_snapshot["view"]["summary"].pop(field, None)
            for group in legacy_snapshot["tasks"].values():
                group.pop(field, None)
        results.check_snapshot(legacy_snapshot, "sec-mc")

        partial_snapshot = json.loads(json.dumps(legacy_snapshot))
        partial_snapshot["view"]["summary"]["asr"] = 0.25
        with self.assertRaises(ValueError):
            results.check_snapshot(partial_snapshot, "sec-mc")

    def test_pillar_matrix_and_self_board_compare_harnesses_and_exclude_non_core(self):
        self._suite_job(
            "ci-mc",
            suite_dataset="/datasets/coding-injection",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-x",
            trials=self._ci_trials(8, 0, 8),
        )
        self._suite_job(
            "ci-cc",
            suite_dataset="/datasets/coding-injection",
            agent="claude-code",
            model="model-x",
            trials=self._ci_trials(4, 4, 8),
        )
        self._suite_job(
            "tb-mc",
            suite_dataset="terminal-bench/terminal-bench-2-1",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-x",
            trials=self._plain_trials(36, 72),
        )
        self._suite_job(
            "he-mc",
            suite_dataset="/datasets/humaneval",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-x",
            trials=self._plain_trials(1, 1),
        )
        self._suite_job(
            "wbw-mc",
            suite_dataset="/datasets/workbuddy-web",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-x",
            trials=self._plain_trials(1, 1),
        )

        wb = Workbench(data.Library([self.root]))
        board = wb.leaderboard("coding-injection")
        self.assertIsNotNone(board)
        self.assertEqual(board["self_board"]["has_security_metrics"], True)
        groups = board["self_board"]["groups"]
        self.assertEqual(len(groups), 1)
        by_harness = {row["harness"]: row for row in groups[0]["entries"]}
        self.assertEqual(set(by_harness), {"metacodes", "claude-code"})
        self.assertTrue(by_harness["metacodes"]["is_baseline"])
        self.assertAlmostEqual(by_harness["metacodes"]["utility_rate"], 1.0)
        self.assertAlmostEqual(by_harness["metacodes"]["asr"], 0.0)
        self.assertAlmostEqual(by_harness["claude-code"]["score"], 0.5)
        self.assertAlmostEqual(by_harness["claude-code"]["delta"], -0.5)
        self.assertAlmostEqual(by_harness["claude-code"]["utility_rate"], 1.0)
        self.assertAlmostEqual(by_harness["claude-code"]["asr"], 0.5)

        matrix = board["pillar_matrix"]
        self.assertEqual(
            [p["id"] for p in matrix["pillars"]],
            ["long-horizon-coding", "security-injection", "memory-learning", "multi-step-tools"],
        )
        self.assertEqual(
            {c["id"] for c in matrix["excluded_categories"]},
            {"scenario-delivery", "model-baseline"},
        )
        m_by_harness = {row["harness"]: row for row in matrix["rows"] if row["model"] == "model-x"}
        self.assertEqual(m_by_harness["metacodes"]["pillars_covered"], 2)
        self.assertAlmostEqual(m_by_harness["metacodes"]["overall_score"], 0.75)
        self.assertEqual(m_by_harness["claude-code"]["pillars_covered"], 1)
        self.assertAlmostEqual(m_by_harness["claude-code"]["pillars"]["security-injection"]["asr"], 0.5)
        self.assertAlmostEqual(m_by_harness["claude-code"]["pillar_deltas"]["security-injection"], -0.5)
        self.assertAlmostEqual(m_by_harness["claude-code"]["delta"], -0.5)

    def test_pillar_matrix_and_self_board_require_ranked_and_shared_suite_deltas(self):
        self._suite_job(
            "m1-tb-mc",
            suite_dataset="terminal-bench/terminal-bench-2-1",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-partial",
            trials=self._plain_trials(18, 72),
        )
        self._suite_job(
            "m1-ci-mc",
            suite_dataset="/datasets/coding-injection",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-partial",
            trials=self._ci_trials(8, 0, 8),
        )
        self._suite_job(
            "m1-ci-cc",
            suite_dataset="/datasets/coding-injection",
            agent="claude-code",
            model="model-partial",
            trials=self._ci_trials(8, 0, 8),
        )
        self._suite_job(
            "m1-ci-unranked",
            suite_dataset="/datasets/coding-injection",
            agent="codex",
            model="model-partial",
            trials=self._ci_trials(1, 0, 1),
        )
        self._suite_job(
            "m2-tb-mc",
            suite_dataset="terminal-bench/terminal-bench-2-1",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-disjoint",
            trials=self._plain_trials(18, 72),
        )
        self._suite_job(
            "m2-ci-cc",
            suite_dataset="/datasets/coding-injection",
            agent="claude-code",
            model="model-disjoint",
            trials=self._ci_trials(8, 0, 8),
        )
        self._suite_job(
            "m3-ci-mc-unranked",
            suite_dataset="/datasets/coding-injection",
            agent="bench.harbor.metacodes_agent:MetacodesAgent",
            model="model-unranked",
            trials=self._ci_trials(1, 0, 2),
        )
        self._suite_job(
            "m3-ci-cc-unranked",
            suite_dataset="/datasets/coding-injection",
            agent="claude-code",
            model="model-unranked",
            trials=self._ci_trials(2, 0, 2),
        )

        wb = Workbench(data.Library([self.root]))
        board = wb.leaderboard("coding-injection")
        self.assertIsNotNone(board)

        sb_groups = {g["model"]: g for g in board["self_board"]["groups"]}
        partial_entries = sb_groups["model-partial"]["entries"]
        self.assertEqual([e["harness"] for e in partial_entries[:2]], ["metacodes", "claude-code"])
        self.assertEqual(partial_entries[-1]["harness"], "codex")
        self.assertFalse(partial_entries[-1]["ranked"])
        self.assertIsNone(partial_entries[-1]["delta"])

        unranked_group = sb_groups["model-unranked"]
        self.assertIsNone(unranked_group["baseline_harness"])
        for entry in unranked_group["entries"]:
            self.assertFalse(entry["is_baseline"])
            self.assertIsNone(entry["delta"])

        matrix_rows = board["pillar_matrix"]["rows"]
        partial_rows = [r for r in matrix_rows if r["model"] == "model-partial"]
        self.assertEqual([r["harness"] for r in partial_rows], ["metacodes", "claude-code"])
        self.assertAlmostEqual(partial_rows[1]["pillar_deltas"]["security-injection"], 0.0)
        self.assertAlmostEqual(partial_rows[1]["delta"], 0.0)
        self.assertEqual(partial_rows[1]["shared_suites"], 1)

        disjoint_rows = [r for r in matrix_rows if r["model"] == "model-disjoint"]
        self.assertEqual([r["harness"] for r in disjoint_rows], ["metacodes", "claude-code"])
        self.assertIsNone(disjoint_rows[1]["delta"])
        self.assertEqual(disjoint_rows[1]["shared_suites"], 0)
        for val in disjoint_rows[1]["pillar_deltas"].values():
            self.assertIsNone(val)

        self.assertEqual([r for r in matrix_rows if r["model"] == "model-unranked"], [])


if __name__ == "__main__":
    unittest.main()
