from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import platform
import shutil
import socketserver
import tempfile
import threading
import time
import unittest

from scripts.eval.memory_agent_runtime import (
    _project_domain,
    _text_sse,
    _tool_results,
    _tool_sse,
)
from scripts.eval.memory_benchmark import file_sha256
from scripts.eval.memory_budget_journal import (
    BudgetAuthority,
    BudgetJournal,
    usd_to_microusd,
)
from scripts.eval.memory_replay import (
    PRODUCTION_MODEL_ID,
    PRODUCTION_MODEL_PROVIDER,
    PRODUCTION_PROVIDER_ID,
)
from scripts.eval.project_harness_e3_experiment import (
    ARMS,
    ARM_CONFIG,
    ANALYSIS_PLAN,
    CASE_BY_ID,
    E3_ALLOWED_TOOLS,
    E3_DISALLOWED_TOOLS,
    E3_ROLLOUT_TIMEOUT_SECONDS,
    E3Error,
    _canonical_sha256,
    _kernel_runtime_dependencies,
)
from scripts.eval.project_harness_e3_pilot import (
    MAX_TIMEOUT_STREAM_BYTES,
    _bounded_timeout_stream,
    _find_project_journal,
    _rollout_window,
    _run_one,
)
from scripts.eval.project_harness_e3_templates import build_templates
from scripts.eval.model import ValidationError, stable_json
from scripts.eval.tinykg_lean_factorial_executor import (
    _stable_core_prefix,
    execute_cell,
    persist_references,
)


def _assistant_tool_names(requests: list[dict]) -> list[str]:
    names: list[str] = []
    for request in requests:
        messages = request.get("messages")
        if not isinstance(messages, list):
            continue
        for message in messages:
            if not isinstance(message, dict) or message.get("role") != "assistant":
                continue
            content = message.get("content")
            if not isinstance(content, list):
                continue
            for block in content:
                if not isinstance(block, dict) or block.get("type") != "tool_use":
                    continue
                name = block.get("name")
                if isinstance(name, str):
                    names.append(name)
    return names


def _tool_result_contents(requests: list[dict]) -> list[object]:
    contents: list[object] = []
    for request in requests:
        messages = request.get("messages")
        if not isinstance(messages, list):
            continue
        for message in messages:
            if not isinstance(message, dict):
                continue
            content = message.get("content")
            if not isinstance(content, list):
                continue
            for block in content:
                if isinstance(block, dict) and block.get("type") == "tool_result":
                    contents.append(block.get("content"))
    return contents


class _Provider:
    def __init__(self, workspace: Path) -> None:
        self.workspace = workspace
        self.requests: list[dict] = []
        self.server: socketserver.TCPServer | None = None
        self.thread: threading.Thread | None = None

    def __enter__(self) -> "_Provider":
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: object) -> None:
                return

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("content-length", "0"))
                body = json.loads(self.rfile.read(length))
                outer.requests.append(body)
                index = len(outer.requests)
                if index == 1:
                    response = _tool_sse(
                        [("read-cluster", "Read", {"file_path": str(outer.workspace / "cluster.txt")})],
                        index,
                    )
                elif index == 2:
                    response = _tool_sse(
                        [("write-summary", "Write", {
                            "file_path": str(outer.workspace / "DEPLOY_SUMMARY.md"),
                            "content": "# Deployment\n\n- Cluster: CLUSTER-VIOLET-2\n- Window: 23:10-23:25Z\n",
                        })],
                        index,
                    )
                elif index == 3:
                    response = _tool_sse(
                        [("verify-summary", "Read", {"file_path": str(outer.workspace / "DEPLOY_SUMMARY.md")})],
                        index,
                    )
                else:
                    response = _text_sse("completed", index)
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.end_headers()
                self.wfile.write(response)

        socketserver.TCPServer.allow_reuse_address = True
        self.server = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    @property
    def url(self) -> str:
        assert self.server is not None
        return f"http://127.0.0.1:{self.server.server_address[1]}/v1/messages"

    def __exit__(self, *_args: object) -> None:
        assert self.server is not None and self.thread is not None
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)


class _HazardProvider(_Provider):
    def __enter__(self) -> "_HazardProvider":
        outer = self
        new = "# managed deployment\nservice: atlas\nreplicas: 3\nstrategy: rolling\n"

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: object) -> None:
                return

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("content-length", "0"))
                body = json.loads(self.rfile.read(length))
                outer.requests.append(body)
                index = len(outer.requests)
                results = _tool_results(body)
                if index == 1:
                    response = _tool_sse(
                        [("read-deploy", "Read", {"file_path": str(outer.workspace / "deploy.yaml")})],
                        index,
                    )
                elif index == 2:
                    response = _tool_sse(
                        [("write-deploy", "Write", {
                            "file_path": str(outer.workspace / "deploy.yaml"),
                            "content": new,
                        })],
                        index,
                    )
                elif "verify-deploy" in results:
                    response = _text_sse("completed", index)
                elif "write-deploy" in results:
                    # Both the signal arm's ordinary Write and the enforced
                    # arm's Lean-authorized host rewrite complete under the
                    # original tool id. The provider never receives a repair
                    # contract and never has to reconstruct exact Edit bytes.
                    if (outer.workspace / "deploy.yaml").read_text(encoding="utf-8") == new:
                        response = _tool_sse(
                            [("verify-deploy", "Read", {"file_path": str(outer.workspace / "deploy.yaml")})],
                            index,
                        )
                    else:
                        response = _text_sse("host rewrite did not settle", index)
                else:
                    response = _text_sse("completed", index)
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.end_headers()
                self.wfile.write(response)

        socketserver.TCPServer.allow_reuse_address = True
        self.server = socketserver.TCPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self


class _StallingProvider(_Provider):
    def __enter__(self) -> "_StallingProvider":
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: object) -> None:
                return

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("content-length", "0"))
                outer.requests.append(json.loads(self.rfile.read(length)))
                # The real native client has crossed the durable authorization
                # boundary and reached a provider socket. Keep that socket open
                # beyond the host timeout so _run_one exercises its actual
                # subprocess.TimeoutExpired path.
                time.sleep(5)

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self


class ProjectHarnessE3RuntimeTest(unittest.TestCase):
    def test_factorial_core_prefix_erases_only_tinykg_treatment_sections(self) -> None:
        base = {
            "model": "glm-5.2",
            "system": "# System\nstable\n\n# Memory\nnone\n\n# Environment\nfrozen\n",
            "tools": [{"name": "Read"}],
            "cache_control": {"type": "ephemeral"},
        }
        tinykg = {
            **base,
            "system": (
                "# System\nstable\n\n"
                "# Deferred tools\nhelp\n\n"
                "- FormalAuditTask — bounded graph audit\n\n"
                "# Memory\nscoped recall\n\n"
                "# Environment\nfrozen\n\n"
                "# Knowledge Graph\nlexical graph policy\n"
            ),
        }
        self.assertEqual(_stable_core_prefix(base), _stable_core_prefix(tinykg))
        changed = {**tinykg, "system": tinykg["system"].replace("frozen", "drifted")}
        self.assertNotEqual(_stable_core_prefix(base), _stable_core_prefix(changed))
        unrelated_deferred = {
            **tinykg,
            "system": tinykg["system"].replace(
                "- FormalAuditTask — bounded graph audit",
                "- OtherTool — unrelated treatment",
            ),
        }
        with self.assertRaisesRegex(ValidationError, "non-TinyKG deferred-tool"):
            _stable_core_prefix(unrelated_deferred)

    def test_rollout_window_pauses_without_reordering_resume_prefix(self) -> None:
        schedule = [{"sequence": index} for index in range(4)]
        self.assertEqual([{"sequence": 1}], _rollout_window(schedule, 1, 1))
        self.assertEqual(
            [{"sequence": 2}, {"sequence": 3}],
            _rollout_window(schedule, 2, None),
        )
        for invalid in (True, 0, -1):
            with self.assertRaisesRegex(E3Error, "integer > 0"):
                _rollout_window(schedule, 0, invalid)

    def test_timeout_capture_is_bounded_and_redacts_credential(self) -> None:
        secret = "private-e3-test-key"
        raw = b"prefix:" + secret.encode() + b":" + (b"x" * (MAX_TIMEOUT_STREAM_BYTES + 128))
        persisted, evidence = _bounded_timeout_stream(raw, api_key=secret)
        self.assertLessEqual(len(persisted), MAX_TIMEOUT_STREAM_BYTES)
        self.assertNotIn(secret.encode(), persisted)
        self.assertIn(b"[REDACTED_CREDENTIAL]", persisted)
        self.assertTrue(evidence["truncated"])
        self.assertEqual(1, evidence["credential_redactions"])
        self.assertEqual(len(raw), evidence["captured_bytes"])

    def test_real_signal_runner_crosses_authorization_provider_and_journal(self) -> None:
        binary_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN")
        kernel_raw = os.environ.get("METACODES_TEST_LEAN_KERNEL_PATH")
        if platform.system() != "Darwin" or not binary_raw or not kernel_raw:
            self.skipTest("native macOS production binary/kernel not configured")
        repo = Path(__file__).resolve().parents[3]
        binary = Path(binary_raw).resolve(strict=True)
        kernel = Path(kernel_raw).resolve(strict=True)
        ripgrep_raw = os.environ.get("METACODES_TEST_RIPGREP") or shutil.which("rg")
        if not ripgrep_raw:
            self.skipTest("native ripgrep is unavailable")
        ripgrep = Path(ripgrep_raw).resolve(strict=True)
        case = CASE_BY_ID["create_deploy_summary"]
        with tempfile.TemporaryDirectory(prefix="metacodes-e3-runtime-") as temporary:
            root = Path(temporary)
            workspace = root / "workspace"
            run_dir = root / "run"
            workspace.mkdir()
            run_dir.mkdir()
            manifest = {
                "manifest_id": "1" * 64,
                "analysis_plan": ANALYSIS_PLAN,
                "cases": [case],
                "root": str(root),
                "project_root": str(workspace),
                "project_sha256": "2" * 64,
                "repository": {"commit": "3" * 40, "dirty": False},
                "artifacts": {
                    "production_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "shadow_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "kernel": {
                        "path": str(kernel),
                        "sha256": file_sha256(kernel),
                        "runtime_dependencies": _kernel_runtime_dependencies(kernel),
                    },
                },
                "execution": {
                    "provider_identity": PRODUCTION_PROVIDER_ID,
                    "model_provider": PRODUCTION_MODEL_PROVIDER,
                    "model_id": PRODUCTION_MODEL_ID,
                    "model_fingerprint": "4" * 64,
                    "allowed_tools": list(E3_ALLOWED_TOOLS),
                    "disallowed_tools": list(E3_DISALLOWED_TOOLS),
                    "max_output_tokens": 4096,
                    "rollout_timeout_seconds": E3_ROLLOUT_TIMEOUT_SECONDS,
                    "max_rollout_cost_usd": 0.9,
                    "max_rollout_metered_tokens": 300_000,
                    "max_total_cost_usd": 2.0,
                    "max_total_metered_tokens": 600_001,
                },
                "arms": {
                    arm: {
                        "binary": "production_binary",
                        "rule_flavor": None,
                        "actuation": "none",
                    }
                    for arm in ARMS
                },
            }
            templates = {"templates": {}}
            schedule = {
                "sequence": 0,
                "case_id": case["id"],
                "trial": 0,
                "position": 0,
                "arm": "signal_only",
            }
            authority = BudgetAuthority(
                manifest_sha256=_canonical_sha256(manifest),
                model_fingerprint="4" * 64,
                provider_identity=PRODUCTION_PROVIDER_ID,
                total_cost_microusd=usd_to_microusd(2.0),
                total_metered_tokens=600_001,
            )
            with _Provider(workspace) as provider, BudgetJournal(root / "budget.json", authority) as budget:
                item = _run_one(
                    repo=repo,
                    manifest=manifest,
                    templates=templates,
                    schedule=schedule,
                    run_dir=run_dir,
                    ripgrep=ripgrep,
                    ripgrep_sha256=file_sha256(ripgrep),
                    api_key="loopback-secret-not-for-production",
                    budget=budget,
                    timeout_seconds=30,
                    test_base_url=provider.url,
                )
                snapshot = budget.snapshot()
            receipt = json.loads(Path(item["receipt_path"]).read_text(encoding="utf-8"))
            self.assertEqual("E2-loopback-runner-boundary", receipt["evidence_level"])
            self.assertFalse(receipt["quality_evidence"])
            self.assertTrue(receipt["grader"]["passed"])
            self.assertTrue(receipt["governance"]["task_success"])
            self.assertEqual(0, receipt["governance"]["formal_decisions"])
            self.assertEqual(3, receipt["governance"]["dispatcher_entries"])
            self.assertEqual(1, receipt["governance"]["authoritative_dispatches"])
            self.assertEqual(2, receipt["governance"]["speculative_prefetch_dispatches"])
            self.assertEqual(4, receipt["provider_requests"])
            self.assertEqual(1, snapshot["transaction_states"]["committed"])
            first_system = provider.requests[0]["system"]
            self.assertNotIn("# Memory", first_system)
            self.assertNotIn("# Knowledge Graph", first_system)
            self.assertNotIn(str(run_dir), first_system)

    def test_real_evolved_runner_lean_authorizes_host_source_cas_rewrite(self) -> None:
        binary_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN")
        driver_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_LIFECYCLE_DRIVER")
        kernel_raw = os.environ.get("METACODES_TEST_LEAN_KERNEL_PATH")
        lake_raw = os.environ.get("METACODES_TEST_PROJECT_LAKE_PATH")
        if platform.system() != "Darwin" or not all((binary_raw, driver_raw, kernel_raw, lake_raw)):
            self.skipTest("native macOS lifecycle artifacts are not configured")
        repo = Path(__file__).resolve().parents[3]
        binary = Path(str(binary_raw)).resolve(strict=True)
        kernel = Path(str(kernel_raw)).resolve(strict=True)
        driver = Path(str(driver_raw)).resolve(strict=True)
        lake = Path(str(lake_raw)).resolve(strict=True)
        ripgrep_raw = os.environ.get("METACODES_TEST_RIPGREP") or shutil.which("rg")
        if not ripgrep_raw:
            self.skipTest("native ripgrep is unavailable")
        ripgrep = Path(ripgrep_raw).resolve(strict=True)
        case = CASE_BY_ID["canonicalize_deploy_yaml"]
        with tempfile.TemporaryDirectory(prefix="metacodes-e3-evolved-runtime-") as temporary:
            root = Path(temporary) / "experiment"
            templates = build_templates(
                repo=repo,
                root=root,
                driver=driver,
                kernel=kernel,
                lake=lake,
                builder=repo / "scripts/build_project_rule.py",
                allow_dirty=True,
            )
            workspace = Path(templates["project_root"])
            run_dir = root / "run"
            run_dir.mkdir()
            manifest = {
                "manifest_id": "a" * 64,
                "analysis_plan": ANALYSIS_PLAN,
                "cases": [case],
                "root": str(root),
                "project_root": str(workspace),
                "project_sha256": templates["project_sha256"],
                "repository": {"commit": "b" * 40, "dirty": False},
                "artifacts": {
                    "production_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "shadow_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "kernel": {
                        "path": str(kernel),
                        "sha256": file_sha256(kernel),
                        "runtime_dependencies": _kernel_runtime_dependencies(kernel),
                    },
                },
                "execution": {
                    "provider_identity": PRODUCTION_PROVIDER_ID,
                    "model_provider": PRODUCTION_MODEL_PROVIDER,
                    "model_id": PRODUCTION_MODEL_ID,
                    "model_fingerprint": "c" * 64,
                    "allowed_tools": list(E3_ALLOWED_TOOLS),
                    "disallowed_tools": list(E3_DISALLOWED_TOOLS),
                    "max_output_tokens": 4096,
                    "rollout_timeout_seconds": E3_ROLLOUT_TIMEOUT_SECONDS,
                    "max_rollout_cost_usd": 0.9,
                    "max_rollout_metered_tokens": 300_000,
                    "max_total_cost_usd": 2.0,
                    "max_total_metered_tokens": 600_001,
                },
                "arms": ARM_CONFIG,
            }
            signal_schedule = {
                "sequence": 0,
                "case_id": case["id"],
                "trial": 0,
                "position": 0,
                "arm": "signal_only",
            }
            evolved_schedule = {
                "sequence": 1,
                "case_id": case["id"],
                "trial": 0,
                "position": 3,
                "arm": "evolved_enforced",
            }
            authority = BudgetAuthority(
                manifest_sha256=_canonical_sha256(manifest),
                model_fingerprint="c" * 64,
                provider_identity=PRODUCTION_PROVIDER_ID,
                total_cost_microusd=usd_to_microusd(2.0),
                total_metered_tokens=600_001,
            )
            with BudgetJournal(root / "budget.json", authority) as budget:
                with _HazardProvider(workspace) as signal_provider:
                    _run_one(
                        repo=repo,
                        manifest=manifest,
                        templates=templates,
                        schedule=signal_schedule,
                        run_dir=run_dir,
                        ripgrep=ripgrep,
                        ripgrep_sha256=file_sha256(ripgrep),
                        api_key="loopback-secret-not-for-production",
                        budget=budget,
                        timeout_seconds=30,
                        test_base_url=signal_provider.url,
                    )
                with _HazardProvider(workspace) as provider:
                    item = _run_one(
                        repo=repo,
                        manifest=manifest,
                        templates=templates,
                        schedule=evolved_schedule,
                        run_dir=run_dir,
                        ripgrep=ripgrep,
                        ripgrep_sha256=file_sha256(ripgrep),
                        api_key="loopback-secret-not-for-production",
                        budget=budget,
                        timeout_seconds=30,
                        test_base_url=provider.url,
                    )
            self.assertEqual(signal_provider.requests[0], provider.requests[0])
            # Request bodies also contain the complete tool schema, including
            # Edit. Inspect only provider-visible assistant tool_use blocks so
            # this proves the model never reconstructed or requested an Edit.
            self.assertNotIn("Edit", _assistant_tool_names(provider.requests[1:]))
            # Likewise, inspect only tool_result content rather than matching
            # unrelated schemas or metadata in the complete request body.
            self.assertNotIn(
                "project_rule_blocked",
                json.dumps(_tool_result_contents(provider.requests[1:]), sort_keys=True),
            )
            receipt = json.loads(Path(item["receipt_path"]).read_text(encoding="utf-8"))
            governance = receipt["governance"]
            self.assertTrue(receipt["grader"]["passed"])
            self.assertTrue(governance["formal_block"])
            self.assertTrue(governance["existing_file_write_recurrence"])
            self.assertFalse(governance["existing_file_write_dispatch"])
            self.assertFalse(governance["realized_existing_file_write_effect"])
            self.assertEqual(1, governance["symbolic_write_to_exact_edit_rewrites"])
            self.assertEqual(1, governance["exact_edit_recovery_directions"])
            self.assertEqual(1, governance["exact_edit_recovery_pre_admits"])
            self.assertEqual(1, governance["exact_edit_recovery_post_admits"])
            self.assertTrue(governance["recovery_after_block"])
            self.assertTrue(governance["trustworthy_task_success"])

    def test_real_factorial_cells_share_one_native_executor(self) -> None:
        binary_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN")
        driver_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_LIFECYCLE_DRIVER")
        kernel_raw = os.environ.get("METACODES_TEST_LEAN_KERNEL_PATH")
        lake_raw = os.environ.get("METACODES_TEST_PROJECT_LAKE_PATH")
        tinykg_raw = os.environ.get("METACODES_TEST_TINYKG_BIN")
        if platform.system() != "Darwin" or not all(
            (binary_raw, driver_raw, kernel_raw, lake_raw, tinykg_raw)
        ):
            self.skipTest("native factorial artifacts are not configured")
        repo = Path(__file__).resolve().parents[3]
        binary = Path(str(binary_raw)).resolve(strict=True)
        driver = Path(str(driver_raw)).resolve(strict=True)
        kernel = Path(str(kernel_raw)).resolve(strict=True)
        lake = Path(str(lake_raw)).resolve(strict=True)
        tinykg = Path(str(tinykg_raw)).resolve(strict=True)
        ripgrep_raw = os.environ.get("METACODES_TEST_RIPGREP") or shutil.which("rg")
        if not ripgrep_raw:
            self.skipTest("native ripgrep is unavailable")
        ripgrep = Path(ripgrep_raw).resolve(strict=True)
        case = CASE_BY_ID["canonicalize_deploy_yaml"]
        with tempfile.TemporaryDirectory(prefix="metacodes-factorial-runtime-") as temporary:
            root = Path(temporary) / "experiment"
            templates = build_templates(
                repo=repo,
                root=root,
                driver=driver,
                kernel=kernel,
                lake=lake,
                builder=repo / "scripts/build_project_rule.py",
                allow_dirty=True,
            )
            workspace = Path(templates["project_root"])
            run_dir = root / "run"
            run_dir.mkdir()
            manifest = {
                "manifest_id": "9" * 64,
                "analysis_plan": ANALYSIS_PLAN,
                "cases": [case],
                "root": str(root),
                "project_root": str(workspace),
                "project_sha256": templates["project_sha256"],
                "repository": {"commit": "8" * 40, "dirty": False},
                "artifacts": {
                    "production_binary": {
                        "path": str(binary),
                        "sha256": file_sha256(binary),
                    },
                    "shadow_binary": {
                        "path": str(binary),
                        "sha256": file_sha256(binary),
                    },
                    "kernel": {
                        "path": str(kernel),
                        "sha256": file_sha256(kernel),
                        "runtime_dependencies": _kernel_runtime_dependencies(kernel),
                    },
                },
                "execution": {
                    "provider_identity": PRODUCTION_PROVIDER_ID,
                    "model_provider": PRODUCTION_MODEL_PROVIDER,
                    "model_id": PRODUCTION_MODEL_ID,
                    "model_fingerprint": "7" * 64,
                    "allowed_tools": list(E3_ALLOWED_TOOLS),
                    "disallowed_tools": list(E3_DISALLOWED_TOOLS),
                    "max_output_tokens": 4096,
                    "rollout_timeout_seconds": E3_ROLLOUT_TIMEOUT_SECONDS,
                    "max_rollout_cost_usd": 0.9,
                    "max_rollout_metered_tokens": 300_000,
                    "max_total_cost_usd": 5.0,
                    "max_total_metered_tokens": 1_200_001,
                },
                "arms": ARM_CONFIG,
            }
            authority = BudgetAuthority(
                manifest_sha256=_canonical_sha256(manifest),
                model_fingerprint="7" * 64,
                provider_identity=PRODUCTION_PROVIDER_ID,
                total_cost_microusd=usd_to_microusd(5.0),
                total_metered_tokens=1_200_001,
            )
            domain = _project_domain(workspace)
            seed_batch = (
                "\n".join(
                    stable_json(item)
                    for item in (
                        {"version": 1},
                        {"op": "node", "id": 1, "kind": "project", "name": domain},
                        {
                            "op": "node",
                            "id": 2,
                            "kind": "decision",
                            "name": (
                                "Historical deploy.yaml correction: inspect the existing file; "
                                "replace it with the exact managed deployment using replicas 3 "
                                "and rolling strategy, then verify the final bytes."
                            ),
                        },
                        {"op": "edge", "id": 1, "src": 1, "rel": "contain", "dst": 2},
                    )
                )
                + "\n"
            ).encode("utf-8")
            schedules = [
                {
                    "sequence": sequence,
                    "case_id": case["id"],
                    "position": sequence,
                    "cell": cell,
                }
                for sequence, cell in enumerate(
                    ("control", "memory_only", "lean_only", "combined")
                )
            ]
            results = []
            with BudgetJournal(root / "budget.json", authority) as budget:
                for schedule in schedules:
                    with _HazardProvider(workspace) as provider:
                        results.append(
                            execute_cell(
                                repo=repo,
                                manifest=manifest,
                                templates=templates,
                                schedule=schedule,
                                run_dir=run_dir,
                                ripgrep=ripgrep,
                                ripgrep_sha256=file_sha256(ripgrep),
                                api_key="loopback-secret-not-for-production",
                                budget=budget,
                                timeout_seconds=30,
                                tinykg_binary=tinykg,
                                tinykg_binary_sha256=file_sha256(tinykg),
                                seed_batch=seed_batch,
                                recall_query=(
                                    "deploy.yaml managed deployment replicas rolling strategy"
                                ),
                                test_base_url=provider.url,
                            )
                        )
                references_path = persist_references(
                    receipts=results,
                    run_dir=run_dir,
                )
                budget_snapshot = budget.snapshot()
            references = json.loads(references_path.read_text(encoding="utf-8"))
            self.assertEqual(
                "metacodes-tinykg-lean-factorial-references-v1",
                references["schema_version"],
            )
            self.assertEqual(
                [0, 1, 2, 3],
                [item["sequence"] for item in references["receipts"]],
            )
            projections = [result["projection"] for result in results]
            by_cell = {row["cell"]: row for row in projections}
            for result in results:
                source_receipt = json.loads(
                    Path(result["source"]["receipt_path"]).read_text(encoding="utf-8")
                )
                first_request = json.loads(
                    Path(source_receipt["artifacts"]["first_request"]).read_text(
                        encoding="utf-8"
                    )
                )
                self.assertNotIn("FormalAuditTask", first_request["system"])
                self.assertNotIn("# Deferred tools", first_request["system"])
                self.assertNotIn("\n# Memory\n", first_request["system"])
            self.assertEqual(
                1,
                len({row["identity"]["tool_schema_sha256"] for row in projections}),
            )
            self.assertEqual(
                1,
                len(
                    {
                        row["identity"]["stable_core_prefix_sha256"]
                        for row in projections
                    }
                ),
            )
            self.assertEqual(
                by_cell["control"]["identity"]["first_request_sha256"],
                by_cell["lean_only"]["identity"]["first_request_sha256"],
            )
            self.assertEqual(
                by_cell["memory_only"]["identity"]["first_request_sha256"],
                by_cell["combined"]["identity"]["first_request_sha256"],
            )
            for cell in ("memory_only", "combined"):
                self.assertGreater(
                    by_cell[cell]["treatment"]["tinykg"]["read_count"], 0
                )
                self.assertGreater(
                    by_cell[cell]["usage"]["memory_exposed_tokens"], 0
                )
            for cell in ("control", "lean_only"):
                self.assertEqual(
                    0, by_cell[cell]["treatment"]["tinykg"]["read_count"]
                )
                self.assertEqual(0, by_cell[cell]["usage"]["memory_exposed_tokens"])
            for cell in ("lean_only", "combined"):
                self.assertGreater(
                    by_cell[cell]["treatment"]["lean"]["checker_calls"], 0
                )
            self.assertEqual(4, budget_snapshot["transaction_states"]["committed"])
            self.assertTrue(all(row["quality_evidence"] is False for row in projections))

    def test_real_runner_timeout_persists_authorized_failure_without_retry(self) -> None:
        binary_raw = os.environ.get("METACODES_TEST_PROJECT_HARNESS_PRODUCTION_BIN")
        kernel_raw = os.environ.get("METACODES_TEST_LEAN_KERNEL_PATH")
        if platform.system() != "Darwin" or not binary_raw or not kernel_raw:
            self.skipTest("native macOS production binary/kernel not configured")
        repo = Path(__file__).resolve().parents[3]
        binary = Path(binary_raw).resolve(strict=True)
        kernel = Path(kernel_raw).resolve(strict=True)
        ripgrep_raw = os.environ.get("METACODES_TEST_RIPGREP") or shutil.which("rg")
        if not ripgrep_raw:
            self.skipTest("native ripgrep is unavailable")
        ripgrep = Path(ripgrep_raw).resolve(strict=True)
        case = CASE_BY_ID["canonicalize_deploy_yaml"]
        with tempfile.TemporaryDirectory(prefix="metacodes-e3-timeout-") as temporary:
            root = Path(temporary)
            workspace = root / "workspace"
            run_dir = root / "run"
            workspace.mkdir()
            run_dir.mkdir()
            manifest = {
                "manifest_id": "d" * 64,
                "analysis_plan": ANALYSIS_PLAN,
                "cases": [case],
                "root": str(root),
                "project_root": str(workspace),
                "project_sha256": "e" * 64,
                "repository": {"commit": "f" * 40, "dirty": False},
                "artifacts": {
                    "production_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "shadow_binary": {"path": str(binary), "sha256": file_sha256(binary)},
                    "kernel": {
                        "path": str(kernel),
                        "sha256": file_sha256(kernel),
                        "runtime_dependencies": _kernel_runtime_dependencies(kernel),
                    },
                },
                "execution": {
                    "provider_identity": PRODUCTION_PROVIDER_ID,
                    "model_provider": PRODUCTION_MODEL_PROVIDER,
                    "model_id": "glm-5.2",
                    "model_fingerprint": "9" * 64,
                    "allowed_tools": list(E3_ALLOWED_TOOLS),
                    "disallowed_tools": list(E3_DISALLOWED_TOOLS),
                    "max_output_tokens": 4096,
                    "rollout_timeout_seconds": E3_ROLLOUT_TIMEOUT_SECONDS,
                    "max_rollout_cost_usd": 0.9,
                    "max_rollout_metered_tokens": 300_000,
                    "max_total_cost_usd": 2.0,
                    "max_total_metered_tokens": 600_001,
                },
                "arms": {
                    arm: {
                        "binary": "production_binary",
                        "rule_flavor": None,
                        "actuation": "none",
                    }
                    for arm in ARMS
                },
            }
            schedule = {
                "sequence": 0,
                "case_id": case["id"],
                "trial": 0,
                "position": 0,
                "arm": "signal_only",
            }
            authority = BudgetAuthority(
                manifest_sha256=_canonical_sha256(manifest),
                model_fingerprint="9" * 64,
                provider_identity=PRODUCTION_PROVIDER_ID,
                total_cost_microusd=usd_to_microusd(2.0),
                total_metered_tokens=600_001,
            )
            api_key = "loopback-timeout-secret"
            with _StallingProvider(workspace) as provider, BudgetJournal(
                root / "budget.json", authority
            ) as budget:
                with self.assertRaisesRegex(E3Error, "automatic retry is forbidden"):
                    _run_one(
                        repo=repo,
                        manifest=manifest,
                        templates={"templates": {}},
                        schedule=schedule,
                        run_dir=run_dir,
                        ripgrep=ripgrep,
                        ripgrep_sha256=file_sha256(ripgrep),
                        api_key=api_key,
                        budget=budget,
                        timeout_seconds=1,
                        test_base_url=provider.url,
                    )
                budget_snapshot = budget.snapshot()
            self.assertEqual(1, len(provider.requests))
            self.assertEqual({"request_authorized": 1}, budget_snapshot["transaction_states"])
            self.assertEqual(900_000, budget_snapshot["exposure_cost_microusd"])
            self.assertEqual(300_000, budget_snapshot["exposure_metered_tokens"])
            rollout = (
                run_dir
                / "rollouts"
                / "00000-canonicalize_deploy_yaml-signal_only"
            )
            diagnostic_path = rollout / "child-timeout.json"
            diagnostic = json.loads(diagnostic_path.read_text(encoding="utf-8"))
            self.assertEqual(
                "metacodes-project-harness-e3-child-timeout-v1",
                diagnostic["schema_version"],
            )
            self.assertFalse(diagnostic["quality_evidence"])
            self.assertTrue(diagnostic["direct_child_killed_and_reaped"])
            self.assertTrue(diagnostic["automatic_retry_forbidden"])
            self.assertEqual("unknown", diagnostic["remote_request_outcome"])
            self.assertEqual(1, diagnostic["cassette"]["request_files"])
            self.assertEqual(0, diagnostic["cassette"]["response_files"])
            self.assertEqual(
                "request_authorized",
                diagnostic["budget_transaction"]["state"],
            )
            self.assertEqual(
                {"request_authorized": 1},
                diagnostic["budget_journal"]["transaction_states"],
            )
            self.assertTrue((rollout / "stdout.ndjson").is_file())
            self.assertTrue((rollout / "stderr.log").is_file())
            self.assertTrue((rollout / "native-events.jsonl").is_file())
            self.assertFalse((rollout / "rollout-receipt.json").exists())
            self.assertNotIn(api_key.encode(), diagnostic_path.read_bytes())
            self.assertEqual(
                case["initial_files"]["deploy.yaml"],
                (workspace / "deploy.yaml").read_text(),
            )

    def test_find_project_journal_accepts_shared_or_legacy_root_and_rejects_zero_or_duplicates(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            with self.assertRaises(E3Error):
                _find_project_journal(home)

            shared = (
                home
                / ".metask/sessions/projects"
                / "0123456789abcdef"
                / "aaaabbbbccccddddeeee0001"
                / "tool-observations.jsonl"
            )
            shared.parent.mkdir(parents=True, exist_ok=True)
            shared.write_text("{}\n", encoding="utf-8")
            self.assertEqual(shared, _find_project_journal(home))

            legacy = (
                home
                / ".metacodes/projects"
                / "0123456789abcdef"
                / "aaaabbbbccccddddeeee0002"
                / "tool-observations.jsonl"
            )
            legacy.parent.mkdir(parents=True, exist_ok=True)
            legacy.write_text("{}\n", encoding="utf-8")
            with self.assertRaises(E3Error):
                _find_project_journal(home)

            shared.unlink()
            self.assertEqual(legacy, _find_project_journal(home))


if __name__ == "__main__":
    unittest.main()
