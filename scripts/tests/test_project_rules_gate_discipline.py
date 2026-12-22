from __future__ import annotations

import os
import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SOURCE_ROOTS = ("src", "apps", "packages")
SPAWN = re.compile(r"\bspawnAgent(?:Sink)?\s*\(")
DEFINITION = re.compile(r"\bfn\s+(?:spawnAgent(?:Sink)?|run|resumeRunWithResults)\s*\(")
TEST_BLOCK = re.compile(r'^\s*test\s+(?:"|[A-Za-z_])')
PARENT_FIELDS = ("project_rule_gate", "tool_observer", "execution_boundary")
LOOP_FILE = Path("packages/coding/src/core/agent_loop.zig")
LOOP_ALIAS = re.compile(r"\bconst\s+(\w+)\s*=\s*(?:@import\(\"[^\"]*agent_loop\.zig\"\)|(?:@import\(\"[^\"]*\"\))?[\w.]*\bagent_loop)\s*;")
FORWARDER = Path("packages/coding/src/core/subagent.zig")

UNGATED = {
    "packages/agentcore/abi_v1.zig": (
        1,
        "the fork executor of AgentSession.runIsolated, which runs only when no project rules are "
        "active: a Run with active rules is refused (ProjectRulesUnsupportedForIsolatedRun) before "
        "this child exists",
    ),
    "packages/coding/src/core/agent_job_registry.zig": (
        1,
        "a background Task: Task(run_in_background) and teammates are refused while a rule gate "
        "is loaded (ProjectRulesRequireSynchronousAgent), and a Run with background work running "
        "is refused (ProjectRulesRequireDetachedWorkersIdle)",
    ),
    "packages/coding/src/core/ephemeral_query.zig": (
        1,
        "no product entry calls it; whoever wires it to one passes the parent Run's gate and "
        "removes this entry",
    ),
    "packages/coding/src/core/isolated_verifier.zig": (
        1,
        "the isolated verifier reads a disposable snapshot of the workspace with read-only tools",
    ),
    "packages/teamwork/src/drivers/metacodes.zig": (
        1,
        "Teamwork (preview) seats run from the Teamwork API outside any Session Run; whether "
        "they take the project rules is an open decision",
    ),
}
OPTIONS_BUILT_IN_FILE = {
    "packages/coding/src/tools/task_batch.zig": (
        ".project_rule_gate = ctx.project_rule_gate",
        ".tool_observer = ctx.tool_observer",
        ".execution_boundary = ctx.execution_boundary",
    ),
}
DIRECT_LOOPS = {
    "packages/session/src/core/agent_session.zig": (
        2,
        ".project_rule_gate = if (run_control) |control| control.formalGate() else null",
        "the Session's own Run: RunControl loads the gate and the loop options carry it",
    ),
    "packages/runner/src/headless.zig": (
        1,
        ".project_rule_gate = project_rule_gate",
        "the -p Run: openRunControl loads the gate and the loop options carry it",
    ),
    "packages/coding/src/core/subagent.zig": (
        1,
        ".project_rule_gate = opts.project_rule_gate",
        "spawnAgentSink's loop, which passes the gate its caller gave it",
    ),
    "packages/session/src/core/hosted_session.zig": (
        1,
        ".project_rule_gate = o.control.project_rule_gate",
        "a hosted Run, whose Host passes the gate in its control options",
    ),
    "packages/runner/src/startup.zig": (
        1,
        None,
        "a teammate process turn: TeamCreate and named teammates are refused while a gate is "
        "loaded, and a gated Run is refused while a team exists",
    ),
    "packages/coding/src/swarm/teammate.zig": (
        1,
        None,
        "a teammate's own loop: TeamCreate and named teammates are refused while a gate is "
        "loaded, and a gated Run is refused while a team exists",
    ),
    "packages/coding/src/skills/sealed/gateway.zig": (
        2,
        None,
        "the sealed Skill gateway's loop: its tool calls are returned to the client, whose own "
        "gated loop executes them",
    ),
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


def passes_parent_field(arguments: str, field: str) -> bool:
    match = re.search(r"\." + field + r"\s*=\s*([^,}]*)", arguments)
    return match is not None and match.group(1).strip() not in ("", "null")


def loop_names(text: str) -> list[str]:
    return sorted(set(LOOP_ALIAS.findall(text)))


def scan_spawns(
    root: Path,
    ungated_table: dict[str, tuple[int, str]] | None = None,
    loop_table: dict[str, tuple[int, str | None, str]] | None = None,
) -> tuple[list[str], int]:
    ungated_table = UNGATED if ungated_table is None else ungated_table
    loop_table = DIRECT_LOOPS if loop_table is None else loop_table
    violations = []
    ungated: dict[str, int] = {}
    loops: dict[str, int] = {}
    gated = 0
    for relative in zig_sources(root):
        text = (root / relative).read_text(encoding="utf-8")
        lines = production_text(text)
        key = relative.as_posix()
        names = [] if relative == LOOP_FILE else loop_names(text)
        loop_call = re.compile(r"\b(?:" + "|".join(map(re.escape, names)) + r")\s*\.\s*(?:run|resumeRunWithResults)\s*\(") if names else None
        for index, (number, line) in enumerate(lines):
            if loop_call is not None:
                for _ in loop_call.finditer(line):
                    loops[key] = loops.get(key, 0) + 1
                    if key not in loop_table:
                        violations.append(f"{key}:{number}: an agent loop started outside spawnAgent and not listed in DIRECT_LOOPS")
            for match in SPAWN.finditer(line):
                if DEFINITION.search(line) or relative == FORWARDER:
                    continue
                arguments = call_arguments(lines, index, match.start())
                if all(passes_parent_field(arguments, field) for field in PARENT_FIELDS):
                    gated += 1
                elif key in ungated_table:
                    ungated[key] = ungated.get(key, 0) + 1
                elif key in OPTIONS_BUILT_IN_FILE and all(snippet in text for snippet in OPTIONS_BUILT_IN_FILE[key]):
                    gated += 1
                else:
                    violations.append(f"{key}:{number}: a child loop without the parent Run's gate, observer and execution boundary")
        if key in loop_table:
            required = loop_table[key][1]
            if required is not None and required not in text:
                violations.append(f"{key}: the listed agent loop no longer passes {required}")
    for key, (allowed, _reason) in sorted(ungated_table.items()):
        found = ungated.get(key, 0)
        if found != allowed and (found or (root / key).is_file()):
            violations.append(f"{key}: {found} ungated child loops, UNGATED allows {allowed}")
    for key, (allowed, _required, _reason) in sorted(loop_table.items()):
        found = loops.get(key, 0)
        if found != allowed and (found or (root / key).is_file()):
            violations.append(f"{key}: {found} direct agent loops, DIRECT_LOOPS allows {allowed}")
    return violations, gated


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
        violations, gated = scan_spawns(ROOT)
        self.assertEqual(
            violations,
            [],
            "a child agent loop passes the parent Run's .project_rule_gate, .tool_observer and "
            ".execution_boundary, or its file is listed in UNGATED or DIRECT_LOOPS with how many such "
            "loops it has and why they can never run under active project rules",
        )
        self.assertGreaterEqual(gated, 4, "the scan no longer sees the gated child loops")
        for key in list(UNGATED) + list(DIRECT_LOOPS):
            self.assertTrue((ROOT / key).is_file(), key)

    def test_every_tui_run_asks_for_the_project_rules_with_the_journal(self):
        self.assertEqual(scan_tui(ROOT), [])

    def write(self, root: Path, relative: str, text: str) -> None:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def scan_sample(self, files: dict[str, str], ungated=None, loops=None) -> tuple[list[str], int]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "src").mkdir()
            for relative, text in files.items():
                self.write(root, relative, text)
            return scan_spawns(root, {} if ungated is None else ungated, {} if loops is None else loops)

    GATED_ARGS = (
        "        .project_rule_gate = ctx.project_rule_gate,\n"
        "        .tool_observer = ctx.tool_observer,\n"
        "        .execution_boundary = ctx.execution_boundary,\n"
    )

    def test_scanner_flags_a_new_child_loop_and_skips_tests_comments_and_listed_files(self):
        violations, gated = self.scan_sample(
            {
                "packages/x/src/new.zig": (
                    "fn fork(ctx: *const ToolContext) !void {\n"
                    "    const r = try subagent.spawnAgentSink(a, p, c, defs, perm, abort, prompt, .{\n"
                    "        .max_turns = 3,\n"
                    "        // .project_rule_gate = ctx.project_rule_gate,\n"
                    "    }, &be);\n"
                    "    _ = r;\n"
                    "}\n"
                    "fn task(ctx: *const ToolContext) !void {\n"
                    "    _ = try subagent.spawnAgent(a, p, c, defs, perm, abort, prompt, .{\n"
                    + self.GATED_ARGS
                    + "    });\n"
                    "}\n"
                    "test \"a test may spawn without a gate\" {\n"
                    "    if (true) {\n"
                    "        _ = try subagent.spawnAgent(a, p, c, defs, perm, abort, prompt, .{});\n"
                    "    }\n"
                    "}\n"
                ),
                "packages/x/tests/t.zig": "fn f() !void { _ = try subagent.spawnAgent(a, p, c, d, q, r, s, .{}); }\n",
                "packages/teamwork/src/drivers/metacodes.zig": "fn seat() !void { _ = try subagent.spawnAgentSink(a, p, c, d, q, r, s, .{}, &be); }\n",
            },
            ungated={"packages/teamwork/src/drivers/metacodes.zig": (1, "listed")},
        )
        self.assertEqual(violations, ["packages/x/src/new.zig:2: a child loop without the parent Run's gate, observer and execution boundary"])
        self.assertEqual(gated, 1)

    def test_scanner_flags_one_more_ungated_child_loop_in_a_listed_file(self):
        violations, _ = self.scan_sample(
            {
                "packages/agentcore/abi_v1.zig": (
                    "fn first() !void { _ = try core.subagent.spawnAgentSink(a, p, c, d, q, r, s, .{}, &be); }\n"
                    "fn second() !void { _ = try core.subagent.spawnAgentSink(a, p, c, d, q, r, s, .{}, &be); }\n"
                ),
            },
            ungated={"packages/agentcore/abi_v1.zig": (1, "listed")},
        )
        self.assertEqual(violations, ["packages/agentcore/abi_v1.zig: 2 ungated child loops, UNGATED allows 1"])

    def test_scanner_flags_a_gate_that_is_null_and_a_missing_observer_or_boundary(self):
        violations, gated = self.scan_sample(
            {
                "packages/x/src/null_gate.zig": (
                    "fn fork(ctx: *const ToolContext) !void {\n"
                    "    _ = try subagent.spawnAgent(a, p, c, d, q, r, s, .{\n"
                    "        .project_rule_gate = null,\n"
                    "        .tool_observer = ctx.tool_observer,\n"
                    "        .execution_boundary = ctx.execution_boundary,\n"
                    "    });\n"
                    "}\n"
                ),
                "packages/x/src/gate_only.zig": (
                    "fn fork(ctx: *const ToolContext) !void {\n"
                    "    _ = try subagent.spawnAgent(a, p, c, d, q, r, s, .{ .project_rule_gate = ctx.project_rule_gate });\n"
                    "}\n"
                ),
            },
        )
        self.assertEqual(
            violations,
            [
                "packages/x/src/gate_only.zig:2: a child loop without the parent Run's gate, observer and execution boundary",
                "packages/x/src/null_gate.zig:2: a child loop without the parent Run's gate, observer and execution boundary",
            ],
        )
        self.assertEqual(gated, 0)

    def test_scanner_flags_an_agent_loop_started_directly_under_any_name(self):
        violations, _ = self.scan_sample(
            {
                "packages/x/src/direct.zig": (
                    "const agent_loop = @import(\"../core/agent_loop.zig\");\n"
                    "fn go() !void { _ = try agent_loop.run(&c, p, d, &perm, opts, &be, a); }\n"
                ),
                "packages/x/src/alias.zig": (
                    "const loop = @import(\"metacodes-coding\").core.agent_loop;\n"
                    "fn go() !void { _ = try loop.resumeRunWithResults(&c, p, d, &perm, results, opts, &be, a); }\n"
                    "test \"tests may run the loop\" { _ = try loop.run(&c, p, d, &perm, opts, &be, a); }\n"
                ),
                "packages/x/src/listed.zig": (
                    "const agent_loop = @import(\"agent_loop.zig\");\n"
                    "fn go() !void { _ = try agent_loop.run(&c, p, d, &perm, .{ .project_rule_gate = gate }, &be, a); }\n"
                    "fn again() !void { _ = try agent_loop.run(&c, p, d, &perm, opts, &be, a); }\n"
                ),
                "packages/x/src/required.zig": (
                    "const agent_loop = @import(\"agent_loop.zig\");\n"
                    "fn go() !void { _ = try agent_loop.run(&c, p, d, &perm, opts, &be, a); }\n"
                ),
            },
            loops={
                "packages/x/src/listed.zig": (1, None, "listed"),
                "packages/x/src/required.zig": (1, ".project_rule_gate = gate", "listed"),
            },
        )
        self.assertEqual(
            violations,
            [
                "packages/x/src/alias.zig:2: an agent loop started outside spawnAgent and not listed in DIRECT_LOOPS",
                "packages/x/src/direct.zig:2: an agent loop started outside spawnAgent and not listed in DIRECT_LOOPS",
                "packages/x/src/required.zig: the listed agent loop no longer passes .project_rule_gate = gate",
                "packages/x/src/listed.zig: 2 direct agent loops, DIRECT_LOOPS allows 1",
            ],
        )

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
