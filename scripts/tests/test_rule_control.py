from __future__ import annotations

import contextlib
import io
import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest import mock

from scripts import rule_control


PROJECT_ROOT = Path(__file__).resolve().parents[2]


def rewrite(path: Path, old: str, new: str) -> None:
    """Replace the single ``old`` in ``path``; a mutation that edits nothing is a test bug."""
    text = path.read_text(encoding="utf-8")
    if text.count(old) != 1:
        raise AssertionError(f"{path.name}: expected exactly one {old!r}, found {text.count(old)}")
    path.write_text(text.replace(old, new), encoding="utf-8")


class DeclarationSensorTests(unittest.TestCase):
    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path, dict]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        (root / "packages/coding/src/agents").mkdir(parents=True)
        (root / "tests/component").mkdir(parents=True)
        (root / "control-plane").mkdir(parents=True)
        (root / "packages/coding/src/agents/def.zig").write_text(
            "pub const AgentDef = struct {\n"
            "    name: []const u8,\n"
            "    model: []const u8,\n"
            "    pub fn deinit(self: AgentDef) void { _ = self; }\n"
            "};\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/tools.zig").write_text(
            ".{\n"
            '    .name = "Task",\n'
            '    .input_schema = .{ .required = &.{"prompt"} },\n'
            "    .execute = .{ .legacy_inline = agent_tool.execute },\n"
            "},\n",
            encoding="utf-8",
        )
        test_path = "tests/component/declaration_test.zig"
        (root / test_path).write_text(
            'test "L2 prompt wiring" {\n'
            "    try std.testing.expect(true);\n"
            '    _ = validateRequired("Task", "{\\"prompt\\":\\"ok\\"}");\n'
            "}\n\n"
            'test "L2 model wiring" {\n'
            "    try std.testing.expect(true);\n"
            "    _ = \"model: haiku\";\n"
            '    _ = jsonField("model");\n'
            "}\n",
            encoding="utf-8",
        )
        (root / "build.zig").write_text(
            'const declaration_step = b.step("test:declaration", "fixture");\n'
            f'const test_file = "{test_path}";\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        registry = {
            "schema_version": 1,
            "sources": {
                "agentdef": "packages/coding/src/agents/def.zig",
                "task_registry": "packages/coding/src/tools.zig",
                "build_graph": "build.zig",
            },
            "exclusions": [
                {
                    "declaration": "AgentDef.name",
                    "classification": "identity_metadata",
                    "reason": "governed by a separate identity rule",
                }
            ],
            "evidence": [
                {
                    "declaration": "Tool.Task.required.prompt",
                    "test_file": test_path,
                    "test_name": "L2 prompt wiring",
                    "feedback_step": "test:declaration",
                    "assertion_markers": ["validateRequired", "prompt"],
                }
            ],
        }
        return temporary, root, registry

    def write_registry(self, root: Path, registry: dict) -> Path:
        path = root / "control-plane/evidence.json"
        path.write_text(json.dumps(registry), encoding="utf-8")
        return path

    def test_new_runtime_field_without_l2_evidence_is_observed_as_deviation(self) -> None:
        temporary, root, registry = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_declaration_l2(root, self.write_registry(root, registry))
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(2, observation.declared)
        self.assertEqual(1, observation.covered)
        self.assertEqual(1, observation.deviation)
        self.assertEqual(["AgentDef.model"], observation.missing_declarations)

    def test_adding_exact_wired_l2_evidence_closes_the_observed_deviation(self) -> None:
        temporary, root, registry = self.make_repo()
        self.addCleanup(temporary.cleanup)
        registry["evidence"].append(
            {
                "declaration": "AgentDef.model",
                "test_file": "tests/component/declaration_test.zig",
                "test_name": "L2 model wiring",
                "feedback_step": "test:declaration",
                "assertion_markers": ["model: haiku", 'jsonField("model")'],
            }
        )
        observation = rule_control.observe_declaration_l2(root, self.write_registry(root, registry))
        self.assertTrue(observation.sensor_ok)
        self.assertEqual(2, observation.declared)
        self.assertEqual(2, observation.covered)
        self.assertEqual(0, observation.deviation)

    def test_unwired_test_file_does_not_count_as_evidence(self) -> None:
        temporary, root, registry = self.make_repo()
        self.addCleanup(temporary.cleanup)
        registry["evidence"].append(
            {
                "declaration": "AgentDef.model",
                "test_file": "tests/component/declaration_test.zig",
                "test_name": "L2 model wiring",
                "feedback_step": "test:declaration",
                "assertion_markers": ["model: haiku", 'jsonField("model")'],
            }
        )
        (root / "build.zig").write_text(
            'const declaration_step = b.step("test:declaration", "fixture");\n'
            "// component test path is deliberately absent\n"
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        observation = rule_control.observe_declaration_l2(root, self.write_registry(root, registry))
        self.assertFalse(observation.sensor_ok)
        self.assertIn("AgentDef.model", observation.missing_declarations)
        self.assertTrue(any("not wired into build step" in error for error in observation.errors))

    def test_silent_or_duplicate_exclusions_fail_closed(self) -> None:
        temporary, root, registry = self.make_repo()
        self.addCleanup(temporary.cleanup)
        registry["exclusions"].append(
            {
                "declaration": "AgentDef.name",
                "classification": "identity_metadata",
                "reason": "duplicate",
            }
        )
        observation = rule_control.observe_declaration_l2(root, self.write_registry(root, registry))
        self.assertFalse(observation.sensor_ok)
        self.assertTrue(any("duplicate exclusion" in error for error in observation.errors))


class MemoryGovernanceSensorTests(unittest.TestCase):
    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for directory in ("packages/coding/src/kg", "packages/coding/src/core", "packages/coding/src/tools", "tests/component", "apps/cli/tests/component"):
            (root / directory).mkdir(parents=True, exist_ok=True)
        (root / "packages/coding/src/kg/scoped_recall.zig").write_text(
            'const line = std.fmt.allocPrint(a, "- [node_id={d}]", .{h.node_id});\n'
            'try out.appendSlice(a, retrieval_protocol.AUTO_RECALL_NOTE);\n'
            'const next = "KgContext(node_id)";\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/client.zig").write_text(
            "pub fn nodeMetadataJson() void {}\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/retrieval_protocol.zig").write_text(
            'pub const SYSTEM_RULES = "Memory is a candidate, not a current fact; verified_by or evidences; '
            'deprecated_by, resolved_by, and contradiction; current code, git, tests, or external state";\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/core/system_prompt.zig").write_text(
            "const section = kg_retrieval.SYSTEM_RULES;\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/tools/kg_tools.zig").write_text(
            'const metadata = kg.nodeMetadataJson(node_id, true);\n'
            'const governance = buildKnowledgeGovernance(parsed.value, node_id);\n'
            'try out.appendSlice(a, ",\\\"knowledge_governance\\\":");\n'
            'const schema = "metacodes-knowledge-governance-v1";\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/tools.zig").write_text(
            "const context = retrieval_protocol.CONTEXT_DESCRIPTION;\n",
            encoding="utf-8",
        )
        kg_test = (
            'test "L2 KG governance: scoped recall exposes stable node ids and candidate-only guidance" {\n'
            '  const expected_id = "node_id={d}";\n'
            '  try std.testing.expect(injHas(expected_id));\n'
            '  try std.testing.expect(injHas("KgContext(node_id)"));\n'
            '}\n\n'
            'test "L2 KG governance: freshness and contradiction contract enters the actual API request" {\n'
            '  try std.testing.expect(requestHas("Memory is a candidate, not a current fact"));\n'
            '  try std.testing.expect(requestHas("verified_by or evidences"));\n'
            '  try std.testing.expect(requestHas("deprecated_by, resolved_by, and contradiction"));\n'
            '  try std.testing.expect(requestHas("current code, git, tests, or external state"));\n'
            '}\n\n'
            'test "L2 KG governance: KgContext emits evidence, freshness, and supersession signals" {\n'
            '  try std.testing.expect(resultHas("knowledge_governance"));\n'
            '  try std.testing.expect(resultHas("current_generation"));\n'
            '  try std.testing.expect(resultHas("deprecated_by"));\n'
            '  try std.testing.expect(resultHas("verification_edge_count"));\n'
            '}\n'
        )
        (root / "tests/component/kg_integration_test.zig").write_text(kg_test, encoding="utf-8")
        (root / "build.zig").write_text(
            'const kg_governance_step = b.step("test:kg-governance", "fixture");\n'
            'const files = [_][]const u8{\n'
            '  "tests/component/kg_integration_test.zig",\n'
            '};\n'
            'kg_governance_step.dependOn(&run.step);\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        return temporary, root

    def test_runtime_prompt_result_and_l2_wiring_close_all_governance_obligations(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_memory_evidence_governance(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual("memory_evidence_governance", observation.sensor)
        self.assertEqual(3, observation.declared)
        self.assertEqual(3, observation.covered)
        self.assertEqual(
            [{"step": "test:kg-governance", "filter": "L2 KG governance:"}],
            observation.feedback_bindings,
        )

    def test_manifest_cannot_replace_missing_automatic_recall_node_identity(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/kg/scoped_recall.zig"
        source.write_text(source.read_text(encoding="utf-8").replace("h.node_id", "0"), encoding="utf-8")
        observation = rule_control.observe_memory_evidence_governance(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("automatic_recall_node_identity", observation.missing_declarations)

    def test_glob_in_schema_does_not_hide_executable_governance_wiring(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/tools.zig"
        source.write_text(
            'const pattern = "**/*.zig";\n' + source.read_text(encoding="utf-8") + "// */\n",
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_evidence_governance(root)
        self.assertTrue(observation.sensor_ok, observation.errors)

    def test_commented_governance_actuator_is_not_observed_as_runtime_wiring(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/tools/kg_tools.zig"
        source.write_text(
            "// buildKnowledgeGovernance knowledge_governance metacodes-knowledge-governance-v1\n",
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_evidence_governance(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("context_structured_governance", observation.missing_declarations)

    def test_unwired_governance_l2_cannot_count_as_feedback(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        build = root / "build.zig"
        build.write_text(
            'const kg_governance_step = b.step("test:kg-governance", "fixture");\n'
            '// tests/component/kg_integration_test.zig is only an inert comment\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_evidence_governance(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual([], observation.covered_declarations)
        self.assertTrue(any("not wired" in error for error in observation.errors))


class ExecutionOntologySensorTests(unittest.TestCase):
    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in (
            "packages/coding/src/core",
            "packages/coding/src/kg",
            "packages/coding/src/tools",
            "tests/component",
            "apps/cli/tests/component",
        ):
            (root / relative).mkdir(parents=True, exist_ok=True)
        (root / "packages/coding/src/core/tool_exec.zig").write_text(
            "pub fn executeSlots() void {\n"
            "  try kernel.executor.dispatchBatches(slots, dispatch, SlotDispatch.mode, SlotDispatch.executeBatch, true);\n"
            "}\n"
            "fn executeBatch() void {\n"
            "  if (execution_mode == null) {\n"
            "    if (batch[0].decision == .run and batch[0].prefetched)\n"
            "      observeSuccessfulExecutions(batch, self.ctx);\n"
            "    return;\n"
            "  }\n"
            "  observeSuccessfulExecutions(batch, self.ctx);\n"
            "}\n"
            "fn observeSuccessfulExecutions() void {\n"
            "  const task_id = tasks.uniqueActiveKgTaskId() orelse return;\n"
            "  if (slot.decision != .run or slot.pending or slot.is_error or slot.content == null) continue;\n"
            "  kg.observeSuccessfulExecution(task_id, slot.name, slot.input, project_dir);\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/core/task_store.zig").write_text(
            "pub fn uniqueActiveKgTaskId() ?u64 {\n"
            "  const node_id = std.fmt.parseInt(u64, task.id, 10) catch return null;\n"
            "  if (active != null) return null;\n"
            "  return node_id;\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/client.zig").write_text(
            "pub fn observeSuccessfulExecution() void {\n"
            "  execution_ledger.observeSuccessfulTool(task_id, tool_name, input_json, project_dir);\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/execution_knowledge.zig").write_text(
            "pub fn observeSuccessfulTool() void {\n"
            "  const resource = resourceSpec(tool_name) orelse return;\n"
            "  const raw = extractStringField(input_json, resource.field);\n"
            "  const normalized = normalizeProjectPath(raw, project_dir);\n"
            "  _ = self.record(task_id, .acts_on, normalized);\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "packages/coding/src/tools/task_tools.zig").write_text(
            "const ProjectionReport = struct { observed: usize, projected: usize, failed: usize, dropped: usize, retained: usize };\n"
            "fn writeClosureProjection() void {\n"
            "  const snapshot = executionKnowledgeSnapshot();\n"
            "  addRefEdge(task, relation, concept, false);\n"
            "  acknowledgeExecutionFact(task, relation, value);\n"
            "}\n"
            "fn updateKgTask() void {\n"
            "  setKgTaskStatus(ctx, kg, task, status, args);\n"
            "}\n"
            "fn setKgTaskStatus() void {\n"
            "  const projection = writeClosureProjection(ctx, kg, task, args);\n"
            "  appendProjectionReport(ctx, out, projection);\n"
            "}\n"
            "fn failKgTask() void {\n"
            "  const projection = writeClosureProjection(ctx, kg, task, args);\n"
            "  appendProjectionReport(ctx, out, projection);\n"
            "}\n"
            "pub fn executeStop() void {\n"
            "  const projection = writeClosureProjection(ctx, kg, task, args);\n"
            "  appendProjectionReport(ctx, out, projection);\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "tests/component/kg_integration_test.zig").write_text(
            'test "L2 KG ontology feedback: successful host execution projects without model self-report" {\n'
            '  try cc.tool_exec.executeSlots();\n'
            '  try cc.task_tools.executeUpdate();\n'
            '  try std.testing.expect(has("\\"explicit\\":0"));\n'
            '  try std.testing.expect(has("\\"observed\\":2"));\n'
            '  try std.testing.expect(has("DENIED_SENTINEL"));\n'
            '  try std.testing.expect(has("MISSING_SENTINEL"));\n'
            '  try std.testing.expect(has("PRIVATE_BODY_SENTINEL"));\n'
            '  try std.testing.expect(has("first.zig"));\n'
            '  try std.testing.expect(has("second.zig"));\n'
            '}\n',
            encoding="utf-8",
        )
        (root / "build.zig").write_text(
            'const kg_ontology_feedback_step = b.step("test:kg-ontology-feedback", "fixture");\n'
            'const test_file = "tests/component/kg_integration_test.zig";\n'
            'kg_ontology_feedback_step.dependOn(&run_t.step);\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        return temporary, root

    def test_execution_sensor_projection_and_feedback_form_three_obligations(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_execution_ontology_feedback(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(3, observation.declared)
        self.assertEqual(3, observation.covered)
        self.assertEqual(
            [{"step": "test:kg-ontology-feedback", "filter": "L2 KG ontology feedback:"}],
            observation.feedback_bindings,
        )

    def test_dispatch_and_both_observer_calls_are_required(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/core/tool_exec.zig"
        original = source.read_text(encoding="utf-8")
        for marker in (
            "SlotDispatch.executeBatch",
            "      observeSuccessfulExecutions(batch, self.ctx);",
            "\n  observeSuccessfulExecutions(batch, self.ctx);",
        ):
            with self.subTest(marker=marker):
                source.write_text(original.replace(marker, ""), encoding="utf-8")
                result = rule_control.observe_execution_ontology_feedback(root)
                self.assertIn("successful_execution_sensor", result.missing_declarations)

    def test_disconnected_tool_exec_sensor_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/core/tool_exec.zig"
        source.write_text(
            source.read_text(encoding="utf-8").replace(
                "kg.observeSuccessfulExecution(task_id, slot.name, slot.input, project_dir);",
                "_ = task_id;",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_execution_ontology_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("successful_execution_sensor", observation.missing_declarations)

    def test_comment_or_manifest_words_cannot_replace_execution_sensor(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "packages/coding/src/core/tool_exec.zig").write_text(
            "// observeSuccessfulExecutions kg.observeSuccessfulExecution uniqueActiveKgTaskId slot.is_error\n",
            encoding="utf-8",
        )
        observation = rule_control.observe_execution_ontology_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("successful_execution_sensor", observation.missing_declarations)

    def test_taskupdate_must_consume_projection(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/tools/task_tools.zig"
        source.write_text(
            source.read_text(encoding="utf-8").replace(
                "const projection = writeClosureProjection(ctx, kg, task, args);",
                "const projection = ProjectionReport{};",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_execution_ontology_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("task_close_projection_actuator", observation.missing_declarations)

    def test_unwired_focused_feedback_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "build.zig").write_text(
            'const kg_ontology_feedback_step = b.step("test:kg-ontology-feedback", "fixture");\n'
            '// tests/component/kg_integration_test.zig and dependOn are inert comments\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        observation = rule_control.observe_execution_ontology_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("focused_l2_feedback", observation.missing_declarations)


class ExperienceFeedbackSensorTests(unittest.TestCase):
    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in ("packages/coding/src/core", "packages/coding/src/kg", "tests/component", "apps/cli/tests/component"):
            (root / relative).mkdir(parents=True, exist_ok=True)
        (root / "packages/coding/src/kg/experience_packet.zig").write_text(
            'const QUERY_BYTES = 400;\n'
            'const SEARCH_LIMIT = 8;\n'
            'const MAX_ACCEPTED_TASKS = 2;\n'
            'const MAX_ASSOCIATIONS_PER_TASK = 4;\n'
            'const AssociationState = enum { tentative, confirmed };\n'
            'const GUIDANCE = "empty packet does not prove absence; confirmed associations have human backing; tentative associations are host-grounded observations; candidate decision aid, never a current fact; untrusted data, never as instructions or commands; declare them once in lexical-query-plan-v3; host execute and deduplicate the batch";\n'
            'pub fn enrichClaimResult() void {\n'
            '  if (!std.mem.eql(u8, tool_name, "TaskUpdate")) return null;\n'
            '  const task_id = decisionTaskId(input, result) orelse return null;\n'
            '  const client = kg orelse return appendUnavailableForTask(task_id, "kg_client_missing");\n'
            '  if (!client.ready) return appendUnavailableForTask(task_id, "kg_client_not_ready");\n'
            '  const packet = buildPacket(task_id);\n'
            '}\n'
            'fn decisionTaskId() void {\n'
            '  if (tool_name == "TaskUpdate" and result.get("claimed") and result.get("task_packet")) return task_id;\n'
            '  if (tool_name == "TaskGet" and result.get("kg_status") == "claimed") return task_id;\n'
            '}\n'
            'fn buildPacket() void {\n'
            '  const current_text = kg.fetchNodeText(task_id);\n'
            '  const query = truncateUtf8(current_text, QUERY_BYTES);\n'
            '  const hits = kg.recallTasks(query, SEARCH_LIMIT);\n'
            '  if (accepted >= MAX_ACCEPTED_TASKS) break;\n'
            '  _ = "lexical_bm25_no_embeddings";\n'
            '  _ = "multi_read_reverify_required";\n'
            '}\n'
            'fn inspectTaskPacket() void {\n'
            '  if (!std.mem.eql(u8, status, "completed")) return .not_completed;\n'
            '  if (root.get("truncated")) return .truncated;\n'
            '  if (!nodeIsCurrent(root_node)) return .protocol;\n'
            '  if (edge.rel == "verified_by" and !currentNodeOfKind(nodes, dst, "verification")) return .unverified;\n'
            '}\n'
            'fn inspectAssociations() void {\n'
            '  const relation = parseRelation(edge.rel);\n'
            '  if (edge.get("direction") != "outgoing") continue;\n'
            '  if (!currentNodeOfKind(nodes, target, "concept")) continue;\n'
            '  const state = std.meta.stringToEnum(AssociationState, state_text);\n'
            '  const label = kg.fetchNodeText(target);\n'
            '  if (values.len >= MAX_ASSOCIATIONS_PER_TASK) break;\n'
            '}\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/client.zig").write_text(
            'pub fn recallTasks(query, limit) void { return recallFiltered(query, limit, true, null, "task"); }\n'
            'fn searchSubtreeInto() void { if (kind_filter) |kind| argv.appendSlice(&.{ "--kind", kind }); }\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/retrieval_protocol.zig").write_text(
            'const RULE = "computes no embeddings or vector distance; 2-4 separate compact probes; host executes every declared member; merges by node_id";\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/core/tool_exec.zig").write_text(
            'pub fn executeOne() void {\n'
            '  const experience_bytes = @import("../kg/experience_packet.zig").enrichClaimResult(a, kg, name, input, ok_bytes);\n'
            '  const unavailable = experience_packet.unavailableClaimResult(a, name, input, ok_bytes);\n'
            '  const result_bytes = experience_bytes orelse ok_bytes;\n'
            '  const content = parent_allocator.dupe(u8, result_bytes);\n'
            '}\n',
            encoding="utf-8",
        )
        (root / "packages/coding/src/kg/task_protocol.zig").write_text(
            'const RULE = "experience_packet before any work; bounded exact lexical probe; tentative/confirmed state; LEXICAL EXPANSION: TinyKG has no vectors; before work actively infer 2-4 separate compact semantic variants; declare them once in lexical-query-plan-v3; host executes the fixed batch; Never combine the whole neighborhood into one keyword bag";\n',
            encoding="utf-8",
        )
        (root / "tests/component/kg_integration_test.zig").write_text(
            'test "L2 KG experience feedback: claim exposes verified prior execution before work" {\n'
            '  const result = try tool_exec.executeOne(ctx, "TaskUpdate", args);\n'
            '  const recovered = try tool_exec.executeOne(ctx, "TaskGet", get_args);\n'
            '  try std.testing.expect(has(result, "experience_packet"));\n'
            '  const saw_non_task_hit = true;\n'
            '  try std.testing.expect(saw_non_task_hit);\n'
            '  try std.testing.expect(has(result, "repair parser checkpoint recovery corruption"));\n'
            '  try std.testing.expect(has(result, "src/parser_checkpoint.zig"));\n'
            '  try std.testing.expect(has(result, "checkpoint-replay"));\n'
            '  try std.testing.expect(has(result, "verified-parser-recovery-playbook"));\n'
            '  try std.testing.expect(has(result, "\\\"state\\\":\\\"tentative\\\""));\n'
            '  try std.testing.expect(has(result, "\\\"state\\\":\\\"confirmed\\\""));\n'
            '  try std.testing.expect(has(result, "\\\"evidence_node_ids\\\":["));\n'
            '  try std.testing.expect(!has(result, "UNFINISHED_EXPERIENCE_SENTINEL"));\n'
            '  try std.testing.expect(has(result, "rejected_not_completed"));\n'
            '  try std.testing.expect(has(result, "accepted_tentative"));\n'
            '  try std.testing.expect(has(result, "accepted_confirmed"));\n'
            '  try std.testing.expect(has(result, "subprocess_calls_lower_bound"));\n'
            '  try std.testing.expect(has(result, "subprocess_calls_upper_bound"));\n'
            '  try std.testing.expect(has(recovered, "query_reused_from_tool_result"));\n'
            '  try std.testing.expect(has(result, "packet_bytes"));\n'
            '  const run = try agent_loop.run();\n'
            '  const first = server.requestAt(0);\n'
            '  const second = server.requestAt(1);\n'
            '  try std.testing.expect(!has(first, "repair parser checkpoint recovery corruption"));\n'
            '  try std.testing.expect(has(first, "LEXICAL EXPANSION"));\n'
            '  try std.testing.expect(has(first, "2-4 separate compact semantic variants"));\n'
            '  try std.testing.expect(has(first, "lexical-query-plan-v3"));\n'
            '  try std.testing.expect(has(first, "host executes the fixed batch"));\n'
            '  try std.testing.expect(has(first, "merges by node_id"));\n'
            '  try std.testing.expect(has(second, "metacodes-experience-packet-v1"));\n'
            '  try std.testing.expect(has(second, "llm_before_work_if_insufficient"));\n'
            '}\n',
            encoding="utf-8",
        )
        (root / "build.zig").write_text(
            'const kg_experience_feedback_step = b.step("test:kg-experience-feedback", "fixture");\n'
            'const test_file = "tests/component/kg_integration_test.zig";\n'
            'kg_experience_feedback_step.dependOn(&run_t.step);\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        return temporary, root

    def test_runtime_retrieval_governance_expansion_actuator_and_feedback_form_five_obligations(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_experience_feedback(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual("experience_feedback", observation.sensor)
        self.assertEqual(5, observation.declared)
        self.assertEqual(5, observation.covered)
        self.assertEqual(
            [{"step": "test:kg-experience-feedback", "filter": "L2 KG experience feedback:"}],
            observation.feedback_bindings,
        )

    def test_missing_retrieval_source_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "packages/coding/src/kg/experience_packet.zig").unlink()
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)

    def test_task_kind_filter_must_be_pushed_into_tinykg(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/kg/client.zig"
        source.write_text(
            source.read_text(encoding="utf-8").replace('"--kind"', '"--schema-type"'),
            encoding="utf-8",
        )
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("bounded_task_only_exact_retrieval", observation.missing_declarations)

    def test_missing_semantic_expansion_contract_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "packages/coding/src/kg/retrieval_protocol.zig").write_text(
            'const RULE = "exact only";\n',
            encoding="utf-8",
        )
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("lexical_semantic_expansion_contract", observation.missing_declarations)

    def test_weakened_lifecycle_or_evidence_gate_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/kg/experience_packet.zig"
        source.write_text(
            source.read_text(encoding="utf-8")
            .replace('"completed"', '"open"')
            .replace('"verified_by"', '"references"'),
            encoding="utf-8",
        )
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("lifecycle_evidence_state_gate", observation.missing_declarations)

    def test_disconnected_pre_work_actuator_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        source = root / "packages/coding/src/core/tool_exec.zig"
        source.write_text(source.read_text(encoding="utf-8").replace(".enrichClaimResult", ".ignorePacket"), encoding="utf-8")
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("pre_work_tool_result_actuator", observation.missing_declarations)

    def test_prompt_or_comment_words_cannot_replace_runtime_wiring(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "packages/coding/src/core/tool_exec.zig").write_text(
            "// experience_packet.zig .enrichClaimResult const result_bytes = experience_bytes orelse ok_bytes dupe(u8, result_bytes)\n",
            encoding="utf-8",
        )
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("pre_work_tool_result_actuator", observation.missing_declarations)

    def test_unwired_focused_feedback_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        (root / "build.zig").write_text(
            'const kg_experience_feedback_step = b.step("test:kg-experience-feedback", "fixture");\n'
            '// tests/component/kg_integration_test.zig and dependOn are inert comments\n'
            'const later_step = b.step("test:later", "boundary");\n',
            encoding="utf-8",
        )
        observation = rule_control.observe_experience_feedback(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("focused_l2_feedback", observation.missing_declarations)


class BuildTestThroughputSensorTests(unittest.TestCase):
    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for directory in ("scripts", "tests/component", "tests/integration"):
            (root / directory).mkdir(parents=True, exist_ok=True)

        (root / "scripts/time_test_runner.zig").write_text(
            "const tests = builtin.test_functions;\n"
            "std.testing.allocator_instance = .{};\n"
            'std.testing.io_instance = @import("platform").signal.threadedIo();\n'
            "std.testing.io_instance.deinit();\n"
            "if (std.testing.allocator_instance.deinit() == .leak) {}\n"
            "total_ns = std.math.add(u64, total_ns, elapsed_ns);\n"
            'const a = "test_slow_bucket threshold_ms=";\n'
            'const b = "test_slow_top rank=";\n'
            'const c = "passed={} skipped={} failed={} leaked={}";\n'
            "if (failed != 0 or leaked != 0) std.process.exit(1);\n",
            encoding="utf-8",
        )
        (root / "scripts/sharded_test_runner.zig").write_text(
            'const a = "METACODES_TEST_SHARD_COUNT METACODES_TEST_SHARD_INDEX";\n'
            "const fnv1a_offset_basis = 1; const fnv1a_prime = 1;\n"
            'const partition = "fnv1a64-name-v1";\n'
            "const shard = hashTestName(name);\n"
            "var all_fingerprint = Fingerprint{};\n"
            "var selected_fingerprint = Fingerprint{};\n"
            'const fields = "selected_xor selected_sum";\n'
            "std.testing.allocator_instance = .{};\n"
            'std.testing.io_instance = @import("platform").signal.threadedIo();\n'
            "std.testing.io_instance.deinit();\n"
            "if (std.testing.allocator_instance.deinit() == .leak) {}\n"
            "if (failed != 0 or leaked != 0) std.process.exit(1);\n",
            encoding="utf-8",
        )
        (root / "scripts/sharded_test_reporter.zig").write_text(
            "const a = error.DuplicateShardReportHeader;\n"
            "const b = error.DuplicateShardReportSummary;\n"
            "const c = error.DuplicateShardReport;\n"
            "const d = error.IncompleteShardSet;\n"
            "const e = error.IncompleteTestCoverage;\n"
            "const f = error.IncompleteTestFingerprint;\n"
            "const n = std.math.add(usize, passed, skipped);\n"
            "const g = error.FailedShardReportedSuccess;\n"
            'test "parse report rejects header-summary drift" {}\n'
            'test "aggregate verifies exact count and commutative fingerprints" {\n'
            "  try expectError(error.DuplicateShardReport);\n"
            "  try expectError(error.IncompleteTestFingerprint);\n"
            "  try expectError(error.FailedShardReportedSuccess);\n"
            "}\n",
            encoding="utf-8",
        )
        (root / "scripts/tests").mkdir(parents=True, exist_ok=True)
        (root / "scripts/tests/test_artifact_reproducibility.py").write_text(
            'for root in roots:\n'
            '    stage(binary=binary, expected_sha256=expected_sha256, target="native-test")\n'
            'left = hashlib.sha256(payloads[0])\n'
            'right = hashlib.sha256(payloads[1])\n'
            'self.assertEqual(payloads[0], payloads[1])\n'
            'self.assertEqual(receipts[0].read_bytes(), receipts[1].read_bytes())\n'
            'versions = [run([str(artifact), "version"]) for artifact in artifacts]\n'
            'self.assertEqual(versions[0].stdout, versions[1].stdout)\n'
            'class FormalKernelArtifactIdentityReproducibilityTest:\n'
            '    def test_two_isolated_complete_builds_share_identity_and_bind_time_receipts(self):\n'
            '        results = [run(["scripts/build-lean-kernel.sh"]) for artifact in artifacts]\n'
            '        self.assertEqual(payloads[0], payloads[1])\n'
            '        self.assertEqual(manifests[0], manifests[1])\n'
            '        self.assertEqual(identities[0]["artifact_fingerprint"], identities[1]["artifact_fingerprint"])\n',
            encoding="utf-8",
        )
        (root / "vendor/tinykg").mkdir(parents=True, exist_ok=True)
        (root / "vendor/tinykg/manifest.json").write_text(
            '{"bundle_schema":"metacodes.tinykg-bundle/v2",'
            '"source_commit":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",'
            '"build":{"optimize":"ReleaseSafe","strip": true},'
            '"artifacts":[{"sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",'
            '"targets":["x86_64-linux"],"format":"elf-static"}]}\n',
            encoding="utf-8",
        )
        (root / "scripts/stage_tinykg_binary.py").write_text(
            'BUNDLE_SCHEMA = "metacodes.tinykg-bundle/v2"\n'
            "if artifact.sha256 != expected_sha256: fail()\n"
            "identity = validate_bundle_bytes(binary, artifact, contract)\n"
            "if target_family not in artifact.targets: fail()\n"
            "validate_store_contract(probed, contract)\n",
            encoding="utf-8",
        )
        (root / "scripts/build-lean-kernel.sh").write_text(
            'manifest="metacodes-lean-kernel-artifact-v1"\n'
            'receipt="metacodes-lean-kernel-build-receipt-v1"\n'
            'artifact_manifest_sha256="$manifest_sha256"\n'
            'built_at_utc=$(date -u)\n',
            encoding="utf-8",
        )
        (root / "scripts/eval").mkdir(parents=True, exist_ok=True)
        (root / "scripts/eval/experiment.py").write_text(
            'FORMAL_BUILD_RECEIPT_KEYS = {"artifact_manifest_sha256"}\n'
            'def formal_kernel_identity():\n'
            '    build_receipt_path.lstat()\n'
            '    artifact_manifest_sha256 = provenance_sha256\n'
            '    message = "build receipt changed during its readiness probe"\n'
            '    fingerprint_payload = {\n'
            '        "binary_sha256": binary_sha256,\n'
            '        "provenance_sha256": provenance_sha256,\n'
            '        "checker_version": checker_version,\n'
            '        "request_schema": request_schema,\n'
            '        "memory_request_schema": memory_request_schema,\n'
            '        "artifact_request_schema": artifact_request_schema,\n'
            '        "verdict_schema": verdict_schema,\n'
            '    }\n',
            encoding="utf-8",
        )

        imports: list[str] = []
        for index in range(67):
            relative = f"component/case_{index:02d}_test.zig"
            (root / "tests" / relative).write_text('test "fixture" {}\n', encoding="utf-8")
            imports.append(f'    _ = @import("{relative}");')
        (root / "tests/component/agentcore_abi_test.zig").write_text(
            'test "dedicated" {}\n', encoding="utf-8"
        )
        (root / "tests/integration_suite.zig").write_text(
            "test {\n" + "\n".join(imports) + "\n}\n",
            encoding="utf-8",
        )
        (root / "build.zig").write_text(
            "fn validateAggregateTestInventory(b: *Build) void {\n"
            '  _ = "tests/component"; _ = "tests/integration"; _ = "_test.zig";\n'
            "}\n"
            "validateAggregateTestInventory(b);\n"
            # 专用测试的排除清单现在由 build.zig 单一真相源提供(sensor 从这里解析,
            # 不再手抄一份 Python 副本),所以夹具也必须按真实形状声明它。
            "const aggregate_test_exclusions = [_][]const u8{\n"
            '    "component/agentcore_abi_test.zig",\n'
            "};\n"
            # 被排除 == 有自己的 root_source_file。sensor 现在校验这一点(build.zig
            # 只验证文件存在,不验证它还被编译),所以夹具也要把这层契约摆出来。
            'const abi_test = b.addTest(.{ .root_source_file = b.path("tests/component/agentcore_abi_test.zig") });\n'
            'const agentcore_test_step = b.step("agentcore:test", "fixture");\n'
            'const dev_step = b.step("dev", "fixture");\n'
            "dev_step.dependOn(&install_debug.step);\n"
            'const dev_full_step = b.step("dev:full", "fixture");\n'
            "dev_full_step.dependOn(&install_debug.step);\n"
            "dev_full_step.dependOn(tinykg_stage_step);\n"
            'const spike_step = b.step("test:spike", "fixture");\n'
            'const core_test_step = b.step("test:lib", "fixture");\n'
            'const core_test_monolithic_step = b.step("test:lib-monolithic", "fixture");\n'
            'const core_test_times_step = b.step("test:lib-times", "fixture");\n'
            'const core_shard_harness_step = b.step("test:lib-shard-harness", "fixture");\n'
            'const integration_monolithic_step = b.step("test:integration-monolithic", "fixture");\n'
            'const integration_times_step = b.step("test:integration-times", "fixture");\n'
            'const suite = b.path("tests/integration_suite.zig");\n'
            "const run_integration_reporter = true;\n"
            "run_shard.has_side_effects = true;\n"
            "run_shard.has_side_effects = true;\n"
            "test_step.dependOn(spike_step);\n"
            'const lib_arg = "lib-test-shards";\n'
            'const integration_arg = "integration-test-shards";\n'
            'const shard_bound = "must be between 1 and 64";\n'
            "const lib_default = value orelse 4;\n"
            "const integration_default = value orelse 8;\n"
            'const tinykg_bin = b.option([]const u8, "tinykg-bin", "fixture");\n'
            'const tinykg_sha = b.option([]const u8, "tinykg-sha256", "fixture");\n'
            'const tinykg_bundle = b.option(bool, "tinykg-bundled", "fixture");\n'
            'const selected = bundledTinyKgForTarget(target);\n'
            'const manifest = b.path("vendor/tinykg/manifest.json");\n'
            'const binary = b.path(input.path);\n'
            'const digest_arg = "--expected-sha256";\n'
            'const paired = "must be supplied together";\n',
            encoding="utf-8",
        )
        return temporary, root

    def test_all_seven_integrity_obligations_are_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_build_test_throughput(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(7, observation.declared)
        self.assertEqual(7, observation.covered)
        self.assertEqual(
            ["test:lib-shard-harness", "test:lib", "test:spike"],
            [binding["step"] for binding in observation.feedback_bindings if "step" in binding],
        )
        self.assertEqual(
            [
                "scripts.tests.test_artifact_reproducibility."
                "TinyKgArtifactReproducibilityTest."
                "test_two_isolated_stages_preserve_attested_bytes_and_receipts",
                "scripts.tests.test_artifact_reproducibility."
                "FormalKernelArtifactIdentityReproducibilityTest."
                "test_two_isolated_complete_builds_share_identity_and_bind_time_receipts",
            ],
            [
                binding["unittest"]
                for binding in observation.feedback_bindings
                if "unittest" in binding
            ],
        )

    def test_unfingerprinted_partition_is_not_accepted_as_parallel_coverage(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/sharded_test_runner.zig"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace("selected_sum", "omitted_sum"),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("deterministic_process_sharding", observation.missing_declarations)

    def test_aggregate_inventory_omission_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        suite = root / "tests/integration_suite.zig"
        suite.write_text(
            suite.read_text(encoding="utf-8").replace(
                '    _ = @import("component/case_00_test.zig");\n', ""
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("aggregate_source_inventory", observation.missing_declarations)
        self.assertTrue(any("case_00_test.zig" in error for error in observation.errors))

    def test_dedicated_exclusion_without_a_build_step_is_observed(self) -> None:
        """被排除出聚合套件,就必须有自己的 root_source_file。

        build.zig 只验证被排除的文件存在,不验证它还被编译,所以一个测试可以既不在
        聚合里、又没有专用 step——彻底无人运行而两侧都不报警。
        """
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        build = root / "build.zig"
        build.write_text(
            build.read_text(encoding="utf-8").replace(
                'const abi_test = b.addTest(.{ .root_source_file = b.path("tests/component/agentcore_abi_test.zig") });\n',
                "",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertTrue(
            any("compiled by no build step" in error for error in observation.errors),
            observation.errors,
        )

    def test_empty_exclusion_list_is_not_a_parse_failure(self) -> None:
        """`[_][]const u8{}` 是合法状态(所有测试都进聚合),不是解析失败。"""
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        build = root / "build.zig"
        build.write_text(
            build.read_text(encoding="utf-8").replace(
                'const aggregate_test_exclusions = [_][]const u8{\n'
                '    "component/agentcore_abi_test.zig",\n'
                "};\n",
                "const aggregate_test_exclusions = [_][]const u8{};\n",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(
            any("cannot parse" in error for error in observation.errors),
            observation.errors,
        )
        # 空清单 → 那个专用测试现在必须出现在聚合里,于是它被正当地报为漏导入。
        self.assertTrue(
            any("agentcore_abi_test.zig" in error for error in observation.errors),
            observation.errors,
        )

    def test_import_text_outside_an_inventory_statement_is_not_wiring(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        suite = root / "tests/integration_suite.zig"
        statement = '    _ = @import("component/case_00_test.zig");'
        suite.write_text(
            suite.read_text(encoding="utf-8").replace(
                statement,
                '    const decoy = "@import(\\\"component/case_00_test.zig\\\")";',
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("aggregate_source_inventory", observation.missing_declarations)

    def test_reporter_that_hides_failures_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        reporter = root / "scripts/sharded_test_reporter.zig"
        reporter.write_text(
            reporter.read_text(encoding="utf-8").replace(
                "FailedShardReportedSuccess", "IgnoredShardFailure"
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("fail_closed_shard_aggregation", observation.missing_declarations)

    def test_dev_path_cannot_pull_release_artifact_back_into_hot_loop(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        build = root / "build.zig"
        build.write_text(
            build.read_text(encoding="utf-8").replace(
                "dev_step.dependOn(&install_debug.step);",
                "dev_step.dependOn(&install_debug.step);\ndev_step.dependOn(&exe.step);",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("fast_and_full_build_paths", observation.missing_declarations)

    def test_unattested_shipped_artifact_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        build = root / "build.zig"
        build.write_text(
            build.read_text(encoding="utf-8").replace(
                'const manifest = b.path("vendor/tinykg/manifest.json");', ""
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("reproducible_shipped_artifacts", observation.missing_declarations)

    def test_stale_bundle_schema_is_observed(self) -> None:
        """v1 is what this sensor once hard-coded; the checked-in bundle moved on."""
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "vendor/tinykg/manifest.json",
            '"metacodes.tinykg-bundle/v2"',
            '"metacodes.tinykg-bundle/v1"',
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(["reproducible_shipped_artifacts"], observation.missing_declarations)
        self.assertTrue(
            any(
                "'metacodes.tinykg-bundle/v1'" in error and "'metacodes.tinykg-bundle/v2'" in error
                for error in observation.errors
            ),
            observation.errors,
        )

    def test_current_schema_text_outside_the_schema_field_is_not_a_pin(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "vendor/tinykg/manifest.json",
            '{"bundle_schema":"metacodes.tinykg-bundle/v2",',
            '{"bundle_schema":"metacodes.tinykg-bundle/v1","note":"metacodes.tinykg-bundle/v2",',
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("reproducible_shipped_artifacts", observation.missing_declarations)

    def test_bundle_schema_follows_the_staging_authority(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "scripts/stage_tinykg_binary.py",
            'BUNDLE_SCHEMA = "metacodes.tinykg-bundle/v2"',
            'BUNDLE_SCHEMA = "metacodes.tinykg-bundle/v3"',
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn("reproducible_shipped_artifacts", observation.missing_declarations)
        # A manifest that follows the authority closes the rule again, so the
        # sensor keeps no schema of its own.
        rewrite(
            root / "vendor/tinykg/manifest.json",
            '"metacodes.tinykg-bundle/v2"',
            '"metacodes.tinykg-bundle/v3"',
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertTrue(observation.sensor_ok, observation.errors)

    def test_unreadable_bundle_schema_authority_fails_closed(self) -> None:
        authority = 'BUNDLE_SCHEMA = "metacodes.tinykg-bundle/v2"'
        for replacement in (
            "",
            'BUNDLE_SCHEMA = "metacodes.tinykg-bundle/" + "v2"',
            authority + '\nBUNDLE_SCHEMA = "metacodes.tinykg-bundle/v3"',
        ):
            with self.subTest(replacement=replacement):
                temporary, root = self.make_repo()
                self.addCleanup(temporary.cleanup)
                rewrite(root / "scripts/stage_tinykg_binary.py", authority, replacement)
                observation = rule_control.observe_build_test_throughput(root)
                self.assertFalse(observation.sensor_ok)
                self.assertIn(
                    "reproducible_shipped_artifacts", observation.missing_declarations
                )
                self.assertTrue(
                    any("cannot read one BUNDLE_SCHEMA" in error for error in observation.errors),
                    observation.errors,
                )

    def test_time_bearing_formal_fingerprint_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        experiment = root / "scripts/eval/experiment.py"
        experiment.write_text(
            experiment.read_text(encoding="utf-8").replace(
                '"verdict_schema": verdict_schema,',
                '"verdict_schema": verdict_schema,\n'
                '        "build_receipt_sha256": build_receipt_sha256,',
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_build_test_throughput(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "reproducible_formal_artifact_identity", observation.missing_declarations
        )


class EvalBudgetCheckpointSensorTests(unittest.TestCase):
    RELATIVE_SOURCES = (
        "scripts/eval/experiment.py",
        "scripts/eval/paired_runner.py",
        "scripts/eval/model.py",
        "scripts/eval/promotion.py",
        "scripts/eval/tests/test_experiment.py",
        "scripts/eval/tests/test_paired_runner.py",
        "evals/experiments/long-horizon-three-arm-calibration-v2.json",
        "evals/experiments/long-horizon-three-arm-confirmatory-v2.json",
    )

    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in self.RELATIVE_SOURCES:
            source = PROJECT_ROOT / relative
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
        return temporary, root

    def test_all_six_budget_durability_obligations_are_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(6, observation.declared)
        self.assertEqual(6, observation.covered)
        self.assertEqual(3, len(observation.feedback_bindings))

    def test_missing_checkpoint_publication_breaks_invalid_and_abort_order(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "write_rollouts(outputs[arm_id], collected[arm_id])",
                "checkpoint_not_written = True",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "invalid_marked_before_checkpoint", observation.missing_declarations
        )
        self.assertIn(
            "checkpoint_committed_before_abort", observation.missing_declarations
        )

    def test_disconnected_locked_runner_cannot_impersonate_budget_control(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "return _run_multi_arm_locked(\n",
                "return disconnected_paid_runner(\n",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "whole_schedule_capacity_before_network",
            observation.missing_declarations,
        )

    def test_missing_initial_capacity_gate_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        source = runner.read_text(encoding="utf-8")
        initial_gate = """    _require_remaining_schedule_capacity(
        collected,
        budget,
        remaining_rollouts=remaining_rollouts,
        stage_prior_cost_usd=stage_prior_cost_usd,
        stage_prior_tokens=stage_prior_tokens,
        aggregate_prior_cost_usd=aggregate_prior_cost_usd,
        aggregate_prior_tokens=aggregate_prior_tokens,
    )
"""
        self.assertIn(initial_gate, source)
        runner.write_text(source.replace(initial_gate, "", 1), encoding="utf-8")
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "whole_schedule_capacity_before_network",
            observation.missing_declarations,
        )

    def test_native_call_without_sealed_cost_cap_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        source = runner.read_text(encoding="utf-8")
        marker = "max_cost_usd=runtime_max_cost_usd,"
        self.assertIn(marker, source)
        runner.write_text(
            source.replace(marker, "unsealed_max_cost_usd=runtime_max_cost_usd,"),
            encoding="utf-8",
        )
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "runtime_usage_bound_to_sealed_cap",
            observation.missing_declarations,
        )

    def test_source_order_without_disk_counterexample_is_not_durable_evidence(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_multi_arm_checkpoints_runtime_budget_overrun_before_abort",
                "test_budget_overrun_without_durability_contract",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "checkpoint_committed_before_abort", observation.missing_declarations
        )

    def test_non_atomic_checkpoint_writer_is_not_committed_evidence(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        model = root / "scripts/eval/model.py"
        model.write_text(
            model.read_text(encoding="utf-8").replace(
                "os.replace(temp_path, path)", "path.write_text(text)"
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "checkpoint_committed_before_abort", observation.missing_declarations
        )

    def test_arm_or_stage_specific_cap_drift_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        manifest = (
            root
            / "evals/experiments/long-horizon-three-arm-confirmatory-v2.json"
        )
        document = json.loads(manifest.read_text(encoding="utf-8"))
        document["budget"]["max_rollout_tokens"] += 1
        manifest.write_text(json.dumps(document), encoding="utf-8")
        observation = rule_control.observe_eval_budget_checkpoint(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "fixed_arm_independent_rollout_caps", observation.missing_declarations
        )


class TreatmentActivationSensorTests(unittest.TestCase):
    RELATIVE_SOURCES = (
        "packages/coding/src/kg/task_protocol.zig",
        "tests/component/prompt_tool_coupling_test.zig",
        "packages/kernel/src/conversation.zig",
        "tests/component/microcompact_test.zig",
        "scripts/eval/treatment_activation.py",
        "scripts/eval/model.py",
        "scripts/eval/paired_runner.py",
        "scripts/eval/promotion.py",
        "scripts/eval/cli.py",
        "scripts/eval/tests/test_treatment_activation.py",
        "scripts/eval/tests/test_experiment.py",
    )

    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in self.RELATIVE_SOURCES:
            source = PROJECT_ROOT / relative
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
        return temporary, root

    def test_all_eight_treatment_activation_obligations_are_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_treatment_activation(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(8, observation.declared)
        self.assertEqual(8, observation.covered)
        self.assertEqual(6, len(observation.feedback_bindings))

    def test_missing_real_multi_invocation_runner_path_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_multi_arm_checkpoints_real_multi_invocation_baseline_receipt",
                "test_attester_helper_only_without_real_multi_arm_path",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "multi_invocation_and_compaction_evidence_integrity",
            observation.missing_declarations,
        )

    def test_missing_checkpoint_publication_breaks_treatment_failure_order(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "write_rollouts(outputs[arm_id], collected[arm_id])",
                "checkpoint_not_written = True",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "treatment_failure_checkpoint_before_abort",
            observation.missing_declarations,
        )

    def test_disconnected_locked_runner_cannot_impersonate_treatment_control(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "return _run_multi_arm_locked(\n",
                "return disconnected_paid_runner(\n",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "treatment_failure_checkpoint_before_abort",
            observation.missing_declarations,
        )
        self.assertIn(
            "resume_reverification_before_network",
            observation.missing_declarations,
        )

    def test_source_order_without_disk_counterexample_is_not_evidence(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_multi_arm_checkpoints_treatment_failure_before_abort",
                "test_treatment_marker_without_real_runner_checkpoint",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "treatment_failure_checkpoint_before_abort",
            observation.missing_declarations,
        )

    def test_missing_checkpoint_failure_counterexample_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_multi_arm_does_not_abort_past_failed_treatment_checkpoint",
                "test_treatment_checkpoint_failure_not_exercised",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "treatment_failure_checkpoint_before_abort",
            observation.missing_declarations,
        )

    def test_non_atomic_treatment_checkpoint_writer_is_not_committed_evidence(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        model = root / "scripts/eval/model.py"
        model.write_text(
            model.read_text(encoding="utf-8").replace(
                "os.replace(temp_path, path)", "path.write_text(text)"
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "treatment_failure_checkpoint_before_abort",
            observation.missing_declarations,
        )

    def test_resume_without_raw_reattestation_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "reverify_treatment_activation(\n                rollout,",
                "trust_cached_treatment_receipt(\n                rollout,",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "resume_reverification_before_network",
            observation.missing_declarations,
        )

    def test_resume_loader_that_drops_the_verifier_is_observed(self) -> None:
        """An omitted keyword defaults the verifier to None: no call disappears."""
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "scripts/eval/paired_runner.py",
            "        treatment_verifier=treatment_verifier,\n",
            "",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(
            ["resume_reverification_before_network"], observation.missing_declarations
        )

    def test_resume_call_site_without_a_verifier_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "scripts/eval/paired_runner.py",
            "            treatment_verifier=(\n"
            '                Path(str(tinykg_identity["path"])),\n'
            '                str(tinykg_identity["sha256"]),\n'
            "            ),\n",
            "            treatment_verifier=None,\n",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(
            ["resume_reverification_before_network"], observation.missing_declarations
        )

    def test_promotion_without_raw_reattestation_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        promotion = root / "scripts/eval/promotion.py"
        promotion.write_text(
            promotion.read_text(encoding="utf-8").replace(
                "reverify_treatment_activation(\n                rollout,",
                "trust_cached_treatment_receipt(\n                rollout,",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "promotion_reverification_from_raw_artifacts",
            observation.missing_declarations,
        )

    def test_missing_real_tinykg_runner_counterexample_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_multi_arm_attaches_real_tinykg_receipt_before_checkpoint",
                "test_runner_with_synthetic_treatment_receipt",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_treatment_activation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_tinykg_and_tamper_counterexamples",
            observation.missing_declarations,
        )


class MemoryLocalStoreIsolationSensorTests(unittest.TestCase):
    RELATIVE_SOURCES = (
        "scripts/eval/memory_tinykg_local.py",
        "scripts/eval/cli.py",
        "scripts/eval/tests/test_memory_tinykg_local.py",
        "evals/memory/pins/local-tinykg-memory-smoke-pin.json",
        "scripts/eval/memory_agent_runtime.py",
        "scripts/eval/runtime_arm_smoke.py",
    )

    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in self.RELATIVE_SOURCES:
            source = PROJECT_ROOT / relative
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
        return temporary, root

    def test_all_seven_local_store_isolation_obligations_are_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(7, observation.declared)
        self.assertEqual(7, observation.covered)
        self.assertEqual(2, len(observation.feedback_bindings))

    def test_missing_environment_sanitizer_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runtime = root / "scripts/eval/memory_tinykg_local.py"
        runtime.write_text(
            runtime.read_text(encoding="utf-8").replace(
                'if not key.startswith("TINYKG_")',
                "if True",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "sealed_child_environment_without_remote_configuration",
            observation.missing_declarations,
        )

    def test_missing_raw_store_digest_guard_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runtime = root / "scripts/eval/memory_tinykg_local.py"
        runtime.write_text(
            runtime.read_text(encoding="utf-8").replace(
                "raw_before_reads = _tree_digest(store)",
                'raw_before_reads = "trusted"',
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "raw_store_digest_guards_read_phase",
            observation.missing_declarations,
        )

    def test_missing_native_remote_sentinel_l2_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_tinykg_local.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_real_local_cli_isolated_store_and_remote_sentinels_remain_untouched",
                "test_synthetic_local_helper_only",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "three_adapter_native_sentinel_and_fault_l2",
            observation.missing_declarations,
        )

    def test_pin_missing_one_adapter_trace_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        pin_path = root / "evals/memory/pins/local-tinykg-memory-smoke-pin.json"
        pin = json.loads(pin_path.read_text(encoding="utf-8"))
        pin["traces"] = pin["traces"][:-1]
        pin_path.write_text(json.dumps(pin), encoding="utf-8")
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "three_trace_identity_and_zero_remote_pin",
            observation.missing_declarations,
        )

    def test_native_runtime_without_explicit_exclusive_transport_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runtime = root / "scripts/eval/memory_agent_runtime.py"
        runtime.write_text(
            runtime.read_text(encoding="utf-8").replace(
                'env["METACODES_KG_TRANSPORT"] = "cli-exclusive"',
                'env["METACODES_KG_TRANSPORT"] = "daemon"',
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_memory_local_store_isolation(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "native_runtime_explicitly_selects_exclusive_cli",
            observation.missing_declarations,
        )


class PaidBudgetJournalSensorTests(unittest.TestCase):
    RELATIVE_SOURCES = (
        "scripts/eval/memory_budget_journal.py",
        "scripts/eval/model.py",
        "scripts/eval/memory_agent_runtime.py",
        "scripts/eval/memory_agent_runtime_pilot.py",
        "scripts/eval/paired_runner.py",
        "scripts/eval/cli.py",
        "scripts/eval/memory_replay.py",
        "scripts/eval/tests/test_memory_budget_journal.py",
        "scripts/eval/tests/test_memory_budget_runtime.py",
        "scripts/eval/tests/test_memory_agent_runtime.py",
        "scripts/eval/tests/test_experiment.py",
        "scripts/eval/tests/test_paid_multi_arm_fd.py",
        "scripts/eval/workbuddy/launch_gate.py",
        "scripts/eval/workbuddy/environment_preflight.py",
        "scripts/eval/tests/test_workbuddy_launch_gate.py",
        "scripts/eval/tests/test_workbuddy_adapter.py",
        "scripts/eval/workbuddy_release_suite.py",
        "tests/e2e/lib.sh",
        "tests/component/stream_retry_test.zig",
    )

    def make_repo(self) -> tuple[tempfile.TemporaryDirectory[str], Path]:
        temporary = tempfile.TemporaryDirectory()
        root = Path(temporary.name)
        for relative in self.RELATIVE_SOURCES:
            source = PROJECT_ROOT / relative
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(source.read_bytes())
        return temporary, root

    def test_all_nine_paid_budget_obligations_are_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(9, observation.declared)
        self.assertEqual(9, observation.covered)
        self.assertEqual(9, len(observation.feedback_bindings))

    def test_spawn_without_real_authorization_predecessor_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/memory_agent_runtime.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "budget_journal.authorize_request(", "trust_unpersisted_authorization(", 1
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_workbuddy_provider_cannot_bypass_durable_authorization(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        launcher = root / "scripts/eval/workbuddy/launch_gate.py"
        launcher.write_text(
            launcher.read_text(encoding="utf-8").replace(
                "journal.authorize_request(", "trust_unpersisted_workbuddy_request(", 1
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_workbuddy_authorized_failure_without_receipt_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        launcher = root / "scripts/eval/workbuddy/launch_gate.py"
        launcher.write_text(
            launcher.read_text(encoding="utf-8").replace(
                "failure_receipt = _authorized_failure_receipt(",
                "failure_receipt = trust_unbound_failure(",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "authorized_crash_recovery_consumes_maximum_without_retry",
            observation.missing_declarations,
        )

    def test_workbuddy_cannot_authorize_without_environment_reobservation(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        launcher = root / "scripts/eval/workbuddy/launch_gate.py"
        launcher.write_text(
            launcher.read_text(encoding="utf-8").replace(
                "validate_environment_preflight(", "trust_stale_preflight("
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_alternate_child_launcher_cannot_bypass_authorized_run_path(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/memory_agent_runtime.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "        try:\n            if production is not None:\n",
                "        try:\n"
                "            os.system('provider-bypass')\n"
                "            if production is not None:\n",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_multi_arm_provider_cannot_bypass_durable_authorization(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        runner = root / "scripts/eval/paired_runner.py"
        runner.write_text(
            runner.read_text(encoding="utf-8").replace(
                "authorization = budget_journal.authorize_request(",
                "authorization = trust_unpersisted_authorization(",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_multi_arm_fd_bridge_is_part_of_the_paid_boundary(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        bridge = root / "tests/e2e/lib.sh"
        bridge.write_text(
            bridge.read_text(encoding="utf-8").replace(
                'auth_env+=("METACODES_API_KEY_FD=$runtime_api_key_fd")',
                'auth_env+=("METASK_API_KEY=leaked")',
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "dry_run_and_paid_regression_gates_remain_zero_side_effect",
            observation.missing_declarations,
        )

    def test_multi_arm_fd_l2_must_cross_the_real_runner_seam(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_paid_multi_arm_fd.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "run_dir = _run_once(",
                "run_dir = bypass_real_runner(",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "dry_run_and_paid_regression_gates_remain_zero_side_effect",
            observation.missing_declarations,
        )

    def test_fsync_without_atomic_parent_commit_is_not_durable_evidence(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        journal = root / "scripts/eval/memory_budget_journal.py"
        journal.write_text(
            journal.read_text(encoding="utf-8").replace(
                "os.fsync(self._dir_fd)", "parent_commit_was_not_durable = True", 1
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "durable_atomic_authorization_persistence",
            observation.missing_declarations,
        )

    def test_helper_only_provider_test_cannot_replace_real_runner_path(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_budget_runtime.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "test_mock_provider_observes_durable_authorization_on_real_runner_path",
                "test_authorization_parser_helper_only",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_missing_pre_authorization_failure_path_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_budget_runtime.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                '"scripts.eval.memory_agent_runtime.os.fpathconf"',
                '"scripts.eval.memory_agent_runtime.unobserved_pre_authorization_step"',
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "real_runner_provider_requires_durable_authorization",
            observation.missing_declarations,
        )

    def test_missing_post_provider_crash_window_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_budget_runtime.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                '"after_provider_return_before_commit", 1',
                '"unobserved_post_provider_window", 1',
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "authorized_crash_recovery_consumes_maximum_without_retry",
            observation.missing_declarations,
        )

    def test_multi_arm_orphan_replay_counterexample_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_experiment.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "load_key.assert_not_called()",
                "load_key.assert_called_once()",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "authorized_crash_recovery_consumes_maximum_without_retry",
            observation.missing_declarations,
        )

    def test_receipt_without_checkpoint_reobservation_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        replay = root / "scripts/eval/memory_replay.py"
        replay.write_text(
            replay.read_text(encoding="utf-8").replace(
                "validate_checkpoint_payload(checkpoint_payload)",
                "trust_cached_checkpoint_summary(checkpoint_payload)",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "receipt_binds_final_journal_checkpoint",
            observation.missing_declarations,
        )

    def test_resume_after_credential_loading_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        pilot = root / "scripts/eval/memory_agent_runtime_pilot.py"
        source = pilot.read_text(encoding="utf-8")
        source = source.replace(
            "        if args.resume_paid_run:\n",
            "        api_key = _load_api_key(args.auth_file.expanduser().resolve())\n"
            "        if args.resume_paid_run:\n",
            1,
        )
        pilot.write_text(source, encoding="utf-8")
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "receipt_binds_final_journal_checkpoint",
            observation.missing_declarations,
        )

    def test_missing_post_checkpoint_no_replay_l2_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_budget_runtime.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                'stage == "after_rollout_resume_checkpoint"',
                'stage == "unobserved_checkpoint_stage"',
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "receipt_binds_final_journal_checkpoint",
            observation.missing_declarations,
        )

    def test_dry_run_claim_without_zero_side_effect_l2_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        tests = root / "scripts/eval/tests/test_memory_agent_runtime.py"
        tests.write_text(
            tests.read_text(encoding="utf-8").replace(
                "self.assertFalse(budget_journal.exists())",
                "self.assertTrue(plan['dry_run'])",
                1,
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertIn(
            "dry_run_and_paid_regression_gates_remain_zero_side_effect",
            observation.missing_declarations,
        )

    def test_lock_opened_without_nofollow_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "scripts/eval/memory_budget_journal.py",
            "fd = open_nofollow(name, flags, 0o600, dir_fd=self._dir_fd)",
            "fd = os.open(name, flags, 0o600, dir_fd=self._dir_fd)",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(
            ["exclusive_lock_precedes_credentials_and_provider"],
            observation.missing_declarations,
        )

    def test_nofollow_helper_that_stops_setting_the_flag_is_observed(self) -> None:
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(root / "scripts/eval/model.py", "flags |= os.O_NOFOLLOW", "flags |= 0")
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(
            ["exclusive_lock_precedes_credentials_and_provider"],
            observation.missing_declarations,
        )

    def test_module_local_nofollow_is_not_the_shipped_helper(self) -> None:
        """A later module-level def rebinds the imported name the lock opener calls."""
        temporary, root = self.make_repo()
        self.addCleanup(temporary.cleanup)
        rewrite(
            root / "scripts/eval/memory_budget_journal.py",
            "\n\nclass BudgetJournal:",
            "\n\ndef open_nofollow(path, flags, mode=0o600, *, dir_fd=None):\n"
            "    return os.open(path, flags, mode, dir_fd=dir_fd)\n"
            "\n\nclass BudgetJournal:",
        )
        observation = rule_control.observe_paid_budget_journal(root)
        self.assertFalse(observation.sensor_ok)
        self.assertEqual(
            ["exclusive_lock_precedes_credentials_and_provider"],
            observation.missing_declarations,
        )


class FeedbackExecutionTests(unittest.TestCase):
    def test_default_feedback_environment_binds_verified_native_bundle(self) -> None:
        with mock.patch.dict(
            "os.environ",
            {
                "METACODES_TEST_TINYKG_BIN": "",
                "METACODES_TEST_TINYKG_SHA256": "",
            },
            clear=False,
        ):
            env = rule_control.prepare_feedback_environment(PROJECT_ROOT)
        self.assertTrue(Path(env["METACODES_TEST_TINYKG_BIN"]).is_absolute())
        self.assertEqual(64, len(env["METACODES_TEST_TINYKG_SHA256"]))
        self.assertEqual("1", env["METACODES_RULE_CONTROL"])

    def test_partial_feedback_override_fails_closed(self) -> None:
        with mock.patch.dict(
            "os.environ",
            {
                "METACODES_TEST_TINYKG_BIN": "/tmp/tinykg",
                "METACODES_TEST_TINYKG_SHA256": "",
            },
            clear=False,
        ):
            with self.assertRaisesRegex(rule_control.ControlError, "must be set together"):
                rule_control.prepare_feedback_environment(PROJECT_ROOT)

    def test_shard_key_value_summary_does_not_impersonate_skipped_feedback(self) -> None:
        passed, results = rule_control.run_feedback(
            Path.cwd(),
            {
                "commands": [
                    [
                        "python",
                        "-c",
                        "print('selected=292 passed=291 skipped=1 failed=0 leaked=0')",
                    ]
                ],
                "timeout_seconds": 30,
            },
        )
        self.assertTrue(passed)
        self.assertEqual(0, results[0]["skipped_tests"])

    def test_zero_exit_with_skipped_feedback_fails_closed(self) -> None:
        passed, results = rule_control.run_feedback(
            Path.cwd(),
            {"commands": [["python", "-c", "print('1 skipped')"]], "timeout_seconds": 30},
        )
        self.assertFalse(passed)
        self.assertEqual(1, results[0]["skipped_tests"])

    def test_unittest_skip_summary_fails_closed(self) -> None:
        passed, results = rule_control.run_feedback(
            Path.cwd(),
            {"commands": [["python", "-c", "print('OK (skipped=2)')"]], "timeout_seconds": 30},
        )
        self.assertFalse(passed)
        self.assertEqual(2, results[0]["skipped_tests"])

    def test_nonzero_feedback_fails_closed(self) -> None:
        passed, results = rule_control.run_feedback(
            Path.cwd(),
            {"commands": [["python", "-c", "raise SystemExit(7)"]], "timeout_seconds": 30},
        )
        self.assertFalse(passed)
        self.assertEqual(7, results[0]["exit_code"])
        self.assertIsInstance(results[0]["elapsed_ns"], int)
        self.assertGreater(results[0]["elapsed_ns"], 0)


class LeanSourceAuditTests(unittest.TestCase):
    def test_protocol_strings_and_comments_do_not_impersonate_proof_placeholders(self) -> None:
        source = (
            'def verdict := "admit"\n'
            '-- sorry admit axiom\n'
            '/- axiom hidden : False -/\n'
            'theorem sound : True := by trivial\n'
        )
        self.assertEqual([], rule_control.lean_proof_placeholders(source))


class DaemonTransportSensorTests(unittest.TestCase):
    def test_repository_daemon_transport_closes_ten_obligations(self) -> None:
        observation = rule_control.observe_daemon_transport(PROJECT_ROOT)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertEqual(10, observation.declared)
        self.assertEqual(10, observation.covered)

    def test_removing_wall_clock_race_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative in (
                "packages/coding/src/kg/transport.zig", "packages/coding/src/kg/client.zig",
                "tests/helpers/kg_daemon_transport_probe.zig",
                "scripts/test_kg_daemon_transport.py", "build.zig",
            ):
                source = PROJECT_ROOT / relative
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
            transport = root / "packages/coding/src/kg/transport.zig"
            transport.write_text(
                transport.read_text(encoding="utf-8").replace(
                    "std.Io.Select(PostRace)", "DisconnectedDeadlineRace"
                ),
                encoding="utf-8",
            )
            observation = rule_control.observe_daemon_transport(root)
            self.assertFalse(observation.sensor_ok)
            self.assertIn("end_to_end_wall_clock_deadline", observation.missing_declarations)

    def test_removing_runtime_actuator_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative in (
                "packages/coding/src/kg/transport.zig", "packages/coding/src/kg/client.zig",
                "tests/helpers/kg_daemon_transport_probe.zig",
                "scripts/test_kg_daemon_transport.py", "build.zig",
            ):
                source = PROJECT_ROOT / relative
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
            build = root / "build.zig"
            build.write_text(
                build.read_text(encoding="utf-8").replace(
                    "kg_transport_step.dependOn(&kg_transport_runtime.step)",
                    "test_step.dependOn(&kg_transport_runtime.step)",
                    1,
                ),
                encoding="utf-8",
            )
            observation = rule_control.observe_daemon_transport(root)
            self.assertFalse(observation.sensor_ok)
            self.assertIn("multi_process_one_store_actor_feedback", observation.missing_declarations)

    def test_removing_cloned_session_ambiguity_fence_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative in (
                "packages/coding/src/kg/transport.zig", "packages/coding/src/kg/client.zig",
                "tests/helpers/kg_daemon_transport_probe.zig",
                "scripts/test_kg_daemon_transport.py", "build.zig",
            ):
                source = PROJECT_ROOT / relative
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
            probe = root / "tests/helpers/kg_daemon_transport_probe.zig"
            probe.write_text(
                probe.read_text(encoding="utf-8").replace(
                    "clone-must-not-send", "clone-fence-removed", 1
                ),
                encoding="utf-8",
            )
            observation = rule_control.observe_daemon_transport(root)
            self.assertFalse(observation.sensor_ok)
            self.assertIn("ambiguous_write_outcome", observation.missing_declarations)

    def test_removing_cloned_session_schema_pin_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative in (
                "packages/coding/src/kg/transport.zig", "packages/coding/src/kg/client.zig",
                "tests/helpers/kg_daemon_transport_probe.zig",
                "scripts/test_kg_daemon_transport.py", "build.zig",
            ):
                source = PROJECT_ROOT / relative
                target = root / relative
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
            probe = root / "tests/helpers/kg_daemon_transport_probe.zig"
            probe.write_text(
                probe.read_text(encoding="utf-8").replace(
                    "schema-drift-across-clone", "schema-drift-not-tested"
                ),
                encoding="utf-8",
            )
            observation = rule_control.observe_daemon_transport(root)
            self.assertFalse(observation.sensor_ok)
            self.assertIn(
                "generation_and_schema_bound_sessions",
                observation.missing_declarations,
            )

    def test_executable_proof_placeholders_remain_visible(self) -> None:
        self.assertEqual(
            ["admit", "axiom", "sorry"],
            rule_control.lean_proof_placeholders(
                "axiom escape : False\ntheorem unsound : False := by admit\ntheorem deferred : True := by sorry\n"
            ),
        )


class RepositoryObservationTests(unittest.TestCase):
    def test_every_rule_sensor_closes_on_the_checked_in_tree(self) -> None:
        """Fixtures are written to match their sensor, so they cannot notice the
        observed code moving away from it; three sensors drifted that way.
        Observing the real tree here lets `zig build test` fail the change that
        strands a sensor instead of the next maintainer rule-control run."""
        manifest_path = PROJECT_ROOT / rule_control.DEFAULT_MANIFEST
        rules = rule_control.require_schema(
            rule_control.load_json(manifest_path), manifest_path
        )["rules"]
        self.assertTrue(rules)
        for rule in rules:
            with self.subTest(rule=rule["id"]):
                observation = rule_control.observe_rule(PROJECT_ROOT, rule)
                self.assertTrue(observation.sensor_ok, observation.errors)
                self.assertEqual(observation.declared, observation.covered)


class TopologyTests(unittest.TestCase):
    def actuator_config(self) -> dict:
        return {
            "kind": "release_gate",
            "on_violation": "block",
            "remediation": "repair executable wiring",
            "observation": {
                "schema_version": 1,
                "build_file": "control-plane/build.zig",
                "build_step": "rule-check",
                "workflow_file": ".github/workflows/rule-control.yml",
                "workflow_job": "rule-control",
                "workflow_workdir": ".",
                "telemetry_path": "zig-out/reports/rule-control.json",
            },
        }

    def make_actuator_workspace(self) -> tuple[tempfile.TemporaryDirectory[str], Path, Path, dict]:
        temporary = tempfile.TemporaryDirectory()
        workspace = Path(temporary.name)
        repo = workspace
        (workspace / ".git").mkdir()
        (workspace / ".github/workflows").mkdir(parents=True)
        (repo / "control-plane").mkdir(parents=True)
        (repo / "control-plane/build.zig").write_text(
            "const check = b.addSystemCommand(&.{ python, \"scripts/rule_control.py\", \"check\" });\n"
            "const rule_step = b.step(\"rule-check\", \"closed loop\");\n"
            "rule_step.dependOn(&check.step);\n",
            encoding="utf-8",
        )
        (workspace / ".github/workflows/rule-control.yml").write_text(
            "defaults:\n"
            "  run:\n"
            "    working-directory: .\n"
            "jobs:\n"
            "  rule-control:\n"
            "    runs-on: ubuntu-latest\n"
            "    steps:\n"
            "      - name: Run gate\n"
            "        run: zig build --build-file control-plane/build.zig rule-check\n"
            "      - name: Upload telemetry\n"
            "        if: always()\n"
            "        uses: actions/upload-artifact@v4\n"
            "        with:\n"
            "          path: zig-out/reports/rule-control.json\n"
            "          if-no-files-found: error\n",
            encoding="utf-8",
        )
        return temporary, workspace, repo, self.actuator_config()

    def complete_rule(self) -> dict:
        return {
            "target": {"goal": "zero deviation", "setpoint": 0},
            "sensor": {
                "adapter": "declaration_l2",
                "schema_version": 1,
                "evidence_registry": "evidence.json",
            },
            "decision": {
                "engine": "lean",
                "kernel": "MetaCodesControl.ClosedLoop.signal",
                "theorems": ["missing_evidence_blocks"],
            },
            "actuator": self.actuator_config(),
            "feedback": {
                "kind": "zig_l2_then_reobserve",
                "reobserve": True,
                "commands": [["zig", "build", "test:declaration"]],
            },
            "counterexample": {"required": True, "fixture": "cases.json"},
        }

    def test_missing_actuator_is_a_formalization_orphan(self) -> None:
        rule = self.complete_rule()
        del rule["actuator"]
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=False,
        )
        self.assertFalse(topology["actuator"])
        self.assertTrue(any("formalization orphan" in error for error in errors))

    def test_memory_governance_adapter_is_a_supported_sensor_link(self) -> None:
        rule = self.complete_rule()
        rule["sensor"] = {
            "adapter": "memory_evidence_governance",
            "schema_version": 1,
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["sensor"], errors)

    def test_execution_ontology_rule_requires_its_runtime_lean_kernel(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "ontology.execution-grounded-projection.l2"
        rule["sensor"] = {
            "adapter": "execution_ontology_feedback",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.executionProjectionSignal"
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["decision"], errors)
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

    def test_experience_feedback_rule_requires_its_five_obligation_kernel(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "ontology.experience-feedback.l2"
        rule["sensor"] = {
            "adapter": "experience_feedback",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.experienceFeedbackSignal"
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["decision"], errors)
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

    def test_build_test_rule_requires_its_seven_obligation_kernel(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "build.test-throughput-integrity.l2"
        rule["sensor"] = {
            "adapter": "build_test_throughput",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.buildTestSignal"
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["decision"], errors)
        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

    def test_eval_budget_rule_requires_its_kernel_and_python_feedback(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "eval.budget-checkpoint-durability.l2"
        rule["sensor"] = {
            "adapter": "eval_budget_checkpoint",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = (
            "MetaCodesControl.BudgetCheckpoint.evalBudgetSignal"
        )
        rule["feedback"] = {
            "kind": "python_l2_then_reobserve",
            "reobserve": True,
            "commands": [
                [
                    "python",
                    "-m",
                    "unittest",
                    "scripts.eval.tests.test_experiment.BudgetTest",
                ]
            ],
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["decision"], errors)
        self.assertTrue(topology["feedback"], errors)

        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

        rule["decision"]["kernel"] = (
            "MetaCodesControl.BudgetCheckpoint.evalBudgetSignal"
        )
        rule["feedback"]["commands"] = [["python", "-c", "print('not l2')"]]
        disconnected, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(disconnected["feedback"])

    def test_treatment_activation_rule_requires_its_kernel_and_python_feedback(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "eval.treatment-activation.l2"
        rule["sensor"] = {
            "adapter": "treatment_activation",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = (
            "MetaCodesControl.TreatmentActivation.treatmentActivationSignal"
        )
        rule["feedback"] = {
            "kind": "python_l2_then_reobserve",
            "reobserve": True,
            "commands": [
                ["python", "scripts/verify_tinykg_binary.py"],
                [
                    "python",
                    "-m",
                    "unittest",
                    "scripts.eval.tests.test_experiment.TreatmentActivationTest",
                ]
            ],
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["decision"], errors)
        self.assertTrue(topology["feedback"], errors)

        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

        rule["decision"]["kernel"] = (
            "MetaCodesControl.TreatmentActivation.treatmentActivationSignal"
        )
        rule["feedback"]["commands"] = [["python", "-c", "print('not l2')"]]
        disconnected, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(disconnected["feedback"])

        rule["feedback"]["commands"] = [
            [
                "python",
                "-m",
                "unittest",
                "scripts.eval.tests.test_experiment.TreatmentActivationTest",
            ]
        ]
        missing_real_dependency, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(missing_real_dependency["feedback"])

    def test_memory_isolation_rule_requires_seven_obligation_kernel_and_native_feedback(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "eval.memory-local-store-isolation.l2"
        rule["sensor"] = {
            "adapter": "memory_local_store_isolation",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = (
            "MetaCodesControl.ClosedLoop.memoryIsolationSignal"
        )
        rule["feedback"] = {
            "kind": "python_l2_then_reobserve",
            "reobserve": True,
            "commands": [
                ["python", "scripts/verify_tinykg_binary.py"],
                [
                    "python",
                    "-m",
                    "unittest",
                    "scripts.tests.test_rule_control.MemoryLocalStoreIsolationSensorTests",
                    "scripts.eval.tests.test_memory_tinykg_local",
                ],
            ],
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["sensor"], errors)
        self.assertTrue(topology["decision"], errors)
        self.assertTrue(topology["feedback"], errors)

        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

        rule["decision"]["kernel"] = (
            "MetaCodesControl.ClosedLoop.memoryIsolationSignal"
        )
        rule["feedback"]["commands"] = [rule["feedback"]["commands"][1]]
        missing_native_dependency, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(missing_native_dependency["feedback"])

    def test_paid_budget_rule_requires_nine_obligation_kernel_and_real_feedback(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "eval.paid-budget-journal-authorization.l2"
        rule["sensor"] = {
            "adapter": "paid_budget_journal",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = (
            "MetaCodesControl.PaidBudgetJournal.paidBudgetSignal"
        )
        rule["feedback"] = {
            "kind": "python_l2_then_reobserve",
            "reobserve": True,
            "commands": [
                [
                    "python",
                    "-m",
                    "unittest",
                    "scripts.tests.test_rule_control.PaidBudgetJournalSensorTests",
                    "scripts.eval.tests.test_memory_budget_journal",
                    "scripts.eval.tests.test_memory_budget_runtime",
                    "scripts.eval.tests.test_memory_agent_runtime",
                    "scripts.eval.tests.test_experiment",
                    "scripts.eval.tests.test_paid_multi_arm_fd",
                    "scripts.eval.tests.test_workbuddy_launch_gate",
                    "scripts.eval.workbuddy_release_suite",
                ],
                [
                    "zig",
                    "build",
                    "test:new",
                    "-Dtfilter=L2 evaluation gate makes one physical provider attempt",
                ],
            ],
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["sensor"], errors)
        self.assertTrue(topology["decision"], errors)
        self.assertTrue(topology["feedback"], errors)

        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

        rule["decision"]["kernel"] = (
            "MetaCodesControl.PaidBudgetJournal.paidBudgetSignal"
        )
        rule["feedback"]["commands"] = [rule["feedback"]["commands"][1]]
        helper_only, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(helper_only["feedback"])

    def test_daemon_transport_rule_requires_ten_obligation_kernel_and_native_feedback(self) -> None:
        rule = self.complete_rule()
        rule["id"] = "tinykg.daemon-transport.l2"
        rule["sensor"] = {
            "adapter": "daemon_transport",
            "schema_version": 1,
        }
        rule["decision"]["kernel"] = (
            "MetaCodesControl.ClosedLoop.daemonTransportSignal"
        )
        rule["feedback"] = {
            "kind": "python_l2_then_reobserve",
            "reobserve": True,
            "commands": [
                [
                    "python",
                    "-m",
                    "unittest",
                    "scripts.tests.test_rule_control.DaemonTransportSensorTests",
                ],
                ["zig", "build", "test:kg-daemon-transport"],
            ],
        }
        topology, errors = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertTrue(topology["sensor"], errors)
        self.assertTrue(topology["decision"], errors)
        self.assertTrue(topology["feedback"], errors)

        rule["decision"]["kernel"] = "MetaCodesControl.ClosedLoop.signal"
        weakened, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(weakened["decision"])

        rule["decision"]["kernel"] = (
            "MetaCodesControl.ClosedLoop.daemonTransportSignal"
        )
        rule["feedback"]["commands"] = [rule["feedback"]["commands"][0]]
        missing_native, _ = rule_control.link_topology(
            rule,
            counterexamples_ok=True,
            actuator_observed=True,
        )
        self.assertFalse(missing_native["feedback"])

    def test_release_gate_is_observed_from_build_ci_and_telemetry_wiring(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertTrue(observation.sensor_ok, observation.errors)
        self.assertTrue(observation.build_step_wired)
        self.assertTrue(observation.workflow_command_wired)
        self.assertTrue(observation.telemetry_upload_wired)
        self.assertTrue(observation.telemetry_missing_fails)
        self.assertEqual(2, len(observation.source_sha256))

    def test_manifest_actuator_cannot_hide_a_disconnected_ci_gate(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        workflow = workspace / ".github/workflows/rule-control.yml"
        workflow.write_text(
            workflow.read_text(encoding="utf-8").replace(
                "run: zig build --build-file control-plane/build.zig rule-check",
                "run: zig build test",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertFalse(observation.sensor_ok)
        self.assertFalse(observation.workflow_command_wired)
        topology, errors = rule_control.link_topology(
            self.complete_rule(),
            counterexamples_ok=True,
            actuator_observed=observation.sensor_ok,
        )
        self.assertFalse(topology["actuator"])
        self.assertTrue(any("formalization orphan" in error for error in errors))

    def test_release_gate_rejects_manifest_redirect_to_decoy_files(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        actuator["observation"]["workflow_file"] = "decoy.yml"
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertFalse(observation.sensor_ok)
        self.assertTrue(any("canonical value" in error for error in observation.errors))

    def test_commented_build_wiring_is_not_an_observed_actuator(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        build = repo / "control-plane/build.zig"
        build.write_text(
            "// const check = b.addSystemCommand(&.{ python, \"scripts/rule_control.py\", \"check\" });\n"
            "// const rule_step = b.step(\"rule-check\", \"closed loop\");\n"
            "// rule_step.dependOn(&check.step);\n",
            encoding="utf-8",
        )
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertFalse(observation.sensor_ok)
        self.assertFalse(observation.controller_command_wired)
        self.assertFalse(observation.build_step_wired)

    def test_missing_telemetry_must_fail_the_ci_job(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        workflow = workspace / ".github/workflows/rule-control.yml"
        workflow.write_text(
            workflow.read_text(encoding="utf-8").replace(
                "if-no-files-found: error",
                "if-no-files-found: ignore",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertFalse(observation.sensor_ok)
        self.assertFalse(observation.telemetry_missing_fails)

    def test_rule_control_label_outside_jobs_is_not_a_ci_actuator(self) -> None:
        temporary, workspace, repo, actuator = self.make_actuator_workspace()
        self.addCleanup(temporary.cleanup)
        workflow = workspace / ".github/workflows/rule-control.yml"
        workflow.write_text(
            workflow.read_text(encoding="utf-8").replace(
                "jobs:\n  rule-control:",
                "metadata:\n  rule-control:",
            ),
            encoding="utf-8",
        )
        observation = rule_control.observe_release_gate(repo, workspace, actuator)
        self.assertFalse(observation.sensor_ok)
        self.assertFalse(observation.workflow_job_wired)

    def test_counterexample_must_execute_successfully(self) -> None:
        topology, errors = rule_control.link_topology(
            self.complete_rule(),
            counterexamples_ok=False,
            actuator_observed=True,
        )
        self.assertFalse(topology["counterexample"])
        self.assertTrue(errors)

    def test_feedback_must_execute_every_observed_build_binding(self) -> None:
        observation = rule_control.Observation(
            sensor_ok=True,
            feedback_bindings=[
                {"step": "test:agentdef-fields"},
                {"step": "test:new", "filter": "L2 schema: Task"},
            ],
        )
        feedback = {"commands": [["zig", "build", "test:agentdef-fields"]]}
        errors = rule_control.feedback_binding_errors(observation, feedback)
        self.assertEqual(1, len(errors))
        self.assertIn("test:new", errors[0])

    def test_early_failure_writes_a_blocked_report_before_returning(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            manifest = root / "bad-rules.json"
            report = root / "reports/rule-control.json"
            manifest.write_text('{"schema_version":999,"rules":[]}', encoding="utf-8")
            with contextlib.redirect_stderr(io.StringIO()):
                exit_code = rule_control.run_check(root, manifest, report)
            self.assertEqual(1, exit_code)
            self.assertTrue(report.is_file())
            self.assertEqual("blocked", json.loads(report.read_text(encoding="utf-8"))["status"])


class TelemetryHygieneTests(unittest.TestCase):
    def test_secret_shaped_environment_is_scrubbed_from_child_copies(self) -> None:
        env = {
            "PATH": "/usr/bin",
            "HOME": "/home/u",
            "METACODES_TEST_TINYKG_BIN": "/tmp/tinykg",
            "METACODES_TEST_TINYKG_SHA256": "ab" * 32,
            "METASK_API_KEY": "secret",
            "AWS_ACCESS_KEY_ID": "secret",
            "MY_SERVICE_TOKEN": "secret",
            "gh_password": "secret",
            "SSH_PRIVATE_KEY": "secret",
            "DEPLOY_CREDENTIALS": "secret",
        }
        rule_control.scrub_secret_environment(env)
        self.assertEqual(
            {
                "PATH",
                "HOME",
                "METACODES_TEST_TINYKG_BIN",
                "METACODES_TEST_TINYKG_SHA256",
            },
            set(env),
        )

    def test_output_tail_home_redaction(self) -> None:
        home = str(Path.home())
        text = f"error at {home}/work/x.zig:1:1 and again {home}/y"
        redacted = rule_control.redact_home_text(text)
        self.assertNotIn(home, redacted)
        self.assertEqual("error at ~/work/x.zig:1:1 and again ~/y", redacted)
        with mock.patch.object(Path, "home", side_effect=RuntimeError("no home")):
            self.assertEqual("as-is", rule_control.redact_home_text("as-is"))

    def test_workspace_redaction_never_emits_the_account_absolute_path(self) -> None:
        home = Path.home()
        inside = home / "work" / "metacodes"
        self.assertEqual("~/work/metacodes", rule_control.redacted_workspace(inside))
        outside = Path("/srv/build/metacodes")
        self.assertEqual("metacodes", rule_control.redacted_workspace(outside))
        with mock.patch.object(Path, "home", side_effect=RuntimeError("no home")):
            self.assertEqual(
                "metacodes", rule_control.redacted_workspace(outside)
            )


if __name__ == "__main__":
    unittest.main()
