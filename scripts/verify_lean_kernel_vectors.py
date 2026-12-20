#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

HEX_A = "a" * 64
HEX_B = "b" * 64
HEX_C = "c" * 64
HEX_D = "d" * 64
HEX_E = "e" * 64
HEX_F = "f" * 64
ZERO = "0" * 64
USAGE_LINE = b"usage: metacodes-lean-kernel <formal|project-harness>\n"


def _canonical(obj: object) -> bytes:
    return json.dumps(obj, separators=(",", ":")).encode("utf-8")


def _build_vectors() -> list[tuple[str, str, list[str], bytes, int, bytes | None, bytes | None]]:
    formal_task_prefix = {
        "schema_version": "metacodes-formal-request-v1",
        "request_id": HEX_A,
        "operation": "task_audit",
        "proposal_sha256": HEX_B,
        "snapshot_sha256": HEX_C,
        "snapshot_revision": HEX_D,
        "expected_checker_version": "metacodes-formal-kernel-v2",
    }
    task_facts_admit = {
        "schema_supported": True,
        "snapshot_bounded": True,
        "task_count": 1,
        "open_count": 1,
        "claimed_count": 0,
        "completed_count": 0,
        "failed_count": 0,
        "claimed_with_owner_count": 0,
        "reachable_task_count": 1,
        "terminal_with_evidence_count": 0,
        "invalid_reference_count": 0,
        "truncated": False,
        "proposal_bound": True,
        "preserves_tasks": True,
        "preserves_evidence": True,
        "preserves_recovery": True,
        "preserves_schema": True,
        "contradiction_safe": True,
        "reversible": True,
    }
    task_facts_block = dict(task_facts_admit, open_count=0, claimed_count=1)
    formal_admit = _canonical(dict(formal_task_prefix, facts=task_facts_admit))
    formal_block = _canonical(dict(formal_task_prefix, facts=task_facts_block))

    memory_admit_obj = {
        "schema_version": "metacodes-memory-migration-request-v1",
        "request_id": HEX_A,
        "operation": "memory_supersede_existing",
        "proposal_sha256": HEX_B,
        "snapshot_sha256": HEX_C,
        "snapshot_revision": HEX_D,
        "expected_checker_version": "metacodes-formal-kernel-v2",
        "snapshot": {
            "bounded": True,
            "truncated": False,
            "source": {
                "id": 1,
                "kind": "observation",
                "schema_type": "lesson",
                "current_generation": True,
                "retrieval_excluded": False,
                "contradicted": False,
            },
            "replacement": {
                "id": 2,
                "kind": "observation",
                "schema_type": "lesson",
                "current_generation": True,
                "retrieval_excluded": False,
                "contradicted": False,
            },
            "evidence": {
                "id": 3,
                "kind": "verification",
                "schema_type": "verification",
                "current_generation": True,
                "retrieval_excluded": False,
                "contradicted": False,
            },
            "deprecated_edge_exists": False,
        },
        "proposal": {
            "source_id": 1,
            "replacement_id": 2,
            "evidence_id": 3,
            "effect": "add_deprecated_by_and_exclude_source",
            "rollback": "remove_deprecated_by_and_restore_source",
            "snapshot_revision": HEX_D,
        },
    }
    memory_admit = _canonical(memory_admit_obj)
    memory_block_obj = json.loads(memory_admit)
    memory_block_obj["proposal"]["replacement_id"] = 4
    memory_block = _canonical(memory_block_obj)

    artifact_admit_obj = {
        "schema_version": "metacodes-artifact-verification-request-v1",
        "request_id": HEX_A,
        "operation": "artifact_transition",
        "proposal_sha256": HEX_B,
        "snapshot_sha256": HEX_C,
        "snapshot_revision": HEX_D,
        "expected_checker_version": "metacodes-formal-kernel-v2",
        "state": {
            "phase": "candidate",
            "task_sha256": HEX_A,
            "actor_run_sha256": HEX_B,
            "artifact_sha256": HEX_C,
            "artifact_revision": HEX_D,
            "verifier_sha256": HEX_A,
            "policy_sha256": HEX_B,
            "budget_authority_sha256": HEX_C,
            "active_provider_authorization_sha256": ZERO,
            "transition_revision": 0,
            "repair_attempts": 0,
            "max_repair_attempts": 3,
            "semantic_verdict_sha256": ZERO,
            "defect_sha256": ZERO,
            "repair_proposal_sha256": ZERO,
        },
        "proposal": {
            "event": "request_verification",
            "expected_phase": "candidate",
            "expected_next_phase": "verification_requested",
            "expected_snapshot_revision": HEX_D,
            "next_snapshot_revision": HEX_A,
            "provider_authorization_sha256": HEX_B,
            "semantic_verdict_sha256": ZERO,
            "defect_sha256": ZERO,
            "repair_proposal_sha256": ZERO,
            "next_artifact_sha256": ZERO,
            "next_artifact_revision": ZERO,
        },
    }
    artifact_admit = _canonical(artifact_admit_obj)
    artifact_block_obj = json.loads(artifact_admit)
    artifact_block_obj["proposal"]["provider_authorization_sha256"] = ZERO
    artifact_block = _canonical(artifact_block_obj)

    proj_rule = {
        "schema_version": "metacodes-project-rule-spec-v3",
        "target_kind": "tool",
        "target": "Write",
        "target_scope": "existing_file",
        "deny_target": True,
        "max_input_bytes": 8192,
        "max_agent_depth": 4,
        "authoritative_only": True,
        "effect_requirement": "none",
    }
    proj_base = {
        "schema_version": "metacodes-project-harness-request-v3",
        "request_id": HEX_A,
        "operation": "pre_decision",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "rule_spec": proj_rule,
    }
    def make_pre(state: str) -> dict[str, object]:
        return {
            "tool": "Write",
            "input_bytes": 10,
            "agent_depth": 0,
            "authoritative": True,
            "file_target_state": state,
            "exact_recovery_material_ready": True,
            "file_mutating": True,
            "within_root": True,
        }

    proj_admit_obj = dict(proj_base, payload={"pre": make_pre("missing")})
    proj_deny_obj = dict(proj_base, payload={"pre": make_pre("regular_existing")})
    proj_admit = _canonical(proj_admit_obj)
    proj_deny = _canonical(proj_deny_obj)
    proj_batch = _canonical({
        "schema_version": "metacodes-project-harness-batch-request-v3",
        "requests": [proj_admit_obj, proj_deny_obj],
    })
    proj_batch_empty = _canonical({
        "schema_version": "metacodes-project-harness-batch-request-v3",
        "requests": [],
    })

    member_facts = {
        "completed_run": True,
        "evidence_authenticated": True,
        "window_occurrences": 1,
        "formal_decisions": 2,
        "formal_faults": 0,
        "exposures": 2,
        "admits": 2,
        "blocks": 0,
        "faults": 0,
        "shadow_divergences": 0,
        "task_success": True,
        "trustworthy_success": True,
        "drift_detected": False,
        "false_interventions": 0,
        "regressions": 0,
        "physical_checker_calls": 2,
        "checker_elapsed_ns": 100,
        "provider_requests": 1,
        "input_tokens": 400,
        "output_tokens": 100,
        "cache_read_tokens": 450,
        "cache_write_tokens": 50,
        "metered_tokens": 1000,
        "cost_microusd": 100,
        "wall_elapsed_ns": 1000,
    }
    agg_facts = dict(
        member_facts,
        window_occurrences=2,
        formal_decisions=4,
        exposures=4,
        admits=4,
        physical_checker_calls=4,
        checker_elapsed_ns=200,
        provider_requests=2,
        input_tokens=800,
        output_tokens=200,
        cache_read_tokens=900,
        cache_write_tokens=100,
        metered_tokens=2000,
        cost_microusd=200,
        wall_elapsed_ns=2000,
    )
    policy_single = {
        "min_exposures": 2,
        "max_formal_faults": 0,
        "max_shadow_divergences": 0,
        "max_false_interventions": 0,
        "max_regressions": 0,
        "max_provider_requests": 2,
        "max_metered_tokens": 2000,
        "max_cost_microusd": 200,
        "max_wall_elapsed_ns": 2000,
    }
    policy_agg = dict(policy_single, min_exposures=4)
    impact_admit = _canonical({
        "schema_version": "metacodes-rule-impact-governance-request-v1",
        "request_id": HEX_A,
        "operation": "promote",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "issuer_sha256": HEX_A,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "current_state": "shadowed",
        "source_interval_sha256": HEX_A,
        "label_receipt_sha256": HEX_B,
        "outcome_evidence_sha256": HEX_C,
        "usage_evidence_sha256": HEX_D,
        "facts": member_facts,
        "policy": policy_single,
    })
    agg_admit = _canonical({
        "schema_version": "metacodes-rule-impact-aggregate-governance-request-v1",
        "request_id": HEX_A,
        "operation": "promote",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "issuer_sha256": HEX_A,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "current_state": "shadowed",
        "policy_epoch": 7,
        "expected_policy_epoch": 7,
        "aggregate_receipt_sha256": HEX_A,
        "members_sha256": HEX_B,
        "source_intervals_sha256": HEX_C,
        "outcome_evidence_sha256": HEX_D,
        "usage_evidence_sha256": HEX_A,
        "facts": agg_facts,
        "members": [
            {
                "project_sha256": HEX_C,
                "issuer_sha256": HEX_A,
                "candidate_id": HEX_B,
                "bundle_sha256": HEX_D,
                "bundle_revision": 1,
                "session_id": "1" * 24,
                "run_id": "2" * 24,
                "first_sequence": 1,
                "last_sequence": 4,
                "source_interval_sha256": HEX_A,
                "label_receipt_sha256": HEX_B,
                "outcome_evidence_sha256": HEX_C,
                "usage_evidence_sha256": HEX_D,
                "facts": member_facts,
            },
            {
                "project_sha256": HEX_C,
                "issuer_sha256": HEX_A,
                "candidate_id": HEX_B,
                "bundle_sha256": HEX_D,
                "bundle_revision": 1,
                "session_id": "3" * 24,
                "run_id": "4" * 24,
                "first_sequence": 1,
                "last_sequence": 4,
                "source_interval_sha256": HEX_C,
                "label_receipt_sha256": HEX_D,
                "outcome_evidence_sha256": HEX_A,
                "usage_evidence_sha256": HEX_B,
                "facts": member_facts,
            },
        ],
        "policy": policy_agg,
    })

    effect_bindings = {
        "schema_version": "metacodes-project-rule-spec-v3",
        "target_kind": "effect_class",
        "target": "existing_file_rewrite",
        "target_scope": "all",
        "deny_target": False,
        "max_input_bytes": 8192,
        "max_agent_depth": 4,
        "authoritative_only": True,
        "effect_requirement": "file_mutation_v1_reobserved",
    }
    proj_post_block = _canonical({
        "schema_version": "metacodes-project-harness-request-v3",
        "request_id": HEX_A,
        "operation": "post_decision",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "rule_spec": effect_bindings,
        "payload": {
            "post": {
                "pre": {
                    "tool": "Edit",
                    "input_bytes": 10,
                    "agent_depth": 0,
                    "authoritative": True,
                    "file_target_state": "regular_existing",
                    "exact_recovery_material_ready": False,
                    "file_mutating": True,
                    "within_root": True,
                },
                "succeeded": True,
                "effect_valid": True,
                "has_file_mutation_v1": True,
                "post_reobserved": False,
            },
        },
    })
    proj_promote_admit = _canonical({
        "schema_version": "metacodes-project-harness-request-v3",
        "request_id": HEX_A,
        "operation": "promote",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "rule_spec": proj_rule,
        "payload": {
            "promotion": {
                "source_kind": "rule_author",
                "source_receipt_bound": True,
                "proposer": HEX_A,
                "builder": HEX_B,
                "auditor": HEX_C,
                "replay_evaluator": HEX_D,
                "shadow_evaluator": "e" * 64,
                "promoter": "f" * 64,
                "replay_checker": HEX_A,
                "shadow_checker": HEX_A,
                "build_receipt": HEX_A,
                "axiom_predecessor": HEX_A,
                "axiom_receipt": HEX_B,
                "replay_predecessor": HEX_B,
                "replay_receipt": HEX_C,
                "shadow_predecessor": HEX_C,
                "build_manifest": HEX_D,
                "rule_spec_sha256": "e" * 64,
                "sdk_olean": "f" * 64,
                "build_completed": True,
                "axiom_completed": True,
                "forbidden_declaration_count": 0,
                "unexpected_axiom_count": 0,
                "replay_completed": True,
                "replay_positive_cases": 1,
                "replay_negative_cases": 1,
                "replay_false_positive_count": 0,
                "replay_false_negative_count": 0,
                "shadow_completed": True,
                "shadow_observed_decisions": 1,
                "shadow_divergence_count": 0,
                "shadow_side_effect_count": 0,
                "previous_revision": 0,
                "previous_bundle_sha256": "0" * 64,
                "previous_rule_count": 0,
                "bundle_rule_count": 1,
                "candidate_occurrences": 1,
            },
        },
    })
    proj_recovery_pre_admit = _canonical({
        "schema_version": "metacodes-project-harness-request-v3",
        "request_id": HEX_A,
        "operation": "recovery_pre_decision",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "rule_spec": proj_rule,
        "payload": {
            "recovery_pre": {
                "tool": "Edit",
                "input_bytes": 20,
                "agent_depth": 0,
                "authoritative": True,
                "target_matches": True,
                "material_available": True,
                "current_matches_source": True,
                "old_matches_current": True,
                "new_matches_blocked": True,
            },
        },
    })
    proj_recovery_post_admit = _canonical({
        "schema_version": "metacodes-project-harness-request-v3",
        "request_id": HEX_A,
        "operation": "recovery_post_decision",
        "expected_checker_version": "metacodes-project-harness-kernel-v3",
        "kernel_sha256": HEX_A,
        "candidate_id": HEX_B,
        "project_sha256": HEX_C,
        "bundle_sha256": HEX_D,
        "bundle_revision": 1,
        "rule_spec": proj_rule,
        "payload": {
            "recovery_post": {
                "pre": {
                    "tool": "Edit",
                    "input_bytes": 20,
                    "agent_depth": 0,
                    "authoritative": True,
                    "target_matches": True,
                    "material_available": True,
                    "current_matches_source": True,
                    "old_matches_current": True,
                    "new_matches_blocked": True,
                },
                "succeeded": True,
                "effect_valid": True,
                "has_file_mutation_v1": True,
                "post_reobserved": True,
                "observed_matches_blocked": True,
            },
        },
    })

    return [
        ("formal_task_audit_admit", "formal", [], formal_admit, 0, b'"decision":"admit"', b""),
        ("formal_task_audit_block", "formal", [], formal_block, 0, b'"claim_without_owner"', b""),
        ("formal_trailing_newline", "formal", [], formal_admit + b"\n", 64, b"", b"invalid formal request:"),
        ("formal_over_64kib", "formal", [], b"x" * (64 * 1024 + 1), 1, b"", b"formal request exceeds 64KiB"),
        ("formal_invalid_utf8", "formal", [], b"\xff\xfe", 1, b"", b"formal request is not UTF-8"),
        (
            "formal_extra_arg",
            "formal",
            ["extra"],
            b"",
            64,
            b"",
            b"metacodes-formal-kernel reads one supported canonical JSON request from stdin\n",
        ),
        ("formal_memory_supersede_admit", "formal", [], memory_admit, 0, b'"decision":"admit"', b""),
        ("formal_memory_supersede_block", "formal", [], memory_block, 0, b'"invalid_reference"', b""),
        ("formal_artifact_transition_admit", "formal", [], artifact_admit, 0, b'"next_phase":"verification_requested"', b""),
        ("formal_artifact_transition_block", "formal", [], artifact_block, 0, b'"artifact_provider_not_authorized"', b""),
        ("project_pre_decision_admit", "project", [], proj_admit, 0, b'"decision":"admit"', b""),
        ("project_pre_decision_deny", "project", [], proj_deny, 0, b'"recover_edit_existing_file_exact"', b""),
        ("project_post_decision_block", "project", [], proj_post_block, 0, b'"decision":"block"', b""),
        ("project_promote_admit", "project", [], proj_promote_admit, 0, b'"decision":"admit"', b""),
        ("project_recovery_pre_admit", "project", [], proj_recovery_pre_admit, 0, b'"decision":"admit"', b""),
        ("project_recovery_post_admit", "project", [], proj_recovery_post_admit, 0, b'"decision":"admit"', b""),
        ("project_batch_normal", "project", [], proj_batch, 0, b'"schema_version":"metacodes-project-harness-batch-verdict-v3"', b""),
        ("project_batch_empty", "project", [], proj_batch_empty, 64, b"", b"invalid project harness request:"),
        ("project_single_over_128kib", "project", [], b"x" * (128 * 1024 + 1), 64, b"", b"single request exceeds 128KiB"),
        ("project_total_over_4mib", "project", [], b"x" * (4 * 1024 * 1024 + 1), 1, b"", b"project harness request exceeds 4MiB"),
        ("project_invalid_utf8", "project", [], b"\xff\xfe", 1, b"", b"project harness request is not UTF-8"),
        (
            "project_extra_arg",
            "project",
            ["extra"],
            b"",
            64,
            b"",
            b"metacodes-project-kernel reads one canonical JSON request from stdin\n",
        ),
        ("project_rule_impact_admit", "project", [], impact_admit, 0, b'"decision":"admit"', b""),
        ("project_rule_impact_aggregate_admit", "project", [], agg_admit, 0, b'"schema_version":"metacodes-rule-impact-aggregate-governance-verdict-v1"', b""),
        ("dispatch_missing_subcommand", "dispatch", [], b"", 64, b"", USAGE_LINE),
        ("dispatch_unknown_subcommand", "dispatch", ["bogus"], b"", 64, b"", USAGE_LINE),
    ]


def _run(argv: list[str], payload: bytes) -> tuple[int, bytes, bytes]:
    proc = subprocess.run(argv, input=payload, capture_output=True, check=False)
    return proc.returncode, proc.stdout, proc.stderr


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("kernel", type=Path)
    parser.add_argument("--compare-formal", type=Path)
    parser.add_argument("--compare-project", type=Path)
    args = parser.parse_args(argv[1:])

    kernel = str(args.kernel)
    vectors = _build_vectors()
    if len(vectors) != 26:
        print(f"expected 26 vectors, got {len(vectors)}", file=sys.stderr)
        return 2

    failures: list[str] = []
    for name, mode, extra_args, payload, expected_rc, stdout_needle, stderr_needle in vectors:
        if mode == "formal":
            new_argv = [kernel, "formal", *extra_args]
            old_argv = [str(args.compare_formal), *extra_args] if args.compare_formal else None
        elif mode == "project":
            new_argv = [kernel, "project-harness", *extra_args]
            old_argv = [str(args.compare_project), *extra_args] if args.compare_project else None
        else:
            new_argv = [kernel, *extra_args]
            old_argv = None

        rc, out, err = _run(new_argv, payload)
        out_norm = out.replace(b"\r\n", b"\n")
        err_norm = err.replace(b"\r\n", b"\n")
        if rc != expected_rc:
            failures.append(f"{name}: returncode {rc} != {expected_rc}")
            continue
        if mode == "dispatch":
            if out_norm != b"" or err_norm != USAGE_LINE:
                failures.append(f"{name}: stdout={out_norm!r} stderr={err_norm!r}")
                continue
        else:
            if stdout_needle is not None and (stdout_needle == b"" and out_norm != b"" or stdout_needle != b"" and stdout_needle not in out_norm):
                failures.append(f"{name}: stdout mismatch: {out_norm[:200]!r}")
                continue
            if stderr_needle is not None and (stderr_needle == b"" and err_norm != b"" or stderr_needle != b"" and stderr_needle not in err_norm):
                failures.append(f"{name}: stderr mismatch: {err_norm[:200]!r}")
                continue
        if old_argv is not None:
            old_rc, old_out, old_err = _run(old_argv, payload)
            if (rc, out, err) != (old_rc, old_out, old_err):
                failures.append(f"{name}: parity diff old=({old_rc},{old_out[:120]!r},{old_err[:120]!r}) new=({rc},{out[:120]!r},{err[:120]!r})")
                continue
        print(f"PASS {name} rc={rc} stdout_bytes={len(out)} stderr_bytes={len(err)}")

    if failures:
        for line in failures:
            print(f"FAIL {line}", file=sys.stderr)
        return 1
    compared = bool(args.compare_formal and args.compare_project)
    print(f"ALL {len(vectors)}/{len(vectors)} VECTORS PASSED (byte_parity_compared={compared})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
