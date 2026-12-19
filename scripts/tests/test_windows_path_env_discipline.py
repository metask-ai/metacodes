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
    "METACODES_LEDGER_DIR",
    "METACODES_FORMAL_KERNEL_PATH",
    "METACODES_PROJECT_KERNEL_PATH",
    "METACODES_FORMAL_TELEMETRY_PATH",
    "RG_BIN",
    "PATH",
    "PATHEXT",
)
HOME_ENV_NAMES = ("HOME", "USERPROFILE")
HOME_ALLOWED = {"packages/base/src/platform/paths.zig"}
PATH_ALLOWED = {"packages/base/src/platform/paths.zig"}
TEST_OPEN = re.compile(r"^\s*test\b.*\{\s*$")
CONST_STRING = re.compile(r"\bconst\s+(?P<name>\w+)\s*=\s*\"(?P<value>[A-Z_]+)\"\s*;")
FN_HEADER = re.compile(r"\bfn\s+(?P<name>\w+)\(\s*(?:comptime\s+)?(?P<param>\w+)\s*:")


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


def production_files(root: Path):
    for scan_root in SCAN_ROOTS:
        base = root / scan_root
        if not base.is_dir():
            raise FileNotFoundError(f"missing scan root: {scan_root}")
        for path in sorted(base.rglob("*.zig")):
            rel = path.relative_to(root).as_posix()
            if path.name.endswith("_test.zig") or "/tests/" in rel or "/test/" in rel:
                continue
            yield rel, path.read_text(encoding="utf-8")


def resolve_names(files) -> dict[str, str]:
    names: dict[str, str] = {}
    for _, text in files:
        for match in CONST_STRING.finditer(text):
            names[match.group("name")] = match.group("value")
    return names


def wrappers(files) -> set[str]:
    found = {"getenv"}
    for _, text in files:
        lines = text.splitlines()
        for index, line in enumerate(lines):
            header = FN_HEADER.search(line)
            if not header:
                continue
            body = "\n".join(lines[index : index + 8])
            if re.search(rf"getenv\(\s*{header.group('param')}(\.ptr)?\s*\)", body):
                found.add(header.group("name"))
    return found


def violations(root: Path) -> list[str]:
    files = list(production_files(root))
    names = resolve_names(files)
    call_names = "|".join(sorted(wrappers(files) | {"getenv"}, key=len, reverse=True))
    call = re.compile(rf"\b(?:std\.c\.)?(?:{call_names})\(\s*(?P<arg>[^,()]+?)\s*\)")
    problems: list[str] = []
    for rel, text in files:
        for number, line in code_lines(text):
            for match in call.finditer(line):
                arg = match.group("arg")
                if arg.startswith('"') and arg.endswith('"'):
                    name = arg[1:-1]
                else:
                    name = names.get(arg.split(".")[-1].removesuffix(".ptr"), "")
                if name in PATH_ENV_NAMES and rel not in PATH_ALLOWED:
                    problems.append(
                        f"{rel}:{number}: {name} read through getenv; use platform.paths.envOwnedZ (value) or envIsSet (presence)"
                    )
                if arg.strip('"') in HOME_ENV_NAMES and rel not in HOME_ALLOWED:
                    problems.append(f"{rel}:{number}: {arg} read through getenv; use platform.paths.homeDir()")
    return problems


class WindowsPathEnvDiscipline(unittest.TestCase):
    def test_repository_reads_path_variables_through_platform_paths(self) -> None:
        self.assertEqual([], violations(ROOT))

    def test_scanner_flags_reads_wrappers_aliases_and_presence_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "packages/coding/src").mkdir(parents=True)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src/probe.zig").write_text(
                "const AUTH_FILE_ENV = \"METACODES_AUTH_FILE\";\n"
                "fn envGet(name: [:0]const u8) ?[]const u8 {\n"
                "    const v = std.c.getenv(name.ptr) orelse return null;\n"
                "    return std.mem.span(v);\n"
                "}\n"
                "fn envSpan(comptime name: [*:0]const u8) ?[]const u8 {\n"
                "    const v = std.c.getenv(name) orelse return null;\n"
                "    return std.mem.span(v);\n"
                "}\n"
                "fn a() void {\n"
                "    const p = envGet(\"METACODES_KG_CONFIG\");\n"
                "    const ok = std.c.getenv(\"METACODES_LOG_FILE\") != null;\n"
                "    const q = std.c.getenv(AUTH_FILE_ENV);\n"
                "    const s = platform.paths.envIsSet(\"METACODES_KG_CONFIG\");\n"
                "    const v = try platform.paths.envOwnedZ(allocator, \"METACODES_LOG_FILE\");\n"
                "    const h = std.c.getenv(\"HOME\");\n"
                "    const e = envSpan(\"PATHEXT\");\n"
                "}\n",
                encoding="utf-8",
            )
            problems = violations(root)
            flagged_lines = sorted({int(p.split(":")[1]) for p in problems if p.startswith("packages/coding/src/probe.zig:")})
            self.assertEqual([11, 12, 13, 16, 17], flagged_lines, problems)


if __name__ == "__main__":
    unittest.main()
