from __future__ import annotations

import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCAN_ROOTS = ("apps", "packages", "src")
PATH_ENV_NAMES = (
    "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR",
    "METACODES_LOG_FILE",
    "METACODES_KG_CONFIG",
    "METACODES_RECORD_DIR",
)
HOME_ENV_NAMES = ("HOME", "USERPROFILE")
HOME_ALLOWED = {"packages/base/src/platform/paths.zig"}
GETENV = re.compile(r"std\.c\.getenv\(\s*\"(?P<name>[A-Z_]+)\"\s*\)(?P<tail>[^\n]*)")
TEST_OPEN = re.compile(r"^\s*test\b.*\{\s*$")


def code_lines(text: str):
    depth = 0
    test_depth: int | None = None
    for number, line in enumerate(text.splitlines(), start=1):
        if test_depth is None and TEST_OPEN.match(line):
            test_depth = depth
        code = line.split("//", 1)[0]
        depth += code.count("{") - code.count("}")
        if test_depth is not None:
            if depth <= test_depth:
                test_depth = None
            continue
        yield number, code


def violations(root: Path) -> list[str]:
    problems: list[str] = []
    for scan_root in SCAN_ROOTS:
        base = root / scan_root
        if not base.is_dir():
            raise FileNotFoundError(f"missing scan root: {scan_root}")
        for path in sorted(base.rglob("*.zig")):
            rel = path.relative_to(root).as_posix()
            if path.name.endswith("_test.zig") or "/tests/" in rel or "/test/" in rel:
                continue
            for number, line in code_lines(path.read_text(encoding="utf-8")):
                for match in GETENV.finditer(line):
                    name = match.group("name")
                    if name in HOME_ENV_NAMES and rel not in HOME_ALLOWED:
                        problems.append(f"{rel}:{number}: std.c.getenv(\"{name}\"); use platform.paths.homeDir()")
                    if name in PATH_ENV_NAMES and not re.match(r"\s*(==|!=)\s*null", match.group("tail")):
                        problems.append(f"{rel}:{number}: std.c.getenv(\"{name}\") reads a path; use platform.paths.envOwnedZ")
    return problems


class WindowsPathEnvDiscipline(unittest.TestCase):
    def test_repository_reads_path_variables_through_platform_paths(self) -> None:
        self.assertEqual([], violations(ROOT))

    def test_scanner_flags_a_narrow_path_read_and_allows_a_presence_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            target = root / "packages/runner/src"
            target.mkdir(parents=True)
            (target / "startup.zig").write_text(
                "fn a() void {\n"
                "    const p = std.c.getenv(\"METACODES_RECORD_DIR\");\n"
                "    const ok = std.c.getenv(\"METACODES_AUTH_FILE\") == null;\n"
                "    const h = std.c.getenv(\"HOME\");\n"
                "}\n",
                encoding="utf-8",
            )
            problems = violations(root)
            self.assertTrue(any("startup.zig:2:" in p and "envOwnedZ" in p for p in problems), problems)
            self.assertFalse(any("startup.zig:3:" in p for p in problems), problems)
            self.assertTrue(any("startup.zig:4:" in p and "homeDir" in p for p in problems), problems)


if __name__ == "__main__":
    unittest.main()
