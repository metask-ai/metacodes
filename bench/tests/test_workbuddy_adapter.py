import hashlib
import json
import os
import tempfile
import unittest
from pathlib import Path


from bench.tests.posix_only import requires_symlinks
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
