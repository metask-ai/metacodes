from __future__ import annotations

import os
import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SOURCE_ROOTS = ("src", "apps", "packages")
SPAWN = re.compile(r"\bspawnAgent(?:Sink)?\s*\(")
DEFINITION = re.compile(r"\bfn\s+spawnAgent(?:Sink)?\s*\(")
TEST_BLOCK = re.compile(r'^\s*test\s+(?:"|[A-Za-z_])')
PASSES_GATE = re.compile(r"\.project_rule_gate\s*=")
FORWARDER = Path("packages/coding/src/core/subagent.zig")

UNGATED = {
    "packages/agentcore/abi_v1.zig": (
        "the fork executor of AgentSession.runIsolated, which refuses a Run whose project rules "
        "are enforced (ProjectRulesUnsupportedForIsolatedRun) before this child exists"
    ),
    "packages/coding/src/core/agent_job_registry.zig": (
        "a background Task: Task(run_in_background) and teammates are refused while a rule gate "
        "is loaded (ProjectRulesRequireSynchronousAgent), and a Run with background work running "
        "is refused (ProjectRulesRequireDetachedWorkersIdle)"
    ),
    "packages/coding/src/core/ephemeral_query.zig": (
        "no product entry calls it; whoever wires it to one passes the parent Run's gate and "
        "removes this entry"
    ),
    "packages/coding/src/core/isolated_verifier.zig": (
        "the isolated verifier reads a disposable snapshot of the workspace with read-only tools"
    ),
    "packages/teamwork/src/drivers/metacodes.zig": (
        "Teamwork (preview) seats run from the Teamwork API outside any Session Run; whether "
        "they take the project rules is an open decision"
    ),
}
OPTIONS_BUILT_IN_FILE = {
    "packages/coding/src/tools/task_batch.zig": ".project_rule_gate = ctx.project_rule_gate",
}

TUI_SOURCES = Path("apps/cli/tui-rs/src")
TUI_CONSTRAINTS = TUI_SOURCES / "kernel" / "protections.rs"
UNCONSTRAINED_RUN = re.compile(r"\.\s*(run_input|run_text)\s*\(\s*\)")
PROJECT_RULES_KEY = re.compile(r'"project_rules"\s*:')
RUST_TEST_MODULE = re.compile(r"^\s*#\[cfg\(test\)\]")
RULES_FROM_JOURNAL = re.compile(r"let\s+durable\s*=\s*journal\.run_control\(\)\s*;")


def zig_sources(root: Path) -> list[Path]:
    found = []
    for name in SOURCE_ROOTS:
        base = root / name
        if not base.is_dir():
            continue
        for current, dirnames, filenames in os.walk(base):
            here = Path(current).relative_to(root)
            if name != "src" and len(here.parts) == 2:
                dirnames[:] = [d for d in dirnames if d != "tests"]
            found.extend(here / filename for filename in filenames if filename.endswith(".zig"))
    return sorted(found)


def strip_comment(line: str) -> str:
    index = line.find("//")
    return line if index < 0 else line[:index]


def production_text(text: str) -> list[tuple[int, str]]:
    lines = []
    depth = 0
    in_test = False
    for number, raw in enumerate(text.splitlines(), 1):
        line = strip_comment(raw)
        if not in_test and depth == 0 and TEST_BLOCK.match(line):
            in_test = True
        if not in_test:
            lines.append((number, line))
        depth += line.count("{") - line.count("}")
        if in_test and depth <= 0:
            in_test = False
            depth = 0
    return lines


def call_arguments(lines: list[tuple[int, str]], index: int, column: int) -> str:
    collected = []
    depth = 0
    started = False
    for _number, line in lines[index:]:
        segment = line[column:] if not collected else line
        for position, char in enumerate(segment):
            if char == "(":
                depth += 1
                started = True
            elif char == ")":
                depth -= 1
                if started and depth == 0:
                    collected.append(segment[: position + 1])
                    return "".join(collected)
        collected.append(segment)
        column = 0
    return "".join(collected)


def scan_spawns(root: Path) -> tuple[list[str], dict[str, int], int]:
    violations = []
    ungated: dict[str, int] = {}
    gated = 0
    for relative in zig_sources(root):
        text = (root / relative).read_text(encoding="utf-8")
        lines = production_text(text)
        key = relative.as_posix()
        for index, (number, line) in enumerate(lines):
            for match in SPAWN.finditer(line):
                if DEFINITION.search(line):
                    continue
                if relative == FORWARDER:
                    continue
                arguments = call_arguments(lines, index, match.start())
                if PASSES_GATE.search(arguments):
                    gated += 1
                elif key in UNGATED:
                    ungated[key] = ungated.get(key, 0) + 1
                elif key in OPTIONS_BUILT_IN_FILE and OPTIONS_BUILT_IN_FILE[key] in text:
                    gated += 1
                else:
                    violations.append(f"{key}:{number}")
    return violations, ungated, gated


def scan_tui(root: Path) -> list[str]:
    violations = []
    base = root / TUI_SOURCES
    if not base.is_dir():
        return violations
    for path in sorted(base.rglob("*.rs")):
        relative = path.relative_to(root)
        for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if RUST_TEST_MODULE.match(raw):
                break
            line = strip_comment(raw)
            if UNCONSTRAINED_RUN.search(line):
                violations.append(f"{relative.as_posix()}:{number}: a Run without run constraints")
            if PROJECT_RULES_KEY.search(line) and relative != TUI_CONSTRAINTS:
                violations.append(f"{relative.as_posix()}:{number}: project_rules set outside protections.rs")
    constraints = root / TUI_CONSTRAINTS
    if constraints.is_file() and not RULES_FROM_JOURNAL.search(constraints.read_text(encoding="utf-8")):
        violations.append(f"{TUI_CONSTRAINTS.as_posix()}: project_rules must follow the journal alone")
    return violations


class ProjectRulesGateDisciplineTest(unittest.TestCase):
    def test_every_child_loop_runs_under_the_parent_runs_rule_gate_or_says_why_not(self):
        violations, ungated, gated = scan_spawns(ROOT)
        self.assertEqual(
            violations,
            [],
            "a child agent loop passes the parent Run's gate (.project_rule_gate = ctx.project_rule_gate, "
            "with .tool_observer and .execution_boundary), or its file is listed in UNGATED with the reason "
            "it can never run under active project rules",
        )
        self.assertEqual(sorted(ungated), sorted(UNGATED), "an UNGATED entry no longer names an ungated child loop")
        self.assertGreaterEqual(gated, 4, "the scan no longer sees the gated child loops")

    def test_every_tui_run_asks_for_the_project_rules_with_the_journal(self):
        self.assertEqual(scan_tui(ROOT), [])

    def test_scanner_flags_a_new_child_loop_and_skips_tests_comments_and_listed_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            (root / "packages" / "x" / "src").mkdir(parents=True)
            (root / "packages" / "x" / "src" / "new.zig").write_text(
                "fn fork(ctx: *const ToolContext) !void {\n"
                "    const r = try subagent.spawnAgentSink(a, p, c, defs, perm, abort, prompt, .{\n"
                "        .max_turns = 3,\n"
                "        // .project_rule_gate = ctx.project_rule_gate,\n"
                "    }, &be);\n"
                "    _ = r;\n"
                "}\n"
                "fn task(ctx: *const ToolContext) !void {\n"
                "    _ = try subagent.spawnAgent(a, p, c, defs, perm, abort, prompt, .{\n"
                "        .project_rule_gate = ctx.project_rule_gate,\n"
                "    });\n"
                "}\n"
                "test \"a test may spawn without a gate\" {\n"
                "    if (true) {\n"
                "        _ = try subagent.spawnAgent(a, p, c, defs, perm, abort, prompt, .{});\n"
                "    }\n"
                "}\n",
                encoding="utf-8",
            )
            (root / "packages" / "x" / "tests").mkdir()
            (root / "packages" / "x" / "tests" / "t.zig").write_text(
                "fn f() !void { _ = try subagent.spawnAgent(a, p, c, d, q, r, s, .{}); }\n",
                encoding="utf-8",
            )
            listed = root / "packages" / "teamwork" / "src" / "drivers"
            listed.mkdir(parents=True)
            (listed / "metacodes.zig").write_text(
                "fn seat() !void { _ = try subagent.spawnAgentSink(a, p, c, d, q, r, s, .{}, &be); }\n",
                encoding="utf-8",
            )
            violations, ungated, gated = scan_spawns(root)
            self.assertEqual(violations, ["packages/x/src/new.zig:2"])
            self.assertEqual(ungated, {"packages/teamwork/src/drivers/metacodes.zig": 1})
            self.assertEqual(gated, 1)

    def test_scanner_flags_an_unconstrained_tui_run_and_rules_chosen_outside_the_journal(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            kernel = root / TUI_SOURCES / "kernel"
            kernel.mkdir(parents=True)
            (kernel / "protections.rs").write_text(
                "pub fn run_constraints(source: RunSource, journal: RunJournal) -> String {\n"
                "    let durable = source != RunSource::Macro && journal.run_control();\n"
                '    serde_json::json!({ "journal": durable, "project_rules": durable }).to_string()\n'
                "}\n",
                encoding="utf-8",
            )
            (kernel / "real.rs").write_text(
                "fn go(&self) {\n"
                "    let run = self.api.session().run_text();\n"
                '    let body = json!({ "project_rules": false });\n'
                "    // self.api.session().run_input();\n"
                '    let rules = value.get("project_rules");\n'
                "}\n"
                "#[cfg(test)]\n"
                "mod tests {\n"
                '    const BODY: &str = r#"{"project_rules":false}"#;\n'
                "}\n",
                encoding="utf-8",
            )
            self.assertEqual(
                scan_tui(root),
                [
                    "apps/cli/tui-rs/src/kernel/real.rs:2: a Run without run constraints",
                    "apps/cli/tui-rs/src/kernel/real.rs:3: project_rules set outside protections.rs",
                    "apps/cli/tui-rs/src/kernel/protections.rs: project_rules must follow the journal alone",
                ],
            )


if __name__ == "__main__":
    unittest.main()
