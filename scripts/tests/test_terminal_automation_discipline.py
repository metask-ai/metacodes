from __future__ import annotations

import os
import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]

SCAN_ROOTS = ("src", "apps", "packages", "tests", "sdk", "lib", "example", "scripts")
SKIPPED_DIRS = {".git", ".zig-cache", "zig-out", ".lake", "node_modules", "deps", "vendor", "__pycache__"}

FORBIDDEN = re.compile(r"/usr/bin/(?:osascript|open)(?![\w.\-])")
TEST_OPEN = re.compile(r"^(\s*)test\b.*\{\s*$")

OSASCRIPT = "/usr/bin/" + "osascript"
OPEN = "/usr/bin/" + "open"
OPENSSL = "/usr/bin/" + "openssl"


def test_code(text: str):
    closing = None
    for number, line in enumerate(text.splitlines(), 1):
        if closing is not None:
            if line.rstrip() == closing:
                closing = None
            else:
                yield number, line
            continue
        opened = TEST_OPEN.match(line)
        if opened:
            closing = opened.group(1) + "}"
            yield number, line


def is_test_file(relative: Path) -> bool:
    return relative.name.endswith("_test.zig") or "tests" in relative.parts[:-1]


def sources(root: Path) -> list[Path]:
    found = []
    for name in SCAN_ROOTS:
        top = root / name
        if not top.is_dir():
            continue
        for current, dirnames, filenames in os.walk(top):
            dirnames[:] = [d for d in dirnames if d not in SKIPPED_DIRS]
            here = Path(current).relative_to(root)
            found.extend(here / filename for filename in filenames if filename.endswith((".zig", ".py")))
    return sorted(found)


def violations(root: Path) -> list[str]:
    problems = []
    for relative in sources(root):
        text = (root / relative).read_text(encoding="utf-8", errors="replace")
        if is_test_file(relative):
            scanned = enumerate(text.splitlines(), 1)
        elif relative.suffix == ".zig":
            scanned = test_code(text)
        else:
            continue
        for number, line in scanned:
            if FORBIDDEN.search(line):
                problems.append(
                    f"{relative.as_posix()}:{number}: test code names the real Terminal automation "
                    "(the system osascript or open); point it at the fake Terminal in "
                    "apps/cli/src/app/terminal_setup/apple_live_kit.zig instead"
                )
    return problems


class TerminalAutomationDisciplineTests(unittest.TestCase):
    def scan(self, files: dict[str, str]) -> list[str]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for relative, body in files.items():
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(body, encoding="utf-8")
            return violations(root)

    def test_a_test_block_naming_osascript_is_a_violation(self):
        problems = self.scan({
            "apps/cli/src/app/x.zig": 'test "t" {\n    const p = "' + OSASCRIPT + '";\n    _ = p;\n}\n',
        })
        self.assertEqual(len(problems), 1)
        self.assertIn("apps/cli/src/app/x.zig:2:", problems[0])

    def test_a_test_block_naming_open_is_a_violation(self):
        problems = self.scan({
            "packages/base/src/x.zig": 'test "t" {\n    const p = "' + OPEN + '";\n    _ = p;\n}\n',
        })
        self.assertEqual(len(problems), 1)

    def test_a_test_file_naming_either_program_is_a_violation(self):
        problems = self.scan({
            "apps/cli/src/app/thing_test.zig": 'const p = "' + OPEN + '";\n',
            "apps/cli/tests/component/y.zig": 'const p = "' + OSASCRIPT + '";\n',
            "scripts/tests/test_z.py": 'OPEN = "' + OPEN + '"\n',
        })
        self.assertEqual(len(problems), 3)

    def test_production_code_may_name_the_programs(self):
        problems = self.scan({
            "packages/coding/src/tools/push.zig": 'const argv = .{ "' + OSASCRIPT + '", "-e" };\n',
            "scripts/apple_terminal_keys.py": 'osascript: str = "' + OSASCRIPT + '"\n',
        })
        self.assertEqual(problems, [])

    def test_other_paths_that_share_the_prefix_are_not_flagged(self):
        problems = self.scan({
            "apps/cli/src/app/z.zig": 'test "t" {\n    const p = "' + OPENSSL + '";\n    _ = p;\n}\n',
        })
        self.assertEqual(problems, [])

    def test_the_checked_in_tree_has_no_violation(self):
        self.assertEqual(violations(ROOT), [])


if __name__ == "__main__":
    unittest.main()
