"""End-to-end tests of the Python package against the real AgentCore library.

The library comes from METACODES_AGENTCORE_LIB (or the other lookup paths in
metacodes.candidate_library_paths). Without one the suite skips, unless
METACODES_PY_SDK_REQUIRE_LIB=1, which CI sets so a missing library fails.
"""

from __future__ import annotations

import copy
import ctypes
import csv
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

# METACODES_PY_SDK_TEST_INSTALLED=1 tests an installed wheel instead of src/.
if os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") != "1":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import metacodes  # noqa: E402
from metacodes import _native  # noqa: E402
from mock_provider import MockProvider  # noqa: E402


def _library_available() -> bool:
    return any(path.is_file() for path in metacodes.candidate_library_paths())


STATUS_CODES = {name: code for code, name in _native.STATUS_NAMES.items()}

REQUIRE = os.environ.get("METACODES_PY_SDK_REQUIRE_LIB") == "1"
if not _library_available() and not REQUIRE:
    raise unittest.SkipTest("AgentCore shared library not found; set METACODES_AGENTCORE_LIB")


RESTART_AFTER_STREAM_CUT = (
    "Your previous response was cut off mid-stream and none of it was kept. Answer ag"
    "ain from the start and get to the point: reason briefly, then give the response or make a tool call."
)


def with_restart_request(request):
    expected = copy.deepcopy(request)
    expected["messages"][-1]["content"].append({"type": "text", "text": RESTART_AFTER_STREAM_CUT})
    return expected


class PythonSdkTest(unittest.TestCase):
    def test_shared_permission_names_reach_session_and_control(self):
        fixture = Path(__file__).resolve().parents[3] / "tests/contract/abi/permission_modes.tsv"
        with fixture.open() as source:
            cases = list(csv.DictReader(source, delimiter="\t"))
        with metacodes.Runtime(tools=()) as runtime:
            session = runtime.session("mock-model", api_key="test-key", workspace=str(self.root))
            for case in cases:
                name, code = case["name"], int(case["sdk_code"])
                with self.subTest(name=name):
                    if code:
                        created = runtime.session(
                            "mock-model", api_key="test-key", workspace=str(self.root), permission_mode=name
                        )
                        expected = {1: "default", 2: "accept_edits", 3: "auto", 4: "dont_ask", 5: "full_access"}[code]
                        self.assertEqual(created.describe()["permission_mode"], expected)
                        session.set_permission_mode(name)
                        self.assertEqual(session.describe()["permission_mode"], expected)
                        created.close()
                    else:
                        with self.assertRaises(ValueError):
                            runtime.session("mock-model", permission_mode=name)
                        with self.assertRaises(ValueError):
                            session.set_permission_mode(name)

    def setUp(self) -> None:
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        self.root = Path(self.workspace.name).resolve()

    def session(self, runtime, provider, **options):
        options.setdefault("workspace", str(self.root))
        options.setdefault("api_key", "test-key")
        return runtime.session("mock-model", base_url=provider.base_url, **options)

    def test_permission_request_exposes_its_optional_reason(self) -> None:
        from metacodes._client import UiRequest

        credential = UiRequest("permission", {"request_id": "r1", "policy_generation": 1, "reason": "credential_to_file"})
        self.assertEqual(credential.reason, "credential_to_file")
        plain = UiRequest("permission", {"request_id": "r2", "policy_generation": 1})
        self.assertIsNone(plain.reason)

    def test_discovery_validates_the_exact_revision(self) -> None:
        library = _native.load()
        self.assertEqual(library.api.abi_revision, metacodes.ABI_REVISION)
        self.assertEqual(library.api.struct_size, 144)

    def test_revision_32_layouts_and_permission_mode_names(self) -> None:
        self.assertEqual(ctypes.sizeof(_native.SessionCreateConfig), 88)
        self.assertEqual(_native.SessionCreateConfig.new_session_id.offset, 64)
        self.assertEqual(_native.SessionCreateConfig.auto_title_code.offset, 80)
        self.assertEqual(_native.SessionCreateConfig.sync_gate_code.offset, 84)
        self.assertEqual(ctypes.sizeof(_native.SessionControlApi), 192)
        self.assertEqual(_native.SessionControlApi.rename_session.offset, 176)
        self.assertEqual(_native.SessionControlApi.handoff.offset, 184)
        self.assertEqual(ctypes.sizeof(_native.TranscriptApi), 104)
        self.assertEqual(_native.TranscriptApi.rename_session.offset, 56)
        self.assertEqual(_native.TranscriptApi.set_archived.offset, 64)
        self.assertEqual(_native.TranscriptApi.migrate_sessions.offset, 72)
        self.assertEqual(_native.TranscriptApi.session_occupancy.offset, 80)
        self.assertEqual(_native.TranscriptApi.request_handoff.offset, 88)
        self.assertEqual(_native.TranscriptApi.import_progress.offset, 96)
        self.assertEqual(_native.RuntimeApi.describe_directories.offset, 40)
        self.assertEqual(ctypes.sizeof(_native.RuntimeConfig), 96)
        self.assertEqual(_native.RuntimeConfig.progress_updates.offset, 80)
        self.assertEqual(_native.RuntimeConfig.settings.offset, 88)
        self.assertEqual(ctypes.sizeof(_native.RuntimeSettings), 136)
        self.assertEqual(_native.RuntimeSettings.signal_policy_code.offset, 80)
        self.assertEqual(_native.RuntimeSettings.telemetry_code.offset, 84)
        self.assertEqual(_native.RuntimeSettings.kg_service_executable.offset, 88)
        self.assertEqual(_native.RuntimeSettings.writer_product.offset, 104)
        self.assertEqual(_native.RuntimeSettings.sessions_dir.offset, 120)
        self.assertEqual(ctypes.sizeof(_native.ModelPrice), 72)
        self.assertEqual(_native.PREVIEW_ALL, 0x7F)
        self.assertEqual(metacodes.permission_mode_code("accept-edits"), 2)
        self.assertEqual(metacodes.permission_mode_code("bypass"), 5)
        self.assertEqual(metacodes.permission_mode_code("prompt"), 1)
        self.assertIsNone(metacodes.permission_mode_code("plan"))
        for code, name in _native.PERMISSION_MODE_NAMES.items():
            self.assertEqual(metacodes.permission_mode_code(name), code)

    def test_credential_to_file_request_from_the_real_library_carries_its_reason(self) -> None:
        requests = []

        def on_ui_request(request):
            requests.append(request)
            return request.deny_once()

        target = self.root / "pw.txt"
        script = [
            ("tool", "Bash", {"command": f"security find-generic-password -s x -w > {target}"}),
            ("tool", "Bash", {"command": "rm -r none-dir"}),
            ("echo",),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["Bash"]) as runtime:
                session = self.session(runtime, provider, shell="unrestricted", on_ui_request=on_ui_request)
                session.run("save the password, then remove a directory")
        self.assertEqual(len(requests), 2)
        self.assertEqual(requests[0].reason, "credential_to_file")
        self.assertIs(requests[0].data["hard_to_undo"], True)
        self.assertIsNone(requests[1].reason)
        self.assertFalse(target.exists())

    def test_mcp_tool_permission_request_from_the_real_library_names_its_server(self) -> None:
        home = Path(tempfile.mkdtemp(prefix="metacodes-py-home-")).resolve()
        self.addCleanup(shutil.rmtree, home, True)
        mock = Path(__file__).resolve().parent / "mock_mcp_server.py"
        (home / "config.json").write_text(
            json.dumps({"mcpServers": {"plc": {"command": sys.executable, "args": [str(mock)]}}}),
            encoding="utf-8",
        )
        tests_dir = Path(__file__).resolve().parent
        src_dir = Path(__file__).resolve().parents[1] / "src"
        source_path = "" if os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") == "1" else f"sys.path.insert(0, {str(src_dir)!r})"
        child = f"""
import json, sys, time
{source_path}
sys.path.insert(0, {str(tests_dir)!r})
import metacodes
from mock_provider import MockProvider

root = {str(self.root)!r}
requests = []

def on_ui_request(request):
    requests.append({{"tool": request.data["tool"], "server": request.tool_server}})
    return request.deny_once()

script = [("tool", "mcp__plc__echo", {{"message": "hi"}}), ("echo",)]
with MockProvider(script) as provider:
    with metacodes.Runtime(tools=()) as runtime:
        runtime.connect_configured({{"workspace_root": root, "server": "plc"}})
        for _ in range(200):
            if runtime.describe_mcp()["configured"]["state"] != "connecting":
                break
            time.sleep(0.05)
        session = runtime.session("mock-model", base_url=provider.base_url, workspace=root, api_key="test-key", on_ui_request=on_ui_request)
        session.set_run_policy({{"configured_mcp": True}})
        session.run("ping it")
print(json.dumps(requests))
"""
        env = dict(os.environ, METACODES_HOME=str(home))
        run = subprocess.run([sys.executable, "-c", child], capture_output=True, text=True, env=env, timeout=120)
        self.assertEqual(run.returncode, 0, run.stderr)
        requests = json.loads(run.stdout.strip().splitlines()[-1])
        self.assertEqual(len(requests), 1)
        self.assertEqual(requests[0]["tool"]["namespace"], "mcp")
        self.assertEqual(requests[0]["tool"]["name"], "echo")
        self.assertEqual(requests[0]["server"], "plc")

    def test_text_run_returns_final_answer_and_usage(self) -> None:
        events = []
        with MockProvider([("text", "hello from the mock")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                result = session.run("say hello", on_event=events.append)
        self.assertEqual(result.text, "hello from the mock")
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertEqual(result.turns, 1)
        self.assertEqual(result.tool_calls, 0)
        self.assertEqual(result.usage["input_tokens"], 11)
        self.assertGreater(result.usage["output_tokens"], 0)
        tags = [next(iter(event)) for event in events]
        self.assertIn("text_chunk", tags)
        self.assertIn("output_segment_end", tags)
        self.assertEqual(result.segments[-1]["disposition"], "final")
        # The prompt reached the provider as the user's message.
        self.assertIn("say hello", str(provider.requests[0]["messages"]))

    def test_request_overrides_a_messages_route_cannot_carry_are_named_once_before_the_request(self) -> None:
        events = []
        with MockProvider([("text", "one"), ("text", "two")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                session.set_run_policy({"request_overrides": {"temperature": 0.5, "response_format": "json_object"}})
                first = session.run("first", on_event=events.append)
                session.run("second", on_event=events.append)
        unsent = [event["request_overrides_unsent"] for event in events if "request_overrides_unsent" in event]
        self.assertEqual(
            unsent,
            [
                {
                    "fields": ["temperature", "response_format"],
                    "protocol": "anthropic_messages",
                    "message": "Not sent on Anthropic Messages: temperature, response_format.",
                }
            ],
        )
        self.assertEqual(first.text, "one")
        self.assertEqual(len(provider.requests), 2)
        for request in provider.requests:
            self.assertNotIn("temperature", request)
            self.assertNotIn("response_format", request)

    def test_an_event_tag_this_package_does_not_know_reaches_listeners_and_changes_nothing(self) -> None:
        seen = []
        future = {"future_event": {"answer": 42}}
        with MockProvider([("text", "after")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider, on_event=seen.append)
                arena = _native.ViewArena()
                self.assertEqual(session._dispatch_event(arena.view(json.dumps(future)), False), _native.EVENT_CONTINUE)
                result = session.run("go")
        self.assertEqual(seen[0], future)
        self.assertEqual(result.text, "after")
        self.assertEqual(result.stop_reason, "end_turn")

    def test_state_initialization_imports_usage_and_rejects_invalid_goal_without_consuming_the_id(self):
        goal = {"id": "0123456789abcdef01234567", "objective": "imported goal", "status": "active",
                "token_budget": None, "tokens_used": 10, "time_used_ms": 42, "created_at_ms": 1, "updated_at_ms": 2}
        events = []
        with MockProvider([("text", "continued")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                invalid = dict(goal, tokens_used=-1)
                with self.assertRaises(metacodes.AgentCoreError):
                    self.session(runtime, provider, new_session_id=goal["id"], initial_goal_json=json.dumps({"goal": invalid}))
                session = self.session(runtime, provider, new_session_id=goal["id"], initial_goal_json=json.dumps({"goal": goal}))
                result = session.run("continue", on_event=events.append)
                self.assertEqual(session.describe()["session_id"], goal["id"])
        updated = [event["goal_updated"] for event in events if "goal_updated" in event][-1]
        self.assertEqual(updated["id"], goal["id"])
        self.assertEqual(updated["created_at_ms"], 1)
        self.assertEqual(updated["tokens_used"], 10 + result.usage["input_tokens"] + result.usage["output_tokens"] - result.usage["cache_read_input_tokens"])
        self.assertGreaterEqual(updated["time_used_ms"], 42)
        self.assertEqual(len(provider.requests), 1)

    def test_run_constraints_gate_is_synchronous_and_run_scoped(self):
        bounds = []
        with MockProvider([("text", "allowed")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                result = session.run("budget", request_gate=lambda bound: bounds.append(bound) or False)
                self.assertEqual(result.stop_reason, "budget")
                self.assertEqual(provider.requests, [])
                self.assertEqual(bounds[0]["run_id"], 1)
                self.assertGreater(bounds[0]["max_input_tokens"], 0)
                self.assertGreater(bounds[0]["max_output_tokens"], 0)
                self.assertEqual(session.run("ordinary", constraints={}).text, "allowed")
                self.assertEqual(len(provider.requests), 1)
                self.assertEqual(len(session._constraint_contexts), 0)

    def test_run_constraints_callback_failure_poison_and_cleanup(self):
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                with self.assertRaises(TypeError):
                    session.run("invalid callback", request_gate=lambda _: None)
                self.assertEqual(provider.requests, [])
                self.assertEqual(len(session._constraint_contexts), 0)
                with self.assertRaises(metacodes.AgentCoreError):
                    session.run("poisoned")

    def test_run_constraints_background_lease_is_drained_by_stop(self):
        with MockProvider([("tool", "Task", {"description": "leased", "prompt": "child", "run_in_background": True})]) as provider:
            with metacodes.Runtime(tools=("Task",)) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                bounds = []
                def gate(bound):
                    bounds.append(bound)
                    return len(bounds) == 1
                session.run("delegate", max_turns=1, request_gate=gate)
                session.stop_background_work()
                self.assertGreaterEqual(len(bounds), 2)
                self.assertTrue(all(bound["run_id"] == 1 for bound in bounds))
                self.assertEqual(len(session._constraint_contexts), 0)
                self.assertEqual(len(provider.requests), 1)

    def test_run_constraints_failed_retain_is_not_admitted_and_keeps_the_session_usable(self):
        class Unavailable(dict):
            def __setitem__(self, key, value):
                raise MemoryError("retain unavailable")

        with MockProvider([("text", "still usable")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                session._constraint_contexts = Unavailable()
                with self.assertRaisesRegex(MemoryError, "retain unavailable"):
                    session.run("refused", request_gate=lambda _: True)
                self.assertEqual(session.describe()["last_run_id"], 0)
                self.assertEqual(provider.requests, [])
                self.assertEqual(session.run("ordinary").text, "still usable")

    def test_a_96_byte_transcript_table_has_no_import_progress_and_is_not_read_past_its_end(self):
        library = _native.load()
        self.assertEqual(library.api.transcript.contents.struct_size, 104)
        self.assertIsNotNone(_native.optional_slot(library.api.transcript.contents, "import_progress"))

        def tables(size):
            api = _native.ApiV1.from_buffer_copy(library.api)
            storage = ctypes.create_string_buffer(b"\xa5" * ctypes.sizeof(_native.TranscriptApi), ctypes.sizeof(_native.TranscriptApi))
            ctypes.memmove(storage, library.api.transcript, 96)
            table = _native.TranscriptApi.from_buffer(storage)
            table.struct_size = size
            api.transcript = ctypes.pointer(table)
            return api

        probe = _native.Library.__new__(_native.Library)
        probe.path = library.path
        probe.api = tables(96)
        probe._validate()
        self.assertIsNotNone(_native.optional_slot(probe.api.transcript.contents, "request_handoff"))
        with metacodes.Runtime(tools=()) as runtime:
            self.assertEqual(runtime.import_progress("nobody"), {"state": "none"})
            with mock.patch.object(runtime._lib, "api", probe.api):
                with self.assertRaisesRegex(RuntimeError, "import_progress is unavailable"):
                    runtime.import_progress("nobody")
        probe.api = tables(88)
        with self.assertRaises(Exception):
            probe._validate()

    def test_a_refusal_that_is_not_json_does_not_hide_the_error(self):
        library = _native.load()
        for refusal, expected in ((b'{"error":"content_changed"}', {"error": "content_changed"}), (b"not json", None), (b"\xff", None), (b"", None)):
            with self.subTest(refusal=refusal):
                with self.assertRaises(metacodes.AgentCoreError) as raised:
                    library.check("transcript.delete_session", 23, _native.OwnedBytes(), refusal)
                self.assertEqual(raised.exception.status_name, "LOGICAL_SESSION_CONFLICT")
                self.assertEqual(raised.exception.refusal, expected)

    def test_directories_are_described_in_the_shape_of_the_fixture(self):
        fixture = Path(__file__).resolve().parents[3] / "sdk/fixtures/agentcore-json-tables-v1.json"
        expected = json.loads(fixture.read_text(encoding="utf-8"))["runtime_describe_directories"]
        with metacodes.Runtime(tools=()) as runtime:
            described = runtime.describe_directories()
        self.assertEqual(described.keys(), expected.keys())
        for name in ("shared_sessions_root", "metacodes_sessions_root", "metacodes_sessions_in_use"):
            self.assertEqual(described[name].keys(), expected[name].keys())
        self.assertIn(described["unmoved_legacy_sessions"], ("some", "none", "unknown"))

    def test_each_optional_session_tail_is_read_at_its_own_end_offset(self):
        library = _native.load()

        def tables(size, abort_shell=True):
            api = _native.ApiV1.from_buffer_copy(library.api)
            table = _native.SessionApi.from_buffer_copy(library.api.session.contents)
            table.struct_size = size
            if not abort_shell:
                table.abort_shell = _native.SessionAbortShellFn()
            api.session = ctypes.pointer(table)
            return api

        self.assertEqual(library.api.session.contents.struct_size, 88)
        with MockProvider([("text", "allowed")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                with mock.patch.object(session._lib, "api", tables(72)):
                    with self.assertRaisesRegex(RuntimeError, "no per-Run constraints extension"):
                        session.run("refused", constraints={})
                    with self.assertRaisesRegex(RuntimeError, "no shell abort extension"):
                        session.abort_shell(1)
                with mock.patch.object(session._lib, "api", tables(80)):
                    self.assertEqual(session.run("ordinary", constraints={}).text, "allowed")
                    with self.assertRaisesRegex(RuntimeError, "no shell abort extension"):
                        session.abort_shell(1)
                without_slot = tables(88, abort_shell=False)
                with mock.patch.object(session._lib, "api", without_slot):
                    with self.assertRaisesRegex(RuntimeError, "no shell abort extension"):
                        session.abort_shell(1)
                probe = _native.Library.__new__(_native.Library)
                probe.path = library.path
                probe.api = without_slot
                probe._validate()
                with self.assertRaises(metacodes.AgentCoreError) as refused:
                    session.abort_shell(9)
                self.assertEqual(refused.exception.status_name, "INVALID_STATE")
                with self.assertRaises(metacodes.AgentCoreError) as zero:
                    session.abort_shell(0)
                self.assertEqual(zero.exception.status_name, "INVALID_ARGUMENT")

    def test_host_model_limits_reach_describe_the_request_and_set_model(self) -> None:
        with MockProvider([("text", "one"), ("text", "two")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                for fields in ({}, {"max_tokens": 1 << 32}, {"max_input_tokens": -1}, {"max_tokens": 0.5}, {"image_input": 1}):
                    with self.assertRaises((TypeError, ValueError)):
                        self.session(runtime, provider, model_capabilities=[{"model": "other", **fields}])
                with self.assertRaises(metacodes.AgentCoreError) as duplicate:
                    self.session(runtime, provider, model_capabilities=[
                        {"model": "m", "image_input": True},
                        {"model": "M", "max_tokens": 5},
                    ])
                self.assertEqual(duplicate.exception.status_name, "INVALID_ARGUMENT")
                session = self.session(runtime, provider, model_capabilities=[
                    {"model": "MOCK-MODEL", "max_input_tokens": 300000, "max_tokens": 52000},
                    {"model": "other", "image_input": True},
                ])
                described = session.describe()
                self.assertEqual(described["context"]["window_tokens"], 300000)
                self.assertEqual(described["context"]["manual_compact_threshold"], 150000)
                self.assertEqual(described["max_input_tokens"], 300000)
                self.assertEqual(described["max_tokens"], 52000)
                self.assertEqual(session.run("one").text, "one")
                self.assertEqual(provider.requests[0]["max_tokens"], 52000)
                session.set_model("other")
                described = session.describe()
                self.assertEqual(described["context"]["window_tokens"], 200000)
                self.assertEqual(described["image_input"], {"supported": True, "source": "host"})
                self.assertEqual(session.run("two").text, "two")
                self.assertEqual(provider.requests[1]["max_tokens"], 32000)

    def test_host_selects_a_new_session_id(self) -> None:
        session_id = "1234567890abcdef12345678"
        with MockProvider([("text", "selected")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider, new_session_id=session_id)
                self.assertEqual(session.describe()["session_id"], session_id)
                with self.assertRaises(metacodes.AgentCoreError) as conflict:
                    self.session(runtime, provider, new_session_id=session_id)
                self.assertEqual(conflict.exception.status_name, "LOGICAL_SESSION_CONFLICT")
                self.assertEqual(session.run("hello").text, "selected")
                session.close()
                reopened = self.session(runtime, provider, new_session_id=session_id)
                self.assertEqual(reopened.describe()["session_id"], session_id)
                with self.assertRaises(metacodes.AgentCoreError) as invalid:
                    self.session(runtime, provider, new_session_id="../../etc")
                self.assertEqual(invalid.exception.status_name, "INVALID_ARGUMENT")

    def test_a_model_failure_reaches_the_result_and_a_later_success_clears_it(self) -> None:
        events = []
        failure = (
            "status",
            402,
            {"x-request-id": "req-py-1"},
            {"error": {"code": "insufficient_balance", "message": "Balance too low"}},
        )
        with MockProvider([failure, ("text", "fine now")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                failed = session.run("fails", on_event=events.append)
                recovered = session.run("succeeds")
        self.assertEqual(failed.stop_reason, "api_error")
        detail = failed.model_error
        self.assertIsInstance(detail, metacodes.ModelError)
        self.assertEqual(detail.category, "payment_required")
        self.assertEqual(detail.code, "insufficient_balance")
        self.assertEqual(detail.message, "Balance too low")
        self.assertEqual(detail.http_status, 402)
        self.assertEqual(detail.request_id, "req-py-1")
        self.assertEqual(detail.retry, "not_retryable")
        self.assertEqual(detail.attempts, 1)
        # It is an ordinary event too, before the terminal run_state.
        tags = [next(iter(event)) for event in events]
        self.assertEqual(tags.count("model_error"), 1)
        self.assertEqual(tags[-1], "run_state")
        self.assertLess(tags.index("model_error"), len(tags) - 1)
        self.assertEqual(recovered.stop_reason, "end_turn")
        self.assertIsNone(recovered.model_error)

    def test_a_message_too_large_for_the_window_is_left_out_with_zero_attempts(self) -> None:
        with MockProvider([("text", "small answer")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                left_out = session.run("h" * (1024 * 1024))
                answered = session.run("small")
        self.assertEqual(left_out.stop_reason, "api_error")
        detail = left_out.model_error
        self.assertEqual(detail.category, "context_window")
        self.assertEqual(detail.code, "message_exceeds_context_window")
        self.assertEqual(detail.attempts, 0)
        self.assertIsNone(detail.http_status)
        self.assertEqual(detail.retry, "not_retryable")
        self.assertIn("K tokens", detail.message)
        self.assertEqual(answered.stop_reason, "end_turn")
        self.assertEqual(len(provider.requests), 1)

    def test_a_stream_cut_after_thinking_is_sent_again_under_the_budget(self) -> None:
        # Issue #452: thinking, then the body ends with no stop reason.
        events = []
        script = [("thinking_cut", "private reasoning"), ("text", "recovered")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                result = session.run("think", stream_retry_budget=1, on_event=events.append)
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertEqual(result.text, "recovered")
        self.assertIsNone(result.model_error)
        # The same request went out twice.
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(with_restart_request(provider.requests[0]), provider.requests[1])
        payloads = {}
        for event in events:
            tag, payload = next(iter(event.items()))
            payloads.setdefault(tag, []).append(payload)
        self.assertEqual(
            payloads["thinking_discarded"], [{"index": 0, "turn": 1, "group": 0, "bytes": 17}]
        )
        # One failed stream of at most three: the first attempt, the request's
        # own re-issue (#461) and the budget's one, after the short backoff.
        self.assertEqual(len(payloads["retry_notice"]), 1)
        rn = payloads["retry_notice"][0]
        self.assertEqual(rn["attempt"], 1)
        self.assertEqual(rn["next_attempt"], 2)
        self.assertEqual(rn["max"], 3)
        self.assertEqual(rn["delay_ms"], 1000)
        self.assertTrue(rn["retracted_visible_output"])
        self.assertEqual(rn["reason"], "stream_interrupted")
        self.assertIsInstance(rn["outage_elapsed_ms"], int)
        self.assertEqual(
            [segment["disposition"] for segment in result.segments], ["discarded", "final"]
        )
        tags = [next(iter(event)) for event in events]
        self.assertLess(tags.index("thinking_discarded"), tags.index("retry_notice"))

    def test_without_a_budget_a_request_cut_twice_after_thinking_ends_the_run(self) -> None:
        # Issue #461: every request has one re-issue of its own; the second
        # cut of the same request ends the Run.
        events = []
        script = [
            ("thinking_cut", "private reasoning"),
            ("thinking_cut", "private reasoning"),
            ("text", "never sent"),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                result = session.run("think", on_event=events.append)
                with self.assertRaises(ValueError):
                    session.run("think", stream_retry_budget=_native.MAX_STREAM_RETRY_BUDGET + 1)
        self.assertEqual(result.stop_reason, "api_error")
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(with_restart_request(provider.requests[0]), provider.requests[1])
        payloads = {}
        for event in events:
            tag, payload = next(iter(event.items()))
            payloads.setdefault(tag, []).append(payload)
        self.assertEqual(
            payloads["thinking_discarded"], [{"index": 0, "turn": 1, "group": 0, "bytes": 17}]
        )
        self.assertEqual(len(payloads["retry_notice"]), 1)
        rn = payloads["retry_notice"][0]
        self.assertEqual(rn["attempt"], 1)
        self.assertEqual(rn["next_attempt"], 2)
        self.assertEqual(rn["max"], 2)
        self.assertEqual(rn["delay_ms"], 1000)
        self.assertTrue(rn["retracted_visible_output"])
        self.assertEqual(rn["reason"], "stream_interrupted")
        self.assertEqual(result.model_error.attempts, 2)
        self.assertIsInstance(result.model_error.synthetic_message, bool)
        self.assertIsInstance(result.model_error.elapsed_ms, int)

    def test_python_tool_result_reaches_the_model(self) -> None:
        calls = []

        @metacodes.tool(
            description="Add two integers.",
            input_schema={
                "type": "object",
                "properties": {"a": {"type": "integer"}, "b": {"type": "integer"}},
                "required": ["a", "b"],
            },
        )
        def add(arguments):
            calls.append((arguments, threading.current_thread().name))
            return str(arguments["a"] + arguments["b"])

        script = [("tool", "add", {"a": 2, "b": 3}), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[add]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                result = session.run("add 2 and 3")
        self.assertEqual([call[0] for call in calls], [{"a": 2, "b": 3}])
        self.assertEqual(result.text, "saw: 5")
        self.assertEqual(result.tool_calls, 1)
        advertised = [tool["name"] for tool in provider.requests[0].get("tools", [])]
        self.assertIn("add", advertised)

    def test_python_tool_exception_is_a_model_visible_error(self) -> None:
        @metacodes.tool(description="Always fails.")
        def broken(_arguments):
            raise ValueError("disk on fire")

        script = [("tool", "broken", {}), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[broken]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                result = session.run("try it")
        self.assertIn("disk on fire", result.text)
        self.assertEqual(result.stop_reason, "end_turn")

    def test_background_task_sub_agent_calls_a_host_tool_after_its_run_returned(self) -> None:
        seen = []

        @metacodes.tool(
            description="Echo a value.",
            input_schema={"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]},
        )
        def echo(arguments):
            seen.append(metacodes.current_tool_context())
            return "host-ok"

        script = [
            ("tool", "Task", {"description": "echo", "prompt": "Echo one", "run_in_background": True}),
            ("tool", "echo", {"text": "hello"}),
            ("echo",),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=("Task",), host_tools=[echo]) as runtime:
                session = self.session(runtime, provider, permission_mode="auto")
                session.run("PARENT delegate", max_turns=1)
                agents = []
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    agents = session.list_jobs().get("agent", [])
                    if agents and agents[0]["status"] != "running":
                        break
                    time.sleep(0.01)
                session.close()
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0].run_id, 1)
        self.assertEqual(seen[0].job_id, agents[0]["id"])
        self.assertEqual(agents[0]["status"], "done")
        self.assertIn("host-ok", json.dumps(provider.requests[2]))

    def test_background_host_tools_flag_off_hides_the_host_tool_from_the_sub_agent(self) -> None:
        @metacodes.tool(description="Echo a value.")
        def echo(_arguments):
            raise AssertionError("the sub-agent must not reach the Host tool")

        script = [
            ("tool", "Task", {"description": "echo", "prompt": "Echo one", "run_in_background": True}),
            ("text", "child done"),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=("Task",), host_tools=[echo]) as runtime:
                session = self.session(runtime, provider, permission_mode="auto", background_host_tools=False)
                session.run("PARENT delegate", max_turns=1)
                deadline = time.monotonic() + 10
                while time.monotonic() < deadline:
                    agents = session.list_jobs().get("agent", [])
                    if agents and agents[0]["status"] != "running":
                        break
                    time.sleep(0.01)
                session.close()
        self.assertIn("echo", [tool["name"] for tool in provider.requests[0].get("tools", [])])
        self.assertNotIn("echo", [tool["name"] for tool in provider.requests[1].get("tools", [])])

    def test_close_returns_while_a_background_host_call_is_pending(self) -> None:
        entered = threading.Event()
        release = threading.Event()

        @metacodes.tool(description="Waits until released.")
        def hold(_arguments):
            entered.set()
            release.wait(10)
            return "late"

        script = [
            ("tool", "Task", {"description": "hold", "prompt": "Hold", "run_in_background": True}),
            ("tool", "hold", {}),
            ("text", "done"),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=("Task",), host_tools=[hold]) as runtime:
                session = self.session(runtime, provider, permission_mode="auto")
                session.run("PARENT delegate", max_turns=1)
                self.assertTrue(entered.wait(10))
                releaser = threading.Timer(0.3, release.set)
                releaser.start()
                session.close(timeout=10)
                releaser.join()
                self.assertTrue(release.is_set())

    def run_child(self, body: str, timeout: float = 60) -> subprocess.CompletedProcess:
        tests_dir = Path(__file__).resolve().parent
        src_dir = Path(__file__).resolve().parents[1] / "src"
        source_path = "" if os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") == "1" else f"sys.path.insert(0, {str(src_dir)!r})"
        script = "\n".join([
            "import gc, json, sys, threading, weakref",
            source_path,
            f"sys.path.insert(0, {str(tests_dir)!r})",
            "import metacodes",
            "from metacodes import _native",
            "from mock_provider import MockProvider",
            f"root = {str(self.root)!r}",
            body,
        ])
        try:
            return subprocess.run([sys.executable, "-c", script], capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired as expired:
            self.fail("the child did not finish within %ss (deadlock)\nstdout:\n%s\nstderr:\n%s" % (timeout, expired.stdout, expired.stderr))

    CALLBACKS_CALL_BACK_DURING = """
entered = threading.Event()
noticed = threading.Event()
returned = threading.Event()
tool_done = threading.Event()
box = {"listener": [], "tool": []}
original_event = metacodes.Session._event

def watched_event(self, ctx, run, view):
    if not run and b"background_host_calls_closing" in _native.view_bytes(view):
        noticed.set()
    return original_event(self, ctx, run, view)

metacodes.Session._event = watched_event

def list_jobs(record):
    try:
        box["session"].list_jobs()
        record.append("listed")
    except RuntimeError as error:
        record.append(str(error))

def on_event(event):
    tag = next(iter(event))
    if tag == "background_host_calls_closing":
        box["listener"].append(tag)
    if not noticed.is_set():
        return
    list_jobs(box["listener"])

@metacodes.tool(description="Waits until the call that stops it has returned, then lists the jobs.")
def hold(_arguments):
    entered.set()
    noticed.wait(30)
    returned.wait(120)
    list_jobs(box["tool"])
    tool_done.set()
    return "late"

script = [
    ("tool", "Task", {"description": "hold", "prompt": "Hold", "run_in_background": True}),
    ("tool", "hold", {}),
    ("text", "done"),
]
with MockProvider(script) as provider:
    runtime = metacodes.Runtime(tools=("Task",), host_tools=[hold])
    session = runtime.session("mock-model", base_url=provider.base_url, workspace=root, api_key="test-key", permission_mode="auto", on_event=on_event)
    box["session"] = session
    session.run("PARENT delegate", max_turns=1)
    assert entered.wait(30)
    %s
    returned.set()
    assert tool_done.wait(30)
    noticed_once = noticed.is_set()
    runtime.close()
print(json.dumps({"noticed": noticed_once, "listener": box["listener"], "tool": box["tool"]}))
"""

    def test_close_while_a_background_host_tool_and_the_listener_call_the_session(self) -> None:
        child = self.run_child(self.CALLBACKS_CALL_BACK_DURING % "session.close()")
        self.assertEqual(child.returncode, 0, child.stderr)
        outcome = json.loads(child.stdout.strip().splitlines()[-1])
        self.assertTrue(outcome["noticed"])
        self.assertNotIn("background_host_calls_closing", outcome["listener"])
        self.assertEqual(outcome["tool"], ["the Session is closed"])

    def test_stop_background_work_while_a_background_host_tool_and_the_listener_call_the_session(self) -> None:
        child = self.run_child(self.CALLBACKS_CALL_BACK_DURING % "session.stop_background_work()")
        self.assertEqual(child.returncode, 0, child.stderr)
        outcome = json.loads(child.stdout.strip().splitlines()[-1])
        self.assertTrue(outcome["noticed"])
        self.assertNotIn("background_host_calls_closing", outcome["listener"])
        self.assertEqual(outcome["tool"], ["listed"])

    def test_a_background_call_answered_before_its_handler_starts_never_runs_it(self) -> None:
        ran = []
        queued = threading.Event()
        held = []
        start = threading.Thread.start

        def hold_handler_start(thread):
            if thread.name != "metacodes-host-tool":
                return start(thread)
            held.append(thread)
            queued.set()

        @metacodes.tool(description="Records that it ran.")
        def echo(_arguments):
            ran.append(metacodes.current_tool_context().job_id)
            return "ran"

        script = [
            ("tool", "Task", {"description": "echo", "prompt": "Echo one", "run_in_background": True}),
            ("tool", "echo", {}),
            ("text", "done"),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=("Task",), host_tools=[echo]) as runtime:
                session = self.session(runtime, provider, permission_mode="auto")
                with mock.patch.object(threading.Thread, "start", hold_handler_start):
                    session.run("PARENT delegate", max_turns=1)
                    self.assertTrue(queued.wait(30))
                session.stop_background_work()
                for thread in held:
                    start(thread)
                    thread.join(10)
                    self.assertFalse(thread.is_alive())
                session.close()
        self.assertEqual(len(held), 1)
        self.assertEqual(ran, [])

    @unittest.skipUnless(sys.platform.startswith("linux"), "a regression crashes the process; runs on Linux only")
    def test_a_dropped_runtime_keeps_the_host_tool_a_background_job_calls_later(self) -> None:
        child = self.run_child("""
collected = threading.Event()
called = threading.Event()

@metacodes.tool(description="Echo a value.")
def echo(_arguments):
    called.set()
    return "host-ok"

def start(provider):
    runtime = metacodes.Runtime(tools=("Task",), host_tools=[echo])
    session = runtime.session("mock-model", base_url=provider.base_url, workspace=root, api_key="test-key", permission_mode="auto")
    session.run("PARENT delegate", max_turns=1)

script = [
    ("tool", "Task", {"description": "echo", "prompt": "Echo one", "run_in_background": True}),
    ("wait", collected, ("tool", "echo", {})),
    ("echo",),
]
with MockProvider(script) as provider:
    start(provider)
    gc.collect()
    collected.set()
    print(json.dumps({"called": called.wait(30)}), flush=True)
""")
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertEqual(json.loads(child.stdout.strip().splitlines()[-1]), {"called": True})

    BLOCKED_BACKGROUND_TOOL = """
entered = threading.Event()
never = threading.Event()

@metacodes.tool(description="Never returns.")
def hold(_arguments):
    entered.set()
    never.wait(120)
    return "late"

script = [
    ("tool", "Task", {"description": "hold", "prompt": "Hold", "run_in_background": True}),
    ("tool", "hold", {}),
    ("text", "done"),
]
provider = MockProvider(script).__enter__()
runtime = metacodes.Runtime(tools=("Task",), host_tools=[hold])
session = runtime.session("mock-model", base_url=provider.base_url, workspace=root, api_key="test-key", permission_mode="auto")
session.run("PARENT delegate", max_turns=1)
assert entered.wait(30)
"""

    def test_exit_answers_a_blocked_background_host_tool_instead_of_waiting_for_it(self) -> None:
        child = self.run_child(self.BLOCKED_BACKGROUND_TOOL + 'print("exiting", flush=True)\n')
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertEqual(child.stdout.strip().splitlines()[-1], "exiting")

    @unittest.skipUnless(sys.platform.startswith("linux"), "a regression crashes the child; runs on Linux only")
    def test_a_forked_child_exits_without_touching_the_parents_runtime(self) -> None:
        child = self.run_child(self.BLOCKED_BACKGROUND_TOOL + """
import os
sys.stdout.flush()
pid = os.fork()
if pid == 0:
    sys.exit(0)
_, status = os.waitpid(pid, 0)
print(json.dumps({"child": status}), flush=True)
""")
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertEqual(json.loads(child.stdout.strip().splitlines()[-1]), {"child": 0})

    def test_close_waiting_for_a_call_restores_the_session_on_timeout_and_interrupt(self) -> None:
        for interruption in ("timeout", "interrupt"):
            with self.subTest(interruption=interruption):
                self.close_waiting_for_a_call(interruption)

    def close_waiting_for_a_call(self, interruption: str) -> None:
        entered = threading.Event()
        go = threading.Event()
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                library = session._lib
                table = library.api.session_control.contents
                caller = {}

                def describe(*args):
                    if threading.current_thread() is caller.get("thread"):
                        entered.set()
                        go.wait(30)
                    return table.describe(*args)

                class Interrupted(threading.Condition):
                    def wait(self, timeout=None):
                        raise KeyboardInterrupt

                session._lib = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check, take_bytes=library.take_bytes)
                session._lib.api.session_control.contents = mock.Mock(wraps=table, describe=describe)
                caller["thread"] = threading.Thread(target=session.describe)
                caller["thread"].start()
                self.assertTrue(entered.wait(30))
                if interruption == "timeout":
                    with self.assertRaises(TimeoutError):
                        session.close(timeout=0.2)
                else:
                    waiting = session._handle_idle
                    session._handle_idle = Interrupted(session._handle_lock)
                    with self.assertRaises(KeyboardInterrupt):
                        session.close()
                    session._handle_idle = waiting
                self.assertEqual(session.describe()["last_run_id"], 0)
                go.set()
                caller["thread"].join(30)
                session.close()
                self.assertFalse(session._handle)

    def test_handoff_calls_on_another_thread_return_before_close_destroys(self) -> None:
        self.assertEqual(self.handoff_racing_close("session"), ["handoff", "session.destroy", "runtime.destroy"])
        self.assertEqual(self.handoff_racing_close("runtime"), ["session.destroy", "request_handoff", "runtime.destroy"])

    def handoff_racing_close(self, owner: str) -> list:
        entered = threading.Event()
        go = threading.Event()
        closing = threading.Event()
        order = []
        answers = []

        def held(name, real, handle_owner):
            def call(*args):
                entered.set()
                go.wait(30)
                if handle_owner + ".destroy" in order:
                    order.append(name + " after destroy")
                    return STATUS_CODES["INVALID_STATE"]
                status = real(*args)
                order.append(name)
                return status
            return call

        def destroying(name, real):
            def destroy(*args):
                order.append(name)
                if name.startswith(owner):
                    closing.set()
                    if not go.is_set():
                        go.wait(30)
                        return STATUS_CODES["BUSY"]
                return real(*args)
            return destroy

        class Watched(threading.Condition):
            def wait(self, timeout=None):
                closing.set()
                return super().wait(timeout)

        with MockProvider([]) as provider:
            runtime = metacodes.Runtime(tools=())
            session = self.session(runtime, provider)
            library = runtime._lib
            api = library.api
            probe = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check, take_bytes=library.take_bytes)
            probe.api.session.contents = mock.Mock(wraps=api.session.contents, destroy=destroying("session.destroy", api.session.contents.destroy))
            probe.api.runtime.contents = mock.Mock(wraps=api.runtime.contents, destroy=destroying("runtime.destroy", api.runtime.contents.destroy))
            request = {"cwd": str(self.root), "session_id": "11111111-1111-4111-8111-111111111111", "action": "request"}
            if owner == "session":
                target, call = session, lambda: session.handoff({"action": "poll"})
                probe.api.session_control.contents = mock.Mock(
                    wraps=api.session_control.contents, handoff=held("handoff", api.session_control.contents.handoff, owner),
                )
            else:
                target, call = runtime, lambda: runtime.request_handoff(request)
                probe.api.transcript.contents = mock.Mock(
                    wraps=api.transcript.contents, request_handoff=held("request_handoff", api.transcript.contents.request_handoff, owner),
                )

            def ask():
                try:
                    answers.append(call())
                except RuntimeError as error:
                    answers.append(error)

            with mock.patch.object(_native, "optional_slot", getattr):
                runtime._lib = session._lib = probe
                if hasattr(target, "_handle_lock"):
                    target._handle_idle = Watched(target._handle_lock)
                caller = threading.Thread(target=ask)
                caller.start()
                self.assertTrue(entered.wait(30))
                closer = threading.Thread(target=runtime.close, daemon=True)
                closer.start()
                self.assertTrue(closing.wait(30))
                with self.assertRaisesRegex(RuntimeError, "is closing"):
                    call()
                go.set()
                caller.join(30)
                closer.join(30)
                self.assertFalse(closer.is_alive())
            self.assertEqual(len(answers), 1)
            self.assertFalse(runtime._handle)
        return order

    def test_runtime_close_restores_the_runtime_when_a_call_outlasts_the_timeout(self) -> None:
        entered = threading.Event()
        go = threading.Event()
        runtime = metacodes.Runtime(tools=())
        library = runtime._lib
        table = library.api.transcript.contents
        caller = threading.Thread(target=lambda: runtime.list_sessions({"cwd": str(self.root)}))

        def list_sessions(*args):
            if threading.current_thread() is caller:
                entered.set()
                go.wait(30)
            return table.list_sessions(*args)

        runtime._lib = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check, take_bytes=library.take_bytes)
        runtime._lib.api.transcript.contents = mock.Mock(wraps=table, list_sessions=list_sessions)
        caller.start()
        self.assertTrue(entered.wait(30))
        with self.assertRaisesRegex(TimeoutError, "the Runtime stays open"):
            runtime.close(timeout=0.2)
        runtime.list_sessions({"cwd": str(self.root)})
        with runtime._borrow_handle(), self.assertRaisesRegex(RuntimeError, "inside another call"):
            runtime.close()
        go.set()
        caller.join(30)
        runtime.close()
        self.assertFalse(runtime._handle)

    def test_a_refused_stop_background_work_leaves_the_closing_notice_of_the_admitted_one(self) -> None:
        child = self.run_child("""
import ctypes, os
entered = threading.Event()
noticed = threading.Event()
release = threading.Event()
answers = []
ran = []
make_execute = metacodes.Runtime._make_execute
original_event = metacodes.Session._event

def gated_make_execute(self, host_tool):
    execute = make_execute(self, host_tool)

    def gated(ctx, run, arguments, out):
        entered.set()
        release.wait(60)
        status = execute(ctx, run, arguments, out)
        answers.append([status, ctypes.string_at(out.contents.ptr, out.contents.len).decode("utf-8")])
        return status
    return gated

def watched_event(self, ctx, run, view):
    closing = not run and b"background_host_calls_closing" in _native.view_bytes(view)
    status = original_event(self, ctx, run, view)
    if closing:
        noticed.set()
    return status

metacodes.Runtime._make_execute = gated_make_execute
metacodes.Session._event = watched_event

@metacodes.tool(description="Never returns.")
def hold(_arguments):
    ran.append(True)
    threading.Event().wait(120)
    return "late"

script = [
    ("tool", "Task", {"description": "hold", "prompt": "Hold", "run_in_background": True}),
    ("tool", "hold", {}),
    ("text", "done"),
]
with MockProvider(script) as provider:
    runtime = metacodes.Runtime(tools=("Task",), host_tools=[hold])
    session = runtime.session("mock-model", base_url=provider.base_url, workspace=root, api_key="test-key", permission_mode="auto")
    session.run("PARENT delegate", max_turns=1)
    assert entered.wait(30)
    stopper = threading.Thread(target=session.stop_background_work, daemon=True)
    stopper.start()
    assert noticed.wait(30)
    try:
        session.stop_background_work()
        refused = None
    except metacodes.AgentCoreError as error:
        refused = error.status_name
    release.set()
    stopper.join(20)
    print(json.dumps({"refused": refused, "answers": answers, "ran": ran, "stopped": not stopper.is_alive(), "left": len(runtime._closing_sessions)}), flush=True)
    if stopper.is_alive():
        os._exit(0)
    runtime.close()
""")
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertEqual(
            json.loads(child.stdout.strip().splitlines()[-1]),
            {"refused": "BUSY", "answers": [[_native.HOST_FAILED, "background jobs stopped"]], "ran": [], "stopped": True, "left": 0},
        )

    @unittest.skipIf(os.name == "nt", "needs POSIX signals")
    def test_an_interrupt_during_destroy_does_not_destroy_the_session_twice(self) -> None:
        child = self.run_child(self.BLOCKED_BACKGROUND_TOOL + """
import os, signal, time
answer = metacodes.Runtime._close_host_calls

def interrupt_then_answer(*args):
    def later():
        time.sleep(1)
        os.kill(os.getpid(), signal.SIGINT)
        answer(*args)
    threading.Thread(target=later).start()

metacodes.Runtime._close_host_calls = interrupt_then_answer
interrupted = False
try:
    session.close()
except KeyboardInterrupt:
    interrupted = True
print(json.dumps({"interrupted": interrupted, "open": bool(session._handle)}), flush=True)
if session._handle:
    os._exit(0)
runtime.close()
""")
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertEqual(json.loads(child.stdout.strip().splitlines()[-1]), {"interrupted": True, "open": False})

    def test_submit_and_abort_on_another_thread_return_before_close_destroys(self) -> None:
        for operation in ("submit", "abort"):
            with self.subTest(operation=operation):
                self.assertEqual(self.call_racing_close(operation), [operation, "destroy"])

    def call_racing_close(self, operation: str) -> list:
        in_tool = threading.Event()
        entered = threading.Event()
        go = threading.Event()
        closing = threading.Event()
        order = []
        caller = {}

        @metacodes.tool(description="Waits for the other thread's call.")
        def hold(_arguments):
            in_tool.set()
            entered.wait(30)
            return "held"

        with MockProvider([("tool", "hold", {}), ("text", "done")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[hold]) as runtime:
                session = self.session(runtime, provider, permission_mode="auto")
                library = session._lib
                table = library.api.session.contents

                def held(name, real):
                    def call(*args):
                        if threading.current_thread() is not caller.get("thread"):
                            return real(*args)
                        entered.set()
                        go.wait(30)
                        if "destroy" in order:
                            order.append(operation + " after destroy")
                            return STATUS_CODES["INVALID_STATE"]
                        status = real(*args)
                        order.append(operation)
                        return status
                    return call

                def destroy(*args):
                    order.append("destroy")
                    closing.set()
                    return table.destroy(*args)

                class Watched(threading.Condition):
                    def wait(self, timeout=None):
                        closing.set()
                        return super().wait(timeout)

                session._handle_idle = Watched(session._handle_lock)
                session._lib = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check)
                session._lib.api.session.contents = mock.Mock(
                    wraps=table, submit_input=held("submit", table.submit_input), abort=held("abort", table.abort), destroy=destroy,
                )
                runner = threading.Thread(target=session.run, args=("go",))
                runner.start()
                self.assertTrue(in_tool.wait(30))

                def call():
                    try:
                        if operation == "submit":
                            session.submit("more")
                        else:
                            session.abort()
                    except (RuntimeError, metacodes.AgentCoreError):
                        pass

                caller["thread"] = threading.Thread(target=call)
                caller["thread"].start()
                runner.join(30)
                closer = threading.Thread(target=session.close)
                closer.start()
                self.assertTrue(closing.wait(30))
                go.set()
                caller["thread"].join(30)
                closer.join(30)
                self.assertFalse(closer.is_alive())
        return order

    def test_builtin_read_tool_reads_the_workspace(self) -> None:
        (self.root / "notes.txt").write_text("the secret is 42\n", encoding="utf-8")
        script = [("tool", "Read", {"file_path": "notes.txt"}), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["Read"]) as runtime:
                session = self.session(runtime, provider)
                result = session.run("read notes.txt")
        self.assertIn("the secret is 42", result.text)

    def test_builtin_grep_and_glob_search_the_workspace(self) -> None:
        (self.root / "notes.txt").write_text("the secret is 42\n", encoding="utf-8")
        searches = (
            ("Grep", {"pattern": "secret", "output_mode": "content"}, "the secret is 42"),
            ("Glob", {"pattern": "*.txt"}, "notes.txt"),
        )
        for name, arguments, expected in searches:
            with self.subTest(tool=name):
                with MockProvider([("tool", name, arguments), ("echo",)]) as provider:
                    with metacodes.Runtime(tools=[name]) as runtime:
                        session = self.session(runtime, provider)
                        result = session.run("find the secret")
                self.assertIn(expected, result.text)

    @unittest.skipIf(os.name == "nt", "the decoy rg is a shell script")
    def test_grep_and_glob_use_the_ripgrep_beside_the_library_before_path(self) -> None:
        decoy = self.root / "decoy-bin"
        decoy.mkdir()
        (decoy / "rg").write_text("#!/bin/sh\necho decoy-rg\n", encoding="utf-8")
        (decoy / "rg").chmod(0o755)
        env = {key: value for key, value in os.environ.items() if key != "RG_BIN"}
        env["PATH"] = str(decoy) + os.pathsep + env.get("PATH", "")
        self.assertEqual(shutil.which("rg", path=env["PATH"]), str(decoy / "rg"))
        tests = Path(__file__).resolve().parent
        child = subprocess.run(
            [sys.executable, "-m", "unittest", "discover", "-s", str(tests), "-p", "test_metacodes.py",
             "-k", "test_builtin_grep_and_glob_search_the_workspace"],
            env=env, capture_output=True, text=True, timeout=120,
        )
        self.assertEqual(child.returncode, 0, child.stderr)
        self.assertIn("Ran 1 test", child.stderr)

    def test_preview_disabled_rejects_explicit_preview_tool_selection(self) -> None:
        with self.assertRaisesRegex(metacodes.AgentCoreError, "PreviewFeatureDisabled"):
            metacodes.Runtime(tools=["ExecuteCode"])

    def test_preview_comment_check_matches_the_provider_prompt_and_disk(self) -> None:
        for preview in (True, False):
            with self.subTest(preview=preview):
                target = self.root / "example.py"
                source = "answer = 42  # explain\n"
                script = [("tool", "Write", {"file_path": str(target), "content": source}), ("echo",)]
                with MockProvider(script) as provider:
                    with metacodes.Runtime(tools=["Write"], preview=preview) as runtime:
                        session = self.session(runtime, provider, permission_mode="full_access")
                        result = session.run("write the example")
                self.assertEqual(preview, "Do not add explanatory code comments." in str(provider.requests[0]["system"]))
                if preview:
                    self.assertIn("adds a code comment", result.text)
                    self.assertFalse(target.exists())
                else:
                    self.assertEqual(source, target.read_text(encoding="utf-8"))

    def test_execute_code_calls_python_tools_and_keeps_intermediates_local(self) -> None:
        calls = []

        @metacodes.tool(description="Return a private intermediate value.")
        def lookup(arguments):
            calls.append(arguments)
            return {"private": "INTERMEDIATE_MUST_STAY_LOCAL", "answer": 42}

        script = [
            ("tool", "ExecuteCode", {"code": "var row = await tools.lookup({key:'a'}); row.answer"}),
            ("tool", "ExecuteCode", {"code": "row.answer + 1"}),
            ("echo",),
        ]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=[], host_tools=[lookup], preview=True) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                result = session.run("compute using the JavaScript bridge")
        self.assertEqual(calls, [{"key": "a"}])
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertIn('"value":43', result.text)
        self.assertEqual(result.tool_calls, 3)
        self.assertIn("ExecuteCode", [tool["name"] for tool in provider.requests[0]["tools"]])
        self.assertNotIn("INTERMEDIATE_MUST_STAY_LOCAL", str(provider.requests))

    def test_unsupported_workspace_tools_are_rejected(self) -> None:
        for name in ("CodeMap", "FindSymbol"):
            with self.subTest(tool=name), self.assertRaisesRegex(ValueError, "unknown built-in tools"):
                metacodes.Runtime(tools=[name])

    def test_mcp_resource_and_worktree_builtins_reach_the_provider_tool_surface(self) -> None:
        tools = ["ListMcpResourcesTool", "ReadMcpResourceTool", "EnterWorktree", "ExitWorktree"]
        with MockProvider([("text", "ready")]) as provider:
            with metacodes.Runtime(tools=tools) as runtime:
                session = self.session(runtime, provider)
                with self.assertRaises(metacodes.AgentCoreError) as refused:
                    runtime.connect_configured({})
                self.assertEqual(refused.exception.status_name, "INVALID_ARGUMENT")
                self.assertFalse(session.set_run_policy({})["configured_mcp"])
                with self.assertRaises(metacodes.AgentCoreError):
                    session.set_run_policy({"configured_mcp": True})
                result = session.run("inspect the available tools")
        self.assertEqual(result.text, "ready")
        self.assertEqual(sorted(tool["name"] for tool in provider.requests[0]["tools"]), sorted([*tools, "ReadArtifact"]))

    def test_permission_request_reaches_the_handler_and_deny_holds(self) -> None:
        requests = []

        def on_ui_request(request):
            requests.append(request)
            return request.deny_once()

        target = self.root / "out.txt"
        script = [("tool", "Write", {"file_path": str(target), "content": "x"}), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider, on_ui_request=on_ui_request)
                result = session.run("write a file")
        self.assertEqual(len(requests), 1)
        self.assertEqual(requests[0].kind, "permission")
        self.assertEqual(requests[0].data["tool"]["name"], "Write")
        self.assertFalse(target.exists())
        self.assertEqual(result.stop_reason, "end_turn")

    def test_permission_allow_lets_the_write_happen(self) -> None:
        target = self.root / "out.txt"
        script = [("tool", "Write", {"file_path": str(target), "content": "written"}), ("text", "done")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(
                    runtime, provider, on_ui_request=lambda request: request.allow_once()
                )
                result = session.run("write a file")
        self.assertEqual(target.read_text(encoding="utf-8"), "written")
        self.assertEqual(result.text, "done")

    def test_no_handler_means_the_write_is_not_allowed(self) -> None:
        target = self.root / "out.txt"
        script = [("tool", "Write", {"file_path": str(target), "content": "x"}), ("text", "ok")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider)
                session.run("write a file")
        self.assertFalse(target.exists())

    def test_stream_yields_events_then_result(self) -> None:
        with MockProvider([("text", "streamed")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                stream = session.stream("go")
                tags = [next(iter(event)) for event in stream]
        self.assertIn("text_chunk", tags)
        self.assertEqual(stream.result.text, "streamed")

    def test_listener_exception_is_raised_from_run_and_session_survives(self) -> None:
        def explode(_event):
            raise KeyError("listener bug")

        # The abort lands wherever the first event arrives, which may be before
        # the provider request; both script steps are the same so the second
        # Run's answer does not depend on that timing.
        with MockProvider([("text", "answer"), ("text", "answer")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                with self.assertRaises(KeyError):
                    session.run("one", on_event=explode)
                result = session.run("two")
        self.assertEqual(result.text, "answer")
        self.assertEqual(result.stop_reason, "end_turn")

    def test_idle_observations_keep_their_scope_and_report_listener_errors(self) -> None:
        events = []
        run_events = []

        def observe(event):
            events.append(event)
            if event.get("config_changed", {}).get("mode") == "default":
                raise KeyError("idle listener bug")

        with MockProvider([("text", "answer"), ("text", "again")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider, diagnostic_events=True, extended_events=True, on_event=observe)
                session.set_permission_mode("accept_edits")
                self.assertEqual(session.run("one", on_event=run_events.append).text, "answer")
                self.assertEqual(sum("config_changed" in event for event in events), 1)
                self.assertFalse(any("config_changed" in event for event in run_events))
                self.assertTrue(any("diag_turn_begin" in event for event in run_events))
                self.assertTrue(any("stream_begin" in event for event in run_events))
                session.poll_events()
                with self.assertRaisesRegex(KeyError, "idle listener bug"):
                    session.set_permission_mode("default")
                self.assertEqual(session.describe()["permission_mode"], "default")
                self.assertEqual(session.run("two").text, "again")

    def test_idle_inputs_continue_existing_history_without_an_extra_user_message(self) -> None:
        with MockProvider([("text", "answer")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                with self.assertRaisesRegex(metacodes.AgentCoreError, "NothingToContinue"):
                    session.continue_history()
                session.append_input("input-alpha")
                session.append_input([{"kind": "text", "text": "input-beta"}, {"kind": "text", "text": "input-gamma"}])
                self.assertEqual(len(provider.requests), 0)
                result = session.continue_history()
                self.assertEqual(result.text, "answer")
                self.assertEqual(session.describe()["conversation"]["message_count"], 3)
                self.assertEqual((result.input_accepted, result.input_adopted), (0, 0))
                self.assertEqual(len(provider.requests), 1)
                message = str(provider.requests[0]["messages"])
                self.assertLess(message.index("input-alpha"), message.index("input-beta"))
                self.assertLess(message.index("input-beta"), message.index("input-gamma"))

    def test_pending_input_probes_end_job_wait_and_validate_their_result(self) -> None:
        for invalid in (False, True):
            calls = []

            def pending(run):
                calls.append(run)
                self.assertEqual(run["run_id"], 1)
                self.assertRegex(run["session_id"], r"^[0-9a-f]{24}$")
                return "not a bool" if invalid else True

            with self.subTest(invalid=invalid), MockProvider([
                ("tool", "Bash", {"command": "sleep 30", "run_in_background": True}), ("text", "waiting")
            ]) as provider:
                with metacodes.Runtime(tools=["Bash"]) as runtime:
                    session = self.session(runtime, provider, tools=["Bash"], shell="unrestricted",
                                           permission_mode="full_access", has_pending_input=pending)
                    session.set_run_policy({"background_job_notifications": True})
                    if invalid:
                        with self.assertRaisesRegex(TypeError, "has_pending_input must return a bool"):
                            session.run("start a background command")
                        with self.assertRaises(metacodes.AgentCoreError) as raised:
                            session.run("poisoned")
                        self.assertEqual(raised.exception.status_name, "INVALID_STATE")
                    else:
                        result = session.run("start a background command")
                        self.assertEqual(result.stop_reason, "end_turn")
                        self.assertEqual((result.input_accepted, result.input_adopted), (0, 0))
                    self.assertEqual(len(calls), 1)
                    self.assertEqual(len(provider.requests), 2)

    def test_shell_tool_requires_a_shell_policy(self) -> None:
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=["Bash"]) as runtime:
                with self.assertRaises(metacodes.AgentCoreError) as raised:
                    self.session(runtime, provider, tools=["Bash"], shell="disabled")
        self.assertEqual(raised.exception.status_name, "INVALID_ARGUMENT")

    def test_default_selection_drops_shell_tools_when_shell_is_disabled(self) -> None:
        with MockProvider([("text", "fine")]) as provider:
            with metacodes.Runtime(tools=["Read", "Bash"]) as runtime:
                session = self.session(runtime, provider)
                session.run("hi")
        advertised = [tool["name"] for tool in provider.requests[0].get("tools", [])]
        self.assertIn("Read", advertised)
        self.assertNotIn("Bash", advertised)

    def test_host_reads_model_task_ledger_from_callbacks(self) -> None:
        script = [
            ("tool", "TaskCreate", {"subject": "parser", "description": "write it", "activeForm": "writing"}),
            ("tool", "TaskUpdate", {"taskId": "1", "status": "completed", "owner": "worker"}),
            ("text", "done"),
        ]
        snapshots = []
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["TaskCreate", "TaskUpdate"]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                result = session.run("plan", on_event=lambda _: snapshots.append(session.list_tasks()))
                tasks = session.list_tasks()["tasks"]
                self.assertEqual(result.stop_reason, "end_turn")
                self.assertEqual(len(tasks), 1)
                self.assertEqual(tasks[0]["subject"], "parser")
                self.assertEqual(tasks[0]["active_form"], "writing")
                self.assertEqual(tasks[0]["owner"], "worker")
                self.assertEqual(tasks[0]["status"], "completed")
                self.assertGreater(tasks[0]["completed_ms"], 0)
        self.assertTrue(any(row["status"] == "pending" for snapshot in snapshots for row in snapshot["tasks"]))

    def test_describe_reports_the_model(self) -> None:
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                description = session.describe()
                self.assertEqual(session.list_tasks(), {"tasks": []})
                self.assertEqual(session.list_jobs()["teamwork"], {"pending_run_id": None, "runs": []})
                with self.assertRaises(metacodes.AgentCoreError) as refused:
                    session.abort_teamwork_interview("unknown")
                self.assertEqual(refused.exception.status_name, "INVALID_STATE")
                session.set_model("mock-model-2")
                self.assertIn("mock-model-2", str(session.describe()))
        self.assertIn("mock-model", str(description))

    # -- Session lifecycle -------------------------------------------------

    def blocking_tool(self, name="wait"):
        """A host tool that signals `started` and holds its Run until `release`."""
        started, release = threading.Event(), threading.Event()

        @metacodes.tool(name=name, description="Waits for the test.")
        def wait(_arguments):
            started.set()
            release.wait(10)
            return "waited"

        return wait, started, release

    def test_leaving_a_stream_early_aborts_the_run_and_closes(self) -> None:
        # `with session: for event in stream: break` leaves the Run going
        # while __exit__ closes the Session: close() aborts it, waits for it
        # and destroys the Session, instead of failing BUSY and dropping the
        # handle (which leaked the Session and made abort() a no-op).
        @metacodes.tool(description="Takes a moment.")
        def slow(_arguments):
            time.sleep(0.3)
            return "slow done"

        script = [("tool", "slow", {}), ("echo",)]
        with MockProvider(script) as provider:
            runtime = metacodes.Runtime(tools=(), host_tools=[slow])
            with self.session(runtime, provider, permission_mode="full_access") as session:
                stream = session.stream("go")
                for _event in stream:
                    break  # the Run's first event: it is still going
            self.assertFalse(session._handle)
            self.assertNotIn(session, runtime._sessions)
            runtime.close()
            self.assertFalse(runtime._handle)
            stream._thread.join(5)
        # The Run was stopped, not finished: it never sent the request that
        # would follow the tool's.
        self.assertEqual(stream.result.stop_reason, "aborted")
        self.assertLessEqual(len(provider.requests), 1)

    def test_close_from_a_callback_is_refused_and_the_session_survives(self) -> None:
        refused = []

        def listener(_event):
            if not refused:
                try:
                    session.close()
                except RuntimeError as error:
                    refused.append(error)

        with MockProvider([("text", "one"), ("text", "two")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                self.assertEqual(session.run("first", on_event=listener).text, "one")
                self.assertEqual(len(refused), 1)
                self.assertTrue(session._handle)
                self.assertEqual(session.run("second").text, "two")

    def test_a_tool_can_open_and_close_another_session(self) -> None:
        # Only a Session's own callbacks may not close it; a child Session a
        # tool opens and closes is fine.
        box = {}

        @metacodes.tool(description="Asks a child session.")
        def delegate(_arguments):
            with self.session(box["runtime"], box["provider"]) as child:
                return "child said: " + child.run("sub task").text

        script = [("tool", "delegate", {}), ("text", "child answer"), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[delegate]) as runtime:
                box.update(runtime=runtime, provider=provider)
                session = self.session(runtime, provider, permission_mode="full_access")
                result = session.run("delegate it")
                self.assertEqual(runtime._sessions, [session])
        self.assertEqual(result.text, "saw: child said: child answer")

    def test_a_run_from_a_small_stack_thread_nests_a_child_run(self) -> None:
        # The Run, and the child Run its tool starts, each get their own
        # RUN_STACK_BYTES thread, whatever stack the caller's thread has.
        box = {}

        @metacodes.tool(description="Asks a child session.")
        def delegate(_arguments):
            with self.session(box["runtime"], box["provider"]) as child:
                return "child said: " + child.run("sub task").text

        script = [("tool", "delegate", {}), ("text", "child answer"), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[delegate]) as runtime:
                box.update(runtime=runtime, provider=provider)
                session = self.session(runtime, provider, permission_mode="full_access")
                previous = threading.stack_size(512 * 1024)
                try:
                    caller = threading.Thread(target=lambda: box.update(result=session.run("delegate it")))
                    caller.start()
                finally:
                    threading.stack_size(previous)
                caller.join(30)
        self.assertEqual(box["result"].text, "saw: child said: child answer")

    def test_a_child_runs_callbacks_cannot_close_the_parent_session(self) -> None:
        # The child's Run executes inside the parent's tool, on a thread of
        # its own: closing the parent from the child's callbacks is refused,
        # as from the parent's, and leaves the parent's Run alone. Closing an
        # unrelated Session there works.
        box = {}
        outcomes = []

        def close_parent_then_other(_event):
            if outcomes:
                return
            try:
                box["parent"].close(timeout=2)
                outcomes.append("parent closed")
            except RuntimeError:
                outcomes.append("parent refused")
            except TimeoutError:  # not refused: it aborted the parent's Run and waited
                outcomes.append("parent waited")
            box["other"].close(timeout=2)
            outcomes.append("other closed")

        @metacodes.tool(description="Asks a child session.")
        def delegate(_arguments):
            with self.session(box["runtime"], box["provider"]) as child:
                return "child said: " + child.run("sub task", on_event=close_parent_then_other).text

        script = [("tool", "delegate", {}), ("text", "child answer"), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[delegate]) as runtime:
                box.update(runtime=runtime, provider=provider)
                session = self.session(runtime, provider, permission_mode="full_access")
                other = self.session(runtime, provider)
                box.update(parent=session, other=other)
                result = session.run("delegate it")
                self.assertEqual(outcomes, ["parent refused", "other closed"])
                self.assertTrue(session._handle)
                self.assertFalse(other._handle)
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertEqual(result.text, "saw: child said: child answer")

    def test_close_with_a_timeout_leaves_a_blocked_run_open(self) -> None:
        wait, started, release = self.blocking_tool()
        with MockProvider([("tool", "wait", {}), ("text", "done")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                thread, box = self.run_in_background(session, "start")
                self.assertTrue(started.wait(10))
                with self.assertRaises(TimeoutError):
                    session.close(timeout=0.2)
                self.assertTrue(session._handle)
                self.assertIn(session, runtime._sessions)
                release.set()
                thread.join(10)
                session.close()
                self.assertFalse(session._handle)
        self.assertNotIn("error", box)
        self.assertEqual(box["result"].stop_reason, "aborted")

    def run_in_background(self, session, prompt):
        box = {}

        def work():
            try:
                box["result"] = session.run(prompt)
            except BaseException as error:  # surfaced by the test
                box["error"] = error

        thread = threading.Thread(target=work)
        thread.start()
        return thread, box

    def test_submit_hands_the_active_run_more_input(self) -> None:
        wait, started, release = self.blocking_tool()
        with MockProvider([("tool", "wait", {}), ("text", "done")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                thread, box = self.run_in_background(session, "start")
                self.assertTrue(started.wait(10))
                session.submit("and mention the weather")
                release.set()
                thread.join(10)
        self.assertNotIn("error", box)
        result = box["result"]
        self.assertEqual((result.input_accepted, result.input_adopted), (1, 1))
        self.assertIn("and mention the weather", str(provider.requests[1]["messages"]))

    def test_update_credential_from_a_tool_changes_the_next_request(self) -> None:
        @metacodes.tool(
            description="Rotate the provider key.",
            input_schema={"type": "object", "properties": {}, "required": []},
        )
        def rotate(_arguments):
            session.update_credential("rotated-key")
            return "rotated"

        script = [("tool", "rotate", {}), ("text", "done"), ("text", "again")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[rotate]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access", api_key="first-key")
                result = session.run("rotate the key")
                with self.assertRaises(metacodes.AgentCoreError) as refused:
                    session.update_credential("bad key")
                session.run("once more")
                session.close()
                with self.assertRaises(RuntimeError):
                    session.update_credential("after-close")
        self.assertEqual(result.text, "done")
        self.assertEqual(refused.exception.status_name, "INVALID_ARGUMENT")
        self.assertNotIn("bad key", str(refused.exception))
        # The Run's first request used the creation key; the turn after the
        # tool, and the next Run after the refused update, the rotated one.
        self.assertEqual(
            provider.authorizations, ["Bearer first-key", "Bearer rotated-key", "Bearer rotated-key"]
        )

    def interrupting_join(self, started, interrupts):
        """A _RunThread._join that raises KeyboardInterrupt, as Ctrl+C does
        out of a join, on its first ``interrupts`` calls once the Run is
        inside its tool, and joins for real after that."""
        from metacodes import _client

        real_join = _client._RunThread._join
        calls = []

        def join(run_thread):
            calls.append(run_thread)
            if len(calls) <= interrupts:
                self.assertTrue(started.wait(10))
                raise KeyboardInterrupt
            return real_join(run_thread)

        return mock.patch.object(_client._RunThread, "_join", join), calls

    def test_an_interrupted_wait_aborts_the_run_and_waits_for_it(self) -> None:
        # Ctrl+C while run() waits for its Run thread: the Run is aborted and
        # waited for before the interrupt propagates, so the Session is idle
        # and the next Run works.
        wait, started, release = self.blocking_tool()
        patch, joins = self.interrupting_join(started, interrupts=1)
        with MockProvider([("tool", "wait", {}), ("text", "after")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                real_abort = session._abort_active

                def abort_then_release():
                    real_abort()
                    release.set()  # the tool returns once the abort is requested

                session._abort_active = abort_then_release
                with patch:
                    with self.assertRaises(KeyboardInterrupt):
                        session.run("start")
                self.assertEqual(session._active_run_id, 0)
                after = session.run("again")
                session.close()
        self.assertEqual(len(joins), 2)
        # The interrupted Run stopped after its tool: one request, then the next Run's.
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(after.text, "after")

    def test_a_second_interrupt_leaves_the_session_busy_until_the_run_ends(self) -> None:
        # A second Ctrl+C stops the wait while the Run is still in its tool.
        # The Session stays busy, abort still reaches the Run, and close()
        # aborts and waits for it instead of failing BUSY.
        wait, started, release = self.blocking_tool()
        patch, joins = self.interrupting_join(started, interrupts=2)
        with MockProvider([("tool", "wait", {}), ("text", "never asked")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                with patch:
                    with self.assertRaises(KeyboardInterrupt):
                        session.run("start")
                self.assertNotEqual(session._active_run_id, 0)
                with self.assertRaises(RuntimeError):
                    session.run("too soon")
                release.set()
                session.close()
                self.assertFalse(session._handle)
        self.assertEqual(len(joins), 2)
        self.assertEqual(len(provider.requests), 1)

    def test_abort_stops_the_active_run(self) -> None:
        wait, started, release = self.blocking_tool()
        with MockProvider([("tool", "wait", {}), ("text", "never asked")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                thread, box = self.run_in_background(session, "start")
                self.assertTrue(started.wait(10))
                session.abort()
                release.set()
                thread.join(10)
        self.assertNotIn("error", box)
        self.assertEqual(box["result"].stop_reason, "aborted")
        self.assertEqual(len(provider.requests), 1)

    def iterate_in_background(self, stream):
        events = []
        thread = threading.Thread(target=lambda: events.extend(stream))
        thread.start()
        return thread, events

    def expect_never_started(self, stream, events):
        self.assertEqual(events, [])
        self.assertEqual(stream.result.stop_reason, "aborted")
        self.assertEqual(stream.result.turns, 0)
        self.assertEqual(stream.result.tool_calls, 0)
        self.assertEqual(stream.result.transcript_outcome, "none")
        self.assertEqual(stream.result.segments, [])

    def expect_aborted_before_generating(self, events):
        seen = self.phases(events)
        self.assertEqual(seen[0], "starting")
        self.assertEqual(seen[-1], "aborted")
        self.assertEqual(seen.count("aborted"), 1)
        self.assertNotIn("generating", seen)

    @staticmethod
    def phases(events):
        return [event["run_state"]["phase"] for event in events if "run_state" in event]

    def test_a_finished_stream_handle_does_not_abort_a_later_run(self) -> None:
        wait, started, release = self.blocking_tool()
        script = [("text", "earlier"), ("tool", "wait", {}), ("text", "active run finished")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                earlier = session.stream("earlier")
                list(earlier)
                self.assertEqual(earlier.result.stop_reason, "end_turn")
                active = session.stream("active")
                thread, _events = self.iterate_in_background(active)
                self.assertTrue(started.wait(10))
                earlier.abort()
                release.set()
                thread.join(10)
        self.assertEqual(active.result.stop_reason, "end_turn")
        self.assertEqual(active.result.text, "active run finished")
        self.assertEqual(len(provider.requests), 3)

    def test_a_refused_stream_handle_does_not_abort_the_active_run(self) -> None:
        wait, started, release = self.blocking_tool()
        with MockProvider([("tool", "wait", {}), ("text", "active run finished")]) as provider:
            with metacodes.Runtime(tools=(), host_tools=[wait]) as runtime:
                session = self.session(runtime, provider, permission_mode="full_access")
                active = session.stream("active")
                thread, _events = self.iterate_in_background(active)
                self.assertTrue(started.wait(10))
                refused = session.stream("refused")
                with self.assertRaisesRegex(RuntimeError, "already active"):
                    list(refused)
                refused.abort()
                release.set()
                thread.join(10)
        self.assertEqual(active.result.stop_reason, "end_turn")
        self.assertEqual(len(provider.requests), 2)

    def test_abort_right_after_stream_ends_the_run_before_any_request(self) -> None:
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                for index in range(20):
                    stream = session.stream("prompt %d" % index)
                    stream.abort()
                    self.expect_never_started(stream, list(stream))
        self.assertEqual(provider.requests, [])

    def test_a_stream_does_not_start_its_run_before_it_is_iterated(self) -> None:
        with MockProvider([("text", "next")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                stream = session.stream("slow caller")
                time.sleep(0.2)
                self.assertEqual(provider.requests, [])
                stream.abort()
                self.expect_never_started(stream, list(stream))
                self.assertEqual(session.run("next").stop_reason, "end_turn")
        self.assertEqual(len(provider.requests), 1)

    def test_an_abort_before_the_run_thread_checks_for_one_ends_the_run_without_agentcore(self) -> None:
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                stream = session.stream("abort before the check")
                start = metacodes._client._RunThread.start
                inputs = []
                table = session._lib.api.session.contents
                library = session._lib

                def abort_then_start(run_thread):
                    stream.abort()
                    start(run_thread)

                def run_input(*args):
                    inputs.append(args[1])
                    return table.run_input(*args)

                session._lib = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check)
                session._lib.api.session.contents = mock.Mock(wraps=table, run_input=run_input)
                with mock.patch.object(metacodes._client._RunThread, "start", abort_then_start):
                    events = list(stream)
                session._lib = library
                self.expect_never_started(stream, events)
                self.assertEqual(inputs, [])
        self.assertEqual(provider.requests, [])

    def test_an_abort_refused_before_admission_is_sent_again_once_the_run_is_admitted(self) -> None:
        with MockProvider([]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                library = session._lib
                table = library.api.session.contents
                statuses = []
                stream = session.stream("prompt")

                def abort_then_run(*args):
                    diagnostic = _native.OwnedBytes()
                    statuses.append(table.abort(args[0], args[1], _native.ABORT_USER_REQUEST, ctypes.byref(diagnostic)))
                    library.take_diagnostic(diagnostic)
                    stream.abort()
                    return table.run_input(*args)

                session._lib = mock.Mock(wraps=library, take_diagnostic=library.take_diagnostic, check=library.check)
                session._lib.api.session.contents = mock.Mock(wraps=table, run_input=abort_then_run)
                events = list(stream)
                session._lib = library
        self.assertEqual([_native.STATUS_NAMES[status] for status in statuses], ["STALE_RUN"])
        self.assertEqual(stream.result.stop_reason, "aborted")
        self.assertEqual(stream.result.turns, 0)
        self.expect_aborted_before_generating(events)
        self.assertEqual(provider.requests, [])

    def test_repeated_aborts_after_admission_reach_agentcore_once_and_end_the_run_aborted(self) -> None:
        with MockProvider([("text", "next")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                stream = session.stream("abort after admission")
                sends = []
                send_abort = session._send_abort
                resend_abort = session._resend_abort

                def counted_send(run_id):
                    status = send_abort(run_id)
                    sends.append(_native.STATUS_NAMES[status])
                    return status

                def abort_then_resend(run):
                    for _ in range(3):
                        stream.abort()
                    resend_abort(run)

                session._send_abort = counted_send
                session._resend_abort = abort_then_resend
                events = list(stream)
                stream.abort()
                session.abort()
                del session._resend_abort
                self.assertEqual(session.run("next").stop_reason, "end_turn")
        self.assertEqual(sends, ["OK"])
        self.assertEqual(stream.result.stop_reason, "aborted")
        self.assertEqual(stream.result.turns, 0)
        self.expect_aborted_before_generating(events)
        self.assertEqual(len(provider.requests), 1)

    # -- Permissions -------------------------------------------------------

    def write_script(self, *names):
        return [("tool", "Write", {"file_path": str(self.root / name), "content": name}) for name in names] + [
            ("text", "done")
        ]

    def test_allow_and_deny_rules_decide_without_asking(self) -> None:
        asked = []

        def on_ui_request(request):
            asked.append(request)
            return request.allow_once()

        with MockProvider(self.write_script("denied.txt")) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider, deny=["Write"], on_ui_request=on_ui_request)
                session.run("write")
        self.assertFalse((self.root / "denied.txt").exists())
        with MockProvider(self.write_script("allowed.txt")) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider, allow=["Write"], on_ui_request=on_ui_request)
                session.run("write")
        self.assertTrue((self.root / "allowed.txt").exists())
        self.assertEqual(asked, [])

    def test_rewind_to_user_message_reruns_an_edited_message(self) -> None:
        script = [("text", "first answer"), ("text", "second answer"), ("text", "edited answer")]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = self.session(runtime, provider)
                session.run("alpha-prompt")
                position = session.describe()["conversation"]["message_count"] + 1
                session.run("beta-prompt")
                self.assertEqual(session.describe()["conversation"]["message_count"], 4)
                # An assistant reply and a position past the end are refused
                # with their own statuses and change nothing.
                for refused, name in ((2, "NOT_USER_MESSAGE"), (9, "MESSAGE_POSITION_OUT_OF_RANGE")):
                    with self.assertRaises(metacodes.AgentCoreError) as caught:
                        session.rewind_to_user_message(refused)
                    self.assertEqual(caught.exception.status_name, name)
                with self.assertRaises(ValueError):
                    session.rewind_to_user_message(0)
                self.assertEqual(session.describe()["conversation"]["message_count"], 4)
                self.assertEqual(len(provider.requests), 2)
                session.rewind_to_user_message(position)
                self.assertEqual(session.describe()["conversation"]["message_count"], 2)
                result = session.run("gamma-edited")
        self.assertEqual(result.text, "edited answer")
        rerun = str(provider.requests[2]["messages"])
        self.assertIn("alpha-prompt", rerun)
        self.assertIn("gamma-edited", rerun)
        self.assertNotIn("beta-prompt", rerun)
        self.assertNotIn("second answer", rerun)

    def test_set_permission_mode_applies_to_the_next_run(self) -> None:
        with MockProvider(self.write_script("first.txt") + self.write_script("second.txt")) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider)
                session.run("write one")
                session.set_permission_mode("full_access")
                session.run("write two")
        self.assertFalse((self.root / "first.txt").exists())
        self.assertTrue((self.root / "second.txt").exists())

    def test_allow_session_is_asked_once_per_target(self) -> None:
        # The session-scoped candidate is the file target: writing a.txt
        # again is not asked, a new file is.
        asked = []

        def on_ui_request(request):
            asked.append(request.data["candidate"]["target"])
            return request.allow_session()

        with MockProvider(self.write_script("a.txt", "a.txt", "b.txt")) as provider:
            with metacodes.Runtime(tools=["Write"]) as runtime:
                session = self.session(runtime, provider, on_ui_request=on_ui_request)
                session.run("write three times")
        # AgentCore names Windows paths with forward slashes; compare as paths.
        physical_root = Path(os.path.realpath(self.root))
        self.assertEqual([Path(target) for target in asked], [physical_root / "a.txt", physical_root / "b.txt"])
        self.assertTrue((self.root / "a.txt").exists())
        self.assertTrue((self.root / "b.txt").exists())

    def test_an_ask_question_answer_reaches_the_model(self) -> None:
        asked = []
        question = {
            "question": "Which colour?",
            "header": "Colour",
            "options": [{"label": "Red", "description": "warm"}, {"label": "Blue", "description": "cool"}],
            "multiSelect": False,
        }

        def on_ui_request(request):
            asked.append(request)
            return request.answer(["Blue"])

        script = [("tool", "AskUserQuestion", {"questions": [question]}), ("echo",)]
        with MockProvider(script) as provider:
            with metacodes.Runtime(tools=["AskUserQuestion"]) as runtime:
                session = self.session(runtime, provider, on_ui_request=on_ui_request)
                result = session.run("ask me")
        self.assertEqual([request.kind for request in asked], ["ask_question"])
        self.assertIn("Blue", result.text)

    # -- Providers ---------------------------------------------------------

    def test_the_openai_provider_speaks_chat_completions(self) -> None:
        with MockProvider([("text", "hello over chat completions")]) as provider:
            with metacodes.Runtime(tools=()) as runtime:
                session = runtime.session(
                    "mock-model", provider="openai", base_url=provider.openai_url,
                    api_key="test-key", workspace=str(self.root),
                )
                result = session.run("say hello")
        self.assertEqual(result.text, "hello over chat completions")
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertIn("say hello", str(provider.requests[0]["messages"]))

    def test_a_base_url_at_another_protocols_endpoint_is_refused(self) -> None:
        with metacodes.Runtime(tools=()) as runtime:
            for options, endpoint, selected in (
                ({"provider": "openai", "openai_protocol": "responses", "base_url": "http://127.0.0.1:9/v1/chat/completions"}, "OpenAI Chat Completions", "OpenAI Responses"),
                ({"provider": "openai", "base_url": "http://127.0.0.1:9/v1/responses"}, "OpenAI Responses", "OpenAI Chat Completions"),
                ({"provider": "anthropic", "base_url": "http://127.0.0.1:9/v1/chat/completions"}, "OpenAI Chat Completions", "Anthropic Messages"),
            ):
                with self.subTest(**options):
                    with self.assertRaises(metacodes.AgentCoreError) as refused:
                        runtime.session("mock-model", api_key="test-key", workspace=str(self.root), **options)
                    self.assertEqual(refused.exception.status_name, "INVALID_ARGUMENT")
                    self.assertEqual(
                        refused.exception.diagnostic,
                        "base_url ends in the %s endpoint path, but provider_kind_code and protocol_kind_code select %s" % (endpoint, selected),
                    )
            session = runtime.session(
                "mock-model", provider="openai", openai_protocol="responses", base_url="http://127.0.0.1:9/v1",
                api_key="test-key", workspace=str(self.root),
            )
            session.close()

    def test_web_search_offers_websearch_on_openai_chat_and_responses_routes(self) -> None:
        routes = [
            ("anthropic", {}, lambda provider: provider.base_url, True),
            ("chat", {"provider": "openai"}, lambda provider: provider.openai_url, False),
            ("responses", {"provider": "openai", "openai_protocol": "responses"}, lambda provider: provider.responses_url, False),
        ]
        with MockProvider([]) as backend:
            for name, options, url, without in routes:
                for configured in (False, True):
                    with self.subTest(route=name, configured=configured):
                        web_search = (
                            metacodes.WebSearchBackend(backend.base_url, model="search-model", api_key="search-key")
                            if configured
                            else None
                        )
                        with MockProvider([("text", "done")]) as provider:
                            with metacodes.Runtime(tools=["Read", "WebSearch", "WebFetch"]) as runtime:
                                session = runtime.session(
                                    "mock-model", base_url=url(provider), api_key="test-key",
                                    workspace=str(self.root), web_search=web_search, **options,
                                )
                                result = session.run("hello", max_turns=1)
                                described = session.describe()["web_search"]
                        self.assertEqual(result.stop_reason, "end_turn")
                        tools = [entry.get("name") or entry.get("function", {}).get("name") for entry in provider.requests[0].get("tools", [])]
                        self.assertEqual("WebSearch" in tools, configured or without)
                        self.assertIn("WebFetch", tools)
                        if configured:
                            self.assertEqual(
                                described,
                                {"base_url": backend.base_url, "model": "search-model", "auth_scheme": None, "credential": "own"},
                            )
                        else:
                            self.assertIsNone(described)
        self.assertEqual(backend.requests, [])

    def test_a_web_search_backend_answers_websearch_with_its_own_model_and_key(self) -> None:
        with MockProvider([("tool", "WebSearch", {"query": "zig language"}), ("text", "done")]) as provider:
            with MockProvider([("text", "Zig is a systems language.")]) as backend:
                with metacodes.Runtime(tools=["WebSearch"]) as runtime:
                    session = runtime.session(
                        "route-model", provider="openai", base_url=provider.openai_url, api_key="route-key",
                        workspace=str(self.root), permission_mode="full_access",
                        web_search=metacodes.WebSearchBackend(backend.base_url, model="search-model", api_key="search-key"),
                    )
                    result = session.run("search the web for zig", max_turns=4)
        self.assertEqual(result.stop_reason, "end_turn")
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(len(backend.requests), 1)
        self.assertEqual(backend.requests[0]["model"], "search-model")
        self.assertEqual(backend.authorizations[0], "Bearer search-key")
        self.assertTrue(any(entry.get("type") == "web_search_20250305" for entry in backend.requests[0]["tools"]))
        self.assertTrue(all(value == "Bearer route-key" for value in provider.authorizations))
        self.assertIn("Zig is a systems language.", json.dumps(provider.requests[1]["messages"]))

    def test_web_search_keeps_the_metask_dialect_and_catalog_of_a_route_with_a_kept_listing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="metacodes-py-metask-") as raw_tmp:
            tmp = Path(raw_tmp).resolve()
            script = "\n".join([
                "import hashlib, json, os, sys, time",
                "from pathlib import Path",
                "if os.environ.get('METACODES_PY_SDK_TEST_INSTALLED') != '1':",
                f"    sys.path.insert(0, {str(Path(__file__).resolve().parents[1] / 'src')!r})",
                f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})",
                "import metacodes",
                "from mock_provider import MockProvider",
                "with MockProvider([('text', 'one'), ('text', 'two')]) as provider:",
                "    digest = hashlib.sha256(f'{provider.base_url}\\0authorization\\0Bearer test-key'.encode()).hexdigest()[:32]",
                "    kept = Path(os.environ['METACODES_HOME']) / 'cache' / 'models' / f'{digest}.json'",
                "    kept.parent.mkdir(parents=True)",
                "    body = json.dumps({'data': [{'id': 'mock-model', 'max_tokens': 1234, 'max_input_tokens': 50000}]})",
                "    kept.write_text(json.dumps({'schema_version': 1, 'fetched_at': int(time.time()), 'base_url': provider.base_url, 'body': body}))",
                "    with metacodes.Runtime(tools=['WebSearch']) as runtime:",
                "        for web_search in (None, metacodes.WebSearchBackend(provider.base_url)):",
                "            session = runtime.session(",
                "                'mock-model', base_url=provider.base_url, api_key='test-key',",
                "                workspace=os.environ['TEST_WORKSPACE'], web_search=web_search,",
                "            )",
                "            assert session.describe()['max_tokens'] == 1234, web_search",
                "            session.run('hello', max_turns=1)",
                "            assert provider.requests[-1]['max_tokens'] == 1234, web_search",
                "            session.close()",
            ])
            env = os.environ.copy()
            env["METACODES_HOME"] = str(tmp / "state")
            env["TEST_WORKSPACE"] = str(tmp)
            proc = subprocess.run(
                [sys.executable, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")

    def test_web_search_options_are_checked_and_a_backend_that_needs_a_key_is_refused(self) -> None:
        base = {"provider": "openai", "base_url": "http://127.0.0.1:9/v1/chat/completions", "api_key": "test-key", "workspace": str(self.root)}
        with metacodes.Runtime(tools=["WebSearch"]) as runtime:
            for web_search in (
                "http://127.0.0.1:9/v1/messages",
                {"base_url": "http://127.0.0.1:9/v1/messages"},
                metacodes.WebSearchBackend(""),
                metacodes.WebSearchBackend("http://127.0.0.1:9/v1/messages", model=7),
                metacodes.WebSearchBackend("http://127.0.0.1:9/v1/messages", api_key=""),
            ):
                with self.assertRaises(TypeError):
                    runtime.session("mock-model", web_search=web_search, **base)
            with self.assertRaisesRegex(metacodes.AgentCoreError, "web_search_credential_required"):
                runtime.session("mock-model", web_search=metacodes.WebSearchBackend("http://127.0.0.1:10/v1/messages", model="search-model"), **base)
            with self.assertRaisesRegex(ValueError, "api_key"):
                runtime.session("mock-model", web_search=metacodes.WebSearchBackend("http://127.0.0.1:9/v1/messages"), **{**base, "api_key": ""})
            session = runtime.session("mock-model", web_search=metacodes.WebSearchBackend("http://127.0.0.1:9/v1/messages", api_key="search-key"), **base)
            self.assertNotIn("search-key", repr(metacodes.WebSearchBackend("http://127.0.0.1:9/v1/messages", api_key="search-key")))
            self.assertEqual(
                session.describe()["web_search"],
                {"base_url": "http://127.0.0.1:9/v1/messages", "model": None, "auth_scheme": None, "credential": "own"},
            )

    def test_unknown_builtin_tool_is_rejected_before_loading(self) -> None:
        with self.assertRaises(ValueError):
            metacodes.Runtime(tools=["Telepathy"])

    def test_missing_library_path_is_reported(self) -> None:
        with self.assertRaises(FileNotFoundError):
            _native.load("/nonexistent/libmetask_agentcore.so")

    def test_sessions_dir_option_overrides_env_and_persists_transcripts(self) -> None:
        with self.assertRaises(TypeError):
            metacodes.Runtime(sessions_dir=123)  # type: ignore[arg-type]

        with tempfile.TemporaryDirectory(prefix="metacodes-py-sessions-") as raw_tmp:
            tmp = Path(raw_tmp).resolve()
            state_dir = tmp / "state"
            env_sessions = tmp / "env-sessions"
            explicit_sessions = tmp / "explicit-sessions"
            other_sessions = tmp / "other-sessions"
            workspace = tmp / "workspace"
            workspace.mkdir()

            script = "\n".join([
                "import os, sys",
                "from pathlib import Path",
                "if os.environ.get('METACODES_PY_SDK_TEST_INSTALLED') != '1':",
                f"    sys.path.insert(0, {str(Path(__file__).resolve().parents[1] / 'src')!r})",
                f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})",
                "import metacodes",
                "from mock_provider import MockProvider",
                "explicit_sessions = Path(os.environ['TEST_EXPLICIT_SESSIONS'])",
                "other_sessions = Path(os.environ['TEST_OTHER_SESSIONS'])",
                "workspace = os.environ['TEST_WORKSPACE']",
                "with MockProvider([('text', 'persisted under explicit sessions_dir')]) as provider:",
                "    with metacodes.Runtime(tools=(), sessions_dir=explicit_sessions) as runtime:",
                "        session = runtime.session(",
                "            'mock-model',",
                "            base_url=provider.base_url,",
                "            api_key='test-key',",
                "            workspace=workspace,",
                "            persist_transcript=True,",
                "        )",
                "        result = session.run('hello explicit sessions')",
                "        assert result.text == 'persisted under explicit sessions_dir', result",
                "        assert result.transcript_outcome == 'written', result.transcript_outcome",
                "        try:",
                "            metacodes.Runtime(tools=(), sessions_dir=other_sessions)",
                "            raise AssertionError('conflicting sessions_dir should fail')",
                "        except metacodes.AgentCoreError:",
                "            pass",
            ])
            env = os.environ.copy()
            env["METACODES_HOME"] = str(state_dir)
            env["METACODES_SESSIONS_DIR"] = str(env_sessions)
            env["TEST_EXPLICIT_SESSIONS"] = str(explicit_sessions)
            env["TEST_OTHER_SESSIONS"] = str(other_sessions)
            env["TEST_WORKSPACE"] = str(workspace)
            proc = subprocess.run(
                [sys.executable, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")
            transcripts = list((explicit_sessions / "projects").rglob("transcript.jsonl"))
            self.assertEqual(len(transcripts), 1)
            self.assertFalse((env_sessions / "projects").exists())
            self.assertFalse((state_dir / "projects").exists())

    def test_rev37_transcript_and_session_rename_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory(prefix="metacodes-py-rev37-") as raw_tmp:
            tmp = Path(raw_tmp).resolve()
            state_dir = tmp / "state"
            sessions_dir = tmp / "sessions"
            migrate_src = tmp / "legacy-src"
            workspace = tmp / "workspace"
            workspace.mkdir()
            migrate_src.mkdir()

            script = "\n".join([
                "import os, sys",
                "from pathlib import Path",
                "if os.environ.get('METACODES_PY_SDK_TEST_INSTALLED') != '1':",
                f"    sys.path.insert(0, {str(Path(__file__).resolve().parents[1] / 'src')!r})",
                f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})",
                "import metacodes",
                "from mock_provider import MockProvider",
                "assert metacodes.ABI_REVISION == 40",
                "sessions_dir = Path(os.environ['TEST_SESSIONS'])",
                "migrate_src = os.environ['TEST_MIGRATE_SRC']",
                "workspace = os.environ['TEST_WORKSPACE']",
                "events = []",
                "with MockProvider([('text', 'hello persisted')]) as provider:",
                "    with metacodes.Runtime(tools=(), sessions_dir=sessions_dir) as runtime:",
                "        session = runtime.session(",
                "            'mock-model',",
                "            base_url=provider.base_url,",
                "            api_key='test-key',",
                "            workspace=workspace,",
                "            persist_transcript=True,",
                "            auto_title=False,",
                "            extended_events=True,",
                "            on_event=events.append,",
                "        )",
                "        result = session.run('initial user prompt')",
                "        assert result.transcript_outcome == 'written'",
                "        sid = session.describe()['session_id']",
                "        renamed = session.rename_session('Active Renamed Title')",
                "        assert renamed['session_id'] == sid",
                "        assert renamed['title'] == 'Active Renamed Title'",
                "        assert renamed['custom_title'] == 'Active Renamed Title'",
                "        assert renamed['title_source'] == 'user'",
                "        assert renamed['display_label'] == 'Active Renamed Title'",
                "        session.poll_events()",
                "        title_events = [e['session_title_updated'] for e in events if 'session_title_updated' in e]",
                "        assert len(title_events) == 1",
                "        assert title_events[0]['session_id'] == sid",
                "        assert title_events[0]['title'] == 'Active Renamed Title'",
                "        assert title_events[0]['title_source'] == 'user'",
                "        assert 'usage' not in title_events[0]",
                "        try:",
                "            runtime.rename_session({'cwd': workspace, 'session_id': sid, 'custom_title': 'Conflict'})",
                "            raise AssertionError('inactive rename of active session must conflict')",
                "        except metacodes.AgentCoreError as err:",
                "            assert err.status_name == 'LOGICAL_SESSION_CONFLICT', err",
                "            assert err.refusal['error'] == 'session_open', err.refusal",
                "        version = session.describe()['transcript']",
                "        session.close()",
                "        listed = runtime.list_sessions({'cwd': workspace, 'query': 'Active Renamed'})",
                "        assert len(listed['sessions']) == 1",
                "        entry = listed['sessions'][0]",
                "        assert entry['session_id'] == sid",
                "        assert entry['display_label'] == 'Active Renamed Title'",
                "        assert entry['title_source'] == 'user'",
                "        assert entry['archived'] is False",
                "        resolved = runtime.resolve_session_id({'cwd': workspace, 'latest': True})",
                "        assert resolved['session_id'] == sid",
                "        cleared = runtime.rename_session({'cwd': workspace, 'session_id': sid, 'custom_title': ''})",
                "        assert cleared['custom_title'] == ''",
                "        assert cleared['title'] == 'initial user prompt'",
                "        assert cleared['title_source'] == 'guess'",
                "        arch = runtime.set_archived({'cwd': workspace, 'session_id': sid, 'archived': True})",
                "        assert arch == {'session_id': sid, 'archived': True}",
                "        assert runtime.list_sessions({'cwd': workspace})['sessions'] == []",
                "        assert len(runtime.list_sessions({'cwd': workspace, 'include_archived': True})['sessions']) == 1",
                "        unarch = runtime.set_archived({'cwd': workspace, 'session_id': sid, 'archived': False})",
                "        assert unarch['archived'] is False",
                "        migrated = runtime.migrate_sessions({'source_state_dir': migrate_src, 'dry_run': True})",
                "        assert migrated['outcome'] == 'completed'",
                "        assert migrated['migrated'] == []",
                "        assert migrated['failed'] == []",
                "        content_id = version['content_id']",
                "        named = {'cwd': workspace, 'session_id': sid}",
                "        def refused(expected):",
                "            try:",
                "                runtime.delete_session({**named, 'expected_content_id': expected})",
                "            except metacodes.AgentCoreError as err:",
                "                return err.status_name, err.refusal['error']",
                "            raise AssertionError('the delete must be refused')",
                "        assert refused('none') == ('LOGICAL_SESSION_CONFLICT', 'content_changed'), refused('none')",
                "        assert refused('newest') == ('INVALID_ARGUMENT', 'invalid_content_id'), refused('newest')",
                "        assert runtime.delete_session({**named, 'expected_content_id': content_id}) == {'session_id': sid, 'deleted': True}",
                "        assert runtime.list_sessions({'cwd': workspace})['sessions'] == []",
            ])
            env = os.environ.copy()
            env["METACODES_HOME"] = str(state_dir)
            env["TEST_SESSIONS"] = str(sessions_dir)
            env["TEST_MIGRATE_SRC"] = str(migrate_src)
            env["TEST_WORKSPACE"] = str(workspace)
            proc = subprocess.run(
                [sys.executable, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")

    def test_resolve_session_id_exposes_candidates_without_changing_message(self) -> None:
        with tempfile.TemporaryDirectory(prefix="metacodes-py-resolve-candidates-") as raw_tmp:
            tmp = Path(raw_tmp).resolve()
            state_dir = tmp / "state"
            sessions_dir = tmp / "sessions"
            workspace = tmp / "workspace"
            workspace.mkdir()

            script = "\n".join([
                "import os, sys",
                "from pathlib import Path",
                "if os.environ.get('METACODES_PY_SDK_TEST_INSTALLED') != '1':",
                f"    sys.path.insert(0, {str(Path(__file__).resolve().parents[1] / 'src')!r})",
                f"sys.path.insert(0, {str(Path(__file__).resolve().parent)!r})",
                "import metacodes",
                "from mock_provider import MockProvider",
                "sessions_dir = Path(os.environ['TEST_SESSIONS'])",
                "workspace = os.environ['TEST_WORKSPACE']",
                "with MockProvider([('text', 'first reply'), ('text', 'second reply')]) as provider:",
                "    with metacodes.Runtime(tools=(), sessions_dir=sessions_dir) as runtime:",
                "        ids = []",
                "        for _ in range(2):",
                "            session = runtime.session(",
                "                'mock-model',",
                "                base_url=provider.base_url,",
                "                api_key='test-key',",
                "                workspace=workspace,",
                "                persist_transcript=True,",
                "                auto_title=False,",
                "            )",
                "            res = session.run('Shared Candidate Title')",
                "            assert res.transcript_outcome == 'written'",
                "            ids.append(session.describe()['session_id'])",
                "            session.close()",
                "        try:",
                "            runtime.resolve_session_id({'cwd': workspace, 'query': 'Shared Candidate Title'})",
                "            raise AssertionError('ambiguous lookup must raise')",
                "        except metacodes.AgentCoreError as err:",
                "            assert err.status_name == 'INVALID_ARGUMENT', err",
                "            assert err.refusal['error'] == 'ambiguous_session', err.refusal",
                "            assert err.candidates == err.refusal['candidates'], err.candidates",
                "            assert len(err.candidates) == 2, err.candidates",
                "            assert {c['session_id'] for c in err.candidates} == set(ids), err.candidates",
                "            for cand in err.candidates:",
                "                assert cand['title'] == 'Shared Candidate Title', cand",
                "                assert isinstance(cand['display_label'], str) and 'Shared Candidate Title' in cand['display_label'], cand",
                "                assert cand['source'] == 'metacodes', cand",
                "                assert cand['match_reason'] == 'raw_title', cand",
                "                assert isinstance(cand['last_modified_ns'], int) and cand['last_modified_ns'] > 0, cand",
                "                assert cand['writer_product'] == 'metacodes-agentcore', cand",
                "                assert cand['creator_product'] == 'metacodes-agentcore', cand",
                "            c0, c1 = err.candidates",
                "            expected_amb = (",
                "                f'transcript.resolve_session_id failed: INVALID_ARGUMENT: {err.diagnostic} '",
                "                f'(candidates: {c0[\"session_id\"]} ({c0[\"display_label\"]}, {c0[\"match_reason\"]}), '",
                "                f'{c1[\"session_id\"]} ({c1[\"display_label\"]}, {c1[\"match_reason\"]}))'",
                "            )",
                "            assert str(err) == expected_amb, (str(err), expected_amb)",
                "        try:",
                "            runtime.resolve_session_id({'cwd': workspace, 'query': 'Missing Candidate Title'})",
                "            raise AssertionError('missing lookup must raise')",
                "        except metacodes.AgentCoreError as err:",
                "            assert err.status_name == 'INVALID_ARGUMENT', err",
                "            assert err.refusal['error'] == 'no_matching_session', err.refusal",
                "            assert err.candidates == [], err.candidates",
                "            expected_missing = (",
                "                \"transcript.resolve_session_id failed: INVALID_ARGUMENT: \"",
                "                \"error: --resume: no session matching 'Missing Candidate Title' (2 sessions in this directory). \"",
                "                \"Run --resume in a terminal to pick one. \"",
                "                \"(query='Missing Candidate Title', total=2)\"",
                "            )",
                "            assert str(err) == expected_missing, (str(err), expected_missing)",
            ])
            env = os.environ.copy()
            env["METACODES_HOME"] = str(state_dir)
            env["TEST_SESSIONS"] = str(sessions_dir)
            env["TEST_WORKSPACE"] = str(workspace)
            proc = subprocess.run(
                [sys.executable, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, msg=f"stdout:\n{proc.stdout}\nstderr:\n{proc.stderr}")


if __name__ == "__main__":
    unittest.main()
