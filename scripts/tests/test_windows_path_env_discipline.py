from __future__ import annotations

import re
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCAN_ROOTS = ("apps", "packages", "src", "example")
TEST_SCAN_ROOTS = ("apps", "packages", "src", "tests")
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
    "METACODES_BASE_URL",
    "METASK_API_BASE_URL",
    "METACODES_KEY_CHECK_URL",
    "METACODE_API_KEYS_URL",
    "METACODE_OAUTH_TOKEN_URL",
    "METACODE_OAUTH_AUTHORIZE_URL",
    "METACODE_OAUTH_CLIENT_ID",
    "METACODE_OAUTH_SCOPE",
    "METASK_API_KEY",
)
HOME_ENV_NAMES = ("HOME", "USERPROFILE")
HOME_ALLOWED = {"packages/base/src/platform/paths.zig"}
PATH_ALLOWED = {"packages/base/src/platform/paths.zig"}
GETENV_ALLOWED = {"packages/base/src/platform/paths.zig"}
UTF8_PENDING_ALLOWLIST = {
    ("example/main.zig", "METACODES_BASE_URL"): "startup-only read; non-ASCII fails on Windows; deferred to Batch 2",
    ("packages/runner/src/headless.zig", "METACODES_BASE_URL"): "read once per headless run; deferred to Batch 3",
    ("packages/runner/src/startup.zig", "METACODES_BASE_URL"): "startup-only read; deferred to Batch 3",
    ("packages/runner/src/startup.zig", "METASK_API_KEY"): "CLI logout shell-key check via routing.nonEmptyEnv; deferred to Batch 3",
    ("packages/runner/src/routing.zig", "METASK_API_KEY"): "startup routing and login status check; deferred to Batch 3",
}
INDIRECT_UTF8_ALLOWLIST = {
    ("packages/coding/src/kg/autostart.zig", "METACODES_KG_CONFIG"): "array/loop helper bypass at line 512; deferred to Batch 2",
}
EXTERN_GETENV_W_PENDING_ALLOWLIST = {
    "packages/base/src/platform/exe_lookup.zig": "test-only extern at top level; deferred to Batch 4",
    "packages/base/src/util/toolchain.zig": "test-only extern at top level; deferred to Batch 4",
}
TEST_NEGATIVE_CONTROL_ALLOWED = {
    "packages/base/src/platform/paths.zig",
}
TEST_OPEN = re.compile(r"^\s*test\b.*\{\s*$")
CONST_STRING = re.compile(r"\b(?P<pub>pub\s+)?const\s+(?P<name>\w+)\s*=\s*\"(?P<value>[A-Za-z_]+)\"\s*;")
FN_HEADER = re.compile(r"\b(?P<pub>pub\s+)?fn\s+(?P<name>\w+)\(\s*(?:comptime\s+)?(?P<param>\w+)\s*:")
DIRECT_READ = re.compile(
    r"(?:(?<![A-Za-z0-9_.])(?:std\.(?:c|posix)|c|libc)\.getenv|"
    r"\bstd\.process\.(?:getEnvVarOwned|getEnvMap)|"
    r"\b(?:std\.c\.)?_wgetenv|"
    r"\bGetEnvironmentVariableA)\("
)
EXTERN_GETENV_W = re.compile(r'\bextern\s+"(?i:kernel32)"\s+fn\s+GetEnvironmentVariableW\b')
ARRAY_DECL_START = re.compile(r"\bconst\s+(?P<name>\w+)\s*(?::[^=]+)?=\s*(?:&?\s*\[[^\]]*\][^;{=]*|&?\s*\.)\{")
FOR_LOOP = re.compile(r"\b(?:inline\s+)?for\s*\((?P<inputs>[^)]+)\)\s*\|(?P<captures>[^|]+)\|")
INDEX_EXPR = re.compile(r"^(?P<arr>\w+)\s*\[")
STRING_LIT = re.compile(r'"([^"\\]*)"')
IDENT_TOKEN = re.compile(r"\b([A-Za-z_]\w*)\b")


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


def inline_test_lines(text: str):
    depth = 0
    test_depth: int | None = None
    for number, line in enumerate(text.splitlines(), start=1):
        if test_depth is None and TEST_OPEN.match(line):
            test_depth = depth
        code, bare = split_line(line)
        depth += bare.count("{") - bare.count("}")
        if test_depth is not None:
            yield number, code
            if depth <= test_depth:
                test_depth = None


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


def test_direct_reads(root: Path) -> Counter[tuple[str, str]]:
    found: Counter[tuple[str, str]] = Counter()
    for scan_root in TEST_SCAN_ROOTS:
        base = root / scan_root
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.zig")):
            rel = path.relative_to(root).as_posix()
            if rel in TEST_NEGATIVE_CONTROL_ALLOWED:
                continue
            text = path.read_text(encoding="utf-8")
            is_test_file = path.name.endswith("_test.zig") or "/tests/" in rel or "/test/" in rel or scan_root == "tests"
            lines = (
                ((n, split_line(line)[0]) for n, line in enumerate(text.splitlines(), start=1))
                if is_test_file
                else inline_test_lines(text)
            )
            for _, code in lines:
                for match in DIRECT_READ.finditer(code):
                    found[(rel, call_argument(code, match.end() - 1))] += 1
    return found


def resolve_names(files) -> tuple[dict[str, str], dict[str, dict[str, str]]]:
    pub_names: dict[str, str] = {}
    per_file: dict[str, dict[str, str]] = {}
    for rel, text in files:
        local: dict[str, str] = {}
        for _, line in code_lines(text):
            for match in CONST_STRING.finditer(line):
                name = match.group("name")
                value = match.group("value")
                local[name] = value
                if match.group("pub"):
                    pub_names[name] = value
        per_file[rel] = local
    return pub_names, per_file


def _lookup_name(rel: str, arg: str, pub_names: dict[str, str], per_file: dict[str, dict[str, str]]) -> str:
    if arg.startswith('"') and arg.endswith('"'):
        return arg[1:-1]
    stripped = arg.removesuffix(".ptr").strip()
    if "." in stripped:
        return pub_names.get(stripped.split(".")[-1], "")
    local = per_file.get(rel, {})
    if stripped in local:
        return local[stripped]
    return pub_names.get(stripped, "")


def wrappers(files) -> tuple[set[str], dict[str, set[str]]]:
    pub_found: set[str] = set()
    per_file: dict[str, set[str]] = {}
    for rel, text in files:
        local: set[str] = {"getenv"}
        lines = text.splitlines()
        for index, line in enumerate(lines):
            header = FN_HEADER.search(line)
            if not header:
                continue
            body = "\n".join(lines[index : index + 8])
            if re.search(rf"getenv\(\s*{header.group('param')}(\.ptr)?\s*\)", body):
                local.add(header.group("name"))
                if header.group("pub"):
                    pub_found.add(header.group("name"))
        per_file[rel] = local
    return pub_found, per_file


def _protected_names_in_initializer(snippet: str, names: dict[str, str], protected: set[str]) -> set[str]:
    found: set[str] = set()
    for literal in STRING_LIT.findall(snippet):
        if literal in protected:
            found.add(literal)
    for ident in IDENT_TOKEN.findall(STRING_LIT.sub("", snippet)):
        resolved = names.get(ident, "")
        if resolved in protected:
            found.add(resolved)
    return found


def _strip_input_var(raw: str) -> str:
    token = raw.strip().lstrip("&").strip()
    token = token.split("[", 1)[0].strip()
    return token


def _strip_capture_var(raw: str) -> str:
    return raw.strip().lstrip("*").strip()


def violations(
    root: Path,
    pending_utf8: dict[tuple[str, str], str] | None = None,
    pending_indirect: dict[tuple[str, str], str] | None = None,
    pending_extern_w: dict[str, str] | None = None,
) -> list[str]:
    if pending_utf8 is None:
        pending_utf8 = UTF8_PENDING_ALLOWLIST if root == ROOT else {}
    if pending_indirect is None:
        pending_indirect = INDIRECT_UTF8_ALLOWLIST if root == ROOT else {}
    if pending_extern_w is None:
        pending_extern_w = EXTERN_GETENV_W_PENDING_ALLOWLIST if root == ROOT else {}
    files = list(production_files(root))
    pub_names, per_file_names = resolve_names(files)
    pub_wrappers, per_file_wrappers = wrappers(files)
    protected = set(UTF8_ENV_NAMES) | set(HOME_ENV_NAMES)
    problems: list[str] = []
    seen_pending_utf8: set[tuple[str, str]] = set()
    seen_pending_indirect: set[tuple[str, str]] = set()
    seen_pending_extern_w: set[str] = set()
    for rel, text in files:
        local_names = per_file_names.get(rel, {})
        combined_names = pub_names | local_names
        local_call_names = sorted(per_file_wrappers.get(rel, {"getenv"}), key=len, reverse=True)
        local_pattern = "|".join(local_call_names)
        parts = [rf"(?<![A-Za-z0-9_.])(?:(?:std\.(?:c|posix)|c|libc)\.)?(?:{local_pattern})\(\s*(?P<arg>[^,()]+?)\s*\)"]
        if pub_wrappers:
            pub_pattern = "|".join(sorted(pub_wrappers, key=len, reverse=True))
            parts.append(rf"\b[A-Za-z_]\w*\.(?:{pub_pattern})\(\s*(?P<pub_arg>[^,()]+?)\s*\)")
        call = re.compile("|".join(parts))
        array_vars: dict[str, set[str]] = {}
        loop_vars: dict[str, tuple[set[str], int]] = {}
        pending_decl_var: str | None = None
        pending_decl_buf: list[str] = []
        depth = 0
        for number, line in code_lines(text):
            if EXTERN_GETENV_W.search(line) and rel not in GETENV_ALLOWED:
                if rel in pending_extern_w:
                    seen_pending_extern_w.add(rel)
                else:
                    problems.append(
                        f"{rel}:{number}: extern GetEnvironmentVariableW outside platform/paths.zig; "
                        "read environment variables through platform.paths"
                    )

            if pending_decl_var is not None:
                pending_decl_buf.append(line)
                if ";" in line:
                    matched = _protected_names_in_initializer(" ".join(pending_decl_buf), combined_names, protected)
                    if matched:
                        array_vars[pending_decl_var] = matched
                    pending_decl_var = None
                    pending_decl_buf = []
            else:
                decl = ARRAY_DECL_START.search(line)
                if decl:
                    var_name = decl.group("name")
                    snippet = line[decl.start() :]
                    if ";" in snippet:
                        matched = _protected_names_in_initializer(snippet, combined_names, protected)
                        if matched:
                            array_vars[var_name] = matched
                    else:
                        pending_decl_var = var_name
                        pending_decl_buf = [snippet]

            for loop_match in FOR_LOOP.finditer(line):
                inputs = [_strip_input_var(item) for item in loop_match.group("inputs").split(",")]
                captures = [_strip_capture_var(item) for item in loop_match.group("captures").split(",")]
                for inp, cap in zip(inputs, captures):
                    if inp in array_vars and cap:
                        loop_vars[cap] = (array_vars[inp], depth)

            for match in call.finditer(line):
                arg = match.group("arg") if match.group("arg") is not None else match.group("pub_arg")
                name = _lookup_name(rel, arg, pub_names, per_file_names)
                if name in UTF8_ENV_NAMES and rel not in PATH_ALLOWED:
                    if (rel, name) in pending_utf8:
                        seen_pending_utf8.add((rel, name))
                    else:
                        problems.append(
                            f"{rel}:{number}: {name} read through getenv; use platform.paths.envUtf8 or envOwnedZ (value), "
                            "envRaw (no allocator), envInterned (process lifetime) or envIsSet/envIsPresent (presence)"
                        )
                if arg.strip('"') in HOME_ENV_NAMES and rel not in HOME_ALLOWED:
                    problems.append(f"{rel}:{number}: {arg} read through getenv; use platform.paths.homeDir()")

                indirect_names: set[str] = set()
                bare_arg = arg.split(".")[-1].removesuffix(".ptr").strip()
                if bare_arg in loop_vars:
                    indirect_names |= loop_vars[bare_arg][0]
                idx_match = INDEX_EXPR.match(arg.strip())
                if idx_match and idx_match.group("arr") in array_vars:
                    indirect_names |= array_vars[idx_match.group("arr")]
                for env_name in sorted(indirect_names):
                    if env_name in UTF8_ENV_NAMES and rel in PATH_ALLOWED:
                        continue
                    if env_name in HOME_ENV_NAMES and rel in HOME_ALLOWED:
                        continue
                    if (rel, env_name) in pending_indirect:
                        seen_pending_indirect.add((rel, env_name))
                    else:
                        problems.append(
                            f"{rel}:{number}: {env_name} read indirectly through getenv via {arg}; "
                            "use platform.paths instead"
                        )

            _, bare_line = split_line(line)
            depth += bare_line.count("{") - bare_line.count("}")
            stale_loops = [k for k, (_, d) in loop_vars.items() if depth <= d and "}" in bare_line]
            for k in stale_loops:
                del loop_vars[k]

    for rel, name in sorted(set(pending_utf8) - seen_pending_utf8):
        problems.append(f"{rel}: UTF8_PENDING_ALLOWLIST lists {name} that is no longer read through getenv; remove it")
    for rel, name in sorted(set(pending_indirect) - seen_pending_indirect):
        problems.append(f"{rel}: INDIRECT_UTF8_ALLOWLIST lists {name} that is no longer read indirectly; remove it")
    for rel in sorted(set(pending_extern_w) - seen_pending_extern_w):
        problems.append(f"{rel}: EXTERN_GETENV_W_PENDING_ALLOWLIST lists stale entry; remove it")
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


def baseline_problems(
    root: Path,
    baseline: Path,
    pending_utf8: dict[tuple[str, str], str] | None = None,
) -> list[str]:
    if pending_utf8 is None:
        pending_utf8 = UTF8_PENDING_ALLOWLIST if root == ROOT else {}
    pub_names, per_file_names = resolve_names(list(production_files(root)))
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
        name = _lookup_name(rel, arg, pub_names, per_file_names)
        if (name in UTF8_ENV_NAMES or name in HOME_ENV_NAMES) and (rel, name) not in pending_utf8:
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
                "METACODES_BASE_URL",
                "METASK_API_BASE_URL",
                "METACODES_KEY_CHECK_URL",
                "METACODE_API_KEYS_URL",
                "METACODE_OAUTH_TOKEN_URL",
                "METACODE_OAUTH_AUTHORIZE_URL",
                "METACODE_OAUTH_CLIENT_ID",
                "METACODE_OAUTH_SCOPE",
                "METASK_API_KEY",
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

    def test_scanner_flags_indirect_array_loop_bypass_and_honors_explicit_allowlist(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src/bypass.zig").write_text(
                "fn leak(slots: *[2]?[]const u8) void {\n"
                "    const names = [_][*:0]const u8{ \"METACODES_KG_URL\", \"METACODES_KG_CONFIG\" };\n"
                "    for (names, slots) |name, *slot| {\n"
                "        slot.* = if (std.c.getenv(name)) |_| null else null;\n"
                "    }\n"
                "}\n",
                encoding="utf-8",
            )
            problems = violations(root)
            self.assertEqual(1, len(problems), problems)
            self.assertIn("packages/coding/src/bypass.zig:4: METACODES_KG_CONFIG read indirectly", problems[0])

            allowed = {("packages/coding/src/bypass.zig", "METACODES_KG_CONFIG"): "pending"}
            self.assertEqual([], violations(root, pending_indirect=allowed))

            stale = {("packages/coding/src/bypass.zig", "METACODES_AUTH_FILE"): "stale"}
            stale_problems = violations(root, pending_indirect=allowed | stale)
            self.assertEqual(1, len(stale_problems), stale_problems)
            self.assertIn("INDIRECT_UTF8_ALLOWLIST", stale_problems[0])

    def test_scanner_flags_wgetenv_get_env_a_get_env_map_c_getenv_and_extern_w(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src/alt.zig").write_text(
                "extern \"kernel32\" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;\n"
                "fn a(allocator: std.mem.Allocator) void {\n"
                "    _ = _wgetenv(\"A\");\n"
                "    _ = GetEnvironmentVariableA(\"B\", &buf, 1);\n"
                "    _ = std.process.getEnvMap(allocator);\n"
                "    _ = c.getenv(\"D\");\n"
                "}\n",
                encoding="utf-8",
            )
            baseline = root / "baseline.tsv"
            baseline.write_text("", encoding="utf-8")
            reads = direct_reads(root)
            self.assertEqual(4, sum(reads.values()), reads)
            problems = baseline_problems(root, baseline)
            self.assertEqual(4, len(problems), problems)
            ext_problems = violations(root)
            self.assertEqual(1, len(ext_problems), ext_problems)
            self.assertIn("extern GetEnvironmentVariableW", ext_problems[0])

    def test_scanner_struct_header_does_not_swallow_following_array_decl(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/coding/src/after_struct.zig").write_text(
                "const Foo = struct {\n"
                "    const names = [_][*:0]const u8{ \"METACODES_KG_CONFIG\" };\n"
                "    fn run() void {\n"
                "        for (names) |name| {\n"
                "            _ = std.c.getenv(name);\n"
                "        }\n"
                "    }\n"
                "};\n",
                encoding="utf-8",
            )
            problems = violations(root)
            self.assertEqual(1, len(problems), problems)
            self.assertIn("packages/coding/src/after_struct.zig:5: METACODES_KG_CONFIG read indirectly", problems[0])

    def test_scanner_flags_case_insensitive_kernel32_extern_w(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src/win_case.zig").write_text(
                "extern \"Kernel32\" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;\n"
                "extern \"KERNEL32\" fn GetEnvironmentVariableW(lpName: [*:0]const u16, lpBuffer: [*]u16, nSize: u32) callconv(.winapi) u32;\n",
                encoding="utf-8",
            )
            problems = violations(root)
            self.assertEqual(2, len(problems), problems)
            self.assertTrue(all("extern GetEnvironmentVariableW" in p for p in problems), problems)

    def test_test_scanner_detects_direct_reads_in_test_files_and_inline_tests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for scan_root in TEST_SCAN_ROOTS:
                (root / scan_root).mkdir(parents=True, exist_ok=True)
            (root / "packages/base/src/platform").mkdir(parents=True, exist_ok=True)
            (root / "packages/base/src/platform/paths.zig").write_text(
                "test \"negative control\" {\n    _ = std.c.getenv(\"METACODES_TEST_ENV_UTF8_WIDE\");\n}\n",
                encoding="utf-8",
            )
            (root / "packages/ai/src").mkdir(parents=True, exist_ok=True)
            (root / "packages/ai/src/mod.zig").write_text(
                "fn prod() void { _ = std.c.getenv(\"IGNORED_IN_TEST_SCAN\"); }\n"
                "test \"inline\" {\n    _ = std.c.getenv(\"INLINE_VAR\");\n}\n",
                encoding="utf-8",
            )
            (root / "tests/component").mkdir(parents=True, exist_ok=True)
            (root / "tests/component/sample_test.zig").write_text(
                "test \"ext\" {\n    _ = std.c.getenv(\"COMPONENT_VAR\");\n}\n",
                encoding="utf-8",
            )
            reads = test_direct_reads(root)
            self.assertEqual(
                {
                    ("packages/ai/src/mod.zig", '"INLINE_VAR"'): 1,
                    ("tests/component/sample_test.zig", '"COMPONENT_VAR"'): 1,
                },
                dict(reads),
            )


if __name__ == "__main__":
    if sys.argv[1:] == ["--print-baseline"]:
        sys.stdout.write(render_baseline(ROOT))
    else:
        unittest.main()
