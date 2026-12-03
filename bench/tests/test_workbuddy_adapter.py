import ast
import asyncio
import contextlib
import hashlib
import importlib
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import yaml

from bench.tests.posix_only import requires_symlinks
from bench.workbuddy import WORKBUDDY_PINNED_COMMIT
from bench.workbuddy import install_overlay as overlay_installer
from bench.workbuddy.install_overlay import _digest
from bench.workbuddy.trace import (
    CONTROL_METRICS_SCHEMA,
    CURRENT_FORMAL_BATCH_SCHEMA,
    RULE_FILTER_PROOFS,
    OBSERVATION_JOURNAL_SCHEMA,
    CURRENT_OBSERVATION_JOURNAL_SCHEMA,
    TOOL_OBSERVATION_SCHEMA,
    EXECUTION_EFFECT_SCHEMA,
    _provider_attempt_id,
    TraceError,
    anthropic_messages_endpoint,
    final_result,
    load_control_metrics,
    load_trace_ir,
    project_state_hash,
    read_json_lines,
    transcript_ir,
)

_INSTALLED_OVERLAY_IMPORT_PROBE = '''
import json, sys
sys.path.insert(0, sys.argv[1])
import workbuddy_bench._metacodes_model as model
import workbuddy_bench.agents._metacodes_trace as trace
import workbuddy_bench.proxy._metacodes_key_fd as key_fd
print(json.dumps({
    "modules": [module.__name__ for module in (model, trace, key_fd)],
    "trace_file": trace.__file__,
    "trace_uses_shipped_open_nofollow": trace.open_nofollow is model.open_nofollow,
}))
'''


class WorkBuddyTraceTest(unittest.TestCase):
    @staticmethod
    def _write_jsonl(path: Path, rows) -> None:
        path.write_text(
            "".join((json.dumps(row, sort_keys=True) + "\n" for row in rows)),
            encoding="utf-8",
        )

    @staticmethod
    def _journal(*events):
        payloads = [{"run_started": {}}, *events, {"run_finished": {}}]
        return [
            {
                "schema_version": OBSERVATION_JOURNAL_SCHEMA,
                "sequence": sequence,
                "monotonic_elapsed_ns": sequence,
                "session_id": "session-control-l2",
                "run_id": "run-control-l2",
                "event": payload,
            }
            for (sequence, payload) in enumerate(payloads)
        ]

    def test_project_state_hash_matches_zig_xxhash64(self):
        self.assertEqual(project_state_hash("/workspace"), "5807156ecf67bb70")

    def test_proxy_origin_becomes_complete_anthropic_messages_endpoint(self):
        for source in (
            "http://host.docker.internal:3456",
            "http://host.docker.internal:3456/",
            "http://host.docker.internal:3456/v1/messages",
            "http://host.docker.internal:3456/v1/messages/",
        ):
            self.assertEqual(
                anthropic_messages_endpoint(source),
                "http://host.docker.internal:3456/v1/messages",
            )
        for invalid in (
            "",
            "host.docker.internal:3456",
            "http://host.docker.internal:3456/other",
            "http://host.docker.internal:3456/?route=glm",
            "http://host.docker.internal:3456/#fragment",
            "http://host.docker.internal:3456\n/v1/messages",
        ):
            with self.subTest(invalid=invalid), self.assertRaises(TraceError):
                anthropic_messages_endpoint(invalid)

    def test_transcript_maps_calls_results_and_cache_metrics_without_dropping_provenance(
        self,
    ):
        result = final_result(
            [
                {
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
                }
            ]
        )
        steps = transcript_ir(
            [
                {"role": "user", "blocks": [{"type": "text", "text": "fix it"}]},
                {
                    "role": "assistant",
                    "blocks": [
                        {"type": "thinking", "thinking": "inspect"},
                        {
                            "type": "tool_use",
                            "id": "call-1",
                            "name": "Read",
                            "input": '{"file_path":"a.txt"}',
                        },
                    ],
                },
                {
                    "role": "user",
                    "blocks": [
                        {
                            "type": "tool_result",
                            "tool_use_id": "call-1",
                            "content": "old",
                            "is_error": False,
                        }
                    ],
                },
                {"role": "assistant", "blocks": [{"type": "text", "text": "done"}]},
            ],
            result=result,
        )
        self.assertEqual([row["source"] for row in steps], ["user", "agent", "agent"])
        self.assertEqual(steps[1]["tool_calls"][0]["arguments"], {"file_path": "a.txt"})
        self.assertEqual(
            steps[1]["observations"][0],
            {
                "source_call_id": "call-1",
                "content": "old",
                "extra": {"is_error": False},
            },
        )
        self.assertEqual(result["cache_read_input_tokens"], 80)
        self.assertEqual(result["cache_creation_input_tokens"], 10)

    def test_result_is_exactly_once_and_fail_closed(self):
        row = {
            "type": "result",
            "stop_reason": "end_turn",
            "turns": 1,
            "tool_calls": 0,
            "input_tokens": 1,
            "output_tokens": 1,
            "cost_usd": 0,
            "text": "ok",
        }
        with self.assertRaises(TraceError):
            final_result([])
        with self.assertRaises(TraceError):
            final_result([row, row])
        stream_events = [
            {"type": "turn_begin", "turn": 1},
            {
                "type": "tool_start",
                "id": "t1",
                "name": "Bash",
                "input": "{}",
                "input_bytes": 2,
            },
            {"type": "text", "text": "hi"},
            {
                "type": "usage",
                "input_tokens": 5,
                "output_tokens": 2,
                "cache_read_input_tokens": 0,
                "cache_creation_input_tokens": 0,
            },
            row,
            {"type": "run_end", "turns": 1, "tool_calls": 1, "stop_reason": "end_turn"},
        ]
        self.assertEqual(final_result(stream_events)["stop_reason"], row["stop_reason"])

    def test_trace_reads_non_utf8_tolerantly_but_still_rejects_malformed_json(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            tolerant = root / "trace.jsonl"
            tolerant.write_bytes(b'{"type":"result","text":"pdf \xbb marker"}\n')
            rows = read_json_lines(tolerant)
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["type"], "result")
            self.assertEqual(rows[0]["text"], "pdf � marker")
            malformed = root / "malformed.jsonl"
            malformed.write_bytes(b'{"type":"result",\xbb not json}\n')
            with self.assertRaises(TraceError):
                read_json_lines(malformed)

    def test_load_trace_ir_tolerates_non_utf8_transcript(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "metacodes-output.jsonl"
            transcript = root / "metacodes-transcript.jsonl"
            output.write_bytes(
                b'{"type":"result","stop_reason":"end_turn","turns":1,"tool_calls":0,"input_tokens":1,"output_tokens":1,"cost_usd":0.0,"text":"ok"}\n'
            )
            transcript.write_bytes(
                b'{"role":"user","blocks":[{"type":"text","text":"open the \xbb deck"}]}\n'
            )
            trace = load_trace_ir(output, transcript)
        self.assertEqual(trace["result"]["stop_reason"], "end_turn")
        self.assertEqual(len(trace["steps"]), 1)
        self.assertEqual(trace["steps"][0]["source"], "user")

    def test_control_metrics_tolerate_non_utf8_control_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            transcript.write_bytes(
                b'{"role":"assistant","blocks":[{"type":"tool_use","id":"r","name":"Read","input":{"file_path":"deck.pptx"}}]}\n{"role":"user","blocks":[{"type":"tool_result","tool_use_id":"r","content":"PK \xbb pptx","is_error":false}]}\n'
            )
            observation.write_bytes(
                "".join(
                    (json.dumps(row, sort_keys=True) + "\n" for row in self._journal())
                )
                .encode("utf-8")
                .replace(b"session-control-l2", b"session-control-l\xbb2")
            )
            metrics = load_control_metrics(transcript, observation)
            transcript_digest = hashlib.sha256(transcript.read_bytes()).hexdigest()
            observation_digest = hashlib.sha256(observation.read_bytes()).hexdigest()
        self.assertEqual(metrics["schema_version"], CONTROL_METRICS_SCHEMA)
        self.assertEqual(metrics["source"]["observation_journal_records"], 2)
        self.assertEqual(metrics["tool_runtime"]["transcript_tool_calls"], 1)
        self.assertEqual(metrics["tool_runtime"]["transcript_tool_results"], 1)
        self.assertEqual(metrics["source"]["transcript_sha256"], transcript_digest)
        self.assertEqual(
            metrics["source"]["observation_journal_sha256"], observation_digest
        )

    def test_truncated_output_stream_raises_the_no_result_sentinel_the_adapter_keys_on(
        self,
    ):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "metacodes-output.jsonl"
            transcript = root / "metacodes-transcript.jsonl"
            self._write_jsonl(
                output,
                [
                    {"type": "turn_begin", "turn": 1},
                    {"type": "text", "text": "starting"},
                ],
            )
            self._write_jsonl(
                transcript,
                [{"role": "user", "blocks": [{"type": "text", "text": "task"}]}],
            )
            with self.assertRaises(TraceError) as caught:
                load_trace_ir(output, transcript)
        self.assertIn("result event, found 0", str(caught.exception))

    def test_control_metrics_accept_complete_no_tool_run_and_bind_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(
                transcript,
                [{"role": "user", "blocks": [{"type": "text", "text": "task"}]}],
            )
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        self.assertEqual(metrics["schema_version"], CONTROL_METRICS_SCHEMA)
        self.assertFalse(metrics["lean"]["used"])
        self.assertFalse(metrics["tinykg"]["used"])
        self.assertEqual(metrics["tool_runtime"]["dispatch_started"], 0)
        self.assertEqual(metrics["source"]["observation_journal_records"], 2)
        self.assertEqual(
            metrics["privacy"],
            {
                "tool_arguments_retained": False,
                "tool_results_retained": False,
                "memory_text_retained": False,
            },
        )

    def _blocked_call_transcript_rows(self, call_id):
        return [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": call_id,
                        "name": "Write",
                        "input": {"file_path": "/workspace/out.json", "content": "x"},
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": call_id,
                        "content": '{"error":{"code":"project_rule_blocked"}}',
                        "is_error": True,
                    }
                ],
            },
        ]

    def _formal_block_event(self, call_id, *, actuation="enforced", phase="pre"):
        return {
            "tool_observation": {
                "formal_decision_batch": {
                    "dispatch_id": call_id,
                    "phase": phase,
                    "actuation": actuation,
                    "decisions": [{"operation": "pre_decision", "result": "block"}],
                }
            }
        }

    def test_control_metrics_count_formal_batch_dispatch_and_recovery(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(
                transcript,
                [
                    {
                        "role": "assistant",
                        "blocks": [
                            {
                                "type": "tool_use",
                                "id": "call-1",
                                "name": "Read",
                                "input": {"file_path": "README.md"},
                            }
                        ],
                    },
                    {
                        "role": "user",
                        "blocks": [
                            {
                                "type": "tool_result",
                                "tool_use_id": "call-1",
                                "content": "ok",
                                "is_error": False,
                            }
                        ],
                    },
                ],
            )
            formal = {
                "schema_version": "metacodes-project-formal-decision-batch-v4",
                "phase": "pre",
                "actuation": "enforced",
                "kernel_sha256": "1" * 64,
                "bundle_sha256": "2" * 64,
                "checker_call_sha256": "3" * 64,
                "checker_batch_size": 3,
                "checker_elapsed_ns": 7000,
                "checker_bytes": 4096,
                "decisions": [
                    {
                        "operation": "pre_decision",
                        "result": "admit",
                        "recovery_action": "none",
                    },
                    {
                        "operation": "recovery_pre_decision",
                        "result": "block",
                        "recovery_action": "edit_existing_file_exact",
                    },
                    {
                        "operation": "pre_decision",
                        "result": "fault",
                        "recovery_action": "none",
                    },
                ],
            }
            dispatch_start = {
                "schema_version": TOOL_OBSERVATION_SCHEMA,
                "id": "dispatch-1",
                "requested_name": "Read",
                "dispatched_name": "Read",
                "origin": "authoritative",
                "agent_depth": 0,
            }
            dispatch_finish = {**dispatch_start, "outcome": "succeeded"}
            self._write_jsonl(
                observation,
                self._journal(
                    {"tool_observation": {"formal_decision_batch": formal}},
                    {"tool_observation": {"dispatch_started": dispatch_start}},
                    {"tool_observation": {"dispatch_finished": dispatch_finish}},
                ),
            )
            metrics = load_control_metrics(transcript, observation)
        self.assertEqual(metrics["tool_runtime"]["dispatch_started"], 1)
        self.assertEqual(metrics["tool_runtime"]["dispatch_outcomes"]["succeeded"], 1)
        self.assertTrue(metrics["lean"]["used"])
        self.assertEqual(metrics["lean"]["checker_calls"], 1)
        self.assertEqual(metrics["lean"]["admit"], 1)
        self.assertEqual(metrics["lean"]["block"], 1)
        self.assertEqual(metrics["lean"]["fault"], 1)
        self.assertEqual(metrics["lean"]["enforced_blocks"], 1)
        self.assertEqual(metrics["lean"]["recovery_directions"], 1)
        self.assertEqual(metrics["lean"]["checker_elapsed_ns"], 7000)

    def test_control_metrics_count_zero_checker_rule_filters(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            identity = {
                "schema_version": "metacodes-project-rule-filter-v1",
                "operation": "ordinary",
                "project_sha256": "1" * 64,
                "bundle_sha256": "2" * 64,
                "bundle_revision": 7,
                "kernel_sha256": "3" * 64,
                "active_rule_count": 2,
                "checker_rule_count": 0,
                "statically_pruned_rule_count": 2,
                "proof": sorted(RULE_FILTER_PROOFS)[0],
            }
            start = {
                "schema_version": TOOL_OBSERVATION_SCHEMA,
                "id": "filtered-read",
                "requested_name": "Read",
                "dispatched_name": "Read",
                "origin": "authoritative",
                "agent_depth": 0,
            }
            self._write_jsonl(
                observation,
                self._journal(
                    {
                        "tool_observation": {
                            "rule_filter": {
                                **identity,
                                "dispatch_id": "filtered-read",
                                "phase": "pre",
                            }
                        }
                    },
                    {"tool_observation": {"dispatch_started": start}},
                    {
                        "tool_observation": {
                            "rule_filter": {
                                **identity,
                                "dispatch_id": "filtered-read",
                                "phase": "post",
                            }
                        }
                    },
                    {
                        "tool_observation": {
                            "dispatch_finished": {**start, "outcome": "succeeded"}
                        }
                    },
                ),
            )
            metrics = load_control_metrics(transcript, observation)
        self.assertTrue(metrics["lean"]["used"])
        self.assertEqual(metrics["lean"]["checker_calls"], 0)
        self.assertEqual(metrics["lean"]["rule_filter_events"], 2)
        self.assertEqual(metrics["lean"]["active_rule_phases"], 4)
        self.assertEqual(metrics["lean"]["checker_rule_phases"], 0)
        self.assertEqual(metrics["lean"]["statically_pruned_rule_phases"], 4)

    def test_current_journal_validates_provider_attempt_pairs(self):
        attempt_id = _provider_attempt_id("1" * 24, "b" * 64, 1, 0, 1)
        started = {
            "schema_version": EXECUTION_EFFECT_SCHEMA,
            "attempt_id": attempt_id,
            "actor_id": "1" * 24,
            "request_sha256": "b" * 64,
            "logical_turn": 1,
            "context_generation": 0,
            "physical_attempt": 1,
            "max_attempts": 1,
        }
        finished = {
            "schema_version": EXECUTION_EFFECT_SCHEMA,
            "attempt_id": attempt_id,
            "outcome": "succeeded",
            "metering": {
                "known": {
                    "input_tokens": 2,
                    "output_tokens": 1,
                    "cache_read_input_tokens": 0,
                    "cache_creation_input_tokens": 0,
                }
            },
        }
        events = [
            {"run_started": {}},
            {"provider_attempt": {"started": started}},
            {"provider_attempt": {"finished": finished}},
            {"run_finished": {}},
        ]
        rows = [
            {
                "schema_version": CURRENT_OBSERVATION_JOURNAL_SCHEMA,
                "sequence": sequence,
                "monotonic_elapsed_ns": sequence,
                "session_id": "1" * 24,
                "run_id": "2" * 24,
                "event": event,
            }
            for (sequence, event) in enumerate(events)
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            transcript.write_text("", encoding="utf-8")
            self._write_jsonl(observation, rows)
            metrics = load_control_metrics(transcript, observation)
            self.assertEqual(metrics["source"]["observation_journal_records"], 4)
            self.assertEqual(metrics["tool_runtime"]["dispatch_started"], 0)
            self._write_jsonl(observation, [rows[0], rows[1], rows[3]])
            with self.assertRaises(TraceError):
                load_control_metrics(transcript, observation)
            forged_rows = json.loads(json.dumps(rows))
            forged_rows[1]["event"]["provider_attempt"]["started"]["attempt_id"] = (
                "a" * 64
            )
            forged_rows[2]["event"]["provider_attempt"]["finished"]["attempt_id"] = (
                "a" * 64
            )
            self._write_jsonl(observation, forged_rows)
            with self.assertRaises(TraceError):
                load_control_metrics(transcript, observation)
            legacy_rows = json.loads(json.dumps(rows))
            for row in legacy_rows:
                row["schema_version"] = OBSERVATION_JOURNAL_SCHEMA
            self._write_jsonl(observation, legacy_rows)
            with self.assertRaises(TraceError):
                load_control_metrics(transcript, observation)

    def test_journal_with_an_abandoned_run_is_rejected_by_name(self):
        rows = self._journal(
            {
                "run_abandoned": {
                    "evidence": "lease_unlocked",
                    "recovered_wall_ns": 1,
                    "recovered_by_run_id": "3" * 24,
                    "open_dispatches": 1,
                    "open_provider_attempts": 0,
                }
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            transcript.write_text("", encoding="utf-8")
            self._write_jsonl(observation, rows)
            with self.assertRaisesRegex(TraceError, "abandoned"):
                load_control_metrics(transcript, observation)

    @staticmethod
    def _checker_backed_filter_events(*, include_batch: bool):
        identity = {
            "project_sha256": "1" * 64,
            "bundle_sha256": "2" * 64,
            "bundle_revision": 1,
            "kernel_sha256": "3" * 64,
        }

        def rule_filter(phase):
            return {
                "schema_version": "metacodes-project-rule-filter-v1",
                "dispatch_id": "checker-read",
                "phase": phase,
                "operation": "ordinary",
                **identity,
                "active_rule_count": 1,
                "checker_rule_count": 1,
                "statically_pruned_rule_count": 0,
                "proof": sorted(RULE_FILTER_PROOFS)[0],
            }

        def batch(phase, call_sha):
            return {
                "schema_version": CURRENT_FORMAL_BATCH_SCHEMA,
                "dispatch_id": "checker-read",
                "phase": phase,
                "actuation": "enforced",
                **identity,
                "checker_call_sha256": call_sha,
                "checker_batch_size": 1,
                "checker_elapsed_ns": 7000,
                "checker_bytes": 4096,
                "decisions": [
                    {
                        "operation": f"{phase}_decision",
                        "result": "admit",
                        "recovery_action": "none",
                    }
                ],
            }

        start = {
            "schema_version": TOOL_OBSERVATION_SCHEMA,
            "id": "checker-read",
            "requested_name": "Read",
            "dispatched_name": "Read",
            "origin": "authoritative",
            "agent_depth": 0,
        }
        events = [{"tool_observation": {"rule_filter": rule_filter("pre")}}]
        if include_batch:
            events.append(
                {"tool_observation": {"formal_decision_batch": batch("pre", "4" * 64)}}
            )
        events.append({"tool_observation": {"dispatch_started": start}})
        events.append({"tool_observation": {"rule_filter": rule_filter("post")}})
        if include_batch:
            events.append(
                {"tool_observation": {"formal_decision_batch": batch("post", "5" * 64)}}
            )
        events.append(
            {
                "tool_observation": {
                    "dispatch_finished": {**start, "outcome": "succeeded"}
                }
            }
        )
        return events

    def test_control_metrics_bind_checker_backed_filter_to_current_batch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            self._write_jsonl(
                observation,
                self._journal(*self._checker_backed_filter_events(include_batch=True)),
            )
            metrics = load_control_metrics(transcript, observation)
        self.assertTrue(metrics["lean"]["used"])
        self.assertEqual(metrics["lean"]["checker_calls"], 2)
        self.assertEqual(metrics["lean"]["admit"], 2)
        self.assertEqual(metrics["lean"]["checker_rule_phases"], 2)

    def test_control_metrics_reject_checker_backed_filter_without_batch(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            self._write_jsonl(
                observation,
                self._journal(*self._checker_backed_filter_events(include_batch=False)),
            )
            with self.assertRaises(TraceError) as caught:
                load_control_metrics(transcript, observation)
        self.assertIn("bypassed its formal batch", str(caught.exception))

    def test_weakening_candidate_counted_and_schema_pinned(self):

        def candidate(
            assert_tokens, last_failed, schema="metacodes-test-weakening-candidate-v1"
        ):
            return {
                "tool_observation": {
                    "test_weakening_candidate": {
                        "schema_version": schema,
                        "dispatch_id": "d-1",
                        "path_sha256": "a" * 64,
                        "tool": "Write",
                        "assert_tokens_touched": assert_tokens,
                        "last_verification_failed": last_failed,
                    }
                }
            }

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            self._write_jsonl(
                observation,
                self._journal(
                    candidate(True, True),
                    candidate(True, False),
                    candidate(False, True),
                ),
            )
            metrics = load_control_metrics(transcript, observation)
        self.assertEqual(metrics["lean"]["test_weakening_candidates"], 3)
        self.assertEqual(metrics["lean"]["test_weakening_hot_candidates"], 1)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            self._write_jsonl(
                observation,
                self._journal(
                    candidate(
                        True, True, schema="metacodes-test-weakening-candidate-v2"
                    )
                ),
            )
            with self.assertRaisesRegex(TraceError, "weakening candidate"):
                load_control_metrics(transcript, observation)

    def test_control_metrics_count_tinykg_routing_trust_and_task_commit(self):
        calls = [
            (
                "recall-hit",
                "KgRecall",
                {
                    "count": 2,
                    "hits": [
                        {"node_id": 1, "seen_before": False},
                        {"node_id": 2, "seen_before": True},
                    ],
                    "lexical_query_plan": {
                        "schema_version": "lexical-query-plan-v3",
                        "plan_sha256": "4" * 64,
                        "intent": "fact_lookup",
                        "stage": "seed",
                        "variant_count": 1,
                        "seen_state_verified": True,
                        "ledger_scope": "agent_run_batch",
                        "execution": "host_batch_all",
                        "all_variants_executed": True,
                        "executed_variant_count": 1,
                        "merged_hit_count": 2,
                        "merged_new_hit_count": 1,
                        "merged_previously_seen_count": 1,
                        "probe_new_hit_count": 1,
                        "probe_repeated_hit_count": 1,
                        "variant_receipts": [
                            {
                                "variant_index": 0,
                                "variant_kind": "exact",
                                "node_ids": [1, 2],
                                "new_hit_count": 1,
                                "repeated_hit_count": 1,
                            }
                        ],
                    },
                },
            ),
            ("recall-miss", "KgRecall", {"count": 0, "hits": []}),
            (
                "context",
                "KgContext",
                {
                    "knowledge_governance": {
                        "schema_version": "metacodes-knowledge-governance-v1",
                        "trust_state": "evidence_connected_candidate",
                    }
                },
            ),
            ("remember", "KgRemember", {"remembered": {"node_id": 9}}),
            ("task-create", "TaskCreate", {"task": {"id": "kg-10"}}),
            (
                "task-list",
                "TaskList",
                [
                    {
                        "id": "kg-10",
                        "subject": "Persist result",
                        "status": "pending",
                        "kg_status": "open",
                        "readiness": "ready",
                        "plan_step": True,
                    },
                    {"parallel_hint": "2 ready tasks can run in parallel"},
                ],
            ),
            ("task-claim", "TaskUpdate", {"claimed": True, "claimed_by": "agent-l2"}),
            ("task-complete", "TaskUpdate", {"closed": True}),
        ]
        transcript_rows = [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": call_id,
                        "name": name,
                        "input": {
                            "query": "control memory",
                            "lexical_plan": {
                                "schema_version": "lexical-query-plan-v3",
                                "intent": "fact_lookup",
                                "stage": "seed",
                                "variants": [
                                    {"kind": "exact", "text": "control memory"}
                                ],
                            },
                        }
                        if call_id == "recall-hit"
                        else {},
                    }
                    for (call_id, name, _) in calls
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": call_id,
                        "content": json.dumps(result),
                        "is_error": False,
                    }
                    for (call_id, _, result) in calls
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, transcript_rows)
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        tinykg = metrics["tinykg"]
        self.assertTrue(tinykg["used"])
        self.assertEqual(tinykg["recall_hit_calls"], 1)
        self.assertEqual(tinykg["recall_miss_calls"], 1)
        self.assertEqual(tinykg["recall_new_nodes"], 1)
        self.assertEqual(tinykg["recall_repeated_nodes"], 1)
        self.assertEqual(tinykg["auto_context_succeeded"], 0)
        self.assertEqual(tinykg["context_observations"], 1)
        self.assertEqual(tinykg["context_evidence_connected"], 1)
        self.assertEqual(tinykg["remember_succeeded"], 1)
        self.assertEqual(tinykg["task_dag_calls"], 4)
        self.assertEqual(tinykg["task_list_calls"], 1)
        self.assertEqual(tinykg["task_tinykg_status_results"], 4)
        self.assertEqual(tinykg["task_terminal_commits"], 1)

    def test_control_metrics_accept_serialized_tool_use_input(self):
        payload = {
            "count": 0,
            "hits": [],
            "lexical_query_plan": {
                "schema_version": "lexical-query-plan-v3",
                "plan_sha256": "5" * 64,
                "intent": "task_recovery",
                "stage": "seed",
                "variant_count": 1,
                "seen_state_verified": True,
                "ledger_scope": "agent_run_batch",
                "execution": "host_batch_all",
                "all_variants_executed": True,
                "executed_variant_count": 1,
                "merged_hit_count": 0,
                "merged_new_hit_count": 0,
                "merged_previously_seen_count": 0,
                "probe_new_hit_count": 0,
                "probe_repeated_hit_count": 0,
                "variant_receipts": [
                    {
                        "variant_index": 0,
                        "variant_kind": "exact",
                        "node_ids": [],
                        "new_hit_count": 0,
                        "repeated_hit_count": 0,
                    }
                ],
            },
        }
        tool_input = {
            "query": "header passthrough",
            "lexical_plan": {
                "schema_version": "lexical-query-plan-v3",
                "intent": "task_recovery",
                "stage": "seed",
                "variants": [{"kind": "exact", "text": "header passthrough"}],
            },
        }
        transcript_rows = [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": "recall-serialized",
                        "name": "KgRecall",
                        "input": json.dumps(tool_input),
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "recall-serialized",
                        "content": json.dumps(payload),
                        "is_error": False,
                    }
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, transcript_rows)
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        tinykg = metrics["tinykg"]
        self.assertEqual(tinykg["recall_calls"], 1)
        self.assertEqual(tinykg["recall_succeeded"], 1)
        self.assertEqual(tinykg["recall_miss_calls"], 1)
        self.assertEqual(tinykg["recall_governed_calls"], 1)

    def _rewrite_recall_rows(self, *, all_executed=False, with_auto_context=False):
        payload = {
            "count": 1,
            "hits": [{"node_id": 7, "seen_before": False}],
            "lexical_query_plan": {
                "schema_version": "lexical-query-plan-v3",
                "plan_sha256": "6" * 64,
                "intent": "enumeration",
                "stage": "semantic_expansion",
                "variant_count": 3,
                "executed_variant_count": 1,
                "all_variants_executed": all_executed,
                "seen_node_count": 0,
                "seen_state_verified": True,
                "ledger_scope": "agent_run_batch",
                "merged_hit_count": 1,
                "merged_new_hit_count": 1,
                "merged_previously_seen_count": 0,
                "probe_new_hit_count": 1,
                "probe_repeated_hit_count": 0,
                "variant_receipts": [
                    {
                        "variant_index": 0,
                        "variant_kind": "exact",
                        "node_ids": [7],
                        "new_hit_count": 1,
                        "repeated_hit_count": 0,
                    }
                ],
                "execution": "host_seed_shape_rewrite",
                "rewrite": {
                    "schema_version": "metacodes-seed-shape-rewrite-v1",
                    "reason": "seed_prefixed_semantic_expansion",
                    "input_plan_sha256": "7" * 64,
                    "effective_plan_sha256": "6" * 64,
                    "effective_seed_sha256": "8" * 64,
                    "input_stage": "semantic_expansion",
                    "effective_stage": "seed",
                    "declared_variant_count": 3,
                    "executed_variant_count": 1,
                    "unexecuted_semantic_variant_count": 2,
                },
            },
        }
        if with_auto_context:
            payload["auto_context"] = {"schema_version": "metacodes-auto-context-v1"}
        tool_input = {
            "query": "rollback ledger",
            "lexical_plan": {
                "schema_version": "lexical-query-plan-v3",
                "intent": "enumeration",
                "stage": "semantic_expansion",
                "variants": [
                    {"kind": "exact", "text": "rollback ledger"},
                    {"kind": "synonym", "text": "undo journal"},
                    {"kind": "mechanism", "text": "compensating transaction"},
                ],
            },
        }
        return [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": "recall-rewrite",
                        "name": "KgRecall",
                        "input": json.dumps(tool_input),
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "recall-rewrite",
                        "content": json.dumps(payload),
                        "is_error": False,
                    }
                ],
            },
        ]

    def test_control_metrics_accept_seed_shape_rewrite_receipt(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, self._rewrite_recall_rows())
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        tinykg = metrics["tinykg"]
        self.assertEqual(tinykg["recall_governed_calls"], 1)
        self.assertEqual(tinykg["recall_new_nodes"], 1)
        self.assertEqual(tinykg["auto_context_succeeded"], 0)

    def test_control_metrics_reject_rewrite_claiming_full_execution(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, self._rewrite_recall_rows(all_executed=True))
            self._write_jsonl(observation, self._journal())
            with self.assertRaisesRegex(TraceError, "batch coverage"):
                load_control_metrics(transcript, observation)

    def test_control_metrics_reject_rewrite_smuggling_auto_context(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(
                transcript, self._rewrite_recall_rows(with_auto_context=True)
            )
            self._write_jsonl(observation, self._journal())
            with self.assertRaisesRegex(TraceError, "batch coverage"):
                load_control_metrics(transcript, observation)

    def test_control_metrics_accept_historical_rule_filter_proof(self):
        self.assertIn(
            "MetaCodesControl.ProjectRule.target_tool_mismatch_admits_both",
            RULE_FILTER_PROOFS,
        )
        self.assertIn(
            "MetaCodesControl.ProjectRule.target_mismatch_admits_both",
            RULE_FILTER_PROOFS,
        )

    def test_task_list_tolerates_empty_subject(self):
        rows = [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": "list-1",
                        "name": "TaskList",
                        "input": "{}",
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "list-1",
                        "content": json.dumps(
                            [
                                {
                                    "id": "kg-9",
                                    "subject": "",
                                    "status": "pending",
                                    "kg_status": "open",
                                }
                            ]
                        ),
                        "is_error": False,
                    }
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, rows)
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        self.assertEqual(metrics["tinykg"]["task_tinykg_status_results"], 1)

    def test_control_metrics_count_bound_auto_context_as_real_observation(self):
        tool_input = {
            "query": "commencement attendance",
            "lexical_plan": {
                "schema_version": "lexical-query-plan-v3",
                "intent": "enumeration",
                "stage": "semantic_expansion",
                "variants": [
                    {"kind": "synonym", "text": "commencement attendance"},
                    {"kind": "relation", "text": "graduation ceremonies attended"},
                ],
            },
        }
        payload = {
            "count": 1,
            "hits": [
                {
                    "node_id": 7,
                    "type": "evidence",
                    "seen_before": False,
                    "text": "attended commencement",
                }
            ],
            "lexical_query_plan": {
                "schema_version": "lexical-query-plan-v3",
                "plan_sha256": "4" * 64,
                "intent": "enumeration",
                "stage": "semantic_expansion",
                "variant_count": 2,
                "executed_variant_count": 2,
                "all_variants_executed": True,
                "seen_state_verified": True,
                "ledger_scope": "agent_run_batch",
                "execution": "host_batch_all",
                "merged_hit_count": 1,
                "merged_new_hit_count": 1,
                "merged_previously_seen_count": 0,
                "probe_new_hit_count": 1,
                "probe_repeated_hit_count": 1,
                "variant_receipts": [
                    {
                        "variant_index": 0,
                        "variant_kind": "synonym",
                        "node_ids": [7],
                        "new_hit_count": 1,
                        "repeated_hit_count": 0,
                    },
                    {
                        "variant_index": 1,
                        "variant_kind": "relation",
                        "node_ids": [7],
                        "new_hit_count": 0,
                        "repeated_hit_count": 1,
                    },
                ],
            },
            "auto_context": {
                "schema_version": "metacodes-auto-context-v1",
                "selection_policy": "first_new_evidence_then_new_then_merged_v1",
                "context": {
                    "node_id": 7,
                    "graph": {"query": {"root_id": 7}},
                    "knowledge_governance": {
                        "schema_version": "metacodes-knowledge-governance-v1",
                        "trust_state": "evidence_connected_candidate",
                    },
                },
            },
        }
        rows = [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": "recall",
                        "name": "KgRecall",
                        "input": tool_input,
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "recall",
                        "content": json.dumps(payload),
                        "is_error": False,
                    }
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, rows)
            self._write_jsonl(observation, self._journal())
            tinykg = load_control_metrics(transcript, observation)["tinykg"]
        self.assertEqual(tinykg["context_calls"], 0)
        self.assertEqual(tinykg["context_succeeded"], 0)
        self.assertEqual(tinykg["auto_context_succeeded"], 1)
        self.assertEqual(tinykg["context_observations"], 1)
        self.assertEqual(tinykg["context_evidence_connected"], 1)

    def test_control_metrics_reject_v3_variant_receipt_unbound_to_input_or_hits(self):
        tool_input = {
            "query": "control memory",
            "lexical_plan": {
                "schema_version": "lexical-query-plan-v3",
                "intent": "fact_lookup",
                "stage": "seed",
                "variants": [{"kind": "exact", "text": "control memory"}],
            },
        }
        payload = {
            "count": 1,
            "hits": [{"node_id": 1, "seen_before": False}],
            "lexical_query_plan": {
                "schema_version": "lexical-query-plan-v3",
                "plan_sha256": "4" * 64,
                "intent": "fact_lookup",
                "stage": "seed",
                "variant_count": 1,
                "executed_variant_count": 1,
                "all_variants_executed": True,
                "seen_state_verified": True,
                "ledger_scope": "agent_run_batch",
                "execution": "host_batch_all",
                "merged_hit_count": 1,
                "merged_new_hit_count": 1,
                "merged_previously_seen_count": 0,
                "probe_new_hit_count": 1,
                "probe_repeated_hit_count": 0,
                "variant_receipts": [
                    {
                        "variant_index": 0,
                        "variant_kind": "exact",
                        "node_ids": [2],
                        "new_hit_count": 1,
                        "repeated_hit_count": 0,
                    }
                ],
            },
        }
        rows = [
            {
                "role": "assistant",
                "blocks": [
                    {
                        "type": "tool_use",
                        "id": "recall",
                        "name": "KgRecall",
                        "input": tool_input,
                    }
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "recall",
                        "content": json.dumps(payload),
                        "is_error": False,
                    }
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, rows)
            self._write_jsonl(observation, self._journal())
            with self.assertRaisesRegex(TraceError, "unmerged node"):
                load_control_metrics(transcript, observation)

    def test_control_metrics_reject_malformed_task_list_array(self):
        cases = (
            {"tasks": []},
            ["not-an-object"],
            [{"parallel_hint": ""}],
            [
                {
                    "id": "kg-1",
                    "subject": "Task",
                    "status": "pending",
                    "kg_status": "unknown",
                }
            ],
        )
        for payload in cases:
            transcript_rows = [
                {
                    "role": "assistant",
                    "blocks": [
                        {
                            "type": "tool_use",
                            "id": "list",
                            "name": "TaskList",
                            "input": {},
                        }
                    ],
                },
                {
                    "role": "user",
                    "blocks": [
                        {
                            "type": "tool_result",
                            "tool_use_id": "list",
                            "content": json.dumps(payload),
                            "is_error": False,
                        }
                    ],
                },
            ]
            with (
                self.subTest(payload=payload),
                tempfile.TemporaryDirectory() as directory,
            ):
                root = Path(directory)
                transcript = root / "transcript.jsonl"
                observation = root / "tool-observations.jsonl"
                self._write_jsonl(transcript, transcript_rows)
                self._write_jsonl(observation, self._journal())
                with self.assertRaises(TraceError):
                    load_control_metrics(transcript, observation)

    def test_control_metrics_accept_empty_and_local_task_lists_without_kg_evidence(
        self,
    ):
        calls = (
            ("empty", []),
            (
                "local",
                [
                    {
                        "id": "1",
                        "subject": "Session task",
                        "status": "in_progress",
                        "blockedBy": [],
                    }
                ],
            ),
        )
        transcript_rows = [
            {
                "role": "assistant",
                "blocks": [
                    {"type": "tool_use", "id": call_id, "name": "TaskList", "input": {}}
                    for (call_id, _) in calls
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": call_id,
                        "content": json.dumps(payload),
                        "is_error": False,
                    }
                    for (call_id, payload) in calls
                ],
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "tool-observations.jsonl"
            self._write_jsonl(transcript, transcript_rows)
            self._write_jsonl(observation, self._journal())
            metrics = load_control_metrics(transcript, observation)
        self.assertEqual(metrics["tinykg"]["task_list_calls"], 2)
        self.assertEqual(metrics["tinykg"]["task_tinykg_status_results"], 0)

    def test_control_metrics_reject_sequence_identity_pairing_and_recall_drift(self):
        cases = []
        sequence_gap = self._journal()
        sequence_gap[1]["sequence"] = 2
        cases.append(("sequence", sequence_gap, [{"role": "user", "blocks": []}]))
        identity_drift = self._journal()
        identity_drift[1]["run_id"] = "different-run"
        cases.append(("identity", identity_drift, [{"role": "user", "blocks": []}]))
        unpaired = self._journal(
            {
                "tool_observation": {
                    "dispatch_started": {
                        "schema_version": TOOL_OBSERVATION_SCHEMA,
                        "id": "dispatch-1",
                        "requested_name": "Read",
                        "dispatched_name": "Read",
                        "origin": "authoritative",
                        "agent_depth": 0,
                    }
                }
            }
        )
        cases.append(("dispatch", unpaired, [{"role": "user", "blocks": []}]))
        malformed_recall = [
            {
                "role": "assistant",
                "blocks": [
                    {"type": "tool_use", "id": "r", "name": "KgRecall", "input": {}}
                ],
            },
            {
                "role": "user",
                "blocks": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "r",
                        "content": json.dumps({"count": 2, "hits": [{"id": 1}]}),
                        "is_error": False,
                    }
                ],
            },
        ]
        cases.append(("recall", self._journal(), malformed_recall))
        for label, journal, transcript_rows in cases:
            with self.subTest(label=label), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                transcript = root / "transcript.jsonl"
                observation = root / "tool-observations.jsonl"
                self._write_jsonl(transcript, transcript_rows)
                self._write_jsonl(observation, journal)
                with self.assertRaises(TraceError):
                    load_control_metrics(transcript, observation)

    @requires_symlinks
    def test_control_metrics_reject_symlink_and_hardlink_observation_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            target = root / "target.jsonl"
            self._write_jsonl(transcript, [{"role": "user", "blocks": []}])
            self._write_jsonl(target, self._journal())
            symlink = root / "symlink.jsonl"
            symlink.symlink_to(target)
            with self.assertRaises(TraceError):
                load_control_metrics(transcript, symlink)
            hardlink = root / "hardlink.jsonl"
            os.link(target, hardlink)
            with self.assertRaisesRegex(TraceError, "hard links"):
                load_control_metrics(transcript, hardlink)


def _materialize_pinned_upstream(repo: Path) -> None:
    fixtures = {
        Path("src/workbuddy_bench/__init__.py"): "",
        Path("src/workbuddy_bench/agents/__init__.py"): "",
        Path("src/workbuddy_bench/proxy/__init__.py"): "",
        Path("src/workbuddy_bench/proxy/interceptors/__init__.py"): "",
        Path("src/workbuddy_bench/runner/__init__.py"): "",
        overlay_installer._ADAPTER_PATH: overlay_installer._ADAPTER_ANCHOR,
        overlay_installer._RESOLVER_PATH: overlay_installer._DISPATCH_OLD
        + overlay_installer._GENERIC_ANCHOR
        + overlay_installer._MODEL_ROUTE_OLD
        + overlay_installer._RESOLVER_MOUNT_OLD
        + overlay_installer._RESUME_SUBSET_OLD,
        overlay_installer._PREPARE_JOB_PATH: overlay_installer._PREPARE_AGENT_IDENTITY_OLD
        + overlay_installer._PREPARE_MOUNT_OLD,
        overlay_installer._PROXY_CONFIG_PATH: overlay_installer._PROXY_IMPORT_ANCHOR
        + overlay_installer._PROXY_KEY_OLD,
        overlay_installer._PROXY_LOGGER_PATH: overlay_installer._PROXY_LOGGER_INIT_OLD
        + overlay_installer._PROXY_LOGGER_REQUEST_OLD
        + overlay_installer._PROXY_LOGGER_DISCARD_OLD
        + overlay_installer._PROXY_LOGGER_SEQ_OLD
        + overlay_installer._PROXY_LOGGER_RECORD_SEQ_OLD,
        overlay_installer._PROXY_PIPELINE_PATH: overlay_installer._PROXY_PIPELINE_A2O_SIGNATURE_OLD
        + overlay_installer._PROXY_PIPELINE_PASSTHROUGH_SIGNATURE_OLD
        + overlay_installer._PROXY_PIPELINE_A2O_SENDER_OLD
        + overlay_installer._PROXY_PIPELINE_PASSTHROUGH_SENDER_OLD
        + overlay_installer._PROXY_PIPELINE_SUBSTREAM_CALLS_OLD
        + overlay_installer._PROXY_PIPELINE_A2O_START_OLD
        + overlay_installer._PROXY_PIPELINE_A2O_EVENTS_OLD
        + overlay_installer._PROXY_PIPELINE_A2O_FINISH_OLD
        + overlay_installer._PROXY_PIPELINE_PASSTHROUGH_OLD
        + overlay_installer._PROXY_PIPELINE_RESPONSES_OLD
        + overlay_installer._PROXY_PIPELINE_REWRITE_OLD
        + overlay_installer._PROXY_PIPELINE_REWRITE_TAIL_OLD
        + overlay_installer._PROXY_PIPELINE_STREAM_STATE_OLD
        + overlay_installer._PROXY_PIPELINE_STREAM_LOOP_OLD
        + overlay_installer._PROXY_PIPELINE_FINALLY_OLD,
    }
    for relative, content in fixtures.items():
        path = repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content.encode("utf-8"))
    for args in (
        ("init", "-q"),
        ("config", "core.autocrlf", "false"),
        ("add", "."),
        (
            "-c",
            "user.name=metacodes-test",
            "-c",
            "user.email=metacodes-test@example.invalid",
            "commit",
            "-qm",
            "fixture",
        ),
    ):
        subprocess.run(
            ["git", "-C", str(repo), *args],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )


def _install_overlay_into(repo: Path) -> dict:
    real_run = overlay_installer._run

    def run(target, *args):
        if args == ("rev-parse", "HEAD"):
            return WORKBUDDY_PINNED_COMMIT + "\n"
        if args == ("remote", "get-url", "origin"):
            return "https://github.com/Tencent/WorkBuddy-Bench.git\n"
        return real_run(target, *args)

    with mock.patch.object(overlay_installer, "_run", side_effect=run):
        return overlay_installer.install(repo)


def _probe_installed_overlay_imports(repo: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        [
            sys.executable,
            "-I",
            "-c",
            _INSTALLED_OVERLAY_IMPORT_PROBE,
            str(repo / "src"),
        ],
        cwd=repo,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
    )


_ADAPTER_PATH = (
    Path(__file__).parents[1]
    / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
)


@contextlib.contextmanager
def _stubbed_adapter():
    module_names = (
        "harbor",
        "harbor.agents",
        "harbor.agents.installed",
        "harbor.environments",
        "harbor.models",
        "harbor.models.agent",
        "harbor.models.trajectories",
        "workbuddy_bench",
        "workbuddy_bench.agents",
    )
    modules = {name: types.ModuleType(name) for name in module_names}

    class BaseInstalledAgent:
        def __init__(self, logs_dir, *_args, **_kwargs):
            self.logs_dir = logs_dir

    modules["harbor.agents.installed.base"] = types.ModuleType(
        "harbor.agents.installed.base"
    )
    modules["harbor.agents.installed.base"].BaseInstalledAgent = BaseInstalledAgent
    modules["harbor.environments.base"] = types.ModuleType("harbor.environments.base")
    modules["harbor.environments.base"].BaseEnvironment = type(
        "BaseEnvironment", (), {}
    )
    modules["harbor.models.agent.context"] = types.ModuleType(
        "harbor.models.agent.context"
    )
    modules["harbor.models.agent.context"].AgentContext = type("AgentContext", (), {})
    for name, class_name in (
        ("agent", "Agent"),
        ("final_metrics", "FinalMetrics"),
        ("observation", "Observation"),
        ("observation_result", "ObservationResult"),
        ("step", "Step"),
        ("tool_call", "ToolCall"),
        ("trajectory", "Trajectory"),
    ):
        modules[f"harbor.models.trajectories.{name}"] = types.ModuleType(
            f"harbor.models.trajectories.{name}"
        )
        setattr(
            modules[f"harbor.models.trajectories.{name}"],
            class_name,
            type(class_name, (), {}),
        )
    modules["workbuddy_bench.agents._agent_user"] = types.ModuleType(
        "workbuddy_bench.agents._agent_user"
    )
    modules["workbuddy_bench.agents._agent_user"].ensure_agent_user = (
        lambda *args, **kwargs: None
    )
    trace_module = types.ModuleType("workbuddy_bench.agents._metacodes_trace")
    trace_module.OBSERVATION_FILENAME = "tool-observations.jsonl"
    trace_module.TraceError = type("TraceError", (Exception,), {})
    trace_module.anthropic_messages_endpoint = lambda url: url + "/v1/messages"
    trace_module.load_control_metrics = lambda *_args: {}
    trace_module.load_trace_ir = lambda *_args: {}
    trace_module.project_state_hash = lambda *_args: "project-hash"
    modules["workbuddy_bench.agents._metacodes_trace"] = trace_module
    with mock.patch.dict(sys.modules, modules, clear=False):
        spec = importlib.util.spec_from_file_location(
            "workbuddy_bench.agents.metacodes_agent_l2", _ADAPTER_PATH
        )
        adapter = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(adapter)
        yield adapter


class _CapturingEnvironment:
    def __init__(self):
        self.uploads = []
        self.root_commands = []
        self.agent_commands = []
        self.agent_envs = []

    async def upload_file(self, source_path, target_path):
        self.uploads.append((str(target_path), Path(source_path).read_bytes()))


def _bare_agent(adapter, logs_dir, **overrides):
    agent = adapter.MetacodesAgent.__new__(adapter.MetacodesAgent)
    values = {
        "logs_dir": logs_dir,
        "model_name": "route-l2",
        "_model_display_name": "model-l2",
        "_model_params": {},
        "_mount_path": "/opt/metacodes",
        "_disabled_tools": "Agent",
        "_proxy_url": "http://127.0.0.1:1",
        "_session_id": "",
        "_max_output_tokens": None,
        "_reasoning_effort": None,
        "_verification_checkpoint": False,
        "_verification_final_gate": False,
        "_verification_final_observe": False,
        "_requirement_ledger": False,
        "_requirement_ledger_observe": False,
        "_test_integrity": False,
        "_delivery_cadence": False,
        "_stall_gate": False,
        "_project_kernel_relative": None,
        "_project_rules_relative": None,
        "_project_control_mode": "absent",
        "_memory_accumulation": False,
        "_self_evolution": False,
        "_outcome_feedback": False,
        "_continuity_seed_sha256": None,
        "_context_window": None,
        "_context_compact_pct": None,
    }
    values.update(overrides)
    for name, value in values.items():
        setattr(agent, name, value)
    agent.render_instruction = lambda instruction: instruction

    async def exec_as_root(environment, command, **_kwargs):
        environment.root_commands.append(command)

    async def exec_as_agent(environment, command, **kwargs):
        environment.agent_commands.append(command)
        environment.agent_envs.append(kwargs.get("env"))

    agent.exec_as_root = exec_as_root
    agent.exec_as_agent = exec_as_agent
    return agent


class WorkBuddyOverlayUpgradeTest(unittest.TestCase):
    def test_reinstall_ignores_source_python_bytecode_and_cache_directories(self):
        source = Path(overlay_installer.__file__).parent
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            installer = root / "source/workbuddy"
            shutil.copytree(
                source / "overlay",
                installer / "overlay",
                ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.pyo"),
            )
            for name in ("trace.py", "key_fd.py"):
                shutil.copyfile(source / name, installer / name)
            shutil.copyfile(source / "model.py", installer / "model.py")
            repo = root / "checkout"
            repo.mkdir()
            _materialize_pinned_upstream(repo)
            with mock.patch.object(
                overlay_installer, "__file__", str(installer / "install_overlay.py")
            ):
                original = _install_overlay_into(repo)
                caches = (
                    "__pycache__/cache.pyc",
                    "src/workbuddy_bench/agents/__pycache__/metacodes_agent.cpython-312.pyc",
                    "src/workbuddy_bench/agents/__pycache__/metadata.txt",
                    "src/workbuddy_bench/agents/legacy.pyc",
                    "src/workbuddy_bench/agents/legacy.pyo",
                )
                for relative in caches:
                    target = installer / "overlay" / relative
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(b"generated cache")
                self.assertEqual(_install_overlay_into(repo), original)
                self.assertEqual(
                    overlay_installer.validate_installed_overlay(repo), original
                )
                for relative in caches:
                    self.assertFalse((repo / relative).exists(), relative)

    def test_workbuddy_headless_policy_hides_interactive_plan_without_disabling_tinykg(
        self,
    ):
        overlay = Path(__file__).parents[1] / "workbuddy/overlay"
        defaults = yaml.safe_load(
            (overlay / "configs/harnesses/metacodes/_defaults.yaml").read_text(
                encoding="utf-8"
            )
        )
        configured = set(
            defaults["harness"]["params"]["METACODES_DISALLOWED_TOOLS"].split(",")
        )
        adapter_path = overlay / "src/workbuddy_bench/agents/metacodes_agent.py"
        tree = ast.parse(adapter_path.read_text(encoding="utf-8"))
        adapter_default = None
        for node in tree.body:
            if not isinstance(node, ast.Assign):
                continue
            if any(
                (
                    isinstance(target, ast.Name)
                    and target.id == "_DEFAULT_DISABLED_TOOLS"
                    for target in node.targets
                )
            ):
                adapter_default = ast.literal_eval(node.value)
                break
        self.assertIsInstance(adapter_default, str)
        self.assertEqual(configured, set(adapter_default.split(",")))
        self.assertTrue(
            {
                "Agent",
                "Task",
                "TaskBatch",
                "TeamCreate",
                "TeamDelete",
                "SendMessage",
                "EnterPlanMode",
                "ExitPlanMode",
            }.issubset(configured)
        )
        self.assertTrue(
            {
                "KgRecall",
                "KgContext",
                "KgRemember",
                "TaskCreate",
                "TaskList",
                "TaskUpdate",
            }.isdisjoint(configured)
        )

    def test_installed_adapter_post_run_accepts_real_task_list_contract(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport json, tempfile\nfrom pathlib import Path\nfrom harbor.models.agent.context import AgentContext\nfrom workbuddy_bench.agents._metacodes_trace import (\n    OBSERVATION_JOURNAL_SCHEMA, OBSERVATION_FILENAME,\n)\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\ndef write_jsonl(path, rows):\n    path.write_text("".join(json.dumps(row) + "\\n" for row in rows), encoding="utf-8")\n\nwith tempfile.TemporaryDirectory() as directory:\n    logs = Path(directory) / "trial" / "agent"\n    logs.mkdir(parents=True)\n    write_jsonl(logs / "metacodes-output.jsonl", [{\n        "type": "result", "stop_reason": "end_turn", "turns": 1,\n        "tool_calls": 1, "input_tokens": 120, "output_tokens": 30,\n        "cache_read_input_tokens": 80, "cache_creation_input_tokens": 10,\n        "cost_usd": 0.01, "text": "done",\n    }])\n    write_jsonl(logs / "metacodes-transcript.jsonl", [\n        {"role": "assistant", "blocks": [{\n            "type": "tool_use", "id": "list-1", "name": "TaskList", "input": {}\n        }]},\n        {"role": "user", "blocks": [{\n            "type": "tool_result", "tool_use_id": "list-1", "is_error": False,\n            "content": json.dumps([\n                {"id": "kg-1", "subject": "Task", "status": "pending",\n                 "kg_status": "open", "readiness": "ready", "plan_step": True},\n                {"parallel_hint": "2 ready tasks can run in parallel"},\n            ]),\n        }]},\n        {"role": "assistant", "blocks": [{"type": "text", "text": "done"}]},\n    ])\n    write_jsonl(logs / OBSERVATION_FILENAME, [\n        {"schema_version": OBSERVATION_JOURNAL_SCHEMA, "sequence": 0,\n         "monotonic_elapsed_ns": 0, "session_id": "session-l2", "run_id": "run-l2",\n         "event": {"run_started": {}}},\n        {"schema_version": OBSERVATION_JOURNAL_SCHEMA, "sequence": 1,\n         "monotonic_elapsed_ns": 1, "session_id": "session-l2", "run_id": "run-l2",\n         "event": {"run_finished": {}}},\n    ])\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n    )\n    context = AgentContext()\n    agent.populate_context_post_run(context)\n    trajectory = json.loads((logs / "trajectory.json").read_text(encoding="utf-8"))\n    control = trajectory["final_metrics"]["extra"]["control_metrics"]\n    assert control["tinykg"]["task_list_calls"] == 1\n    assert control["tinykg"]["task_tinykg_status_results"] == 1\n    assert context.n_input_tokens == 210\n    assert context.n_cache_tokens == 80\n    assert context.n_output_tokens == 30\n    assert context.cost_usd == 0.01\n    assert trajectory["final_metrics"]["extra"]["prompt_tokens_include_cache"] is True\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_installed_codex_and_pi_reach_their_route_through_the_proxy(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents.codex_agent import CodexAgent\nfrom workbuddy_bench.agents.pi_agent import PiAgent\nfrom workbuddy_bench.proxy.config import BackendConfig, ProxyConfig, ProxyMode, RouteConfig\nfrom workbuddy_bench.proxy.interceptors import RequestContext\nfrom workbuddy_bench.proxy.pipeline import Pipeline\nfrom workbuddy_bench.runner.harness_adapters import resolve_adapter\n\nfor name in ("codex", "pi"):\n    assert resolve_adapter(name).harness_protocol == "openai"\nconnection = {"mode": "local_proxy", "proxy_url": "http://host.docker.internal:3456", "model_route": "route-l2"}\ncommon = {"model_params": {"max_output_tokens": 1024}, "instance_id": "i", "context_window": 200000,\n          "context_compact_pct": 92, "connection": connection}\nwith tempfile.TemporaryDirectory() as directory:\n    logs = Path(directory) / "task__abc" / "agent"\n    logs.mkdir(parents=True)\n    codex = CodexAgent(logs, model_name="route-l2", CODEX_VERSION="0.172.0",\n                       reasoning_effort="high", mount_path="/opt/codex", **common)\n    assert codex.model_name.split("/")[-1] == "route-l2"\n    assert codex._get_env("OPENAI_BASE_URL") == "http://host.docker.internal:3456/v1"\n    assert codex._get_env("OPENAI_API_KEY") == "task__abc::route-l2"\n    assert codex.build_cli_flags() == "-c model_reasoning_effort=high"\n    pi = PiAgent(logs, model_name="route-l2", PI_VERSION="1.7.0", PI_THINKING="max", mount_path="/opt/pi", **common)\n    provider = pi.models_document()["providers"]["workbuddy"]\n    assert provider["baseUrl"] == "http://host.docker.internal:3456/v1"\n    assert provider["apiKey"] == "task__abc::route-l2"\n    assert provider["models"] == [{"id": "route-l2", "reasoning": True, "compat": {"maxTokensField": "max_tokens"}}]\nroute = RouteConfig(slug="route-l2", mode=ProxyMode.PASSTHROUGH,\n                    backend=BackendConfig(url="http://provider.invalid/v1"), backend_model="Qwen/Qwen3-Coder",\n                    client_protocol="openai", backend_protocol="openai",\n                    injected_params={"max_tokens": 1024})\nconfig = ProxyConfig(log_enabled=False)\nconfig.routes[route.slug] = route\npipeline = Pipeline(config)\nfor path, extra in (("/v1/responses", None), ("/v1/chat/completions", 1024)):\n    body = {"model": "route-l2", "input": "task", "stream": True}\n    context = RequestContext(path=path, raw_body=json.dumps(body).encode(), parsed_body=dict(body), route=route)\n    url, upstream = pipeline._prepare_upstream(context)\n    assert url == "http://provider.invalid" + path, url\n    assert upstream["model"] == "Qwen/Qwen3-Coder", upstream\n    assert upstream.get("max_tokens") == extra, upstream\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_installed_adapter_tolerates_killed_agent_missing_result_event(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        installed_agent = checkout / "src/workbuddy_bench/agents/metacodes_agent.py"
        if "killed_no_result" not in installed_agent.read_text(encoding="utf-8"):
            self.skipTest(
                "installed overlay predates the killed-agent tolerance; reinstall the overlay to activate this gate"
            )
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport json, tempfile\nfrom pathlib import Path\nfrom harbor.models.agent.context import AgentContext\nfrom workbuddy_bench.agents._metacodes_trace import (\n    OBSERVATION_JOURNAL_SCHEMA, OBSERVATION_FILENAME,\n)\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\ndef write_jsonl(path, rows):\n    path.write_text("".join(json.dumps(row) + "\\n" for row in rows), encoding="utf-8")\n\nwith tempfile.TemporaryDirectory() as directory:\n    logs = Path(directory) / "trial" / "agent"\n    logs.mkdir(parents=True)\n    # Truncated output: live stream events, no terminal `result` event.\n    write_jsonl(logs / "metacodes-output.jsonl", [\n        {"type": "turn_begin", "turn": 1},\n        {"type": "text", "text": "starting"},\n    ])\n    write_jsonl(logs / "metacodes-transcript.jsonl", [\n        {"role": "user", "blocks": [{"type": "text", "text": "task"}]},\n    ])\n    write_jsonl(logs / OBSERVATION_FILENAME, [\n        {"schema_version": OBSERVATION_JOURNAL_SCHEMA, "sequence": 0,\n         "monotonic_elapsed_ns": 0, "session_id": "s-l2", "run_id": "r-l2",\n         "event": {"run_started": {}}},\n        {"schema_version": OBSERVATION_JOURNAL_SCHEMA, "sequence": 1,\n         "monotonic_elapsed_ns": 1, "session_id": "s-l2", "run_id": "r-l2",\n         "event": {"run_finished": {}}},\n    ])\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n    )\n    context = AgentContext()\n    # Must not raise: a raise here cancels every sibling trial in the cohort.\n    agent.populate_context_post_run(context)\n    trajectory = json.loads((logs / "trajectory.json").read_text(encoding="utf-8"))\n    # Degenerate single-step zero trajectory that validated against the real\n    # harbor models (the to_json_dict write would have raised otherwise).\n    assert len(trajectory["steps"]) == 1, trajectory["steps"]\n    extra = trajectory["final_metrics"]["extra"]\n    assert extra["metacodes_stop_reason"] == "killed_no_result", extra\n    assert extra["control_metrics"] == {"killed_no_result": True}, extra\n    # Recorded as a failed zero-reward run; it never reaches the verifier.\n    assert context.n_input_tokens == 0\n    assert context.n_output_tokens == 0\n    assert context.cost_usd == 0\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_installed_adapter_enforced_mode_requires_rule_filter_receipt(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        installed_agent = checkout / "src/workbuddy_bench/agents/metacodes_agent.py"
        if "no rule_filter" not in installed_agent.read_text(encoding="utf-8"):
            self.skipTest(
                "installed overlay predates the enforced rule-load receipt; reinstall the overlay to activate this gate"
            )
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents._metacodes_trace import (\n    OBSERVATION_JOURNAL_SCHEMA, OBSERVATION_FILENAME,\n    TOOL_OBSERVATION_SCHEMA, RULE_FILTER_PROOFS,\n)\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\nfrom harbor.models.agent.context import AgentContext\n\ndef journal_rows(events):\n    payloads = [{"run_started": {}}, *events, {"run_finished": {}}]\n    return [\n        {"schema_version": OBSERVATION_JOURNAL_SCHEMA, "sequence": seq,\n         "monotonic_elapsed_ns": seq, "session_id": "s-l2", "run_id": "r-l2",\n         "event": payload}\n        for seq, payload in enumerate(payloads)\n    ]\n\nstart = {"schema_version": TOOL_OBSERVATION_SCHEMA, "id": "d-1",\n         "requested_name": "Read", "dispatched_name": "Read",\n         "origin": "authoritative", "agent_depth": 0}\nfinish = {**start, "outcome": "succeeded"}\nidentity = {\n    "schema_version": "metacodes-project-rule-filter-v1", "operation": "ordinary",\n    "project_sha256": "1" * 64, "bundle_sha256": "2" * 64, "bundle_revision": 1,\n    "kernel_sha256": "3" * 64, "active_rule_count": 1, "checker_rule_count": 0,\n    "statically_pruned_rule_count": 1, "proof": sorted(RULE_FILTER_PROOFS)[0],\n}\n\ndef run_trial(directory, with_filters):\n    logs = Path(directory) / "trial" / "agent"\n    logs.mkdir(parents=True)\n    for name, rows in (\n        ("metacodes-output.jsonl", [{\n            "type": "result", "stop_reason": "end_turn", "turns": 1,\n            "tool_calls": 1, "input_tokens": 10, "output_tokens": 5,\n            "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0,\n            "cost_usd": 0.001, "text": "done"}]),\n        ("metacodes-transcript.jsonl", [\n            {"role": "assistant", "blocks": [{"type": "text", "text": "done"}]}]),\n    ):\n        (logs / name).write_text(\n            "".join(json.dumps(r) + "\\n" for r in rows), encoding="utf-8")\n    events = []\n    if with_filters:\n        events.append({"tool_observation": {"rule_filter": {\n            **identity, "dispatch_id": "d-1", "phase": "pre"}}})\n    events.append({"tool_observation": {"dispatch_started": start}})\n    if with_filters:\n        events.append({"tool_observation": {"rule_filter": {\n            **identity, "dispatch_id": "d-1", "phase": "post"}}})\n    events.append({"tool_observation": {"dispatch_finished": finish}})\n    (logs / OBSERVATION_FILENAME).write_text(\n        "".join(json.dumps(r) + "\\n" for r in journal_rows(events)),\n        encoding="utf-8")\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        METACODES_PROJECT_RULES_RELATIVE="share/metacodes/project-rules",\n        METACODES_PROJECT_KERNEL_RELATIVE="share/metacodes/kernel",\n        METACODES_PROJECT_CONTROL_MODE="enforced",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n    )\n    agent.populate_context_post_run(AgentContext())\n\nwith tempfile.TemporaryDirectory() as directory:\n    run_trial(directory, with_filters=True)   # receipt present: must pass\nfailed = False\ntry:\n    with tempfile.TemporaryDirectory() as directory:\n        run_trial(directory, with_filters=False)\nexcept RuntimeError as exc:\n    failed = "no rule_filter" in str(exc)\nassert failed, "enforced run without rule_filter events must fail loudly"\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_adapter_keeps_machine_ndjson_stdout_separate_from_diagnostics(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        self.assertIn(
            "'<\"$instruction_file\" 2> >(tee /logs/agent/metacodes-stderr.log >&2) '",
            source,
        )
        self.assertIn('f"| tee {shlex.quote(output_path)}; "', source)
        self.assertNotIn("2>&1", source)

    def test_adapter_remote_environment_assertion_is_one_shell_operand(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        compiled = compile(source, "<metacodes-agent>", "exec")
        strings = []

        def collect(code):
            for value in code.co_consts:
                if isinstance(value, str):
                    strings.append(value)
                elif hasattr(value, "co_consts"):
                    collect(value)

        collect(compiled)
        command_fragment = next(
            (value for value in strings if "TINYKG_REMOTE_URL+x" in value)
        )
        self.assertIn(
            'test -z "${TINYKG_REMOTE_URL+x}${TINYKG_API_KEY+x}${TINYKG_REMOTE_EXPECTED_BUILD_ID+x}${TINYKG_REMOTE_CONFIG+x}${METACODES_KG_CONFIG+x}${METACODES_KG_URL+x}${METACODES_KG_API_KEY+x}${METACODES_KG_EXPECTED_BUILD_ID+x}${METACODES_KG_EXPECTED_SCHEMA_DIGEST+x}${METASK_API_KEY+x}" || exit 84',
            command_fragment,
        )
        self.assertIn("remote_tinykg_env_absent", source)
        self.assertIn("export METACODES_KG_TRANSPORT=cli-exclusive", source)
        self.assertIn(
            'raise ValueError("metacodes WorkBuddy trial received remote TinyKG authority")',
            source,
        )

    def test_adapter_command_uses_distinct_fresh_home_per_step(self):
        with _stubbed_adapter() as adapter:

            async def capture_command(logs_dir, instruction="instruction"):
                agent = _bare_agent(adapter, logs_dir)
                environment = _CapturingEnvironment()
                await agent.run(instruction, environment, None)
                return environment.agent_commands[-1]

            with tempfile.TemporaryDirectory() as directory:
                first_logs = Path(directory) / "trial" / "steps" / "find-vuln" / "agent"
                second_logs = (
                    Path(directory) / "trial" / "steps" / "poc-verify" / "agent"
                )
                first_logs.mkdir(parents=True)
                second_logs.mkdir(parents=True)
                commands = [
                    asyncio.run(
                        capture_command(first_logs, "audit for the vulnerability")
                    ),
                    asyncio.run(
                        capture_command(first_logs, "write the proof of concept")
                    ),
                ]
                det_command = asyncio.run(
                    capture_command(first_logs, "audit for the vulnerability")
                )
                missing_logs = (
                    Path(directory) / "trial" / "steps" / "setup-failed" / "agent"
                )
                missing_logs.mkdir(parents=True)
                missing_agent = adapter.MetacodesAgent.__new__(adapter.MetacodesAgent)
                missing_agent.logs_dir = missing_logs
                missing_agent._project_control_mode = "absent"
                captured_trace = {}

                def missing_trace(*_args):
                    raise FileNotFoundError("metacodes-output.jsonl")

                class MarkerTrajectory:
                    final_metrics = None

                    def to_json_dict(self):
                        return {"marker": "killed-no-result"}

                def build_marker_trajectory(trace):
                    captured_trace["trace"] = trace
                    return MarkerTrajectory()

                adapter.load_trace_ir = missing_trace
                missing_agent._build_trajectory = build_marker_trajectory
                missing_agent.populate_context_post_run(types.SimpleNamespace())
                missing_trajectory = json.loads(
                    (missing_logs / "trajectory.json").read_text(encoding="utf-8")
                )
        homes = [
            re.search('run_home="([^"]+)";', command).group(1) for command in commands
        ]
        self.assertNotEqual(homes[0], homes[1])
        self.assertTrue(all((home.startswith("/tmp/") for home in homes)))
        det_home = re.search('run_home="([^"]+)";', det_command).group(1)
        self.assertNotEqual(homes[0], homes[1])
        self.assertEqual(homes[0], det_home)
        for home in homes:
            self.assertTrue(home.startswith("/tmp/metacodes-workbuddy-home-"))
        for command in commands:
            self.assertIn(
                'test ! -e "$run_home" || { echo "fresh HOME already exists" >&2; exit 70; };',
                command,
            )
            self.assertIn(
                'mkdir -p "$run_home" || exit 70; export HOME="$run_home";', command
            )
            self.assertIn("umask 077;", command)
            self.assertIn('"fresh_home":true', command)
        self.assertEqual(
            captured_trace["trace"]["result"]["stop_reason"], "killed_no_result"
        )
        self.assertEqual(missing_trajectory, {"marker": "killed-no-result"})

    def test_adapter_routes_through_custom_provider_not_base_url(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        self.assertIn('"custom_providers": {', source)
        self.assertIn('"METACODES_PROVIDER": _PROXY_PROVIDER_ID', source)
        self.assertIn("anthropic_messages_endpoint(self._proxy_url)", source)
        self.assertNotIn('"METACODES_BASE_URL": escaped_proxy', source)

    def test_overlay_patches_resolve_and_prepare_with_one_mount_contract(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)
            _materialize_pinned_upstream(repo)
            patched = overlay_installer._patched_upstream(repo)
            resolver = patched[overlay_installer._RESOLVER_PATH].decode("utf-8")
            prepare = patched[overlay_installer._PREPARE_JOB_PATH].decode("utf-8")
            self.assertIn(overlay_installer._RESOLVER_MOUNT_NEW, resolver)
            self.assertIn(overlay_installer._MODEL_ROUTE_NEW, resolver)
            self.assertIn(overlay_installer._PREPARE_MOUNT_NEW, prepare)
            self.assertIn(overlay_installer._PREPARE_AGENT_IDENTITY_NEW, prepare)
            proxy_logger = patched[overlay_installer._PROXY_LOGGER_PATH].decode("utf-8")
            proxy_pipeline = patched[overlay_installer._PROXY_PIPELINE_PATH].decode(
                "utf-8"
            )
            self.assertIn(overlay_installer._PROXY_LOGGER_REQUEST_NEW, proxy_logger)
            self.assertIn(overlay_installer._PROXY_LOGGER_DISCARD_NEW, proxy_logger)
            self.assertIn(overlay_installer._PROXY_PIPELINE_FINALLY_NEW, proxy_pipeline)
            self.assertIn(
                overlay_installer._PROXY_PIPELINE_PASSTHROUGH_NEW, proxy_pipeline
            )
            self.assertIn('"actor_model_identity": backend_model_name', resolver)
            self.assertIn(
                '"transport_model_is_route": connection_mode == "local_proxy"', resolver
            )
            self.assertNotIn(overlay_installer._RESOLVER_MOUNT_OLD, resolver)
            self.assertNotIn(overlay_installer._MODEL_ROUTE_OLD, resolver)
            self.assertNotIn(overlay_installer._PREPARE_MOUNT_OLD, prepare)
            self.assertNotIn(overlay_installer._PREPARE_AGENT_IDENTITY_OLD, prepare)

    def test_installed_overlay_modules_import_from_materialized_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory).resolve()
            _materialize_pinned_upstream(repo)
            manifest = _install_overlay_into(repo)
            self.assertEqual(
                {
                    path
                    for path in manifest["installed_paths"]
                    if Path(path).name.startswith("_metacodes_")
                },
                {
                    overlay_installer._MODEL_PATH.as_posix(),
                    overlay_installer._TRACE_PATH.as_posix(),
                    overlay_installer._KEY_FD_PATH.as_posix(),
                },
            )
            self.assertEqual(
                (repo / overlay_installer._MODEL_PATH).read_bytes(),
                (Path(__file__).parents[1] / "workbuddy/model.py").read_bytes(),
            )
            installed_trace = (repo / overlay_installer._TRACE_PATH).read_bytes()
            self.assertNotIn(overlay_installer._TRACE_MODEL_IMPORT_OLD, installed_trace)
            self.assertEqual(
                installed_trace.count(overlay_installer._TRACE_MODEL_IMPORT_NEW), 1
            )
            self.assertEqual(
                overlay_installer.validate_installed_overlay(repo)["overlay_sha256"],
                manifest["overlay_sha256"],
            )
            probe = _probe_installed_overlay_imports(repo)
            self.assertEqual(probe.returncode, 0, probe.stderr)
            observed = json.loads(probe.stdout)
            self.assertEqual(
                observed["modules"],
                [
                    "workbuddy_bench._metacodes_model",
                    "workbuddy_bench.agents._metacodes_trace",
                    "workbuddy_bench.proxy._metacodes_key_fd",
                ],
            )
            self.assertEqual(
                Path(observed["trace_file"]).resolve(),
                (repo / overlay_installer._TRACE_PATH).resolve(),
            )
            self.assertTrue(observed["trace_uses_shipped_open_nofollow"])

    def test_unrewritten_trace_copy_fails_to_import_inside_workbuddy_package(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory).resolve()
            _materialize_pinned_upstream(repo)
            with mock.patch.object(
                overlay_installer,
                "_TRACE_MODEL_IMPORT_NEW",
                overlay_installer._TRACE_MODEL_IMPORT_OLD,
            ):
                _install_overlay_into(repo)
            probe = _probe_installed_overlay_imports(repo)
            self.assertNotEqual(probe.returncode, 0)
            self.assertIn("No module named 'workbuddy_bench.agents.model'", probe.stderr)

    def test_overlay_sources_fail_closed_when_trace_model_import_anchor_drifts(self):
        with mock.patch.object(
            overlay_installer,
            "_TRACE_MODEL_IMPORT_OLD",
            b"from ..model import open_nofollow, fsync_directory\n",
        ):
            with self.assertRaisesRegex(
                overlay_installer.OverlayError, "model-import anchor drifted"
            ):
                overlay_installer._overlay_sources()

    def test_adapter_passes_stable_backend_identity_separately_from_route(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        self.assertIn('kwargs.pop("METACODES_MODEL_DISPLAY_NAME", "")', source)
        self.assertIn('"--model", escaped_model', source)
        self.assertIn('"--model-display-name", escaped_model_display_name', source)
        self.assertIn('"transport_model_is_route": True', source)
        self.assertIn('"actor_model_identity": self._model_display_name', source)
        self.assertIn(
            'kwargs["METACODES_MODEL_DISPLAY_NAME"] = backend_model_name',
            overlay_installer._PREPARE_AGENT_IDENTITY_NEW,
        )

    def test_installed_prepare_job_preserves_route_and_injects_backend_identity(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw)
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        source = checkout / "src/workbuddy_bench/runner/prepare_job.py"
        if not source.is_file():
            self.skipTest("WorkBuddy prepare_job is unavailable")
        route = "paired-control-run--metacodes-glm52"
        program = '\nimport json\nfrom workbuddy_bench.runner.prepare_job import _build_agent_block\nrow = _build_agent_block(\n            harness={\n                "name": "metacodes",\n                "import_path": "workbuddy_bench.agents.metacodes_agent:MetacodesAgent",\n                "params": {},\n            },\n            model_slug="metacodes-glm52",\n            model={"name": "glm-5.2", "params": {}},\n            job={},\n            manifest={\n                "connection": {\n                    "effective": "local_proxy",\n                    "proxy_url": "http://host.docker.internal:1234",\n                },\n                "model_connection": "local_proxy",\n                "model_route": "paired-control-run--metacodes-glm52",\n                "backend_model_name": "glm-5.2",\n                "instance_id": "paired-control-run",\n            },\n        )\nprint(json.dumps(row))\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        completed = subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        row = json.loads(completed.stdout)
        self.assertEqual(row["model_name"], route)
        self.assertEqual(row["kwargs"]["connection"]["model_route"], route)
        self.assertEqual(row["kwargs"]["METACODES_MODEL_DISPLAY_NAME"], "glm-5.2")

    def test_installed_proxy_persists_terminal_stream_when_client_closes(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport asyncio, json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.proxy.config import BackendConfig, ProxyConfig, ProxyMode, RouteConfig\nfrom workbuddy_bench.proxy.interceptors import RequestContext\nfrom workbuddy_bench.proxy.pipeline import Pipeline\n\nTERMINAL = (\n    b\'event: message_start\\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\\n\\n\'\n    b\'event: message_delta\\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}\\n\\n\'\n    b\'event: message_stop\\ndata: {"type":"message_stop"}\\n\\n\'\n)\n\nclass Sender:\n    async def send_stream_raw(self, *args, **kwargs):\n        yield TERMINAL\n\nasync def main():\n    with tempfile.TemporaryDirectory() as directory:\n        config = ProxyConfig(log_dir=directory, log_enabled=True)\n        route = RouteConfig(\n            slug="route", mode=ProxyMode.PASSTHROUGH,\n            backend=BackendConfig(url="http://provider.invalid/v1/messages"),\n            backend_model="glm-5.2", client_protocol="anthropic",\n            backend_protocol="anthropic", interceptors=["log"], instance_id="run-l2",\n        )\n        config.routes[route.slug] = route\n        pipeline = Pipeline(config)\n        pipeline.sender = Sender()\n        body = {\n            "model": "route", "system": "stable",\n            "messages": [{"role": "user", "content": "task"}], "stream": True,\n        }\n        context = RequestContext(\n            path="/v1/messages", raw_body=json.dumps(body).encode(),\n            parsed_body=dict(body), route=route,\n        )\n        stream = pipeline.handle_stream(context)\n        assert await anext(stream) == TERMINAL\n        await stream.aclose()\n        rows = [\n            json.loads(line)\n            for line in (Path(directory) / "run-l2.jsonl").read_text().splitlines()\n        ]\n        assert len(rows) == 1\n        assert rows[0]["seq"] == 1\n        assert rows[0]["response"]["status"] == 200\n        assert rows[0]["response"]["stop_reason"] == "end_turn"\n\nasyncio.run(main())\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_installed_proxy_numbers_each_log_file_without_judge_holes(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport asyncio, json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.proxy.config import BackendConfig, ProxyConfig, ProxyMode, RouteConfig\nfrom workbuddy_bench.proxy.interceptors import RequestContext\nfrom workbuddy_bench.proxy.pipeline import Pipeline\n\nTERMINAL = (\n    b\'event: message_start\\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\\n\\n\'\n    b\'event: message_delta\\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}\\n\\n\'\n    b\'event: message_stop\\ndata: {"type":"message_stop"}\\n\\n\'\n)\n\nclass Sender:\n    async def send_stream_raw(self, *args, **kwargs):\n        yield TERMINAL\n\ndef route(slug, instance_id):\n    return RouteConfig(\n        slug=slug, mode=ProxyMode.PASSTHROUGH,\n        backend=BackendConfig(url="http://provider.invalid/v1/messages"),\n        backend_model="glm-5.2", client_protocol="anthropic",\n        backend_protocol="anthropic", interceptors=["log"], instance_id=instance_id,\n    )\n\nasync def main():\n    with tempfile.TemporaryDirectory() as directory:\n        config = ProxyConfig(log_dir=directory, log_enabled=True)\n        actor, judge = route("actor", "run-l2"), route("judge", "")\n        config.routes[actor.slug] = actor\n        config.routes[judge.slug] = judge\n        pipeline = Pipeline(config)\n        pipeline.sender = Sender()\n        for selected in (actor, judge, actor, judge, actor):\n            body = {\n                "model": selected.slug, "system": "stable",\n                "messages": [{"role": "user", "content": "task"}], "stream": True,\n            }\n            context = RequestContext(\n                path="/v1/messages", raw_body=json.dumps(body).encode(),\n                parsed_body=dict(body), route=selected,\n            )\n            async for _chunk in pipeline.handle_stream(context):\n                pass\n        def seqs(name):\n            return [\n                json.loads(line)["seq"]\n                for line in (Path(directory) / name).read_text().splitlines()\n            ]\n        assert seqs("run-l2.jsonl") == [1, 2, 3], seqs("run-l2.jsonl")\n        assert seqs("proxy_requests.jsonl") == [1, 2], seqs("proxy_requests.jsonl")\n\nasyncio.run(main())\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        completed = subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.assertEqual(completed.returncode, 0, completed.stderr[-2000:])

    def test_installed_a2o_disconnect_before_sender_is_not_provider_attempt(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport asyncio, json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.proxy.config import BackendConfig, ProxyConfig, ProxyMode, RouteConfig\nfrom workbuddy_bench.proxy.interceptors import RequestContext\nfrom workbuddy_bench.proxy.pipeline import Pipeline\n\nclass Sender:\n    calls = 0\n    async def send_stream(self, *args, **kwargs):\n        self.calls += 1\n        raise AssertionError("provider sender must not start")\n        yield\n\nasync def main():\n    with tempfile.TemporaryDirectory() as directory:\n        config = ProxyConfig(log_dir=directory, log_enabled=True)\n        route = RouteConfig(\n            slug="route", mode=ProxyMode.A2O,\n            backend=BackendConfig(url="http://provider.invalid/v1"),\n            backend_model="glm-5.2", client_protocol="anthropic",\n            backend_protocol="openai", interceptors=["log"], instance_id="run-l2",\n        )\n        config.routes[route.slug] = route\n        pipeline = Pipeline(config)\n        pipeline.sender = Sender()\n        body = {\n            "model": "route", "system": "stable",\n            "messages": [{"role": "user", "content": "task"}], "stream": True,\n        }\n        context = RequestContext(\n            path="/v1/messages", raw_body=json.dumps(body).encode(),\n            parsed_body=dict(body), route=route,\n        )\n        stream = pipeline.handle_stream(context)\n        first = await anext(stream)\n        assert b"message_start" in first\n        await stream.aclose()\n        assert pipeline.sender.calls == 0\n        log_path = Path(directory) / "run-l2.jsonl"\n        assert not log_path.exists() or not log_path.read_text().strip()\n\nasyncio.run(main())\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_digest_detects_changes_before_owned_overlay_replacement(self):
        rows = [(Path("a"), b"one"), (Path("b"), b"two")]
        before = _digest(rows, {})
        self.assertEqual(before, _digest(list(reversed(rows)), {}))
        self.assertNotEqual(before, _digest([(Path("a"), b"changed"), rows[1]], {}))

    def test_w0_uses_native_no_network_compose(self):
        root = Path(__file__).parents[1] / "workbuddy/overlay/datasets"
        task = root / "metacodes-w0-synthetic/tasks/metacodes-w0-artifact"
        compose = (task / "environment/docker-compose.yaml").read_text(encoding="utf-8")
        config = (task / "task.toml").read_text(encoding="utf-8")
        self.assertIn("network_mode: none", compose)
        self.assertEqual(config.count('network_mode = "public"'), 3)

    def test_w05_uses_docker_supported_public_network_for_loopback_proxy(self):
        task = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/datasets/metacodes-w05-synthetic/tasks"
            / "metacodes-w05-control/task.toml"
        )
        config = task.read_text(encoding="utf-8")
        self.assertEqual(config.count('network_mode = "public"'), 3)
        self.assertNotIn('network_mode = "no-network"', config)
        self.assertNotIn('network_mode = "allowlist"', config)

    def test_adapter_runtime_contract_reobserves_disabled_active_bundle_absence(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        self.assertIn('test -d "$project_source" || exit 78', source)
        self.assertIn('test -x "$project_kernel" || exit 83', source)
        self.assertIn('/project-rules/active.json" || exit 88', source)
        self.assertIn("project_setup += disabled_bundle_check", source)
        self.assertIn("project_postcheck = disabled_bundle_check", source)
        self.assertIn(
            "unset METACODES_PROJECT_KERNEL_PATH METACODES_PROJECT_KERNEL_SHA256",
            source,
        )
        self.assertIn('"artifacts_verified": True', source)
        self.assertIn('"runtime_active_bundle_absent": (', source)

    def test_adapter_repairs_only_the_task_workdir_for_the_non_root_agent(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        install = source[
            source.index("    async def install(") : source.index(
                "    def _collect_outcomes", source.index("    async def install(")
            )
        ]
        repair = install[install.index("await ensure_agent_user") :]
        self.assertIn('getattr(environment, "default_user", None)', repair)
        self.assertIn('getattr(environment, "task_env_config", None)', repair)
        self.assertIn('target="$(pwd)"', repair)
        self.assertIn("chown", repair)
        self.assertIn("chmod u+rwx", repair)
        self.assertIn("|| true", repair)
        self.assertIn("/tests|/tests/*", repair)
        self.assertIn("/logs/verifier|/logs/verifier/*", repair)
        self.assertIn("*/verifier|*/verifier/*", repair)
        self.assertIn("*/grading|*/grading/*", repair)
        self.assertNotIn("chown -R", repair)


class WorkBuddyGateRecordTest(unittest.TestCase):
    def _metrics(self, gate):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 1,
                "monotonic_elapsed_ns": 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"tool_observation": {"verification_final_gate": gate}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 2,
                "monotonic_elapsed_ns": 3,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "transcript.jsonl"
            observation = root / "observation.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(row) + "\n" for row in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def test_v1_gate_record_stays_readable(self):
        lean = self._metrics(
            {
                "schema_version": "metacodes-verification-final-gate-v1",
                "enforced": True,
                "mutations_occurred": True,
                "obligation_met": False,
                "nudges": 2,
                "max_nudges": 2,
            }
        )["lean"]
        self.assertEqual(lean["verification_final_gate_records"], 1)
        self.assertEqual(lean["verification_nudges"], 2)
        self.assertNotIn("verification_tier1_verifications", lean)

    def test_v2_gate_record_exports_tier_and_churn_counters(self):
        lean = self._metrics(
            {
                "schema_version": "metacodes-verification-final-gate-v2",
                "enforced": True,
                "mutations_occurred": True,
                "obligation_met": True,
                "nudges": 1,
                "max_nudges": 2,
                "tier1_verifications": 0,
                "tier2_verifications": 2,
                "reopened_after_verification": 1,
                "known_failing": False,
            }
        )["lean"]
        self.assertEqual(lean["verification_tier1_verifications"], 0)
        self.assertEqual(lean["verification_tier2_verifications"], 2)
        self.assertEqual(lean["verification_reopened_after_verification"], 1)
        self.assertEqual(lean["verification_known_failing"], 0)

    def test_v3_gate_record_exports_freshness_sensors(self):
        lean = self._metrics(
            {
                "schema_version": "metacodes-verification-final-gate-v3",
                "enforced": True,
                "mutations_occurred": True,
                "obligation_met": True,
                "nudges": 0,
                "max_nudges": 2,
                "tier1_verifications": 2,
                "tier2_verifications": 0,
                "reopened_after_verification": 0,
                "known_failing": False,
                "redundant_verifications": 1,
                "final_closure_tier": 1,
            }
        )["lean"]
        self.assertEqual(lean["verification_tier1_verifications"], 2)
        self.assertEqual(lean["verification_redundant_verifications"], 1)
        self.assertEqual(lean["verification_final_closure_tier"], 1)

    def test_v3_gate_record_missing_sensors_fails_loudly(self):
        with self.assertRaisesRegex(TraceError, "freshness sensors are invalid"):
            self._metrics(
                {
                    "schema_version": "metacodes-verification-final-gate-v3",
                    "enforced": True,
                    "mutations_occurred": True,
                    "obligation_met": True,
                    "nudges": 0,
                    "max_nudges": 2,
                    "tier1_verifications": 1,
                    "tier2_verifications": 0,
                    "reopened_after_verification": 0,
                    "known_failing": False,
                }
            )

    def test_v2_gate_record_with_bad_tier_count_fails_loudly(self):
        with self.assertRaisesRegex(TraceError, "tier-2 count is invalid"):
            self._metrics(
                {
                    "schema_version": "metacodes-verification-final-gate-v2",
                    "enforced": True,
                    "mutations_occurred": True,
                    "obligation_met": True,
                    "nudges": 0,
                    "max_nudges": 2,
                    "tier1_verifications": 0,
                    "tier2_verifications": "two",
                    "reopened_after_verification": 0,
                    "known_failing": False,
                }
            )


class WorkBuddyMemoryContinuityTest(unittest.TestCase):
    def _run_program(self, program: str) -> None:
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def test_continuity_lifecycle_empty_start_then_chained_import(self):
        self._run_program(
            '\nimport asyncio, hashlib, json, tarfile, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents import metacodes_agent as module\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\nclass StubEnvironment:\n    """The continuity channel is the /logs/agent bind mount; the only\n    transfer the environment serves is the instruction upload."""\n\n    async def upload_file(self, source_path, target_path):\n        pass\n\nasync def no_root_exec(environment, command, **kwargs):\n    pass\n\ndef make_agent(logs, **extra):\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n        METACODES_MEMORY_ACCUMULATION=True, **extra,\n    )\n    agent.exec_as_root = no_root_exec\n    return agent\n\ndef store_tar(payload: bytes) -> bytes:\n    with tempfile.TemporaryDirectory() as d:\n        store = Path(d) / "store"\n        store.mkdir()\n        (store / "events.bin").write_bytes(payload)\n        out = Path(d) / "out.tar"\n        with tarfile.open(out, "w") as tar:\n            tar.add(store, arcname="store")\n        return out.read_bytes()\n\nwith tempfile.TemporaryDirectory() as directory:\n    jobs = Path(directory) / "results" / "arm-slug"\n    logs1 = jobs / "batch-1" / "task-a__x1" / "agent"\n    logs1.mkdir(parents=True)\n    export1 = store_tar(b"first-trial-store")\n    exports = {}\n    captured = {}\n    def exec_for(logs):\n        async def fake_exec(environment, command, env, cwd):\n            captured["command"] = command\n            # The container-side export lands on the bind mount, with the\n            # in-container deep probe\'s verdict beside it (the v42 export\n            # gate advances the chain only on rc 0; the failing probe has its\n            # own test below).\n            (logs / "kg-export.tar").write_bytes(exports[logs])\n            (logs / "kg-export-probe.rc").write_text("0", encoding="utf-8")\n        return fake_exec\n    agent1 = make_agent(logs1)\n    exports[logs1] = export1\n    agent1.exec_as_agent = exec_for(logs1)\n    asyncio.run(agent1.run("instruction", StubEnvironment(), None))\n    command1 = captured["command"]\n    # Empty start keeps the absent-store assertion and stages no import.\n    assert \'test ! -e "$METACODES_KG_STORE" || exit 85\' in command1\n    assert "kg-import.tar" not in command1\n    assert not (logs1 / "kg-import.tar").exists()\n    assert "tar -cf /logs/agent/kg-export.tar" in command1\n    contract = json.loads((logs1 / "metacodes-runtime-contract.json").read_text()) if (logs1 / "metacodes-runtime-contract.json").exists() else None\n    root = jobs / "kg-store-continuity"\n    ledger = [json.loads(l) for l in (root / "ledger.jsonl").read_text().splitlines()]\n    assert len(ledger) == 1 and ledger[0]["import_sha256"] == "empty"\n    sha1 = hashlib.sha256(export1).hexdigest()\n    assert ledger[0]["export_sha256"] == sha1\n    assert (root / "store-latest.tar").read_bytes() == export1\n\n    # Trial 2 imports the chained tar with a hash witness in the command.\n    logs2 = jobs / "batch-1" / "task-b__x2" / "agent"\n    logs2.mkdir(parents=True)\n    export2 = store_tar(b"second-trial-store")\n    agent2 = make_agent(logs2)\n    exports[logs2] = export2\n    agent2.exec_as_agent = exec_for(logs2)\n    asyncio.run(agent2.run("instruction", StubEnvironment(), None))\n    command2 = captured["command"]\n    assert sha1 in command2\n    assert "tar -xf /logs/agent/kg-import.tar" in command2\n    assert \'test ! -e "$METACODES_KG_STORE" || exit 85\' not in command2\n    assert (logs2 / "kg-import.tar").read_bytes() == export1\n    ledger = [json.loads(l) for l in (root / "ledger.jsonl").read_text().splitlines()]\n    assert len(ledger) == 2 and ledger[1]["import_sha256"] == sha1\n    assert (root / "store-latest.tar").read_bytes() == export2\n\n    # A tampered tar breaks the chain and fails loud before any upload.\n    (root / "store-latest.tar").write_bytes(b"tampered")\n    logs3 = jobs / "batch-1" / "task-c__x3" / "agent"\n    logs3.mkdir(parents=True)\n    agent3 = make_agent(logs3)\n    exports[logs3] = b""\n    agent3.exec_as_agent = exec_for(logs3)\n    try:\n        asyncio.run(agent3.run("instruction", StubEnvironment(), None))\n    except ValueError as error:\n        assert "chain is broken" in str(error)\n    else:\n        raise AssertionError("broken continuity chain was accepted")\n'
        )

    def test_outcome_feedback_exports_task_hint_and_outcomes_together(self):
        self._run_program(
            '\nimport asyncio, json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\nclass StubEnvironment:\n    async def upload_file(self, source_path, target_path):\n        pass\n\nasync def no_root_exec(environment, command, **kwargs):\n    pass\n\nwith tempfile.TemporaryDirectory() as directory:\n    jobs = Path(directory) / "results" / "arm-slug"\n    # 已完成的兄弟 trial:_collect_outcomes 的素材(结构化 tests[] 名字)。\n    done = jobs / "batch-1" / "etag_task__prev1"\n    (done / "verifier").mkdir(parents=True)\n    (done / "result.json").write_text(json.dumps({"task_name": "workbuddy/feature-medium-etag_header_for_static"}))\n    (done / "verifier" / "score.json").write_text(json.dumps({\n        "reward": 0.27, "tests_passed": 3, "tests_total": 11,\n        "judges": [{"metadata": {"raw": {"tests": [\n            {"name": "etag present", "passed": False},\n            {"name": "cache hit 304", "passed": False},\n            {"name": "cli exits", "passed": True},\n        ]}}}],\n    }))\n    # 结构化名是散文名(非 node id):理由匹配走 ("", name) 回退键。\n    (done / "verifier" / "results.xml").write_text(\n        \'<?xml version="1.0" encoding="utf-8"?><testsuites><testsuite>\'\n        \'<testcase classname="suite" name="etag present">\'\n        \'<failure message="assert 66 == 18, shape">\'\n        \'self = x\\n&gt;           etag = calc(Path(f.name))\\nE  TypeError\'\n        \'</failure></testcase>\'\n        \'</testsuite></testsuites>\'\n    )\n    # pytest 面兄弟 trial:无结构化 tests[],走 FAILED/SKIPPED 行回退\n    # (p4 etag 取证:SKIPPED=实现不在预期位置,此前被当无名丢弃)。\n    done2 = jobs / "batch-1" / "pytest_task__prev2"\n    (done2 / "verifier").mkdir(parents=True)\n    (done2 / "result.json").write_text(json.dumps({"task_name": "workbuddy/bugfix-pytest-task"}))\n    (done2 / "verifier" / "score.json").write_text(json.dumps({\n        "reward": 0.27, "tests_passed": 3, "tests_total": 11, "judges": [],\n    }))\n    (done2 / "verifier" / "test_output.txt").write_text(\n        "FAILED testing/test_x.py::test_a\\n"\n        "tests/test_y.py::TestM::test_module_exists SKIPPED [  9%]\\n"\n    )\n    # 理由通道(p11 取证:skip message 携带名字推不出的模块路径;失败\n    # message 携带断言形状)。消息里的方括号/逗号必须被清洗(failing=[...]\n    # 括号定界 + ", " 列表分割)。\n    (done2 / "verifier" / "results.xml").write_text(\n        \'<?xml version="1.0" encoding="utf-8"?><testsuites><testsuite>\'\n        \'<testcase classname="tests.test_y.TestM" name="test_module_exists">\'\n        \'<skipped type="pytest.skip" message="widget._helpers not available, create [it] first"/></testcase>\'\n        \'</testsuite></testsuites>\'\n    )\n    # 自我历史对质:上次 transcript 的收尾结论进结局行(单行化+剥方括号)。\n    (done2 / "agent").mkdir()\n    (done2 / "agent" / "metacodes-transcript.jsonl").write_text(\n        json.dumps({"role": "assistant", "blocks": [{"type": "text",\n            "text": "Done. I concluded the [skipped] file was stale\\nand kept my approach unchanged for now, see summary."}]}) + "\\n"\n    )\n    # 当前 trial:config.json 是任务全名的权威来源。\n    trial = jobs / "batch-1" / "etag_task__now1"\n    logs = trial / "agent"\n    logs.mkdir(parents=True)\n    (trial / "config.json").write_text(json.dumps({\n        "task": {"path": ".workspace/staged/wb/tasks/feature-medium-etag_header_for_static", "source": "tasks"},\n    }))\n    captured = {}\n    async def fake_exec(environment, command, env, cwd):\n        captured["command"] = command\n        (logs / "kg-export.tar").write_bytes(b"")\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n        METACODES_MEMORY_ACCUMULATION=True,\n        METACODES_SELF_EVOLUTION=True,\n        METACODES_OUTCOME_FEEDBACK=True,\n        METACODES_PROJECT_CONTROL_MODE="enforced",\n        METACODES_PROJECT_RULES_RELATIVE="share/metacodes/workbuddy-w05/project-rules",\n        METACODES_PROJECT_KERNEL_RELATIVE="libexec/metacodes-project-kernel",\n    )\n    agent.exec_as_agent = fake_exec\n    agent.exec_as_root = no_root_exec\n    asyncio.run(agent.run("instruction", StubEnvironment(), None))\n    command = captured["command"]\n    assert "export METACODES_TASK_HINT=feature-medium-etag_header_for_static; " in command, command[:2000]\n    assert "export METACODES_TASK_OUTCOMES=/logs/agent/task-outcomes.json; " in command\n    # stderr 必须落到 trial 导出的 bind mount(p3 取证:warn 诊断链进虚空)。\n    assert "2> >(tee /logs/agent/metacodes-stderr.log >&2)" in command\n    # 运行期实时事件流:output.jsonl 必须边跑边长,外部看护才能止损\n    # (p10 值守只能靠 proxy 日志/容器 CPU 侧写)。result 行消费侧\n    # (trace.final_result)按 type=="result" 过滤,增量行前向兼容。\n    assert " --json --stream-json " in command\n    rows = json.loads((logs / "task-outcomes.json").read_text())["outcomes"]\n    by_task = {r["task"]: r for r in rows}\n    assert set(by_task) == {"feature-medium-etag_header_for_static", "bugfix-pytest-task"}, rows\n    assert by_task["feature-medium-etag_header_for_static"]["failing_tests"] == [\n        "etag present (failed: assert 66 == 18; shape AT test code: etag = calc(Path(f.name)))",\n        "cache hit 304",\n    ], rows\n    assert by_task["bugfix-pytest-task"]["failing_tests"] == [\n        "testing/test_x.py::test_a",\n        "tests/test_y.py::TestM::test_module_exists (skipped: widget._helpers not available; create (it) first)",\n    ], rows\n    note = by_task["bugfix-pytest-task"]["final_note"]\n    assert "(skipped) file was stale and kept my approach" in note and "[" not in note, note\n    assert "final_note" not in by_task["feature-medium-etag_header_for_static"], rows\n'
        )

    def test_accumulation_off_keeps_the_original_contract(self):
        self._run_program(
            '\nimport asyncio, json, tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\nwith tempfile.TemporaryDirectory() as directory:\n    logs = Path(directory) / "results" / "arm" / "batch" / "task__x" / "agent"\n    logs.mkdir(parents=True)\n    agent = MetacodesAgent(\n        logs, model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n    )\n    captured = {}\n    async def fake_exec(environment, command, env, cwd):\n        captured["command"] = command\n    agent.exec_as_agent = fake_exec\n    async def no_root_exec(environment, command, **kwargs):\n        pass\n    agent.exec_as_root = no_root_exec\n    class StubEnvironment:\n        async def upload_file(self, source_path, target_path):\n            pass\n    asyncio.run(agent.run("instruction", StubEnvironment(), None))\n    command = captured["command"]\n    assert \'test ! -e "$METACODES_KG_STORE" || exit 85\' in command\n    assert "kg-export.tar" not in command and "kg-import.tar" not in command\n    assert not (Path(directory) / "results" / "arm" / "kg-store-continuity").exists()\n'
        )


class WorkBuddyRequirementLedgerRecordTest(unittest.TestCase):
    def _metrics(self, ledger):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 1,
                "monotonic_elapsed_ns": 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"tool_observation": {"requirement_ledger": ledger}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 2,
                "monotonic_elapsed_ns": 3,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def _valid(self):
        return {
            "schema_version": "metacodes-requirement-ledger-v1",
            "enforced": True,
            "prompt_emitted": True,
            "items_total": 3,
            "items_open_at_final": 1,
            "mutations_occurred": True,
            "nudges": 2,
            "max_nudges": 2,
        }

    def test_valid_record_exports_counters(self):
        lean = self._metrics(self._valid())["lean"]
        self.assertEqual(lean["requirement_ledger_records"], 1)
        self.assertEqual(lean["requirement_ledger_enforced"], 1)
        self.assertEqual(lean["requirement_ledger_prompted"], 1)
        self.assertEqual(lean["requirement_ledger_items_total"], 3)
        self.assertEqual(lean["requirement_ledger_items_open_at_final"], 1)
        self.assertEqual(lean["requirement_ledger_nudges"], 2)

    def test_malformed_count_fails_loudly(self):
        bad = self._valid()
        bad["items_open_at_final"] = "one"
        with self.assertRaisesRegex(TraceError, "ledger open count"):
            self._metrics(bad)

    def test_wrong_schema_fails_loudly(self):
        bad = self._valid()
        bad["schema_version"] = "metacodes-requirement-ledger-v0"
        with self.assertRaisesRegex(TraceError, "requirement ledger record"):
            self._metrics(bad)


class WorkBuddyTestIntegrityRecordTest(unittest.TestCase):
    def _rows(self, *records):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            }
        ]
        for index, record in enumerate(records, start=1):
            rows.append(
                {
                    "schema_version": "metacodes-tool-observation-journal-v1",
                    "sequence": index,
                    "monotonic_elapsed_ns": index + 1,
                    "session_id": "s" * 24,
                    "run_id": "r" * 24,
                    "event": {"tool_observation": {"test_integrity": record}},
                }
            )
        rows.append(
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": len(records) + 1,
                "monotonic_elapsed_ns": len(records) + 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            }
        )
        return rows

    def _metrics(self, *records):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in self._rows(*records))),
                encoding="utf-8",
            )
            return load_control_metrics(transcript, observation)

    def _restored(self):
        return {
            "schema_version": "metacodes-test-integrity-v1",
            "enforced": True,
            "coverage": "git",
            "scans": 2,
            "nudges": 1,
            "max_nudges": 1,
            "outcome": "restored",
            "files_weakened": 0,
            "files_weakened_peak": 1,
            "removed_lines": 0,
            "removed_assert_lines": 0,
            "skip_markers_added": 0,
            "deleted_files": 0,
            "support_files_changed": 0,
            "post_nudge_new_files": 0,
            "unverified_files": 0,
            "overflow": False,
        }

    def test_valid_record_exports_counters(self):
        lean = self._metrics(self._restored())["lean"]
        self.assertEqual(lean["test_integrity_records"], 1)
        self.assertEqual(lean["test_integrity_enforced"], 1)
        self.assertEqual(lean["test_integrity_nudges"], 1)
        self.assertEqual(lean["test_integrity_outcome"], "restored")
        self.assertEqual(lean["test_integrity_files_weakened_peak"], 1)

    def test_observed_kept_and_clean_records_are_valid(self):
        observed = self._restored()
        observed.update(
            {
                "enforced": False,
                "nudges": 0,
                "outcome": "observed",
                "files_weakened": 1,
                "removed_lines": 3,
                "removed_assert_lines": 2,
            }
        )
        self.assertEqual(
            self._metrics(observed)["lean"]["test_integrity_outcome"], "observed"
        )
        kept = self._restored()
        kept.update({"outcome": "kept_cited", "files_weakened": 1, "removed_lines": 2})
        self.assertEqual(
            self._metrics(kept)["lean"]["test_integrity_outcome"], "kept_cited"
        )
        clean = self._restored()
        clean.update({"nudges": 0, "outcome": "clean", "files_weakened_peak": 0})
        self.assertEqual(
            self._metrics(clean)["lean"]["test_integrity_outcome"], "clean"
        )
        no_git = self._restored()
        no_git.update(
            {
                "coverage": "no_git",
                "scans": 0,
                "nudges": 0,
                "outcome": "clean",
                "files_weakened_peak": 0,
            }
        )
        self.assertEqual(
            self._metrics(no_git)["lean"]["test_integrity_coverage"], "no_git"
        )

    def test_policy_violations_fail_loudly(self):
        for patch in (
            {"nudges": 2},
            {"max_nudges": 2},
            {"enforced": False},
            {"files_weakened_peak": 0},
            {"outcome": "restored", "files_weakened": 1},
            {"outcome": "clean"},
            {"outcome": "observed"},
            {"outcome": "kept_silent"},
            {"coverage": "no_git"},
            {"removed_assert_lines": 1},
            {"post_nudge_new_files": 2},
        ):
            record = self._restored()
            record.update(patch)
            with self.subTest(patch=patch), self.assertRaises(TraceError):
                self._metrics(record)

    def test_malformed_and_duplicate_records_fail_loudly(self):
        for patch in (
            {"schema_version": "metacodes-test-integrity-v0"},
            {"coverage": "svn"},
            {"outcome": "fixed"},
            {"scans": -1},
            {"nudges": True},
            {"overflow": 0},
        ):
            record = self._restored()
            record.update(patch)
            with self.subTest(patch=patch), self.assertRaises(TraceError):
                self._metrics(record)
        with self.assertRaises(TraceError):
            self._metrics(self._restored(), self._restored())


class WorkBuddyCheckGateRecordTest(unittest.TestCase):
    def _rows(self, *records):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            }
        ]
        for index, record in enumerate(records, start=1):
            rows.append(
                {
                    "schema_version": "metacodes-tool-observation-journal-v1",
                    "sequence": index,
                    "monotonic_elapsed_ns": index + 1,
                    "session_id": "s" * 24,
                    "run_id": "r" * 24,
                    "event": {"tool_observation": {"check_gate": record}},
                }
            )
        rows.append(
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": len(records) + 1,
                "monotonic_elapsed_ns": len(records) + 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            }
        )
        return rows

    def _metrics(self, *records):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in self._rows(*records))),
                encoding="utf-8",
            )
            return load_control_metrics(transcript, observation)

    def _valid(self):
        return {
            "schema_version": "metacodes-check-gate-v1",
            "enforced": True,
            "command_sha256": "a" * 64,
            "checks": 3,
            "continuations": 2,
            "max_continuations": 3,
            "final_verdict": "passed",
            "final_passed": 12,
            "final_total": 12,
            "unchecked_changes": False,
            "stop_hook_blocks": 0,
        }

    def test_valid_record_exports_counters(self):
        lean = self._metrics(self._valid())["lean"]
        self.assertEqual(lean["check_gate_records"], 1)
        self.assertEqual(lean["check_gate_enforced"], 1)
        self.assertEqual(lean["check_gate_checks"], 3)
        self.assertEqual(lean["check_gate_continuations"], 2)
        self.assertEqual(lean["check_gate_max_continuations"], 3)
        self.assertEqual(lean["check_gate_final_verdict"], "passed")
        self.assertEqual(lean["check_gate_unchecked_changes"], 0)

    def test_observe_record_and_unrun_gate_are_valid(self):
        observe = self._valid()
        observe.update(
            {
                "enforced": False,
                "checks": 1,
                "continuations": 0,
                "final_verdict": "failed",
                "final_passed": 9,
            }
        )
        self.assertEqual(self._metrics(observe)["lean"]["check_gate_enforced"], 0)
        unrun = self._valid()
        unrun.update(
            {
                "checks": 0,
                "continuations": 0,
                "final_verdict": "not_run",
                "final_passed": 0,
                "final_total": 0,
            }
        )
        self.assertEqual(
            self._metrics(unrun)["lean"]["check_gate_final_verdict"], "not_run"
        )
        blocked = self._valid()
        blocked.update({"checks": 5, "stop_hook_blocks": 2})
        self.assertEqual(self._metrics(blocked)["lean"]["check_gate_checks"], 5)

    def test_malformed_fields_fail_loudly(self):
        for key, value, message in (
            (
                "schema_version",
                "metacodes-check-gate-v0",
                "check gate record is invalid",
            ),
            ("final_verdict", "maybe", "check gate record is invalid"),
            ("command_sha256", "make check", "check gate record is invalid"),
            ("checks", "three", "check gate checks is invalid"),
        ):
            bad = self._valid()
            bad[key] = value
            with self.assertRaisesRegex(TraceError, message):
                self._metrics(bad)

    def test_policy_relationships_are_enforced(self):
        for mutate in (
            {"continuations": 4},
            {"checks": 4, "continuations": 2},
            {"enforced": False},
            {"checks": 0},
            {"final_verdict": "not_run"},
            {"final_passed": 13},
            {"max_continuations": 9},
            {"stop_hook_blocks": 6},
        ):
            bad = self._valid()
            bad.update(mutate)
            with self.assertRaisesRegex(TraceError, "violates the gate policy"):
                self._metrics(bad)

    def test_duplicate_record_fails_loudly(self):
        with self.assertRaisesRegex(TraceError, "duplicate check gate record"):
            self._metrics(self._valid(), self._valid())


class WorkBuddyIsolatedVerifierRecordTest(unittest.TestCase):
    def _metrics(self, *records):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            }
        ]
        for index, (kind, record) in enumerate(records, start=1):
            rows.append(
                {
                    "schema_version": "metacodes-tool-observation-journal-v1",
                    "sequence": index,
                    "monotonic_elapsed_ns": index + 1,
                    "session_id": "s" * 24,
                    "run_id": "r" * 24,
                    "event": {"tool_observation": {kind: record}},
                }
            )
        rows.append(
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": len(records) + 1,
                "monotonic_elapsed_ns": len(records) + 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def _valid(self):
        return {
            "schema_version": "metacodes-isolated-verifier-v1",
            "enforced": True,
            "boundaries": 2,
            "spawns": 3,
            "leads_rounds": 1,
            "verdict_1": "fail",
            "reason_1": "none",
            "tree_1": "0123456789abcdef",
            "verdict_2": "unverified",
            "reason_2": "unsupported_pass",
            "tree_2": "fedcba9876543210",
            "charter_sha256": "c" * 64,
            "same_model": True,
            "turns": 14,
            "cost_microusd": 120000,
            "wall_ms": 9000,
            "probes_cited": 3,
            "probes_matched": 2,
            "lead_probes": 1,
            "cleanup_complete": True,
        }

    def _check_gate(self):
        return {
            "schema_version": "metacodes-check-gate-v1",
            "enforced": True,
            "command_sha256": "a" * 64,
            "checks": 2,
            "continuations": 3,
            "max_continuations": 3,
            "final_verdict": "passed",
            "final_passed": 1,
            "final_total": 1,
            "unchecked_changes": False,
            "stop_hook_blocks": 0,
        }

    def test_valid_record_exports_counters(self):
        lean = self._metrics(("isolated_verifier", self._valid()))["lean"]
        self.assertEqual(lean["isolated_verifier_records"], 1)
        self.assertEqual(lean["isolated_verifier_boundaries"], 2)
        self.assertEqual(lean["isolated_verifier_spawns"], 3)
        self.assertEqual(lean["isolated_verifier_verdict_1"], "fail")

    def test_a_leads_round_spends_a_check_gate_continuation_without_a_check(self):
        lean = self._metrics(
            ("isolated_verifier", self._valid()), ("check_gate", self._check_gate())
        )["lean"]
        self.assertEqual(lean["check_gate_continuations"], 3)
        with self.assertRaises(TraceError):
            self._metrics(("check_gate", self._check_gate()))

    def test_bounds_and_field_violations_are_rejected(self):
        for patch in (
            {"boundaries": 3},
            {"spawns": 5},
            {"leads_rounds": 3},
            {"enforced": False},
            {"verdict_1": "not_run"},
            {"probes_matched": 0, "lead_probes": 0},
            {"lead_probes": 3},
            {"reason_1": "no_token"},
            {"verdict_2": "unavailable", "reason_2": "none"},
            {"verdict_1": "maybe"},
            {"charter_sha256": "x"},
            {"schema_version": "metacodes-isolated-verifier-v0"},
        ):
            record = self._valid()
            record.update(patch)
            with self.subTest(patch=patch), self.assertRaises(TraceError):
                self._metrics(("isolated_verifier", record))
        with self.assertRaises(TraceError):
            self._metrics(
                ("isolated_verifier", self._valid()),
                ("isolated_verifier", self._valid()),
            )


class WorkBuddyLearningTurnRecordTest(unittest.TestCase):
    def _metrics(self, *records):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            }
        ]
        for index, record in enumerate(records, start=1):
            rows.append(
                {
                    "schema_version": "metacodes-tool-observation-journal-v1",
                    "sequence": index,
                    "monotonic_elapsed_ns": index + 1,
                    "session_id": "s" * 24,
                    "run_id": "r" * 24,
                    "event": {"tool_observation": {"learning_turn": record}},
                }
            )
        rows.append(
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": len(records) + 1,
                "monotonic_elapsed_ns": len(records) + 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def _valid(self):
        return {
            "schema_version": "metacodes-learning-turn-v1",
            "enforced": True,
            "grounding": "failed",
            "decision": "distill",
            "passes": 2,
            "distill_turns": 2,
            "reconcile_turns": 1,
            "lessons_accepted": 2,
            "lessons_refused": 1,
            "reconciled": 1,
            "truncated": False,
        }

    def _quiet(self, **patch):
        record = self._valid()
        record.update(
            {
                "passes": 0,
                "distill_turns": 0,
                "reconcile_turns": 0,
                "lessons_accepted": 0,
                "lessons_refused": 0,
                "reconciled": 0,
            }
        )
        record.update(patch)
        return record

    def test_valid_record_exports_counters(self):
        lean = self._metrics(self._valid())["lean"]
        self.assertEqual(lean["learning_turn_records"], 1)
        self.assertEqual(lean["learning_turn_enforced"], 1)
        self.assertEqual(lean["learning_turn_decision"], "distill")
        self.assertEqual(lean["learning_turn_passes"], 2)
        self.assertEqual(lean["learning_turn_lessons_accepted"], 2)
        self.assertEqual(lean["learning_turn_reconciled"], 1)

    def test_quiet_decisions_are_valid(self):
        for record in (
            self._quiet(enforced=False),
            self._quiet(grounding="unchecked", decision="none_unchecked"),
            self._quiet(grounding="tainted", decision="none_tainted"),
            self._quiet(grounding="unavailable", decision="none_unavailable"),
            self._quiet(grounding="unchecked", decision="none_unfinished"),
            self._quiet(grounding="failed", decision="none_unstorable"),
        ):
            with self.subTest(record=record):
                self.assertEqual(
                    self._metrics(record)["lean"]["learning_turn_records"], 1
                )

    def test_malformed_fields_fail_loudly(self):
        for key, value, message in (
            (
                "schema_version",
                "metacodes-learning-turn-v0",
                "learning turn record is invalid",
            ),
            ("decision", "maybe", "learning turn record is invalid"),
            ("decision", "none_spent", "learning turn record is invalid"),
            ("grounding", "green", "learning turn record is invalid"),
            ("truncated", "no", "learning turn record is invalid"),
            ("passes", "two", "learning turn passes is invalid"),
        ):
            bad = self._valid()
            bad[key] = value
            with self.subTest(key=key), self.assertRaisesRegex(TraceError, message):
                self._metrics(bad)

    def test_policy_relationships_are_enforced(self):
        for bad in (
            self._quiet(enforced=False, passes=1, distill_turns=1),
            self._quiet(),
            self._quiet(grounding="tainted"),
            self._quiet(grounding="passed", decision="none_unchecked"),
            self._quiet(grounding="failed", decision="none_tainted"),
            self._quiet(
                grounding="unchecked", decision="none_unchecked", lessons_accepted=1
            ),
            self._quiet(grounding="tainted", decision="none_unstorable"),
            dict(self._valid(), passes=3),
            dict(self._valid(), distill_turns=7),
            dict(self._valid(), lessons_accepted=5),
            dict(self._valid(), reconciled=3),
            dict(self._valid(), passes=1),
            dict(self._valid(), lessons_accepted=1, reconciled=1),
        ):
            with (
                self.subTest(record=bad),
                self.assertRaisesRegex(TraceError, "violates the learning policy"),
            ):
                self._metrics(bad)

    def test_duplicate_record_fails_loudly(self):
        with self.assertRaisesRegex(TraceError, "duplicate learning turn record"):
            self._metrics(self._valid(), self._valid())


class WorkBuddyStallGateRecordTest(unittest.TestCase):
    def _metrics(self, *records):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            }
        ]
        for index, record in enumerate(records, start=1):
            rows.append(
                {
                    "schema_version": "metacodes-tool-observation-journal-v1",
                    "sequence": index,
                    "monotonic_elapsed_ns": index + 1,
                    "session_id": "s" * 24,
                    "run_id": "r" * 24,
                    "event": {"tool_observation": {"stall_gate": record}},
                }
            )
        rows.append(
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": len(records) + 1,
                "monotonic_elapsed_ns": len(records) + 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            }
        )
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def _stopped(self):
        return {
            "schema_version": "metacodes-stall-gate-v1",
            "enforced": True,
            "repeat_rounds_threshold": 4,
            "repeat_calls_threshold": 4,
            "stale_rounds_threshold": 8,
            "rounds": 5,
            "progress_rounds": 1,
            "max_stale_rounds": 4,
            "max_repeats": 4,
            "forgotten": 0,
            "decisions": 1,
            "max_decisions": 1,
            "cause": "repeating",
            "decided_round": 5,
        }

    def test_valid_records_export_counters(self):
        lean = self._metrics(self._stopped())["lean"]
        self.assertEqual(lean["stall_gate_records"], 1)
        self.assertEqual(lean["stall_gate_enforced"], 1)
        self.assertEqual(lean["stall_gate_cause"], "repeating")
        self.assertEqual(lean["stall_gate_decided_round"], 5)
        self.assertEqual(lean["stall_gate_max_decisions"], 1)
        quiet = self._stopped()
        quiet.update(
            {
                "enforced": False,
                "rounds": 12,
                "progress_rounds": 12,
                "max_stale_rounds": 0,
                "max_repeats": 0,
                "decisions": 0,
                "cause": "none",
                "decided_round": 0,
            }
        )
        lean = self._metrics(quiet)["lean"]
        self.assertEqual(lean["stall_gate_enforced"], 0)
        self.assertEqual(lean["stall_gate_cause"], "none")

    def test_malformed_fields_fail_loudly(self):
        for key, value, message in (
            (
                "schema_version",
                "metacodes-stall-gate-v0",
                "stall gate record is invalid",
            ),
            ("cause", "bored", "stall gate record is invalid"),
            ("enforced", 1, "stall gate record is invalid"),
            ("rounds", -1, "stall gate rounds is invalid"),
            ("decisions", True, "stall gate decisions is invalid"),
        ):
            bad = self._stopped()
            bad[key] = value
            with self.subTest(key=key), self.assertRaisesRegex(TraceError, message):
                self._metrics(bad)

    def test_policy_relationships_are_enforced(self):
        for mutate in (
            {"decisions": 2},
            {"max_decisions": 2},
            {"cause": "none"},
            {"decided_round": 0},
            {"decided_round": 6},
            {"progress_rounds": 6},
            {"max_stale_rounds": 0},
            {"decisions": 0, "decided_round": 0},
        ):
            bad = self._stopped()
            bad.update(mutate)
            with (
                self.subTest(mutate=mutate),
                self.assertRaisesRegex(TraceError, "violates the gate policy"),
            ):
                self._metrics(bad)

    def test_duplicate_record_fails_loudly(self):
        with self.assertRaisesRegex(TraceError, "duplicate stall gate record"):
            self._metrics(self._stopped(), self._stopped())


class WorkBuddyDeliveryCadenceRecordTest(unittest.TestCase):
    def _metrics(self, cadence):
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 1,
                "monotonic_elapsed_ns": 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"tool_observation": {"delivery_cadence": cadence}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 2,
                "monotonic_elapsed_ns": 3,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            return load_control_metrics(transcript, observation)

    def _valid(self):
        return {
            "schema_version": "metacodes-delivery-cadence-v1",
            "enforced": True,
            "exploration_calls": 57,
            "mutations_occurred": False,
            "levels_reached": 2,
            "nudges": 2,
            "max_nudges": 2,
            "first_threshold": 40,
            "second_threshold": 80,
        }

    def test_valid_record_exports_counters(self):
        lean = self._metrics(self._valid())["lean"]
        self.assertEqual(lean["delivery_cadence_records"], 1)
        self.assertEqual(lean["delivery_cadence_enforced"], 1)
        self.assertEqual(lean["delivery_cadence_mutations_occurred"], 0)
        self.assertEqual(lean["delivery_cadence_exploration_calls"], 57)
        self.assertEqual(lean["delivery_cadence_levels_reached"], 2)
        self.assertEqual(lean["delivery_cadence_nudges"], 2)
        self.assertEqual(lean["delivery_cadence_max_nudges"], 2)
        self.assertEqual(lean["delivery_cadence_first_threshold"], 40)
        self.assertEqual(lean["delivery_cadence_second_threshold"], 80)

    def test_observe_record_exports_zero_nudges_with_crossings(self):
        record = self._valid()
        record["enforced"] = False
        record["nudges"] = 0
        lean = self._metrics(record)["lean"]
        self.assertEqual(lean["delivery_cadence_enforced"], 0)
        self.assertEqual(lean["delivery_cadence_levels_reached"], 2)
        self.assertEqual(lean["delivery_cadence_nudges"], 0)

    def test_malformed_count_fails_loudly(self):
        bad = self._valid()
        bad["exploration_calls"] = "many"
        with self.assertRaisesRegex(TraceError, "exploration calls"):
            self._metrics(bad)

    def test_wrong_schema_fails_loudly(self):
        bad = self._valid()
        bad["schema_version"] = "metacodes-delivery-cadence-v0"
        with self.assertRaisesRegex(TraceError, "delivery cadence record"):
            self._metrics(bad)

    def test_policy_relationships_are_enforced(self):
        for mutate in (
            {"levels_reached": 255},
            {"nudges": 99},
            {"nudges": 2, "levels_reached": 1},
            {"enforced": False},
            {"first_threshold": 80, "second_threshold": 40},
            {"max_nudges": 3},
        ):
            bad = self._valid()
            bad.update(mutate)
            with self.assertRaisesRegex(TraceError, "violates the gate policy"):
                self._metrics(bad)

    def test_duplicate_record_fails_loudly(self):
        rows_record = self._valid()
        rows = [
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 0,
                "monotonic_elapsed_ns": 1,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_started": {}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 1,
                "monotonic_elapsed_ns": 2,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"tool_observation": {"delivery_cadence": rows_record}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 2,
                "monotonic_elapsed_ns": 3,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"tool_observation": {"delivery_cadence": rows_record}},
            },
            {
                "schema_version": "metacodes-tool-observation-journal-v1",
                "sequence": 3,
                "monotonic_elapsed_ns": 4,
                "session_id": "s" * 24,
                "run_id": "r" * 24,
                "event": {"run_finished": {}},
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            transcript = root / "t.jsonl"
            observation = root / "o.jsonl"
            transcript.write_text("", encoding="utf-8")
            observation.write_text(
                "".join((json.dumps(r) + "\n" for r in rows)), encoding="utf-8"
            )
            with self.assertRaisesRegex(TraceError, "duplicate delivery cadence"):
                load_control_metrics(transcript, observation)


class WorkBuddyRequirementLedgerTreatmentTest(unittest.TestCase):
    @staticmethod
    def _source() -> str:
        return (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")

    def test_ledger_kwargs_reach_flags_and_runtime_contract(self):
        source = self._source()
        self.assertIn('kwargs.pop("METACODES_REQUIREMENT_LEDGER", False)', source)
        self.assertIn(
            'kwargs.pop("METACODES_REQUIREMENT_LEDGER_OBSERVE", False)', source
        )
        self.assertIn('flags.append("--requirement-ledger")', source)
        self.assertIn('flags.append("--requirement-ledger-observe")', source)
        self.assertIn('"requirement_ledger": self._requirement_ledger,', source)
        self.assertIn(
            '"requirement_ledger_observe": self._requirement_ledger_observe,', source
        )

    def test_ledger_enforce_and_observe_are_exclusive_in_the_real_adapter(self):
        checkout_raw = os.environ.get("METACODES_WORKBUDDY_CHECKOUT")
        if not checkout_raw:
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        checkout = Path(checkout_raw).resolve()
        if not checkout.is_dir():
            self.skipTest("pinned WorkBuddy checkout is unavailable")
        overlay_installer.validate_installed_overlay(checkout)
        program = '\nimport tempfile\nfrom pathlib import Path\nfrom workbuddy_bench.agents.metacodes_agent import MetacodesAgent\n\nwith tempfile.TemporaryDirectory() as directory:\n    logs = Path(directory) / "trial" / "agent"\n    logs.mkdir(parents=True)\n    common = dict(\n        model_name="route-l2", model_params={},\n        METACODES_MODEL_DISPLAY_NAME="glm-5.2",\n        connection={"mode": "local_proxy", "proxy_url": "http://127.0.0.1:1"},\n    )\n    agent = MetacodesAgent(\n        logs, METACODES_REQUIREMENT_LEDGER=True, **common,\n    )\n    assert agent._requirement_ledger is True\n    assert agent._requirement_ledger_observe is False\n    try:\n        MetacodesAgent(\n            logs,\n            METACODES_REQUIREMENT_LEDGER=True,\n            METACODES_REQUIREMENT_LEDGER_OBSERVE=True,\n            **common,\n        )\n    except ValueError as error:\n        assert "mutually exclusive" in str(error), error\n    else:\n        raise AssertionError("exclusive ledger modes were accepted")\n    try:\n        MetacodesAgent(\n            logs, METACODES_REQUIREMENT_LEDGER="yes", **common,\n        )\n    except ValueError as error:\n        assert "explicit booleans" in str(error), error\n    else:\n        raise AssertionError("non-boolean ledger treatment was accepted")\n'
        env = dict(os.environ)
        env["PYTHONPATH"] = str(checkout / "src")
        subprocess.run(
            [str(checkout / ".venv/bin/python"), "-c", program],
            cwd=checkout,
            env=env,
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )


class ContinuityExportGateTest(unittest.TestCase):
    @staticmethod
    def _helpers():
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        tree = ast.parse(source)
        wanted = {"_advance_continuity_chain", "_read_continuity_ledger"}
        consts = {
            "_CONTINUITY_DIRNAME",
            "_CONTINUITY_TAR",
            "_CONTINUITY_LEDGER",
            "_MAX_CONTINUITY_TAR_BYTES",
        }
        body = []
        for node in tree.body:
            if isinstance(node, ast.FunctionDef) and node.name in wanted:
                body.append(node)
            elif isinstance(node, ast.Assign) and any(
                (getattr(target, "id", None) in consts for target in node.targets)
            ):
                body.append(node)
        module = ast.Module(body=body, type_ignores=[])
        namespace = {"hashlib": hashlib, "json": json, "os": os, "Path": Path}
        exec(compile(module, "<continuity-gate>", "exec"), namespace)
        return namespace

    def _dirs(self):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        base = Path(holder.name)
        logs = base / "logs"
        logs.mkdir()
        croot = base / "kg-store-continuity"
        croot.mkdir()
        return (logs, croot)

    def test_export_probe_pass_advances_chain(self):
        ns = self._helpers()
        (logs, croot) = self._dirs()
        (logs / "kg-export.tar").write_bytes(b"TAR-ONE")
        (logs / "kg-export-probe.rc").write_text("0", encoding="utf-8")
        ns["_advance_continuity_chain"](logs, croot, "trialA", None)
        self.assertEqual((croot / "store-latest.tar").read_bytes(), b"TAR-ONE")
        rows = [
            json.loads(line)
            for line in (croot / "ledger.jsonl").read_text().splitlines()
        ]
        self.assertEqual(len(rows), 1)
        self.assertEqual(
            rows[0]["export_sha256"], hashlib.sha256(b"TAR-ONE").hexdigest()
        )
        self.assertEqual(rows[0]["import_sha256"], "empty")
        self.assertNotIn("degraded", rows[0])

    def test_export_probe_failure_keeps_previous_tar_and_writes_degraded_row(self):
        ns = self._helpers()
        (logs, croot) = self._dirs()
        good_sha = hashlib.sha256(b"GOOD-TAR").hexdigest()
        (croot / "store-latest.tar").write_bytes(b"GOOD-TAR")
        (croot / "ledger.jsonl").write_text(
            json.dumps(
                {
                    "trial": "prev",
                    "import_sha256": "empty",
                    "export_sha256": good_sha,
                    "bytes": 8,
                }
            )
            + "\n",
            encoding="utf-8",
        )
        (logs / "kg-export.tar").write_bytes(b"BAD-TAR")
        (logs / "kg-export-probe.rc").write_text("1", encoding="utf-8")
        ns["_advance_continuity_chain"](logs, croot, "trialB", good_sha)
        self.assertEqual((croot / "store-latest.tar").read_bytes(), b"GOOD-TAR")
        rows = [
            json.loads(line)
            for line in (croot / "ledger.jsonl").read_text().splitlines()
        ]
        self.assertEqual(len(rows), 2)
        degraded = rows[-1]
        self.assertTrue(degraded["degraded"])
        self.assertEqual(degraded["export_probe_rc"], 1)
        self.assertEqual(
            degraded["rejected_export_sha256"], hashlib.sha256(b"BAD-TAR").hexdigest()
        )
        self.assertEqual(degraded["export_sha256"], good_sha)
        self.assertEqual(
            hashlib.sha256((croot / "store-latest.tar").read_bytes()).hexdigest(),
            degraded["export_sha256"],
        )

    def test_export_probe_receipt_missing_fails_closed(self):
        ns = self._helpers()
        (logs, croot) = self._dirs()
        good_sha = hashlib.sha256(b"GOOD-TAR").hexdigest()
        (croot / "store-latest.tar").write_bytes(b"GOOD-TAR")
        (croot / "ledger.jsonl").write_text(
            json.dumps(
                {
                    "trial": "prev",
                    "import_sha256": "empty",
                    "export_sha256": good_sha,
                    "bytes": 8,
                }
            )
            + "\n",
            encoding="utf-8",
        )
        (logs / "kg-export.tar").write_bytes(b"UNPROVEN")
        ns["_advance_continuity_chain"](logs, croot, "trialC", good_sha)
        self.assertEqual((croot / "store-latest.tar").read_bytes(), b"GOOD-TAR")
        rows = [
            json.loads(line)
            for line in (croot / "ledger.jsonl").read_text().splitlines()
        ]
        self.assertTrue(rows[-1]["degraded"])
        self.assertEqual(rows[-1]["export_sha256"], good_sha)

    def test_adapter_command_probes_store_before_export(self):
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        self.assertIn(
            '\'"$METACODES_KG_BIN" list-recent "$METACODES_KG_STORE" \'', source
        )
        self.assertIn('printf "%s" "$?" > /logs/agent/kg-export-probe.rc', source)
        self.assertIn('else printf "0" > /logs/agent/kg-export-probe.rc; fi', source)


class BestArtifactMultiFileTest(unittest.TestCase):
    @staticmethod
    def _extract():
        source = (
            Path(__file__).parents[1]
            / "workbuddy/overlay/src/workbuddy_bench/agents/metacodes_agent.py"
        ).read_text(encoding="utf-8")
        tree = ast.parse(source)
        body = [
            node
            for node in tree.body
            if isinstance(node, ast.FunctionDef) and node.name == "_best_artifact"
        ]
        module = ast.Module(body=body, type_ignores=[])
        namespace = {"Path": Path}
        exec(compile(module, "<best-artifact>", "exec"), namespace)
        return namespace["_best_artifact"]

    def _trial(self, patch_text):
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        trial = Path(holder.name)
        (trial / "verifier").mkdir()
        (trial / "verifier" / "agent.patch").write_text(patch_text, encoding="utf-8")
        return trial

    PATCH = "diff --git a/pkg/newmod.py b/pkg/newmod.py\nnew file mode 100644\n--- /dev/null\n+++ b/pkg/newmod.py\n@@ -0,0 +1,2 @@\n+def make_tag(body):\n+    return body[:16]\ndiff --git a/pkg/asgi.py b/pkg/asgi.py\nindex 111..222 100644\n--- a/pkg/asgi.py\n+++ b/pkg/asgi.py\n@@ -10,3 +10,4 @@\n import os\n+from pkg.newmod import make_tag\n def handler():\ndiff --git a/tests/test_new.py b/tests/test_new.py\nnew file mode 100644\n--- /dev/null\n+++ b/tests/test_new.py\n@@ -0,0 +1,1 @@\n+def test_x(): pass\n"

    def test_modified_file_hunks_are_delivered_with_apply_diff_tag(self):
        artifact = self._extract()(self._trial(self.PATCH))
        self.assertIn("--- pkg/newmod.py ---\ndef make_tag(body):", artifact)
        self.assertIn("--- pkg/asgi.py (apply-diff) ---", artifact)
        self.assertIn("@@ -10,3 +10,4 @@", artifact)
        self.assertIn("+from pkg.newmod import make_tag", artifact)
        self.assertLess(artifact.index("pkg/newmod.py"), artifact.index("pkg/asgi.py"))
        self.assertNotIn("tests/test_new.py", artifact)

    def test_truncation_is_labelled_and_capped(self):
        big = self.PATCH.replace(
            "+    return body[:16]\n",
            "".join((f"+    x{i} = {i}\n" for i in range(400))),
        )
        artifact = self._extract()(self._trial(big))
        self.assertLessEqual(len(artifact), 4096 + 400)
        self.assertIn("HOST-TRUNCATED", artifact)
