from __future__ import annotations

import re
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCAN_ROOTS = ("apps", "packages", "src", "example")
BASELINE = Path(__file__).resolve().with_name("getenv_baseline.tsv")
UTF8_ENV_NAMES = (
    "METACODES_AUTH_FILE",
    "METACODES_OAUTH_DIR",
    "METACODES_LOG_FILE",
    "METACODES_KG_CONFIG",
    "METACODES_RECORD_DIR",
    "METACODES_LEDGER_DIR",
    "METACODES_LEAN_KERNEL_PATH",
    "METACODES_FORMAL_TELEMETRY_PATH",
    "RG_BIN",
    "PATH",
    "PATHEXT",
    "METACODES_HOME",
    "METACODES_SESSIONS_DIR",
    "METASK_HOME",
    "CODEX_HOME",
    "TMPDIR",
    "TEMP",
    "TMP",
    "METACODES_COMPACT_PROMPT_FILE",
    "METACODES_COMPACT_SUMMARY_PREFIX_FILE",
    "METACODES_CONTEXT_CAPS_FILE",
    "METACODES_TASK_OUTCOMES",
    "METACODES_SELF_EVOLUTION_REPORT",
    "METACODES_KG_STORE",
    "METACODES_KG_BIN",
    "METACODES_KGD_BIN",
    "METACODES_ANSWERS",
    "METACODES_HOST_CHECK",
    "METACODES_TASK_HINT",
    "METACODES_IMAGE",
    "SystemRoot",
    "METASK_SITE_URL",
    "METASK_GATEWAY_URL",
    "METACODES_OPENROUTER_URL",
)
HOME_ENV_NAMES = ("HOME", "USERPROFILE")
HOME_ALLOWED = {"packages/base/src/platform/paths.zig"}
PATH_ALLOWED = {"packages/base/src/platform/paths.zig"}
GETENV_ALLOWED = {"packages/base/src/platform/paths.zig"}
TEST_OPEN = re.compile(r"^\s*test\b.*\{\s*$")
CONST_STRING = re.compile(r"\bconst\s+(?P<name>\w+)\s*=\s*\"(?P<value>[A-Za-z_]+)\"\s*;")
FN_HEADER = re.compile(r"\bfn\s+(?P<name>\w+)\(\s*(?:comptime\s+)?(?P<param>\w+)\s*:")
DIRECT_READ = re.compile(r"\b(?:std\.(?:c|posix)\.getenv|std\.process\.getEnvVarOwned)\(")


def split_line(line: str) -> tuple[str, str]:
    if line.lstrip().startswith("\\\\"):
        return "", ""
    code: list[str] = []
    bare: list[str] = []
    index = 0
    while index < len(line):
        char = line[index]
        if char == "/" and line.startswith("//", index):
            break
        if char in "\"'":
            end = index + 1
            while end < len(line) and line[end] != char:
                end += 2 if line[end] == "\\" else 1
            code.append(line[index : end + 1])
            bare.append(char + char)
            index = end + 1
            continue
        code.append(char)
        bare.append(char)
        index += 1
    return "".join(code), "".join(bare)


def code_lines(text: str):
    depth = 0
    test_depth: int | None = None
    for number, line in enumerate(text.splitlines(), start=1):
        if test_depth is None and TEST_OPEN.match(line):
            test_depth = depth
        code, bare = split_line(line)
        depth += bare.count("{") - bare.count("}")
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
                if name in UTF8_ENV_NAMES and rel not in PATH_ALLOWED:
                    problems.append(
                        f"{rel}:{number}: {name} read through getenv; use platform.paths.envUtf8 or envOwnedZ (value), "
                        "envRaw (no allocator), envInterned (process lifetime) or envIsSet/envIsPresent (presence)"
                    )
                if arg.strip('"') in HOME_ENV_NAMES and rel not in HOME_ALLOWED:
                    problems.append(f"{rel}:{number}: {arg} read through getenv; use platform.paths.homeDir()")
    return problems


def call_argument(code: str, open_paren: int) -> str:
    depth = 0
    for index in range(open_paren, len(code)):
        if code[index] == "(":
            depth += 1
        elif code[index] == ")":
            depth -= 1
            if depth == 0:
                return code[open_paren + 1 : index].strip()
    return code[open_paren + 1 :].strip()


def direct_reads(root: Path) -> Counter[tuple[str, str]]:
    found: Counter[tuple[str, str]] = Counter()
    for rel, text in production_files(root):
        if rel in GETENV_ALLOWED:
            continue
        for _, code in code_lines(text):
            for match in DIRECT_READ.finditer(code):
                found[(rel, call_argument(code, match.end() - 1))] += 1
    return found


def read_baseline(path: Path) -> Counter[tuple[str, str]]:
    entries: Counter[tuple[str, str]] = Counter()
    if not path.exists():
        return entries
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        rel, _, arg = line.partition("\t")
        entries[(rel, arg)] += 1
    return entries


def baseline_problems(root: Path, baseline: Path) -> list[str]:
    names = resolve_names(list(production_files(root)))
    actual = direct_reads(root)
    listed = read_baseline(baseline)
    problems: list[str] = []
    for key in sorted(set(actual) | set(listed)):
        rel, arg = key
        extra = actual[key] - listed[key]
        stale = listed[key] - actual[key]
        if extra > 0:
            problems.append(
                f"{rel}: new environment read getenv({arg}) x{extra}; read it through platform.paths instead "
                f"({baseline.name} only shrinks)"
            )
        if stale > 0:
            problems.append(f"{rel}: {baseline.name} lists getenv({arg}) x{stale} that the code no longer has; delete the line")
    for rel, arg in sorted(listed):
        name = arg[1:-1] if arg.startswith('"') and arg.endswith('"') else names.get(arg.split(".")[-1].removesuffix(".ptr"), "")
        if name in UTF8_ENV_NAMES or name in HOME_ENV_NAMES:
            problems.append(f"{rel}: {baseline.name} lists {name}, which must never be read through getenv")
    return problems


def render_baseline(root: Path) -> str:
    lines = []
    for (rel, arg), count in sorted(direct_reads(root).items()):
        lines.extend([f"{rel}\t{arg}"] * count)
    return "\n".join(lines) + "\n"


class WindowsPathEnvDiscipline(unittest.TestCase):
    def test_repository_reads_path_variables_through_platform_paths(self) -> None:
        self.assertEqual([], violations(ROOT))

    def test_repository_adds_no_getenv_read_beyond_the_baseline(self) -> None:
        self.assertEqual([], baseline_problems(ROOT, BASELINE))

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

    def test_scanner_flags_every_class_a_variable_and_the_url_overrides(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            names = (
                "METACODES_TASK_HINT",
                "METACODES_HOST_CHECK",
                "METACODES_ANSWERS",
                "SystemRoot",
                "METASK_SITE_URL",
                "METASK_GATEWAY_URL",
                "METACODES_OPENROUTER_URL",
                "METACODES_KG_STORE",
            )
            body = "".join(f"    _ = std.c.getenv(\"{name}\");\n" for name in names)
            (root / "packages/coding/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src/probe.zig").write_text(
                "const CHECK_ENV = \"METACODES_HOST_CHECK\";\n"
                "fn a() void {\n" + body + "    _ = std.c.getenv(CHECK_ENV);\n}\n"
                "test \"a test may set and read any of them\" {\n    _ = std.c.getenv(\"METACODES_TASK_HINT\");\n}\n",
                encoding="utf-8",
            )
            flagged = sorted(int(p.split(":")[1]) for p in violations(root))
            self.assertEqual(list(range(3, 3 + len(names) + 1)), flagged)

    def test_a_url_or_brace_inside_a_string_does_not_hide_the_code_after_a_test(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src/probe.zig").write_text(
                "test \"a URL and braces in strings\" {\n"
                "    const cases = .{ .endpoint = \"https://r.example/v1\" }, .{ .x = '}' };\n"
                "    const text = \"{ not a block\";\n"
                "    const brace = '{';\n"
                "    const lines =\n"
                "        \\\\ a line with } and // inside\n"
                "    ;\n"
                "    _ = std.c.getenv(\"METACODES_TASK_HINT\");\n"
                "}\n"
                "fn after() void {\n"
                "    _ = std.c.getenv(\"METACODES_TASK_HINT\"); // a comment with \"quotes\" and {\n"
                "    _ = std.c.getenv(\"METACODES_BRAND_NEW\");\n"
                "}\n",
                encoding="utf-8",
            )
            self.assertEqual([11], sorted(int(p.split(":")[1]) for p in violations(root)))
            self.assertEqual(
                {("packages/ai/src/probe.zig", '"METACODES_TASK_HINT"'): 1, ("packages/ai/src/probe.zig", '"METACODES_BRAND_NEW"'): 1},
                dict(direct_reads(root)),
            )

    def test_baseline_refuses_a_new_read_and_a_stale_entry_and_ignores_tests_and_paths(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src").mkdir(parents=True)
            (root / "packages/base/src/platform").mkdir(parents=True)
            (root / "packages/ai/src/probe.zig").write_text(
                "fn a() void {\n"
                "    _ = std.c.getenv(\"METACODES_LOG\");\n"
                "    _ = std.c.getenv(@ptrCast(&buffer));\n"
                "}\n"
                "test \"tests are not counted\" {\n    _ = std.c.getenv(\"METACODES_NEW\");\n}\n",
                encoding="utf-8",
            )
            (root / "packages/base/src/platform/paths.zig").write_text(
                "fn b() void {\n    _ = std.c.getenv(name);\n}\n", encoding="utf-8"
            )
            baseline = root / "baseline.tsv"
            baseline.write_text(render_baseline(root), encoding="utf-8")
            self.assertEqual(
                "packages/ai/src/probe.zig\t\"METACODES_LOG\"\npackages/ai/src/probe.zig\t@ptrCast(&buffer)\n",
                baseline.read_text(encoding="utf-8"),
            )
            self.assertEqual([], baseline_problems(root, baseline))

            probe = root / "packages/ai/src/probe.zig"
            probe.write_text(probe.read_text(encoding="utf-8").replace(
                "fn a() void {\n", "fn a() void {\n    _ = std.posix.getenv(\"METACODES_NEW\");\n"
            ), encoding="utf-8")
            problems = baseline_problems(root, baseline)
            self.assertEqual(1, len(problems), problems)
            self.assertIn("new environment read getenv(\"METACODES_NEW\")", problems[0])

            baseline.write_text(render_baseline(root) + "packages/ai/src/probe.zig\t\"METACODES_GONE\"\n", encoding="utf-8")
            problems = baseline_problems(root, baseline)
            self.assertEqual(1, len(problems), problems)
            self.assertIn("no longer has", problems[0])

            probe.write_text("fn a() void {\n    _ = std.c.getenv(\"METACODES_TASK_HINT\");\n}\n", encoding="utf-8")
            baseline.write_text(render_baseline(root), encoding="utf-8")
            problems = baseline_problems(root, baseline)
            self.assertEqual(1, len(problems), problems)
            self.assertIn("must never be read through getenv", problems[0])


if __name__ == "__main__":
    if sys.argv[1:] == ["--print-baseline"]:
        sys.stdout.write(render_baseline(ROOT))
    else:
        unittest.main()
