from __future__ import annotations

import argparse
import http.client
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import cli, suites
from bench.harbor.bench import data, datasets
from bench.harbor.bench.runner import RunManager, atomic_json, settings
from bench.harbor.bench.workbench import Workbench
from bench.harbor.viewer import server
from bench.tests.posix_only import POSIX

REPO_ROOT = Path(__file__).resolve().parents[2]


def _make_task_dir(root: Path, task_id: str) -> Path:
    task_dir = root / task_id
    task_dir.mkdir(parents=True, exist_ok=True)
    (task_dir / "task.toml").write_text("[task]\n", encoding="utf-8")
    return task_dir


def _http_request(port: int, method: str, path: str, body=None, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    req_headers = {"Host": f"127.0.0.1:{port}"}
    payload = None
    if body is not None:
        payload = json.dumps(body).encode("utf-8")
        req_headers["Content-Type"] = "application/json"
    if headers:
        req_headers.update(headers)
    try:
        conn.request(method, path, body=payload, headers=req_headers)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        return resp.status, json.loads(raw) if raw else None
    finally:
        conn.close()


class DatasetCoreTests(unittest.TestCase):
    def test_prepare_suite_shared_with_cli_and_clears_stale_override(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "workbench.json"
            stale = root / "stale-dir"
            _make_task_dir(stale, "old-task")
            atomic_json(config, {"datasets": {"coding-injection": str(stale)}})
            cfg = settings(config)

            args = argparse.Namespace(suite="coding-injection")
            result = cli.prepare_suite(args, root, config, cfg)

            self.assertEqual(result["suite"], "coding-injection")
            self.assertEqual(result["task_count"], 8)
            self.assertEqual(Path(result["dataset"]), (root / "datasets" / "coding-injection").resolve())
            saved = settings(config)
            self.assertNotIn("coding-injection", saved.get("datasets", {}))
            self.assertNotIn("coding-injection", cfg.get("datasets", {}))

    def test_prepare_suite_persists_custom_returned_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "workbench.json"
            alt = root / "alt-output"

            fake_module = types.SimpleNamespace(
                prepare=lambda dest: (_make_task_dir(alt, "custom-1"), alt)[1],
            )
            with patch.object(suites, "adapter_module", return_value=fake_module):
                result = datasets.prepare_suite("humaneval", root, config_path=config)

            self.assertEqual(result["suite"], "humaneval")
            self.assertEqual(result["task_count"], 1)
            self.assertEqual(Path(result["dataset"]), alt.resolve())
            self.assertEqual(settings(config)["datasets"]["humaneval"], str(alt.resolve()))

    def test_prepare_suite_rejects_registry_suite(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(ValueError, "不需要准备数据集"):
                datasets.prepare_suite("terminal-bench-2.1", Path(tmp))

    def test_configure_dataset_dir_validates_persists_and_clears(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "workbench.json"
            custom = root / "my-humaneval"
            _make_task_dir(custom, "he-0")
            _make_task_dir(custom, "he-1")

            saved = datasets.configure_dataset_dir(config, "humaneval", str(custom))
            self.assertTrue(saved["configured"])
            self.assertTrue(saved["ready"])
            self.assertEqual(saved["task_count"], 2)
            self.assertEqual(Path(saved["dataset_path"]), custom.resolve())
            self.assertEqual(settings(config)["datasets"]["humaneval"], str(custom.resolve()))

            cleared = datasets.configure_dataset_dir(config, "humaneval", "")
            self.assertFalse(cleared["configured"])
            self.assertFalse(cleared["ready"])
            self.assertIsNone(cleared["task_count"])
            self.assertNotIn("datasets", settings(config))

    def test_validate_dataset_dir_rejects_invalid_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            empty_dir = root / "empty"
            empty_dir.mkdir()
            wrong_suite = root / "wrong-suite"
            _make_task_dir(wrong_suite, "task-a")
            (wrong_suite / ".metacodes-dataset.json").write_text(
                json.dumps({"suite": "mbpp"}),
                encoding="utf-8",
            )

            with self.assertRaisesRegex(ValueError, "字符串"):
                datasets.validate_dataset_dir("humaneval", 123)
            with self.assertRaisesRegex(ValueError, "绝对路径"):
                datasets.validate_dataset_dir("humaneval", "relative/path")
            with self.assertRaisesRegex(ValueError, "不存在"):
                datasets.validate_dataset_dir("humaneval", str(root / "missing"))
            with self.assertRaisesRegex(ValueError, "未找到有效"):
                datasets.validate_dataset_dir("humaneval", str(empty_dir))
            with self.assertRaisesRegex(ValueError, "属于 mbpp"):
                datasets.validate_dataset_dir("humaneval", str(wrong_suite))

    def test_dataset_info_never_exposes_secret_value(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            secret = "hf_secret_token_never_expose_12345"
            ctx = suites.Context({}, root, env={"HF_TOKEN": secret, "HF_ENDPOINT": "https://hf-mirror.example"})
            livemath_info = suites.dataset_info(suites.get("livemath"), ctx)
            gaia_info = suites.dataset_info(suites.get("gaia2-cli"), ctx)

            self.assertTrue(livemath_info["requires_hf_token"])
            self.assertTrue(livemath_info["hf_token_configured"])
            self.assertNotIn(secret, json.dumps(livemath_info))
            self.assertTrue(gaia_info["supports_hf_endpoint"])
            self.assertEqual(gaia_info["hf_endpoint"], "https://hf-mirror.example")


@unittest.skipUnless(POSIX, "subprocess dataset preparation tests require POSIX")
class DatasetHTTPTests(unittest.TestCase):
    def _start_server(self, root: Path, writable: bool = True):
        jobs_dir = root / "jobs"
        jobs_dir.mkdir(parents=True, exist_ok=True)
        config = root / "workbench.json"
        if not config.exists():
            atomic_json(config, {"jobs_dir": str(jobs_dir)})
        library = data.Library([jobs_dir])
        manager = RunManager(jobs_dir, config) if writable else None
        wb = Workbench(library, manager)
        httpd = server.make_server(wb, "127.0.0.1", 0)
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        return httpd.server_address[1], wb, config

    def _wait_dataset_done(self, port: int, suite_id: str, timeout: float = 15.0):
        deadline = time.monotonic() + timeout
        last = None
        while time.monotonic() < deadline:
            status, body = _http_request(port, "GET", f"/api/datasets?suite={suite_id}")
            self.assertEqual(status, 200)
            last = body.get("dataset")
            if last and last.get("status") not in (None, "running"):
                return last
            time.sleep(0.1)
        self.fail(f"dataset preparation did not settle for {suite_id}: {last}")

    def test_http_prepare_coding_injection_end_to_end(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            port, _, _ = self._start_server(root)

            status, before_suite = _http_request(port, "GET", "/api/suite?id=coding-injection")
            self.assertEqual(status, 200)
            self.assertTrue(before_suite["error"])
            self.assertEqual(before_suite["tasks"], [])

            status, started = _http_request(
                port,
                "POST",
                "/api/datasets/prepare",
                {"suite": "coding-injection"},
                headers={"Origin": f"http://127.0.0.1:{port}"},
            )
            self.assertEqual(status, 202)
            self.assertEqual(started["suite"], "coding-injection")
            self.assertEqual(started["status"], "running")

            final = self._wait_dataset_done(port, "coding-injection")
            self.assertEqual(final["status"], "done")
            self.assertEqual(final["task_count"], 8)
            self.assertTrue(final["log"])

            status, after_suite = _http_request(port, "GET", "/api/suite?id=coding-injection")
            self.assertEqual(status, 200)
            self.assertIsNone(after_suite.get("error"))
            self.assertEqual(len(after_suite["tasks"]), 8)

            status, wb_body = _http_request(port, "GET", "/api/workbench")
            self.assertEqual(status, 200)
            entry = next(s for s in wb_body["suites"] if s["id"] == "coding-injection")
            self.assertEqual(entry["suite_reasons"], [])
            self.assertEqual(entry["task_count"], 8)
            self.assertEqual(entry["dataset_config"]["mode"], "local")

    def test_http_config_local_dir_and_reset(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            custom = root / "custom-humaneval"
            _make_task_dir(custom, "he-10")
            _make_task_dir(custom, "he-11")
            port, _, _ = self._start_server(root)
            origin = {"Origin": f"http://127.0.0.1:{port}"}

            status, body = _http_request(
                port,
                "POST",
                "/api/datasets/config",
                {"suite": "humaneval", "path": str(custom)},
                headers=origin,
            )
            self.assertEqual(status, 200)
            self.assertTrue(body["configured"])
            self.assertTrue(body["ready"])
            self.assertEqual(body["task_count"], 2)

            status, suite_body = _http_request(port, "GET", "/api/suite?id=humaneval")
            self.assertEqual(status, 200)
            self.assertEqual(suite_body["tasks"], ["he-10", "he-11"])

            status, wb_body = _http_request(port, "GET", "/api/workbench")
            self.assertEqual(status, 200)
            he = next(s for s in wb_body["suites"] if s["id"] == "humaneval")
            self.assertEqual(he["suite_reasons"], [])
            self.assertEqual(he["task_count"], 2)
            self.assertTrue(he["dataset_config"]["configured"])
            self.assertEqual(Path(he["dataset_config"]["custom_path"]), custom.resolve())

            status, reset = _http_request(
                port,
                "POST",
                "/api/datasets/config",
                {"suite": "humaneval", "path": ""},
                headers=origin,
            )
            self.assertEqual(status, 200)
            self.assertFalse(reset["configured"])
            self.assertFalse(reset["ready"])

            status, bad = _http_request(
                port,
                "POST",
                "/api/datasets/config",
                {"suite": "humaneval", "path": "not-absolute"},
                headers=origin,
            )
            self.assertEqual(status, 400)
            self.assertIn("绝对路径", bad["error"])

    def test_read_only_and_same_origin_guards(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ro_port, _, _ = self._start_server(root, writable=False)
            origin = {"Origin": f"http://127.0.0.1:{ro_port}"}

            for method, path, body in (
                ("GET", "/api/datasets", None),
                ("POST", "/api/datasets/prepare", {"suite": "coding-injection"}),
                ("POST", "/api/datasets/config", {"suite": "coding-injection", "path": ""}),
            ):
                status, _ = _http_request(ro_port, method, path, body, headers=origin)
                self.assertEqual(status, 403, f"expected 403 for {method} {path}")

            rw_port, _, _ = self._start_server(root, writable=True)
            for path, body in (
                ("/api/datasets/prepare", {"suite": "coding-injection"}),
                ("/api/datasets/config", {"suite": "coding-injection", "path": ""}),
            ):
                status, _ = _http_request(
                    rw_port,
                    "POST",
                    path,
                    body,
                    headers={"Origin": "https://evil.example"},
                )
                self.assertEqual(status, 403)

            status, _ = _http_request(rw_port, "GET", "/api/datasets?suite=nonexistent-suite")
            self.assertEqual(status, 404)

    def test_per_suite_concurrency_guard_and_cross_suite_parallel(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            port, wb, _ = self._start_server(root)
            origin = {"Origin": f"http://127.0.0.1:{port}"}
            release = threading.Event()

            class FakeProc:
                def poll(self):
                    return None if not release.is_set() else 0

                def wait(self):
                    release.wait(timeout=5)
                    return 0

            captured = []

            def fake_popen(argv, **kwargs):
                captured.append((argv, kwargs["env"]))
                return FakeProc()

            with patch.object(subprocess, "Popen", side_effect=fake_popen):
                status1, body1 = _http_request(
                    port,
                    "POST",
                    "/api/datasets/prepare",
                    {"suite": "humaneval"},
                    headers=origin,
                )
                self.assertEqual(status1, 202)
                self.assertEqual(body1["status"], "running")

                status2, dup = _http_request(
                    port,
                    "POST",
                    "/api/datasets/prepare",
                    {"suite": "humaneval"},
                    headers=origin,
                )
                self.assertEqual(status2, 400)
                self.assertIn("正在准备中", dup["error"])

                status3, cfg_err = _http_request(
                    port,
                    "POST",
                    "/api/datasets/config",
                    {"suite": "humaneval", "path": ""},
                    headers=origin,
                )
                self.assertEqual(status3, 400)
                self.assertIn("正在准备数据集", cfg_err["error"])

                status4, body4 = _http_request(
                    port,
                    "POST",
                    "/api/datasets/prepare",
                    {"suite": "mbpp"},
                    headers=origin,
                )
                self.assertEqual(status4, 202)
                self.assertEqual(body4["suite"], "mbpp")

                release.set()

            self.assertEqual(len(captured), 2)
            self.assertEqual(wb.datasets.latest("humaneval")["status"], "interrupted")

    def test_hf_token_forwarded_via_env_only_and_redacted_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            secret = "hf_super_secret_token_987654321"
            config = root / "workbench.json"
            atomic_json(config, {})
            progress = root / "dataset-prep" / "livemath" / "job1.json"
            progress.parent.mkdir(parents=True, exist_ok=True)
            progress.write_text(json.dumps({"id": "job1", "suite": "livemath", "status": "running"}), encoding="utf-8")

            seen_env = {}

            def failing_prepare(dest, ctx=None):
                seen_env["HF_TOKEN"] = os.environ.get("HF_TOKEN")
                print("stdout saw " + secret)
                print("stderr saw " + secret, file=sys.stderr)
                raise RuntimeError("upstream failed with " + secret)

            fake_module = types.SimpleNamespace(prepare=failing_prepare)
            with patch.dict(os.environ, {"HF_TOKEN": secret}, clear=False), \
                 patch.object(suites, "adapter_module", return_value=fake_module):
                log_file = progress.with_suffix(".log")
                with log_file.open("w", encoding="utf-8") as handle:
                    old_out, old_err = sys.stdout, sys.stderr
                    sys.stdout = handle
                    sys.stderr = handle
                    try:
                        rc = datasets.main([
                            "--config", str(config),
                            "--suite", "livemath",
                            "--progress", str(progress),
                        ])
                    finally:
                        sys.stdout, sys.stderr = old_out, old_err

            self.assertEqual(rc, 1)
            self.assertEqual(seen_env["HF_TOKEN"], secret)
            progress_text = progress.read_text(encoding="utf-8")
            log_text = log_file.read_text(encoding="utf-8")
            self.assertNotIn(secret, progress_text)
            self.assertNotIn(secret, log_text)
            self.assertIn("[REDACTED]", progress_text)
            self.assertIn("[REDACTED]", log_text)

            manager = datasets.DatasetManager(config)
            latest = manager.latest("livemath")
            self.assertEqual(latest["status"], "failed")
            self.assertNotIn(secret, json.dumps(latest))

            captured = {}

            class DoneProc:
                def poll(self):
                    return 0

                def wait(self):
                    return 0

            def spy_popen(argv, **kwargs):
                captured["argv"] = argv
                captured["env"] = kwargs["env"]
                return DoneProc()

            with patch.object(subprocess, "Popen", side_effect=spy_popen):
                started = manager.start(
                    {"suite": "livemath", "hf_token": secret, "hf_endpoint": "https://hf-mirror.example/"},
                    {"PATH": os.environ.get("PATH", "")},
                    str(REPO_ROOT),
                )

            self.assertNotIn(secret, json.dumps(captured["argv"]))
            self.assertNotIn(secret, json.dumps(started))
            self.assertEqual(captured["env"]["HF_TOKEN"], secret)
            self.assertEqual(captured["env"]["HF_ENDPOINT"], "https://hf-mirror.example")
            self.assertNotIn(secret, config.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
