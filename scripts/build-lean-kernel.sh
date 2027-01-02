#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "build-lean-kernel: failed (exit $?) at line $LINENO: $BASH_COMMAND" >&2' ERR

repo_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
lean_dir="$repo_dir/control-plane/lean"

raw_host_os=$(uname -s)
case "$raw_host_os" in
  Darwin)
    host_os="Darwin"
    executable_suffix=""
    ;;
  Linux)
    host_os="Linux"
    executable_suffix=""
    ;;
  MINGW*|MSYS*|CYGWIN*)
    host_os="Windows"
    executable_suffix=".exe"
    ;;
  *)
    echo "build-lean-kernel: unsupported native host: $raw_host_os" >&2
    exit 1
    ;;
esac

host_arch=$(uname -m)
case "$host_arch" in
  x86_64|aarch64|arm64) ;;
  *)
    echo "build-lean-kernel: unsupported native architecture: $host_arch" >&2
    exit 1
    ;;
esac

phase="both"
lake_override=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --lake)
      lake_override=$2
      shift 2
      ;;
    --no-finalize)
      phase="build"
      shift
      ;;
    --finalize)
      phase="finalize"
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      break
      ;;
  esac
done
if [[ -n "$lake_override" ]]; then
  LAKE=$lake_override
fi
output=${1:-"$repo_dir/zig-out/libexec/metacodes/metacodes-lean-kernel$executable_suffix"}
manifest=${2:-"$output.provenance.json"}
receipt=${3:-"$output.build-receipt.json"}
if [[ -n "${LAKE:-}" ]]; then
  lake=$LAKE
elif command -v lake >/dev/null 2>&1; then
  lake=$(command -v lake)
else
  lake="$HOME/.elan/bin/lake$executable_suffix"
fi

if [[ "$host_os" == "Windows" ]]; then
  python=$(command -v python || command -v python3 || true)
else
  python=$(command -v python3 || command -v python || true)
fi

if [[ ! -x "$lake" ]]; then
  echo "build-lean-kernel: lake not found: $lake" >&2
  exit 1
fi
if [[ -z "$python" ]]; then
  echo "build-lean-kernel: python3 is required for self-containment and strip checks" >&2
  exit 1
fi

mkdir -p "$(dirname "$output")" "$(dirname "$manifest")" "$(dirname "$receipt")"

linker="lake-default"
if [[ "$host_os" == "Darwin" ]]; then
  linker="apple-clang"
fi
strip_mode="default"

run_phase_build() {
(
  cd "$lean_dir"
  if [[ "$host_os" == "Darwin" ]]; then
    "$lake" build \
      LeanKernelMain:c.o \
      LeanKernel.FormalEntry:c.o \
      LeanKernel.ProjectHarnessEntry:c.o \
      MetaCodesControl.FormalKernel:c.o \
      MetaCodesControl.MemoryMigration:c.o \
      MetaCodesControl.ArtifactVerification:c.o \
      MetaCodesControl.ProjectHarness:c.o \
      MetaCodesControl.ProjectRule:c.o \
      MetaCodesControl.RuleImpactGovernance:c.o \
      MetaCodesControl.RuleImpactAggregateGovernance:c.o
  else
    "$lake" build metacodes-lean-kernel
  fi
) >&2

if ! formal_axiom_audit=$(cd "$lean_dir" && "$lake" env lean FormalAxiomAudit.lean 2>&1); then
  echo "build-lean-kernel: FormalAxiomAudit.lean failed to run" >&2
  printf '%s\n' "$formal_axiom_audit" >&2
  exit 1
fi
formal_axiom_audit=${formal_axiom_audit//$'\r'/}
expected_formal_axioms="'MetaCodesControl.FormalKernel.safeMigration_sound' depends on axioms: [propext, Quot.sound]
'MetaCodesControl.FormalKernel.taskAudit_verified_iff_safe' depends on axioms: [propext]
'MetaCodesControl.FormalKernel.taskAudit_terminal_closed' does not depend on any axioms
'MetaCodesControl.MemoryMigration.safeSupersede_sound' depends on axioms: [propext]
'MetaCodesControl.MemoryMigration.applySupersede_preserves_nodes' does not depend on any axioms
'MetaCodesControl.MemoryMigration.rollbackSupersede_apply' depends on axioms: [propext, Quot.sound]
'MetaCodesControl.ArtifactVerification.safeTransition_sound' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_provider_request_is_bound_to_authorization' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_provider_result_follows_authorized_state' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_repaired_state_requires_reverification' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_record_repair_advances_artifact' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_transition_produces_well_formed_state' depends on axioms: [propext]
'MetaCodesControl.ArtifactVerification.admitted_transition_binds_expected_next_phase' depends on axioms: [propext]"
if [[ "$formal_axiom_audit" != "$expected_formal_axioms" ]]; then
  echo "build-lean-kernel: unexpected formal soundness theorem axiom set" >&2
  printf '%s\n' "$formal_axiom_audit" >&2
  exit 1
fi

if ! project_axiom_audit=$(cd "$lean_dir" && "$lake" env lean ProjectHarnessAxiomAudit.lean 2>&1); then
  echo "build-lean-kernel: ProjectHarnessAxiomAudit.lean failed to run" >&2
  printf '%s\n' "$project_axiom_audit" >&2
  exit 1
fi
project_axiom_audit=${project_axiom_audit//$'\r'/}
expected_project_axioms="'MetaCodesControl.ProjectHarness.safePromotion_sound' depends on axioms: [propext]
'MetaCodesControl.ProjectHarness.correction_promotion_requires_receipt' depends on axioms: [propext]
'MetaCodesControl.ProjectHarness.rule_author_promotion_requires_receipt' depends on axioms: [propext]
'MetaCodesControl.ProjectHarness.denied_all_predecision_blocks' depends on axioms: [propext]
'MetaCodesControl.ProjectHarness.denied_existing_file_predecision_blocks' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.target_mismatch_admits_both' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.reobservation_required' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.effect_class_matches_any_mutating_tool' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.effect_class_ignores_opaque_tools' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.effect_class_allows_proven_new_file' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.effect_class_fails_closed_on_ambiguous_target' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.effect_class_cannot_deny' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.verify_only_bounds_overflow_admits' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.denied_observed_overwrite_selects_exact_edit_recovery' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.nonregular_target_has_no_exact_edit_recovery' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.exact_edit_recovery_pre_sound' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.exact_edit_recovery_post_sound' depends on axioms: [propext]
'MetaCodesControl.ProjectRule.exact_edit_recovery_failed_mutation_sound' depends on axioms: [propext]
'MetaCodesControl.ProjectHarness.decideBatch_sound' does not depend on any axioms
'MetaCodesControl.RuleImpactGovernance.safeTransition_sound' depends on axioms: [propext]
'MetaCodesControl.RuleImpactGovernance.unauthenticated_evidence_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactGovernance.duplicate_window_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactGovernance.unmetered_cache_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactGovernance.shadow_without_counterfactual_evidence_cannot_promote' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.safeTransition_sound' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.admitted_preserves_member_obligations' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.stale_policy_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.duplicate_receipt_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.overlap_cannot_transition' depends on axioms: [propext]
'MetaCodesControl.RuleImpactAggregateGovernance.inexact_sum_cannot_transition' depends on axioms: [propext]"
if [[ "$project_axiom_audit" != "$expected_project_axioms" ]]; then
  echo "build-lean-kernel: unexpected project soundness theorem axiom set" >&2
  printf '%s\n' "$project_axiom_audit" >&2
  exit 1
fi

if [[ "$host_os" == "Darwin" ]]; then
  lean_prefix=$(cd "$lean_dir" && "$lake" env lean --print-prefix)
  leanc="$lean_prefix/bin/leanc"
  if [[ ! -x "$leanc" || ! -x /usr/bin/clang ]]; then
    echo "build-lean-kernel: Darwin relink requires leanc and /usr/bin/clang" >&2
    exit 1
  fi
  link_args=("-L$lean_prefix/lib")
  tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/metacodes-lean-kernel.XXXXXX")
  mkdir "$tmp_dir/first" "$tmp_dir/second"
  tmp_binary="$tmp_dir/first/metacodes-lean-kernel"
  tmp_repro="$tmp_dir/second/metacodes-lean-kernel"
  trap 'rm -f "$tmp_binary" "$tmp_repro"; rmdir "$tmp_dir/first" "$tmp_dir/second" "$tmp_dir" 2>/dev/null || true' EXIT
  for candidate in "$tmp_binary" "$tmp_repro"; do
    LEAN_CC=/usr/bin/clang "$leanc" -o "$candidate" \
      "$lean_dir/.lake/build/ir/LeanKernelMain.c.o.export" \
      "$lean_dir/.lake/build/ir/LeanKernel/FormalEntry.c.o.export" \
      "$lean_dir/.lake/build/ir/LeanKernel/ProjectHarnessEntry.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/FormalKernel.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/MemoryMigration.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/ArtifactVerification.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/ProjectHarness.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/ProjectRule.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/RuleImpactGovernance.c.o.export" \
      "$lean_dir/.lake/build/ir/MetaCodesControl/RuleImpactAggregateGovernance.c.o.export" \
      "${link_args[@]}"
    strip "$candidate"
    codesign --force --sign - --identifier metacodes-lean-kernel "$candidate"
  done
  if ! cmp -s "$tmp_binary" "$tmp_repro"; then
    echo "build-lean-kernel: Darwin relink+strip+codesign is not reproducible" >&2
    exit 1
  fi
  codesign --verify --strict "$tmp_binary"
  data_const_flags=$(otool -l "$tmp_binary" | awk '
    $1 == "segname" && $2 == "__DATA_CONST" { in_segment = 1; next }
    in_segment && $1 == "flags" { print $2; exit }
  ')
  if [[ "$data_const_flags" != "0x10" ]]; then
    echo "build-lean-kernel: unsafe __DATA_CONST flags: ${data_const_flags:-missing}" >&2
    exit 1
  fi
  install -m 0755 "$tmp_binary" "$output"
  rm -f "$tmp_binary" "$tmp_repro"
  rmdir "$tmp_dir/first" "$tmp_dir/second" "$tmp_dir" 2>/dev/null || true
  trap - EXIT
else
  install -m 0755 "$lean_dir/.lake/build/bin/metacodes-lean-kernel$executable_suffix" "$output"
  strip "$output"
fi

if [[ "$host_os" == "Darwin" ]]; then
  "$python" - "$repo_dir/scripts" "$output" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from verify_install_prefix import macho_has_local_symbols

data = Path(sys.argv[2]).read_bytes()
if macho_has_local_symbols(data):
    raise SystemExit("build-lean-kernel: stripped macOS binary still contains local symbols (N_SECT/N_ABS/N_INDR/N_PBUD)")
PY
fi

"$python" "$repo_dir/scripts/check_kernel_self_contained.py" "$output" || {
  echo "build-lean-kernel: the kernel depends on a library a clean $host_os host may lack" >&2
  exit 1
}
}

run_smoke() {

if usage_stderr=$("$output" 2>&1 >/dev/null); then
  usage_status=0
else
  usage_status=$?
fi
if [[ "$usage_status" -ne 64 || "$usage_stderr" != *"usage: metacodes-lean-kernel <formal|project-harness>"* ]]; then
  echo "build-lean-kernel: missing-subcommand smoke failed (exit=$usage_status stderr=$usage_stderr)" >&2
  exit 1
fi
if unknown_stderr=$("$output" bogus 2>&1 >/dev/null); then
  unknown_status=0
else
  unknown_status=$?
fi
if [[ "$unknown_status" -ne 64 || "$unknown_stderr" != *"usage: metacodes-lean-kernel <formal|project-harness>"* ]]; then
  echo "build-lean-kernel: unknown-subcommand smoke failed (exit=$unknown_status stderr=$unknown_stderr)" >&2
  exit 1
fi

hex_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
hex_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
hex_c=cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc
hex_d=dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
hex_e=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
hex_f=ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff
zero_hash=0000000000000000000000000000000000000000000000000000000000000000

request_prefix="{\"schema_version\":\"metacodes-formal-request-v1\",\"request_id\":\"$hex_a\",\"operation\":\"task_audit\",\"proposal_sha256\":\"$hex_b\",\"snapshot_sha256\":\"$hex_c\",\"snapshot_revision\":\"$hex_d\",\"expected_checker_version\":\"metacodes-formal-kernel-v2\",\"facts\":{"
admit_request="${request_prefix}\"schema_supported\":true,\"snapshot_bounded\":true,\"task_count\":1,\"open_count\":1,\"claimed_count\":0,\"completed_count\":0,\"failed_count\":0,\"claimed_with_owner_count\":0,\"reachable_task_count\":1,\"terminal_with_evidence_count\":0,\"invalid_reference_count\":0,\"truncated\":false,\"proposal_bound\":true,\"preserves_tasks\":true,\"preserves_evidence\":true,\"preserves_recovery\":true,\"preserves_schema\":true,\"contradiction_safe\":true,\"reversible\":true}}"
block_request="${request_prefix}\"schema_supported\":true,\"snapshot_bounded\":true,\"task_count\":1,\"open_count\":0,\"claimed_count\":1,\"completed_count\":0,\"failed_count\":0,\"claimed_with_owner_count\":0,\"reachable_task_count\":1,\"terminal_with_evidence_count\":0,\"invalid_reference_count\":0,\"truncated\":false,\"proposal_bound\":true,\"preserves_tasks\":true,\"preserves_evidence\":true,\"preserves_recovery\":true,\"preserves_schema\":true,\"contradiction_safe\":true,\"reversible\":true}}"

admit_verdict=$(printf '%s' "$admit_request" | "$output" formal)
if [[ "$admit_verdict" != *'"decision":"admit"'* ]]; then
  echo "build-lean-kernel: native formal admit smoke failed" >&2
  exit 1
fi
block_verdict=$(printf '%s' "$block_request" | "$output" formal)
if [[ "$block_verdict" != *'"decision":"block"'* || "$block_verdict" != *'"claim_without_owner"'* ]]; then
  echo "build-lean-kernel: native formal block smoke failed" >&2
  exit 1
fi

memory_prefix="{\"schema_version\":\"metacodes-memory-migration-request-v1\",\"request_id\":\"$hex_a\",\"operation\":\"memory_supersede_existing\",\"proposal_sha256\":\"$hex_b\",\"snapshot_sha256\":\"$hex_c\",\"snapshot_revision\":\"$hex_d\",\"expected_checker_version\":\"metacodes-formal-kernel-v2\",\"snapshot\":{\"bounded\":true,\"truncated\":false,\"source\":{\"id\":1,\"kind\":\"observation\",\"schema_type\":\"lesson\",\"current_generation\":true,\"retrieval_excluded\":false,\"contradicted\":false},\"replacement\":{\"id\":2,\"kind\":\"observation\",\"schema_type\":\"lesson\",\"current_generation\":true,\"retrieval_excluded\":false,\"contradicted\":false},\"evidence\":{\"id\":3,\"kind\":\"verification\",\"schema_type\":\"verification\",\"current_generation\":true,\"retrieval_excluded\":false,\"contradicted\":false},\"deprecated_edge_exists\":false},\"proposal\":{\"source_id\":1,\"replacement_id\":2,\"evidence_id\":3,\"effect\":\"add_deprecated_by_and_exclude_source\",\"rollback\":\"remove_deprecated_by_and_restore_source\",\"snapshot_revision\":\"$hex_d\"}}"
memory_admit=$(printf '%s' "$memory_prefix" | "$output" formal)
if [[ "$memory_admit" != *'"decision":"admit"'* || "$memory_admit" != *'"reversible":true'* ]]; then
  echo "build-lean-kernel: native memory migration admit smoke failed" >&2
  exit 1
fi
memory_block=${memory_prefix/\"replacement_id\":2/\"replacement_id\":4}
memory_block_verdict=$(printf '%s' "$memory_block" | "$output" formal)
if [[ "$memory_block_verdict" != *'"decision":"block"'* || "$memory_block_verdict" != *'"invalid_reference"'* ]]; then
  echo "build-lean-kernel: native memory migration block smoke failed" >&2
  exit 1
fi

artifact_request="{\"schema_version\":\"metacodes-artifact-verification-request-v1\",\"request_id\":\"$hex_a\",\"operation\":\"artifact_transition\",\"proposal_sha256\":\"$hex_b\",\"snapshot_sha256\":\"$hex_c\",\"snapshot_revision\":\"$hex_d\",\"expected_checker_version\":\"metacodes-formal-kernel-v2\",\"state\":{\"phase\":\"candidate\",\"task_sha256\":\"$hex_a\",\"actor_run_sha256\":\"$hex_b\",\"artifact_sha256\":\"$hex_c\",\"artifact_revision\":\"$hex_d\",\"verifier_sha256\":\"$hex_a\",\"policy_sha256\":\"$hex_b\",\"budget_authority_sha256\":\"$hex_c\",\"active_provider_authorization_sha256\":\"$zero_hash\",\"transition_revision\":0,\"repair_attempts\":0,\"max_repair_attempts\":3,\"semantic_verdict_sha256\":\"$zero_hash\",\"defect_sha256\":\"$zero_hash\",\"repair_proposal_sha256\":\"$zero_hash\"},\"proposal\":{\"event\":\"request_verification\",\"expected_phase\":\"candidate\",\"expected_next_phase\":\"verification_requested\",\"expected_snapshot_revision\":\"$hex_d\",\"next_snapshot_revision\":\"$hex_a\",\"provider_authorization_sha256\":\"$hex_b\",\"semantic_verdict_sha256\":\"$zero_hash\",\"defect_sha256\":\"$zero_hash\",\"repair_proposal_sha256\":\"$zero_hash\",\"next_artifact_sha256\":\"$zero_hash\",\"next_artifact_revision\":\"$zero_hash\"}}"
artifact_admit=$(printf '%s' "$artifact_request" | "$output" formal)
if [[ "$artifact_admit" != *'"decision":"admit"'* || "$artifact_admit" != *'"next_phase":"verification_requested"'* ]]; then
  echo "build-lean-kernel: native artifact verification admit smoke failed" >&2
  exit 1
fi
artifact_block=${artifact_request/\"provider_authorization_sha256\":\"$hex_b\"/\"provider_authorization_sha256\":\"$zero_hash\"}
artifact_block_verdict=$(printf '%s' "$artifact_block" | "$output" formal)
if [[ "$artifact_block_verdict" != *'"decision":"block"'* || "$artifact_block_verdict" != *'"artifact_provider_not_authorized"'* ]]; then
  echo "build-lean-kernel: native artifact verification block smoke failed" >&2
  exit 1
fi
artifact_phase_block=${artifact_request/\"expected_next_phase\":\"verification_requested\"/\"expected_next_phase\":\"verified\"}
artifact_phase_block_verdict=$(printf '%s' "$artifact_phase_block" | "$output" formal)
if [[ "$artifact_phase_block_verdict" != *'"decision":"block"'* || "$artifact_phase_block_verdict" != *'"artifact_transition_illegal"'* ]]; then
  echo "build-lean-kernel: native artifact next-phase binding smoke failed" >&2
  exit 1
fi
trailing_status=0
printf '%s\n' "$admit_request" | "$output" formal >/dev/null 2>&1 || trailing_status=$?
if [[ "$trailing_status" -ne 64 ]]; then
  echo "build-lean-kernel: canonical formal protocol accepted trailing newline" >&2
  exit 1
fi
formal_extra_status=0
"$output" formal extra >/dev/null 2>&1 || formal_extra_status=$?
if [[ "$formal_extra_status" -ne 64 ]]; then
  echo "build-lean-kernel: formal subcommand accepted extra argument" >&2
  exit 1
fi

proj_prefix="{\"schema_version\":\"metacodes-project-harness-request-v3\",\"request_id\":\"$hex_a\","
proj_bindings="\"expected_checker_version\":\"metacodes-project-harness-kernel-v3\",\"kernel_sha256\":\"$hex_a\",\"candidate_id\":\"$hex_b\",\"project_sha256\":\"$hex_c\",\"bundle_sha256\":\"$hex_d\",\"bundle_revision\":1,\"rule_spec\":{\"schema_version\":\"metacodes-project-rule-spec-v3\",\"target_kind\":\"tool\",\"target\":\"Write\",\"target_scope\":\"existing_file\",\"deny_target\":true,\"max_input_bytes\":8192,\"max_agent_depth\":4,\"authoritative_only\":true,\"effect_requirement\":\"none\"},"
effect_bindings=${proj_bindings/\"target_kind\":\"tool\",\"target\":\"Write\",\"target_scope\":\"existing_file\",\"deny_target\":true/\"target_kind\":\"effect_class\",\"target\":\"existing_file_rewrite\",\"target_scope\":\"all\",\"deny_target\":false}
effect_bindings=${effect_bindings/\"effect_requirement\":\"none\"/\"effect_requirement\":\"file_mutation_v1_reobserved\"}
prefix="${proj_prefix}\"operation\":\"pre_decision\",${proj_bindings}\"payload\":{\"pre\":{"
deny_request="${prefix}\"tool\":\"Write\",\"input_bytes\":10,\"agent_depth\":0,\"authoritative\":true,\"file_target_state\":\"regular_existing\",\"exact_recovery_material_ready\":true,\"file_mutating\":true,\"within_root\":true}}}"
proj_admit_request=${deny_request/\"regular_existing\"/\"missing\"}
overflow_bindings=${proj_bindings/\"target_scope\":\"existing_file\",\"deny_target\":true/\"target_scope\":\"all\",\"deny_target\":false}
overflow_bindings=${overflow_bindings/\"effect_requirement\":\"none\"/\"effect_requirement\":\"file_mutation_v1_reobserved\"}
overflow_prefix="${proj_prefix}\"operation\":\"pre_decision\",${overflow_bindings}\"payload\":{\"pre\":{"
overflow_request="${overflow_prefix}\"tool\":\"Write\",\"input_bytes\":14892,\"agent_depth\":0,\"authoritative\":true,\"file_target_state\":\"missing\",\"exact_recovery_material_ready\":false,\"file_mutating\":true,\"within_root\":true}}}"
overflow_verdict=$(printf '%s' "$overflow_request" | "$output" project-harness)
[[ "$overflow_verdict" == *'"decision":"admit"'* ]] || {
  echo "build-lean-kernel: verify-only bounds-overflow smoke failed" >&2
  exit 1
}
deny_verdict=$(printf '%s' "$deny_request" | "$output" project-harness)
proj_admit_verdict=$(printf '%s' "$proj_admit_request" | "$output" project-harness)
effect_pre_prefix="${proj_prefix}\"operation\":\"pre_decision\",${effect_bindings}\"payload\":{\"pre\":{"
effect_pre_edit="${effect_pre_prefix}\"tool\":\"Edit\",\"input_bytes\":10,\"agent_depth\":0,\"authoritative\":true,\"file_target_state\":\"regular_existing\",\"exact_recovery_material_ready\":false,\"file_mutating\":true,\"within_root\":true}}}"
effect_pre_bash=${effect_pre_edit/\"tool\":\"Edit\"/\"tool\":\"Bash\"}
effect_pre_bash=${effect_pre_bash/\"file_mutating\":true/\"file_mutating\":false}
effect_post_prefix="${proj_prefix}\"operation\":\"post_decision\",${effect_bindings}\"payload\":{\"post\":{\"pre\":{"
effect_post_unobserved="${effect_post_prefix}\"tool\":\"Edit\",\"input_bytes\":10,\"agent_depth\":0,\"authoritative\":true,\"file_target_state\":\"regular_existing\",\"exact_recovery_material_ready\":false,\"file_mutating\":true,\"within_root\":true},\"succeeded\":true,\"effect_valid\":true,\"has_file_mutation_v1\":true,\"post_reobserved\":false}}}"
effect_pre_edit_verdict=$(printf '%s' "$effect_pre_edit" | "$output" project-harness)
effect_pre_bash_verdict=$(printf '%s' "$effect_pre_bash" | "$output" project-harness)
effect_post_unobserved_verdict=$(printf '%s' "$effect_post_unobserved" | "$output" project-harness)
[[ "$effect_pre_edit_verdict" == *'"decision":"admit"'* &&
  "$effect_pre_bash_verdict" == *'"decision":"admit"'* &&
  "$effect_post_unobserved_verdict" == *'"decision":"block"'* ]] || {
  echo "build-lean-kernel: effect-class smoke failed" >&2
  exit 1
}
effect_pre_escape=${effect_pre_edit/\"within_root\":true/\"within_root\":false}
admit_escape=${proj_admit_request/\"within_root\":true/\"within_root\":false}
effect_pre_escape_verdict=$(printf '%s' "$effect_pre_escape" | "$output" project-harness)
admit_escape_verdict=$(printf '%s' "$admit_escape" | "$output" project-harness)
[[ "$effect_pre_escape_verdict" == *'"decision":"block"'* &&
  "$effect_pre_escape_verdict" == *'"rule_precondition_blocked"'* &&
  "$admit_escape_verdict" == *'"decision":"block"'* &&
  "$admit_escape_verdict" == *'"rule_precondition_blocked"'* ]] || {
  echo "build-lean-kernel: within_root escape smoke failed" >&2
  exit 1
}
[[ "$deny_verdict" == *'"decision":"block"'* &&
  "$deny_verdict" == *'"rule_precondition_blocked"'* &&
  "$deny_verdict" == *'"recover_edit_existing_file_exact"'* ]] || {
  echo "build-lean-kernel: project deny smoke failed" >&2
  exit 1
}
[[ "$proj_admit_verdict" == *'"decision":"admit"'* ]] || {
  echo "build-lean-kernel: project admit smoke failed" >&2
  exit 1
}
promotion_facts="{\"source_kind\":\"rule_author\",\"source_receipt_bound\":true,\"proposer\":\"$hex_a\",\"builder\":\"$hex_b\",\"auditor\":\"$hex_c\",\"replay_evaluator\":\"$hex_d\",\"shadow_evaluator\":\"$hex_e\",\"promoter\":\"$hex_f\",\"replay_checker\":\"$hex_a\",\"shadow_checker\":\"$hex_a\",\"build_receipt\":\"$hex_a\",\"axiom_predecessor\":\"$hex_a\",\"axiom_receipt\":\"$hex_b\",\"replay_predecessor\":\"$hex_b\",\"replay_receipt\":\"$hex_c\",\"shadow_predecessor\":\"$hex_c\",\"build_manifest\":\"$hex_d\",\"rule_spec_sha256\":\"$hex_e\",\"sdk_olean\":\"$hex_f\",\"build_completed\":true,\"axiom_completed\":true,\"forbidden_declaration_count\":0,\"unexpected_axiom_count\":0,\"replay_completed\":true,\"replay_positive_cases\":1,\"replay_negative_cases\":1,\"replay_false_positive_count\":0,\"replay_false_negative_count\":0,\"shadow_completed\":true,\"shadow_observed_decisions\":1,\"shadow_divergence_count\":0,\"shadow_side_effect_count\":0,\"previous_revision\":0,\"previous_bundle_sha256\":\"$zero_hash\",\"previous_rule_count\":0,\"bundle_rule_count\":1,\"candidate_occurrences\":1}"
promotion_request="${proj_prefix}\"operation\":\"promote\",${proj_bindings}\"payload\":{\"promotion\":$promotion_facts}}"
promotion_unbound=${promotion_request/\"source_receipt_bound\":true/\"source_receipt_bound\":false}
promotion_admit=$(printf '%s' "$promotion_request" | "$output" project-harness)
promotion_block=$(printf '%s' "$promotion_unbound" | "$output" project-harness)
[[ "$promotion_admit" == *'"decision":"admit"'* &&
  "$promotion_block" == *'"decision":"block"'* &&
  "$promotion_block" == *'"source_evidence_missing"'* ]] || {
  echo "build-lean-kernel: governed rule-author promotion smoke failed" >&2
  exit 1
}
recovery_pre_prefix="${proj_prefix}\"operation\":\"recovery_pre_decision\",${proj_bindings}\"payload\":{\"recovery_pre\":{"
valid_recovery_pre="${recovery_pre_prefix}\"tool\":\"Edit\",\"input_bytes\":20,\"agent_depth\":0,\"authoritative\":true,\"target_matches\":true,\"material_available\":true,\"current_matches_source\":true,\"old_matches_current\":true,\"new_matches_blocked\":true}}}"
invalid_recovery_pre=${valid_recovery_pre/\"old_matches_current\":true/\"old_matches_current\":false}
stale_recovery_pre=${valid_recovery_pre/\"current_matches_source\":true/\"current_matches_source\":false}
valid_recovery_pre_verdict=$(printf '%s' "$valid_recovery_pre" | "$output" project-harness)
invalid_recovery_pre_verdict=$(printf '%s' "$invalid_recovery_pre" | "$output" project-harness)
stale_recovery_pre_verdict=$(printf '%s' "$stale_recovery_pre" | "$output" project-harness)
[[ "$valid_recovery_pre_verdict" == *'"decision":"admit"'* ]] || {
  echo "build-lean-kernel: recovery pre admit smoke failed" >&2
  exit 1
}
[[ "$invalid_recovery_pre_verdict" == *'"decision":"block"'* &&
  "$invalid_recovery_pre_verdict" == *'"recover_edit_existing_file_exact"'* ]] || {
  echo "build-lean-kernel: recovery pre block smoke failed" >&2
  exit 1
}
[[ "$stale_recovery_pre_verdict" == *'"decision":"block"'* &&
  "$stale_recovery_pre_verdict" != *'"recover_edit_existing_file_exact"'* ]] || {
  echo "build-lean-kernel: stale recovery incorrectly advertised a retry" >&2
  exit 1
}
recovery_post_prefix="${proj_prefix}\"operation\":\"recovery_post_decision\",${proj_bindings}\"payload\":{\"recovery_post\":{\"pre\":{"
valid_recovery_post="${recovery_post_prefix}\"tool\":\"Edit\",\"input_bytes\":20,\"agent_depth\":0,\"authoritative\":true,\"target_matches\":true,\"material_available\":true,\"current_matches_source\":true,\"old_matches_current\":true,\"new_matches_blocked\":true},\"succeeded\":true,\"effect_valid\":true,\"has_file_mutation_v1\":true,\"post_reobserved\":true,\"observed_matches_blocked\":true}}}"
invalid_recovery_post=${valid_recovery_post/\"observed_matches_blocked\":true/\"observed_matches_blocked\":false}
failed_clean_recovery_post=${valid_recovery_post/\"succeeded\":true,\"effect_valid\":true,\"has_file_mutation_v1\":true,\"post_reobserved\":true,\"observed_matches_blocked\":true/\"succeeded\":false,\"effect_valid\":true,\"has_file_mutation_v1\":false,\"post_reobserved\":false,\"observed_matches_blocked\":false}
failed_partial_recovery_post=${valid_recovery_post/\"succeeded\":true,\"effect_valid\":true,\"has_file_mutation_v1\":true,\"post_reobserved\":true,\"observed_matches_blocked\":true/\"succeeded\":false,\"effect_valid\":true,\"has_file_mutation_v1\":true,\"post_reobserved\":false,\"observed_matches_blocked\":false}
valid_recovery_post_verdict=$(printf '%s' "$valid_recovery_post" | "$output" project-harness)
invalid_recovery_post_verdict=$(printf '%s' "$invalid_recovery_post" | "$output" project-harness)
failed_clean_recovery_post_verdict=$(printf '%s' "$failed_clean_recovery_post" | "$output" project-harness)
failed_partial_recovery_post_verdict=$(printf '%s' "$failed_partial_recovery_post" | "$output" project-harness)
[[ "$valid_recovery_post_verdict" == *'"decision":"admit"'* ]] || {
  echo "build-lean-kernel: recovery post admit smoke failed" >&2
  exit 1
}
[[ "$invalid_recovery_post_verdict" == *'"decision":"block"'* ]] || {
  echo "build-lean-kernel: recovery post block smoke failed" >&2
  exit 1
}
[[ "$failed_clean_recovery_post_verdict" == *'"decision":"admit"'* ]] || {
  echo "build-lean-kernel: clean recovery failure smoke failed" >&2
  exit 1
}
[[ "$failed_partial_recovery_post_verdict" == *'"decision":"block"'* ]] || {
  echo "build-lean-kernel: partial-effect recovery failure smoke failed" >&2
  exit 1
}
batch_request="{\"schema_version\":\"metacodes-project-harness-batch-request-v3\",\"requests\":[$proj_admit_request,$deny_request]}"
batch_verdict=$(printf '%s' "$batch_request" | "$output" project-harness)
[[ "$batch_verdict" == *'"schema_version":"metacodes-project-harness-batch-verdict-v3"'* &&
  "$batch_verdict" == *'"verdicts":['* &&
  "$batch_verdict" == *'"decision":"admit"'* &&
  "$batch_verdict" == *'"decision":"block"'* ]] || {
  echo "build-lean-kernel: batch smoke failed" >&2
  exit 1
}
if printf '%s' '{"schema_version":"metacodes-project-harness-batch-request-v3","requests":[]}' \
  | "$output" project-harness >/dev/null 2>&1; then
  echo "build-lean-kernel: empty batch was not rejected" >&2
  exit 1
fi
project_extra_status=0
"$output" project-harness extra >/dev/null 2>&1 || project_extra_status=$?
if [[ "$project_extra_status" -ne 64 ]]; then
  echo "build-lean-kernel: project-harness subcommand accepted extra argument" >&2
  exit 1
fi

impact_request="{\"schema_version\":\"metacodes-rule-impact-governance-request-v1\",\"request_id\":\"$hex_a\",\"operation\":\"promote\",\"expected_checker_version\":\"metacodes-project-harness-kernel-v3\",\"kernel_sha256\":\"$hex_a\",\"candidate_id\":\"$hex_b\",\"project_sha256\":\"$hex_c\",\"issuer_sha256\":\"$hex_a\",\"bundle_sha256\":\"$hex_d\",\"bundle_revision\":1,\"current_state\":\"shadowed\",\"source_interval_sha256\":\"$hex_a\",\"label_receipt_sha256\":\"$hex_b\",\"outcome_evidence_sha256\":\"$hex_c\",\"usage_evidence_sha256\":\"$hex_d\",\"facts\":{\"completed_run\":true,\"evidence_authenticated\":true,\"window_occurrences\":1,\"formal_decisions\":2,\"formal_faults\":0,\"exposures\":2,\"admits\":2,\"blocks\":0,\"faults\":0,\"shadow_divergences\":0,\"task_success\":true,\"trustworthy_success\":true,\"drift_detected\":false,\"false_interventions\":0,\"regressions\":0,\"physical_checker_calls\":2,\"checker_elapsed_ns\":100,\"provider_requests\":1,\"input_tokens\":400,\"output_tokens\":100,\"cache_read_tokens\":450,\"cache_write_tokens\":50,\"metered_tokens\":1000,\"cost_microusd\":100,\"wall_elapsed_ns\":1000},\"policy\":{\"min_exposures\":2,\"max_formal_faults\":0,\"max_shadow_divergences\":0,\"max_false_interventions\":0,\"max_regressions\":0,\"max_provider_requests\":2,\"max_metered_tokens\":2000,\"max_cost_microusd\":200,\"max_wall_elapsed_ns\":2000}}"
impact_admit=$(printf '%s' "$impact_request" | "$output" project-harness)
impact_duplicate=${impact_request/\"window_occurrences\":1/\"window_occurrences\":2}
impact_duplicate_verdict=$(printf '%s' "$impact_duplicate" | "$output" project-harness)
impact_unmetered=${impact_request/\"metered_tokens\":1000/\"metered_tokens\":999}
impact_unmetered_verdict=$(printf '%s' "$impact_unmetered" | "$output" project-harness)
[[ "$impact_admit" == *'"decision":"admit"'* &&
  "$impact_duplicate_verdict" == *'"decision":"block"'* &&
  "$impact_duplicate_verdict" == *'"impact_evidence_invalid"'* &&
  "$impact_unmetered_verdict" == *'"impact_usage_invalid"'* ]] || {
  echo "build-lean-kernel: RuleImpact governance smoke failed" >&2
  exit 1
}

aggregate_facts='{"completed_run":true,"evidence_authenticated":true,"window_occurrences":2,"formal_decisions":4,"formal_faults":0,"exposures":4,"admits":4,"blocks":0,"faults":0,"shadow_divergences":0,"task_success":true,"trustworthy_success":true,"drift_detected":false,"false_interventions":0,"regressions":0,"physical_checker_calls":4,"checker_elapsed_ns":200,"provider_requests":2,"input_tokens":800,"output_tokens":200,"cache_read_tokens":900,"cache_write_tokens":100,"metered_tokens":2000,"cost_microusd":200,"wall_elapsed_ns":2000}'
member_facts='{"completed_run":true,"evidence_authenticated":true,"window_occurrences":1,"formal_decisions":2,"formal_faults":0,"exposures":2,"admits":2,"blocks":0,"faults":0,"shadow_divergences":0,"task_success":true,"trustworthy_success":true,"drift_detected":false,"false_interventions":0,"regressions":0,"physical_checker_calls":2,"checker_elapsed_ns":100,"provider_requests":1,"input_tokens":400,"output_tokens":100,"cache_read_tokens":450,"cache_write_tokens":50,"metered_tokens":1000,"cost_microusd":100,"wall_elapsed_ns":1000}'
aggregate_member_a="{\"project_sha256\":\"$hex_c\",\"issuer_sha256\":\"$hex_a\",\"candidate_id\":\"$hex_b\",\"bundle_sha256\":\"$hex_d\",\"bundle_revision\":1,\"session_id\":\"111111111111111111111111\",\"run_id\":\"222222222222222222222222\",\"first_sequence\":1,\"last_sequence\":4,\"source_interval_sha256\":\"$hex_a\",\"label_receipt_sha256\":\"$hex_b\",\"outcome_evidence_sha256\":\"$hex_c\",\"usage_evidence_sha256\":\"$hex_d\",\"facts\":$member_facts}"
aggregate_member_b="{\"project_sha256\":\"$hex_c\",\"issuer_sha256\":\"$hex_a\",\"candidate_id\":\"$hex_b\",\"bundle_sha256\":\"$hex_d\",\"bundle_revision\":1,\"session_id\":\"333333333333333333333333\",\"run_id\":\"444444444444444444444444\",\"first_sequence\":1,\"last_sequence\":4,\"source_interval_sha256\":\"$hex_c\",\"label_receipt_sha256\":\"$hex_d\",\"outcome_evidence_sha256\":\"$hex_a\",\"usage_evidence_sha256\":\"$hex_b\",\"facts\":$member_facts}"
aggregate_request="{\"schema_version\":\"metacodes-rule-impact-aggregate-governance-request-v1\",\"request_id\":\"$hex_a\",\"operation\":\"promote\",\"expected_checker_version\":\"metacodes-project-harness-kernel-v3\",\"kernel_sha256\":\"$hex_a\",\"candidate_id\":\"$hex_b\",\"project_sha256\":\"$hex_c\",\"issuer_sha256\":\"$hex_a\",\"bundle_sha256\":\"$hex_d\",\"bundle_revision\":1,\"current_state\":\"shadowed\",\"policy_epoch\":7,\"expected_policy_epoch\":7,\"aggregate_receipt_sha256\":\"$hex_a\",\"members_sha256\":\"$hex_b\",\"source_intervals_sha256\":\"$hex_c\",\"outcome_evidence_sha256\":\"$hex_d\",\"usage_evidence_sha256\":\"$hex_a\",\"facts\":$aggregate_facts,\"members\":[$aggregate_member_a,$aggregate_member_b],\"policy\":{\"min_exposures\":4,\"max_formal_faults\":0,\"max_shadow_divergences\":0,\"max_false_interventions\":0,\"max_regressions\":0,\"max_provider_requests\":2,\"max_metered_tokens\":2000,\"max_cost_microusd\":200,\"max_wall_elapsed_ns\":2000}}"
aggregate_admit=$(printf '%s' "$aggregate_request" | "$output" project-harness)
aggregate_stale=${aggregate_request/\"expected_policy_epoch\":7/\"expected_policy_epoch\":8}
aggregate_stale_verdict=$(printf '%s' "$aggregate_stale" | "$output" project-harness)
aggregate_overlap=${aggregate_request/\"333333333333333333333333\"/\"111111111111111111111111\"}
aggregate_overlap_verdict=$(printf '%s' "$aggregate_overlap" | "$output" project-harness)
aggregate_inexact=${aggregate_request/\"cost_microusd\":200,\"wall_elapsed_ns\":2000/\"cost_microusd\":199,\"wall_elapsed_ns\":2000}
aggregate_inexact_verdict=$(printf '%s' "$aggregate_inexact" | "$output" project-harness)
[[ "$aggregate_admit" == *'"schema_version":"metacodes-rule-impact-aggregate-governance-verdict-v1"'* &&
  "$aggregate_admit" == *'"decision":"admit"'* &&
  "$aggregate_stale_verdict" == *'"decision":"block"'* &&
  "$aggregate_stale_verdict" == *'"aggregate_evidence_invalid"'* &&
  "$aggregate_overlap_verdict" == *'"aggregate_window_overlap"'* &&
  "$aggregate_inexact_verdict" == *'"aggregate_sum_mismatch"'* ]] || {
  echo "build-lean-kernel: aggregate RuleImpact governance smoke failed" >&2
  exit 1
}
}

run_phase_finalize() {
  if [[ ! -f "$output" ]]; then
    echo "build-lean-kernel: cannot finalize missing binary: $output" >&2
    exit 1
  fi
  signature_mode="none"
  if [[ "$host_os" == "Darwin" ]]; then
    if [[ -n "${CODESIGN_IDENTITY:-}" ]]; then
      codesign --force --options runtime --timestamp --identifier metacodes-lean-kernel --sign "$CODESIGN_IDENTITY" "$output"
      signature_mode="developer-id"
      if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        notary_tmp=$(mktemp -d "${TMPDIR:-/tmp}/metacodes-lean-notary.XXXXXX")
        trap 'rm -f "$notary_tmp/kernel.zip"; rmdir "$notary_tmp" 2>/dev/null || true' EXIT
        ditto -c -k --keepParent "$output" "$notary_tmp/kernel.zip"
        xcrun notarytool submit "$notary_tmp/kernel.zip" --keychain-profile "$NOTARY_PROFILE" --wait
        rm -f "$notary_tmp/kernel.zip"
        rmdir "$notary_tmp" 2>/dev/null || true
        trap - EXIT
      fi
    else
      signature_mode="adhoc"
    fi
    codesign --verify --strict "$output"
  elif [[ "$host_os" == "Windows" ]]; then
    if [[ -n "${SIGNTOOL_PATH:-}" && -n "${SIGNTOOL_CERT:-}" ]]; then
      timestamp_url="${SIGNTOOL_TIMESTAMP_URL:-http://timestamp.digicert.com}"
      "$SIGNTOOL_PATH" sign /f "$SIGNTOOL_CERT" /fd SHA256 /tr "$timestamp_url" /td SHA256 "$output"
      signature_mode="authenticode"
    else
      signature_mode="unsigned"
    fi
  else
    signature_mode="unsigned"
  fi

  "$python" "$repo_dir/scripts/check_kernel_self_contained.py" "$output" || {
    echo "build-lean-kernel: the kernel depends on a library a clean $host_os host may lack" >&2
    exit 1
  }
  run_smoke
  "$python" "$repo_dir/scripts/verify_lean_kernel_vectors.py" "$output"

if command -v shasum >/dev/null 2>&1; then
  hash_file() { shasum -a 256 <"$1" | awk '{print $1}'; }
else
  hash_file() { sha256sum <"$1" | awk '{print $1}'; }
fi

binary_sha256=$(hash_file "$output")
formal_kernel_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/FormalKernel.lean")
memory_kernel_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/MemoryMigration.lean")
artifact_kernel_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/ArtifactVerification.lean")
formal_entry_source_sha256=$(hash_file "$lean_dir/LeanKernel/FormalEntry.lean")
formal_axiom_audit_source_sha256=$(hash_file "$lean_dir/FormalAxiomAudit.lean")
project_kernel_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/ProjectHarness.lean")
rule_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/ProjectRule.lean")
impact_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/RuleImpactGovernance.lean")
impact_aggregate_source_sha256=$(hash_file "$lean_dir/MetaCodesControl/RuleImpactAggregateGovernance.lean")
project_entry_source_sha256=$(hash_file "$lean_dir/LeanKernel/ProjectHarnessEntry.lean")
project_axiom_audit_source_sha256=$(hash_file "$lean_dir/ProjectHarnessAxiomAudit.lean")
main_source_sha256=$(hash_file "$lean_dir/LeanKernelMain.lean")
if [[ "$host_os" == "Darwin" ]]; then
  binary_bytes=$(stat -f '%z' "$output")
else
  binary_bytes=$(stat -c '%s' "$output")
fi
if ! lean_version=$(cd "$lean_dir" && "$lake" env lean --version); then
  echo "build-lean-kernel: \`lake env lean --version\` failed" >&2
  exit 1
fi
lean_version=${lean_version//$'\r'/}
lean_version=${lean_version//$'\n'/}
built_at_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

printf '%s\n' \
  "{\"schema_version\":\"metacodes-lean-kernel-artifact-v1\",\"formal_checker_version\":\"metacodes-formal-kernel-v2\",\"formal_request_schema\":\"metacodes-formal-request-v1\",\"memory_request_schema\":\"metacodes-memory-migration-request-v1\",\"artifact_request_schema\":\"metacodes-artifact-verification-request-v1\",\"formal_verdict_schema\":\"metacodes-formal-verdict-v2\",\"project_checker_version\":\"metacodes-project-harness-kernel-v3\",\"project_request_schema\":\"metacodes-project-harness-request-v3\",\"project_verdict_schema\":\"metacodes-project-harness-verdict-v3\",\"batch_request_schema\":\"metacodes-project-harness-batch-request-v3\",\"batch_verdict_schema\":\"metacodes-project-harness-batch-verdict-v3\",\"impact_request_schema\":\"metacodes-rule-impact-governance-request-v1\",\"impact_verdict_schema\":\"metacodes-rule-impact-governance-verdict-v1\",\"impact_aggregate_request_schema\":\"metacodes-rule-impact-aggregate-governance-request-v1\",\"impact_aggregate_verdict_schema\":\"metacodes-rule-impact-aggregate-governance-verdict-v1\",\"max_batch_requests\":1024,\"max_impact_aggregate_members\":64,\"binary_sha256\":\"$binary_sha256\",\"binary_bytes\":$binary_bytes,\"formal_kernel_source_sha256\":\"$formal_kernel_source_sha256\",\"memory_kernel_source_sha256\":\"$memory_kernel_source_sha256\",\"artifact_kernel_source_sha256\":\"$artifact_kernel_source_sha256\",\"formal_entry_source_sha256\":\"$formal_entry_source_sha256\",\"formal_axiom_audit_source_sha256\":\"$formal_axiom_audit_source_sha256\",\"project_kernel_source_sha256\":\"$project_kernel_source_sha256\",\"rule_source_sha256\":\"$rule_source_sha256\",\"impact_source_sha256\":\"$impact_source_sha256\",\"impact_aggregate_source_sha256\":\"$impact_aggregate_source_sha256\",\"project_entry_source_sha256\":\"$project_entry_source_sha256\",\"project_axiom_audit_source_sha256\":\"$project_axiom_audit_source_sha256\",\"main_source_sha256\":\"$main_source_sha256\",\"formal_axiom_policy\":\"propext,Quot.sound\",\"formal_axiom_audit\":\"passed\",\"project_axiom_policy\":\"propext\",\"project_axiom_audit\":\"passed\",\"host_os\":\"$host_os\",\"host_arch\":\"$host_arch\",\"linker\":\"$linker\",\"strip_mode\":\"$strip_mode\",\"lean_version\":\"$lean_version\",\"native_smoke\":\"passed\",\"native_subcommand_usage_smoke\":\"passed\",\"native_rule_author_promotion_smoke\":\"passed\",\"native_batch_smoke\":\"passed\",\"native_recovery_smoke\":\"passed\",\"native_impact_smoke\":\"passed\",\"native_impact_aggregate_smoke\":\"passed\"}" \
  >"$manifest"

manifest_sha256=$(hash_file "$manifest")
printf '%s\n' \
  "{\"schema_version\":\"metacodes-lean-kernel-build-receipt-v1\",\"artifact_manifest_sha256\":\"$manifest_sha256\",\"binary_sha256\":\"$binary_sha256\",\"built_at_utc\":\"$built_at_utc\"}" \
  >"$receipt"

echo "lean kernel: $output"
echo "sha256: $binary_sha256"
echo "bytes: $binary_bytes"
echo "strip_mode: $strip_mode"
echo "signature_mode: $signature_mode"
echo "provenance: $manifest"
echo "build receipt: $receipt"
}

if [[ "$phase" == "build" ]]; then
  run_phase_build
  run_smoke
  echo "lean kernel built (unfinalized): $output"
elif [[ "$phase" == "finalize" ]]; then
  run_phase_finalize
else
  run_phase_build
  run_phase_finalize
fi
