from __future__ import annotations

import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]

SCAN_ROOTS = ("apps/cli/src", "packages/runner/src", "packages/base/src/app")
EXIT = re.compile(r"\bstd\.process\.exit\(")
TEST_OPEN = re.compile(r"^\s*test\b.*\{\s*$")

ALLOWED_EXITS = {
    "apps/cli/src/runner_forward.zig": (
        "forwardKernelCommand runs before initializeProcess in apps/cli/src/main.zig; no code page was switched"
    ),
    "apps/cli/src/tui_handoff.zig": (
        "begin runs before initializeProcess; handOver restores the code page before it execs the TUI"
    ),
    "apps/cli/src/app/update_notice.zig": (
        "the forked background check child exits without touching the parent's console"
    ),
}


def code_lines(text: str):
    """Yield (line number, line) for lines outside test blocks, with comments dropped."""
    depth = 0
    test_depth: int | None = None
    for number, line in enumerate(text.splitlines(), start=1):
        opens_test = TEST_OPEN.match(line) is not None
        if test_depth is None and opens_test:
            test_depth = depth
        code = line.split("//", 1)[0]
        depth += code.count("{") - code.count("}")
        if test_depth is not None:
            if depth <= test_depth:
                test_depth = None
            continue
        yield number, code


def scan(root: Path):
    found: dict[str, list[int]] = {}
    for scan_root in SCAN_ROOTS:
        base = root / scan_root
        if not base.is_dir():
            raise FileNotFoundError(f"missing scan root: {scan_root}")
        for path in sorted(base.rglob("*.zig")):
            rel = path.relative_to(root).as_posix()
            lines = [number for number, line in code_lines(path.read_text(encoding="utf-8")) if EXIT.search(line)]
            if lines:
                found[rel] = lines
    return found


def violations(root: Path) -> list[str]:
    found = scan(root)
    problems = [
        f"{rel}:{number}: std.process.exit after the console code page switch; use exitProcess"
        for rel, lines in found.items()
        if rel not in ALLOWED_EXITS
        for number in lines
    ]
    problems += [
        f"{rel}: listed in ALLOWED_EXITS but has no std.process.exit left; remove the entry"
        for rel in ALLOWED_EXITS
        if rel not in found
    ]
    return problems


class ExitConsoleRestoreDiscipline(unittest.TestCase):
    def test_repository_exits_restore_the_console(self) -> None:
        self.assertEqual([], violations(ROOT))

    def test_scanner_flags_a_bare_exit_and_ignores_tests_and_comments(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "packages/runner/src"
            target.mkdir(parents=True)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (target / "routing.zig").write_text(
                "fn run() void {\n"
                "    std.process.exit(2);\n"
                "    // std.process.exit(3);\n"
                "}\n"
                "test \"x\" {\n"
                "    std.process.exit(4);\n"
                "}\n"
                "fn after() void {\n"
                "    platform_term.exitProcess(5);\n"
                "}\n",
                encoding="utf-8",
            )
            self.assertEqual({"packages/runner/src/routing.zig": [2]}, scan(root))
            self.assertIn(
                "packages/runner/src/routing.zig:2: std.process.exit after the console code page switch; use exitProcess",
                violations(root),
            )


if __name__ == "__main__":
    unittest.main()
