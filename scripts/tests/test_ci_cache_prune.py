from __future__ import annotations

import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io
import json
import os
from pathlib import Path
import sys
import threading
import unittest
from unittest import mock
import urllib.error
import urllib.parse

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ci_cache_prune  # noqa: E402


def make_cache(cache_id: int, key: str, ref: str = "refs/heads/main", size: int = 1024) -> dict:
    return {
        "id": cache_id,
        "key": key,
        "ref": ref,
        "size_in_bytes": size,
    }


class LoopbackHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def server_bind(self) -> None:
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        self.server_name = "127.0.0.1"
        self.server_port = self.server_address[1]


class PlanPruneTest(unittest.TestCase):
    def test_prunes_older_runs_only_for_lines_saved_by_current_run(self) -> None:
        caches = [
            make_cache(1, "zig-0.16.0-Linux-X64-gates-core-run-100-1", size=200),
            make_cache(2, "zig-0.16.0-Linux-X64-gates-core-run-200-1", size=210),
            make_cache(3, "zig-0.16.0-Linux-X64-gates-units-run-100-1", size=700),
            make_cache(4, "zig-0.16.0-Windows-X64-agentcore-gate-run-150-1", size=350),
            make_cache(5, "lean-Linux-X64-abcdef1234", size=300),
            make_cache(6, "setup-zig-tarball-zig-x86_64-linux-0.16.0", size=50),
            make_cache(7, "setup-uv-2-x86_64-unknown-linux-gnu-abc", size=70),
        ]
        plan = ci_cache_prune.plan_prune(caches, current_run_id=200, target_ref="refs/heads/main")
        self.assertEqual(plan.matched_lines, 3)
        self.assertEqual(plan.eligible_lines, 1)
        self.assertEqual([e.cache_id for e in plan.superseded], [1])

    def test_keeps_newest_attempt_of_current_run_and_prunes_earlier_attempts(self) -> None:
        caches = [
            make_cache(10, "zig-0.16.0-Linux-X64-gates-checks-run-100-1"),
            make_cache(11, "zig-0.16.0-Linux-X64-gates-checks-run-200-1"),
            make_cache(12, "zig-0.16.0-Linux-X64-gates-checks-run-200-2"),
        ]
        plan = ci_cache_prune.plan_prune(caches, current_run_id=200, target_ref="refs/heads/main")
        self.assertEqual([e.cache_id for e in plan.superseded], [10, 11])

    def test_never_prunes_newer_run_id_or_other_refs(self) -> None:
        caches = [
            make_cache(20, "zig-0.16.0-macOS-ARM64-gates-product-run-100-1"),
            make_cache(21, "zig-0.16.0-macOS-ARM64-gates-product-run-200-1"),
            make_cache(22, "zig-0.16.0-macOS-ARM64-gates-product-run-300-1"),
            make_cache(23, "zig-0.16.0-macOS-ARM64-gates-product-run-100-1", ref="refs/pull/42/merge"),
        ]
        plan = ci_cache_prune.plan_prune(caches, current_run_id=200, target_ref="refs/heads/main")
        self.assertEqual([e.cache_id for e in plan.superseded], [20])

    def test_deduplicates_ids_ignores_malformed_and_handles_future_zig_versions(self) -> None:
        caches = [
            {"id": True, "key": "zig-0.16.0-Linux-X64-sdk-run-100-1", "ref": "refs/heads/main"},
            {"id": 0, "key": "zig-0.16.0-Linux-X64-sdk-run-100-1", "ref": "refs/heads/main"},
            {"id": -5, "key": "zig-0.16.0-Linux-X64-sdk-run-100-1", "ref": "refs/heads/main"},
            {"id": "99", "key": "zig-0.16.0-Linux-X64-sdk-run-100-1", "ref": "refs/heads/main"},
            make_cache(29, "zig-0.17.1-Linux-X64-sdk-run-100-1\n"),
            make_cache(30, "zig-0.17.1-Linux-X64-sdk-run-100-1"),
            make_cache(30, "zig-0.17.1-Linux-X64-sdk-run-100-1"),
            make_cache(31, "zig-0.17.1-Linux-X64-sdk-run-200-1"),
        ]
        plan = ci_cache_prune.plan_prune(caches, current_run_id=200, target_ref="refs/heads/main")
        self.assertEqual([e.cache_id for e in plan.superseded], [30])


class ValidationTest(unittest.TestCase):
    def test_rejects_invalid_repositories_and_api_bases(self) -> None:
        for bad_repo in ("invalid", "owner/repo\n", "owner/..", "../repo", "owner/repo/extra"):
            with self.subTest(repo=bad_repo), self.assertRaises(ValueError):
                ci_cache_prune.validate_repository(bad_repo)
        self.assertEqual(ci_cache_prune.validate_repository("metask-ai/metacodes"), "metask-ai/metacodes")

        for bad_url in ("file:///etc/passwd", "http://api.github.com", "https://", "ftp://127.0.0.1"):
            with self.subTest(url=bad_url), self.assertRaises(ValueError):
                ci_cache_prune.validate_api_base(bad_url)
        self.assertEqual(ci_cache_prune.validate_api_base("https://api.github.com/"), "https://api.github.com")
        self.assertEqual(ci_cache_prune.validate_api_base("http://127.0.0.1:8080/"), "http://127.0.0.1:8080")


class ExecutePruneTest(unittest.TestCase):
    def test_deletes_superseded_and_treats_absent_as_non_error(self) -> None:
        caches = [
            make_cache(1, "zig-0.16.0-Linux-X64-cli-pty-run-10-1", size=1024 * 1024),
            make_cache(2, "zig-0.16.0-Linux-X64-cli-pty-run-11-1", size=2 * 1024 * 1024),
            make_cache(3, "zig-0.16.0-Linux-X64-cli-pty-run-20-1", size=1024 * 1024),
        ]
        calls = []

        def delete(cache_id: int) -> bool:
            calls.append(cache_id)
            return cache_id != 2

        out, err = io.StringIO(), io.StringIO()
        rc = ci_cache_prune.execute_prune(
            lambda _ref: caches,
            delete,
            current_run_id=20,
            target_ref="refs/heads/main",
            dry_run=False,
            out=out,
            err=err,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [1, 2])
        self.assertEqual(err.getvalue(), "")
        self.assertIn("deleted zig-0.16.0-Linux-X64-cli-pty-run-10-1", out.getvalue())
        self.assertIn("already absent zig-0.16.0-Linux-X64-cli-pty-run-11-1", out.getvalue())
        self.assertIn("deleted=1 failures=0 reclaimed=1.0 MiB", out.getvalue())

    def test_dry_run_never_invokes_delete(self) -> None:
        caches = [
            make_cache(1, "zig-0.16.0-Linux-X64-sdk-run-10-1", size=2 * 1024 * 1024),
            make_cache(2, "zig-0.16.0-Linux-X64-sdk-run-20-1", size=2 * 1024 * 1024),
        ]
        calls = []
        out, err = io.StringIO(), io.StringIO()
        rc = ci_cache_prune.execute_prune(
            lambda _ref: caches,
            lambda cid: calls.append(cid) or True,
            current_run_id=20,
            target_ref="refs/heads/main",
            dry_run=True,
            out=out,
            err=err,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [])
        self.assertIn("would delete zig-0.16.0-Linux-X64-sdk-run-10-1", out.getvalue())
        self.assertIn("would reclaim=2.0 MiB", out.getvalue())

    def test_delete_failure_closes_http_error_logs_message_and_continues(self) -> None:
        caches = [
            make_cache(1, "zig-0.16.0-Linux-X64-sdk-run-10-1", size=1024),
            make_cache(2, "zig-0.16.0-Linux-X64-sdk-run-15-1", size=1024),
            make_cache(3, "zig-0.16.0-Linux-X64-sdk-run-20-1", size=1024),
        ]

        def delete(cache_id: int) -> bool:
            if cache_id == 1:
                raise urllib.error.HTTPError(
                    "https://api.github.com",
                    403,
                    "Forbidden",
                    {},
                    io.BytesIO(b'{"message":"Resource not accessible by integration"}'),
                )
            return True

        out, err = io.StringIO(), io.StringIO()
        rc = ci_cache_prune.execute_prune(
            lambda _ref: caches,
            delete,
            current_run_id=20,
            target_ref="refs/heads/main",
            dry_run=False,
            out=out,
            err=err,
        )
        self.assertEqual(rc, 1)
        self.assertIn("Resource not accessible by integration", err.getvalue())
        self.assertIn("deleted=1 failures=1", out.getvalue())

    def test_list_failure_returns_nonzero(self) -> None:
        def failing_list(_ref: str) -> list:
            raise RuntimeError("network down")

        out, err = io.StringIO(), io.StringIO()
        rc = ci_cache_prune.execute_prune(
            failing_list,
            lambda _cid: True,
            current_run_id=20,
            target_ref="refs/heads/main",
            dry_run=False,
            out=out,
            err=err,
        )
        self.assertEqual(rc, 1)
        self.assertIn("cache prune list failed: network down", err.getvalue())


class GitHubCacheApiHttpTest(unittest.TestCase):
    def _start_server(self, state: dict) -> LoopbackHTTPServer:
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _format: str, *_args: object) -> None:
                return

            def do_GET(self) -> None:
                parsed = urllib.parse.urlsplit(self.path)
                query = urllib.parse.parse_qs(parsed.query)
                state["requests"].append(
                    ("GET", parsed.path, query, self.headers.get("Authorization"), self.headers.get("X-GitHub-Api-Version"))
                )
                if state.get("raw_get_body") is not None:
                    body = state["raw_get_body"]
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(body)
                    return
                page = int(query.get("page", ["1"])[0])
                pages = state["pages"]
                batch = pages.get(page, [])
                payload = {"total_count": state["total_count"], "actions_caches": batch}
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(payload).encode("utf-8"))

            def do_DELETE(self) -> None:
                state["requests"].append(
                    ("DELETE", self.path, {}, self.headers.get("Authorization"), self.headers.get("X-GitHub-Api-Version"))
                )
                cache_id = int(self.path.rsplit("/", 1)[-1])
                status = state.get("delete_status", {}).get(cache_id, 204)
                self.send_response(status)
                if status >= 400:
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(json.dumps({"message": f"status {status}"}).encode("utf-8"))
                else:
                    self.end_headers()

        server = LoopbackHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def test_paginates_encodes_ref_and_handles_204_404_500(self) -> None:
        state = {
            "requests": [],
            "total_count": 3,
            "pages": {
                1: [
                    make_cache(1, "zig-0.16.0-Linux-X64-sdk-run-10-1", size=100),
                    make_cache(2, "zig-0.16.0-Linux-X64-sdk-run-15-1", size=100),
                ],
                2: [
                    make_cache(3, "zig-0.16.0-Linux-X64-sdk-run-20-1", size=100),
                ],
            },
            "delete_status": {1: 204, 2: 404, 99: 500},
        }
        server = self._start_server(state)
        api = ci_cache_prune.GitHubCacheApi(
            "metask-ai/metacodes",
            "secret-token",
            api_base=f"http://127.0.0.1:{server.server_port}",
            page_size=2,
            max_pages=5,
        )
        found = api.list_caches("refs/heads/main")
        self.assertEqual([c["id"] for c in found], [1, 2, 3])
        self.assertEqual(state["requests"][0][1], "/repos/metask-ai/metacodes/actions/caches")
        self.assertEqual(state["requests"][0][2]["ref"], ["refs/heads/main"])
        self.assertEqual(state["requests"][0][2]["sort"], ["created_at"])
        self.assertEqual(state["requests"][0][2]["direction"], ["desc"])
        self.assertEqual(state["requests"][0][3], "Bearer secret-token")
        self.assertEqual(state["requests"][0][4], ci_cache_prune.API_VERSION)

        self.assertTrue(api.delete_cache(1))
        self.assertFalse(api.delete_cache(2))
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            api.delete_cache(99)
        self.assertEqual(ctx.exception.code, 500)
        self.assertIn("status 500", ci_cache_prune.format_http_error(ctx.exception))

    def test_raises_on_non_dict_payload_or_page_cap_overflow(self) -> None:
        state = {"requests": [], "raw_get_body": b"[]"}
        server = self._start_server(state)
        api = ci_cache_prune.GitHubCacheApi(
            "metask-ai/metacodes",
            "tok",
            api_base=f"http://127.0.0.1:{server.server_port}",
            page_size=1,
            max_pages=1,
        )
        with self.assertRaises(ValueError):
            api.list_caches("refs/heads/main")

        state["raw_get_body"] = None
        state["total_count"] = 5
        state["pages"] = {1: [make_cache(1, "zig-0.16.0-Linux-X64-sdk-run-10-1")]}
        with self.assertRaises(RuntimeError):
            api.list_caches("refs/heads/main")

    def test_main_resolves_env_and_best_effort_masks_setup_and_runtime_errors(self) -> None:
        state = {
            "requests": [],
            "total_count": 2,
            "pages": {
                1: [
                    make_cache(1, "zig-0.16.0-Linux-X64-sdk-run-10-1", size=1024),
                    make_cache(2, "zig-0.16.0-Linux-X64-sdk-run-20-1", size=1024),
                ]
            },
            "delete_status": {1: 500},
        }
        server = self._start_server(state)
        base_url = f"http://127.0.0.1:{server.server_port}"

        for bad_argv, expected_err in (
            (["--repository", "invalid", "--run-id", "20"], "cache prune setup failed"),
            (["--repository", "metask-ai/metacodes", "--run-id", "0"], "run-id must be positive"),
            (["--repository", "metask-ai/metacodes", "--run-id", "20", "--ref", ""], "ref must not be empty"),
        ):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertEqual(ci_cache_prune.main(bad_argv), 1)
                self.assertEqual(ci_cache_prune.main([*bad_argv, "--best-effort"]), 0)
            self.assertIn(expected_err, err.getvalue())

        env = {"GITHUB_TOKEN": "fallback-token", "GITHUB_API_URL": base_url}
        with mock.patch.dict(os.environ, env, clear=True):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc_strict = ci_cache_prune.main(["--repository", "metask-ai/metacodes", "--run-id", "20"])
                rc_soft = ci_cache_prune.main(["--repository", "metask-ai/metacodes", "--run-id", "20", "--best-effort"])
            self.assertEqual(rc_strict, 1)
            self.assertEqual(rc_soft, 0)
            self.assertIn("status 500", err.getvalue())


if __name__ == "__main__":
    unittest.main()
