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

PRODUCTION_ALLOWED = {
    "packages/coding/src/tools/push_notification.zig": "the push notification tool runs osascript for a user notification",
    "scripts/apple_terminal_keys.py": "the probe script drives the real Terminal on purpose, on a runner or a developer's own Mac",
}


def test_code(text: str):
    closing = None
    for number, line in enumerate(text.splitlines(), 1):
        if closing is not None:
            if line.rstrip() == closing:
                closing = None
            yield number, line, True
            continue
        opened = TEST_OPEN.match(line)
        if opened:
            closing = opened.group(1) + "}"
            yield number, line, True
            continue
        yield number, line, False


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


def scan(root: Path, allowed: dict[str, str]) -> tuple[list[str], list[str]]:
    problems = []
    stale = []
    seen_allowed: set[str] = set()
    for relative in sources(root):
        key = relative.as_posix()
        text = (root / relative).read_text(encoding="utf-8", errors="replace")
        listed = key in allowed
        whole_file_is_test = relative.name.endswith("_test.zig") or "tests" in relative.parts[:-1]
        if relative.suffix == ".zig":
            lines = [(number, line, whole_file_is_test or in_test) for number, line, in_test in test_code(text)]
        else:
            lines = [(number, line, whole_file_is_test) for number, line in enumerate(text.splitlines(), 1)]
        for number, line, in_test in lines:
            if not FORBIDDEN.search(line):
                continue
            if listed and not in_test:
                seen_allowed.add(key)
                continue
            problems.append(
                f"{key}:{number}: names the real Terminal automation programs outside the allowed production "
                "entry points; test code must use the fake Terminal in "
                "apps/cli/src/app/terminal_setup/apple_live_kit.zig"
            )
    for key in allowed:
        if key not in seen_allowed:
            stale.append(f"{key}: allowed production entry no longer names the programs; remove it from the allowlist")
    return problems, stale


def violations(root: Path, allowed: dict[str, str] = PRODUCTION_ALLOWED) -> list[str]:
    problems, stale = scan(root, allowed)
    return problems + stale


class TerminalAutomationDisciplineTests(unittest.TestCase):
    def tree(self, files: dict[str, str]) -> Path:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        for relative, body in files.items():
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body, encoding="utf-8")
        return root

    def test_a_test_block_in_a_test_file_naming_osascript_is_a_violation(self):
        root = self.tree({"apps/cli/src/app/x.zig": 'test "t" {\n    const p = "' + OSASCRIPT + '";\n    _ = p;\n}\n'})
        problems = violations(root, {})
        self.assertEqual(len(problems), 1)
        self.assertIn("apps/cli/src/app/x.zig:2:", problems[0])

    def test_a_test_block_in_an_allowed_production_file_is_still_a_violation(self):
        root = self.tree({
            "packages/coding/src/tools/push_notification.zig": 'test "t" {\n    const p = "' + OSASCRIPT + '";\n    _ = p;\n}\n',
        })
        problems, _ = scan(root, PRODUCTION_ALLOWED)
        self.assertEqual(len(problems), 1)
        self.assertIn("push_notification.zig:2:", problems[0])

    def test_a_top_level_helper_in_a_test_kit_file_is_a_violation(self):
        root = self.tree({
            "apps/cli/src/app/terminal_setup/apple_live_kit.zig": 'pub const helper = "' + OPEN + '";\n',
        })
        problems = violations(root, {})
        self.assertEqual(len(problems), 1)
        self.assertIn("apple_live_kit.zig:1:", problems[0])

    def test_a_top_level_helper_in_a_test_file_is_a_violation(self):
        root = self.tree({
            "apps/cli/src/app/thing_test.zig": 'const p = "' + OPEN + '";\n',
            "apps/cli/tests/component/y.zig": 'const p = "' + OSASCRIPT + '";\n',
            "scripts/tests/test_z.py": 'OPEN = "' + OPEN + '"\n',
        })
        self.assertEqual(len(violations(root, {})), 3)

    def test_production_code_outside_the_allowlist_is_a_violation(self):
        root = self.tree({
            "packages/coding/src/tools/other.zig": 'const argv = .{ "' + OSASCRIPT + '", "-e" };\n',
        })
        problems, _ = scan(root, PRODUCTION_ALLOWED)
        self.assertEqual(len(problems), 1)
        self.assertIn("other.zig:1:", problems[0])

    def test_allowed_production_entries_may_name_the_programs(self):
        root = self.tree({
            "packages/coding/src/tools/push_notification.zig": 'const argv = .{ "' + OSASCRIPT + '", "-e" };\n',
            "scripts/apple_terminal_keys.py": 'osascript: str = "' + OSASCRIPT + '"\n',
        })
        self.assertEqual(scan(root, PRODUCTION_ALLOWED), ([], []))

    def test_an_allowed_entry_that_no_longer_names_the_programs_is_stale(self):
        root = self.tree({
            "packages/coding/src/tools/push_notification.zig": 'const argv = .{ "-e" };\n',
            "scripts/apple_terminal_keys.py": 'osascript: str = "' + OSASCRIPT + '"\n',
        })
        problems = violations(root, PRODUCTION_ALLOWED)
        self.assertEqual(len(problems), 1)
        self.assertIn("push_notification.zig", problems[0])

    def test_other_paths_that_share_the_prefix_are_not_flagged(self):
        root = self.tree({
            "apps/cli/src/app/z.zig": 'test "t" {\n    const p = "' + OPENSSL + '";\n    _ = p;\n}\n',
        })
        self.assertEqual(violations(root, {}), [])

    def test_the_checked_in_tree_has_no_violation(self):
        self.assertEqual(violations(ROOT), [])


if __name__ == "__main__":
    unittest.main()
