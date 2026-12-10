from __future__ import annotations

import json
import posixpath
import re
import shlex
from typing import Any, Dict, Iterable, List, Optional, Tuple

from . import data, trace_cards

ARG_EXTRACT_KEYS = (
    "cmd",
    "command",
    "file_path",
    "path",
    "filepath",
    "filename",
    "target_file",
    "pattern",
    "query",
    "glob",
    "subject",
    "description",
    "name",
    "chars",
    "input",
    "patch",
    "diff",
    "url",
    "prompt",
)
ARG_EXTRACT_RE = re.compile(
    r'"(' + "|".join(ARG_EXTRACT_KEYS) + r')"\s*:\s*"((?:[^"\\]|\\.)*)'
)
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
WRAPPER_CMDS = frozenset({"env", "sudo", "time", "nice", "nohup", "stdbuf", "command"})
SETUP_CMDS = frozenset({"cd", "export", "set", "unset", "source", ".", "true", ":"})
READ_TOOLS = frozenset({
    "read",
    "read_file",
    "view_file",
    "view",
    "cat",
    "ls",
    "list_dir",
    "list_files",
})
SEARCH_TOOLS = frozenset({
    "grep",
    "ripgrep",
    "rg",
    "search",
    "search_files",
    "codebase_search",
    "glob",
    "find",
    "find_files",
    "websearch",
    "web_search",
    "webfetch",
    "web_fetch",
})
EXTRA_EDIT_TOOLS = frozenset({
    "applypatch",
    "multi_edit",
    "replace",
    "create_file",
    "patch",
    "notebook_edit",
})
PLAN_TOOLS = frozenset({
    "taskcreate",
    "taskupdate",
    "taskget",
    "tasklist",
    "taskstop",
    "todowrite",
    "todo_write",
    "update_plan",
    "agent",
    "task",
    "taskbatch",
    "subagent",
    "skill",
    "kgremember",
    "enterworktree",
    "exitworktree",
})
READ_SHELL_CMDS = frozenset({
    "ls",
    "ll",
    "la",
    "dir",
    "tree",
    "pwd",
    "find",
    "fd",
    "locate",
    "stat",
    "file",
    "wc",
    "du",
    "df",
    "realpath",
    "readlink",
    "dirname",
    "basename",
    "cat",
    "head",
    "tail",
    "nl",
    "less",
    "more",
    "awk",
    "cut",
    "sort",
    "uniq",
    "tr",
    "jq",
    "yq",
    "xxd",
    "hexdump",
    "od",
    "strings",
    "rg",
    "grep",
    "egrep",
    "fgrep",
    "ag",
    "ack",
    "env",
    "printenv",
    "which",
    "whereis",
    "type",
    "uname",
    "id",
    "whoami",
    "ps",
    "ss",
    "netstat",
    "lsof",
    "free",
    "nproc",
    "lscpu",
    "hostname",
    "echo",
    "printf",
})
FILE_READ_CMDS = frozenset({"cat", "head", "tail", "nl", "less", "more", "stat", "file", "wc"})
TEST_SHELL_CMDS = frozenset({
    "pytest",
    "py.test",
    "nosetests",
    "tox",
    "nox",
    "jest",
    "vitest",
    "mocha",
    "rspec",
    "phpunit",
    "ctest",
    "bats",
    "make",
    "cmake",
    "ninja",
    "meson",
    "gcc",
    "g++",
    "clang",
    "clang++",
    "rustc",
    "javac",
    "tsc",
    "ruff",
    "flake8",
    "pylint",
    "mypy",
    "pyright",
    "eslint",
    "shellcheck",
    "diff",
    "cmp",
    "curl",
})
EDIT_SHELL_CMDS = frozenset({
    "apply_patch",
    "patch",
    "cp",
    "mv",
    "rm",
    "mkdir",
    "touch",
    "chmod",
    "chown",
    "ln",
    "install",
})
GIT_READ_SUBCMDS = frozenset({
    "status",
    "log",
    "diff",
    "show",
    "reflog",
    "ls-files",
    "blame",
    "rev-parse",
    "remote",
    "describe",
    "shortlog",
    "cat-file",
    "for-each-ref",
})
GIT_EDIT_SUBCMDS = frozenset({
    "checkout",
    "switch",
    "reset",
    "apply",
    "commit",
    "merge",
    "rebase",
    "cherry-pick",
    "stash",
    "restore",
    "add",
    "rm",
    "am",
    "revert",
    "tag",
})
APPLY_PATCH_LINE_RE = re.compile(r"^\*\*\*\s+(?:Update File|Add File|Delete File|Move to):\s*(.+?)\s*$")
UNIFIED_DIFF_LINE_RE = re.compile(r"^\+\+\+\s+(?:b/)?(.+?)(?:\t.*)?$")
HEREDOC_RE = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
PY_WRITE_RE = re.compile(r"(?:\.write_text\(|\.write_bytes\(|open\([^)]*['\"][wax+])")
PY_TEST_RE = re.compile(r"\b(?:pytest|unittest|assert)\b")
TEST_SCRIPT_RE = re.compile(r"(?:^|[/._-])(?:test|tests|verify|check)(?:[/._-]|$)", re.I)
WORKSPACE_PREFIXES = ("/workspace/", "/work/", "/app/", "/repo/", "/root/")
GIT_VALUE_FLAGS = frozenset({"-C", "-c", "--git-dir", "--work-tree", "--namespace"})
CATEGORY_PRIORITY = {"test": 5, "edit": 4, "exec": 3, "read": 2, "plan": 1}
BEHAVIOR_CATEGORIES = ("read", "edit", "test", "exec", "plan", "think", "user")


def _clip_text(text: str, limit: int) -> str:
    clean = " ".join(text.split())
    return clean if len(clean) <= limit else clean[: limit - 1] + "…"


def _strip_matching_quotes(text: str) -> str:
    s = text.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ("'", '"'):
        return s[1:-1]
    return s


def _normalize_path(raw: str) -> str:
    text = _strip_matching_quotes(raw)
    if not text:
        return ""
    for prefix in WORKSPACE_PREFIXES:
        if text.startswith(prefix):
            text = text[len(prefix):]
            break
    is_abs = text.startswith("/")
    norm = posixpath.normpath(text)
    if norm == ".":
        return "."
    if not is_abs and norm.startswith("./"):
        norm = norm[2:]
    return norm


def _display_path(norm: str, limit: int = 34) -> str:
    if not norm:
        return ""
    if len(norm) <= limit:
        return norm
    parts = [part for part in norm.split("/") if part]
    if len(parts) > 2:
        short = "/".join(parts[-2:])
        if len(short) <= limit:
            return short
    return _clip_text(norm, limit)


def _dedupe(items: Iterable[str], limit: int = 24) -> List[str]:
    out: List[str] = []
    seen = set()
    for item in items:
        if item and item not in seen:
            seen.add(item)
            out.append(item)
            if len(out) >= limit:
                break
    return out


def _parse_arguments(arguments: Any) -> Tuple[Dict[str, Any], str]:
    if isinstance(arguments, dict):
        return arguments, ""
    if not isinstance(arguments, str):
        return {}, ""
    stripped = arguments.strip()
    if not stripped:
        return {}, ""
    if stripped[0] == "{":
        try:
            parsed = json.loads(stripped)
            if isinstance(parsed, dict):
                return parsed, ""
        except ValueError:
            pass
        extracted: Dict[str, Any] = {}
        for match in ARG_EXTRACT_RE.finditer(stripped):
            key, raw_val = match.group(1), match.group(2)
            if key in extracted:
                continue
            try:
                extracted[key] = json.loads('"' + raw_val + '"')
            except ValueError:
                extracted[key] = raw_val
        return extracted, stripped
    return {}, stripped


def _extract_patch_files(text: str) -> List[str]:
    apply_paths: List[str] = []
    unified_paths: List[str] = []
    for raw_line in text.splitlines():
        line = raw_line.rstrip("\r\n")
        m_apply = APPLY_PATCH_LINE_RE.match(line)
        if m_apply:
            candidate = _normalize_path(m_apply.group(1))
            if candidate and candidate != "/dev/null":
                apply_paths.append(candidate)
            continue
        m_diff = UNIFIED_DIFF_LINE_RE.match(line)
        if m_diff:
            raw_target = m_diff.group(1).strip()
            if raw_target and raw_target != "/dev/null":
                candidate = _normalize_path(raw_target)
                if candidate and candidate != "/dev/null":
                    unified_paths.append(candidate)
    chosen = apply_paths if apply_paths else unified_paths
    return _dedupe(chosen, 24)


def _read_shell_word(text: str, pos: int) -> Tuple[str, int]:
    n = len(text)
    while pos < n and text[pos].isspace():
        pos += 1
    out: List[str] = []
    in_single = False
    in_double = False
    while pos < n:
        ch = text[pos]
        if in_single:
            if ch == "'":
                in_single = False
            else:
                out.append(ch)
            pos += 1
            continue
        if in_double:
            if ch == "\\" and pos + 1 < n:
                out.append(text[pos + 1])
                pos += 2
                continue
            if ch == '"':
                in_double = False
            else:
                out.append(ch)
            pos += 1
            continue
        if ch.isspace() or ch in "|;&<>()":
            break
        if ch == "'":
            in_single = True
            pos += 1
            continue
        if ch == '"':
            in_double = True
            pos += 1
            continue
        if ch == "\\" and pos + 1 < n:
            out.append(text[pos + 1])
            pos += 2
            continue
        out.append(ch)
        pos += 1
    return "".join(out), pos


def _extract_redirects(stage: str) -> Tuple[str, List[str]]:
    out: List[str] = []
    files: List[str] = []
    n = len(stage)
    i = 0
    in_single = False
    in_double = False
    while i < n:
        ch = stage[i]
        if in_single:
            out.append(ch)
            if ch == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(stage[i + 1])
                i += 2
                continue
            if ch == '"':
                in_double = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            out.append(ch)
            out.append(stage[i + 1])
            i += 2
            continue
        if ch == "'":
            in_single = True
            out.append(ch)
            i += 1
            continue
        if ch == '"':
            in_double = True
            out.append(ch)
            i += 1
            continue

        at_boundary = i == 0 or stage[i - 1].isspace() or stage[i - 1] in ";|&("
        j = i
        if at_boundary and ch.isdigit() and i + 1 < n and stage[i + 1] == ">":
            j = i + 1
        elif at_boundary and ch == "&" and i + 1 < n and stage[i + 1] == ">":
            j = i + 1
        elif ch != ">":
            out.append(ch)
            i += 1
            continue

        op_end = j + 1
        if op_end < n and stage[op_end] in (">", "|"):
            op_end += 1
        if op_end < n and stage[op_end] == "&":
            k = op_end + 1
            while k < n and (stage[k].isalnum() or stage[k] == "-"):
                k += 1
            out.append(" ")
            i = k
            continue

        word, next_pos = _read_shell_word(stage, op_end)
        if word:
            if not word.startswith("/dev/") and not word.isdigit():
                norm = _normalize_path(word)
                if norm and not norm.startswith("/dev/"):
                    files.append(norm)
            out.append(" ")
            i = next_pos
            continue
        out.append(ch)
        i += 1
    return " ".join("".join(out).split()), _dedupe(files, 12)


def _split_unquoted(text: str, *, split_lists: bool, split_pipes: bool) -> List[str]:
    parts: List[str] = []
    buf: List[str] = []
    n = len(text)
    i = 0
    in_single = False
    in_double = False
    paren_depth = 0
    while i < n:
        ch = text[i]
        if in_single:
            buf.append(ch)
            if ch == "'":
                in_single = False
            i += 1
            continue
        if in_double:
            buf.append(ch)
            if ch == "\\" and i + 1 < n:
                buf.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_double = False
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            buf.append(ch)
            buf.append(text[i + 1])
            i += 2
            continue
        if ch == "'":
            in_single = True
            buf.append(ch)
            i += 1
            continue
        if ch == '"':
            in_double = True
            buf.append(ch)
            i += 1
            continue
        if ch == "(":
            paren_depth += 1
            buf.append(ch)
            i += 1
            continue
        if ch == ")" and paren_depth > 0:
            paren_depth -= 1
            buf.append(ch)
            i += 1
            continue
        if paren_depth == 0:
            if ch == "#" and (i == 0 or text[i - 1].isspace()):
                break
            if split_lists:
                if text[i : i + 2] in ("&&", "||"):
                    part = "".join(buf).strip()
                    if part:
                        parts.append(part)
                    buf = []
                    i += 2
                    continue
                if ch == ";":
                    part = "".join(buf).strip()
                    if part:
                        parts.append(part)
                    buf = []
                    i += 1
                    continue
            if split_pipes:
                if ch == "|" and (i + 1 >= n or text[i + 1] != "|") and (i == 0 or text[i - 1] != "|"):
                    part = "".join(buf).strip()
                    if part:
                        parts.append(part)
                    buf = []
                    i += 1
                    continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        parts.append(tail)
    return parts


def _split_shell_segments(raw_cmd: str) -> List[str]:
    segments: List[str] = []
    lines = raw_cmd.splitlines()
    heredoc_end: Optional[str] = None
    for line in lines:
        if heredoc_end is not None:
            if line.strip() == heredoc_end:
                heredoc_end = None
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        hd = HEREDOC_RE.search(stripped)
        if hd:
            heredoc_end = hd.group(2)
            for part in _split_unquoted(stripped, split_lists=True, split_pipes=False):
                if part and not part.startswith("#"):
                    segments.append(part)
            continue
        for part in _split_unquoted(stripped, split_lists=True, split_pipes=False):
            if part and not part.startswith("#"):
                segments.append(part)
    return segments


def _split_pipeline(segment: str) -> List[str]:
    return _split_unquoted(segment, split_lists=False, split_pipes=True)


def _git_subcommand(args: List[str]) -> str:
    idx = 0
    while idx < len(args):
        tok = args[idx]
        if tok in GIT_VALUE_FLAGS:
            idx += 2
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        return tok.lower()
    return ""


def _sed_file_args(args: List[str]) -> List[str]:
    has_expr_flag = any(a in {"-e", "-f"} for a in args)
    files: List[str] = []
    skipped_expr = has_expr_flag
    idx = 0
    while idx < len(args):
        tok = args[idx]
        if tok in {"-e", "-f"}:
            idx += 2
            continue
        if tok == "-i":
            idx += 1
            if idx < len(args) and args[idx] == "":
                idx += 1
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        if not skipped_expr:
            skipped_expr = True
            idx += 1
            continue
        if _looks_like_file(tok):
            files.append(_normalize_path(tok))
        idx += 1
    return _dedupe(files, 12)


def _tokenize_command(segment: str) -> List[str]:
    try:
        tokens = shlex.split(segment, posix=True)
    except ValueError:
        tokens = segment.split()
    pos = 0
    while pos < len(tokens):
        tok = tokens[pos]
        if ENV_ASSIGN_RE.match(tok):
            pos += 1
            continue
        base = tok.rsplit("/", 1)[-1].lower()
        if base in WRAPPER_CMDS:
            pos += 1
            while pos < len(tokens) and tokens[pos].startswith("-"):
                pos += 1
            continue
        if base == "timeout":
            pos += 1
            while pos < len(tokens) and tokens[pos].startswith("-"):
                pos += 1
            if pos < len(tokens):
                pos += 1
            continue
        break
    return tokens[pos:]


def _looks_like_file(token: str) -> bool:
    if not token or token.startswith("-") or token in {"|", ">", ">>", "<", "2>&1"}:
        return False
    if token.startswith(("/dev/", "http://", "https://", "s/", "y/")):
        return False
    if token.isdigit():
        return False
    return "/" in token or "." in token


def _shell_inline_script(args: List[str]) -> str:
    idx = 0
    while idx < len(args):
        tok = args[idx]
        if tok == "-c" or (tok.startswith("-") and not tok.startswith("--") and "c" in tok[1:]):
            return args[idx + 1] if idx + 1 < len(args) else ""
        if tok.startswith("-"):
            idx += 1
            continue
        break
    return ""


def _classify_shell_stage(stage: str, full_cmd: str, depth: int = 0) -> Tuple[str, str, List[str], List[str]]:
    cleaned, redirect_files = _extract_redirects(stage)
    display = _clip_text(cleaned or stage, 36)
    tokens = _tokenize_command(cleaned)
    if not tokens:
        if redirect_files:
            return "edit", f"写 {_display_path(redirect_files[0])}", redirect_files, []
        return "read", _clip_text(stage, 36), [], []
    cmd = tokens[0].rsplit("/", 1)[-1].lower()
    args = tokens[1:]

    cat, summary, cmd_edited, read_files = _classify_command_tokens(cmd, args, display, full_cmd, depth)
    all_edited = _dedupe(cmd_edited + redirect_files, 12)
    if redirect_files and cat == "read":
        return "edit", f"写 {_display_path(redirect_files[0])}", all_edited, read_files
    return cat, summary, all_edited, read_files


def _classify_command_tokens(
    cmd: str,
    args: List[str],
    display: str,
    full_cmd: str,
    depth: int,
) -> Tuple[str, str, List[str], List[str]]:
    if cmd == "apply_patch":
        patched = _extract_patch_files(full_cmd)
        summary = (
            f"补丁 {_display_path(patched[0])}" + (f" +{len(patched) - 1}" if len(patched) > 1 else "")
            if patched
            else "apply_patch"
        )
        return "edit", summary, patched, []

    if cmd == "tee":
        targets = _dedupe(
            [_normalize_path(a) for a in args if not a.startswith("-") and a != "-" and not a.startswith("/dev/")],
            12,
        )
        summary = f"写 {_display_path(targets[0])}" if targets else display
        return "edit", summary, targets, []

    if cmd in TEST_SHELL_CMDS:
        return "test", display, [], []

    if cmd in {"python", "python3", "pypy3"} or (cmd == "uv" and args[:1] == ["run"]):
        py_args = args[1:] if cmd == "uv" else args
        if py_args and py_args[0].rsplit("/", 1)[-1].lower() in {"python", "python3"}:
            py_args = py_args[1:]
        if "--version" in py_args or "-V" in py_args:
            return "read", display, [], []
        if len(py_args) >= 2 and py_args[0] == "-m" and py_args[1].lower() in {
            "pytest",
            "unittest",
            "doctest",
            "mypy",
            "ruff",
            "flake8",
            "compileall",
            "py_compile",
        }:
            return "test", display, [], []
        if len(py_args) >= 2 and py_args[0] == "-c":
            snippet = py_args[1]
            if PY_WRITE_RE.search(snippet):
                return "edit", display, [], []
            if PY_TEST_RE.search(snippet):
                return "test", display, [], []
        script_arg = next((a for a in py_args if not a.startswith("-")), "")
        if script_arg and TEST_SCRIPT_RE.search(script_arg):
            return "test", display, [], []
        return "exec", display, [], []

    if cmd in {"cargo", "go", "zig", "npm", "yarn", "pnpm", "bun", "mvn", "gradle", "gradlew", "dotnet", "bundle"}:
        sub = args[0].lower() if args else ""
        sub2 = args[1].lower() if len(args) > 1 else ""
        if sub in {"test", "check", "clippy", "build", "vet", "lint", "verify", "typecheck"}:
            return "test", display, [], []
        if sub == "run" and any(k in sub2 for k in ("test", "build", "lint", "check", "typecheck")):
            return "test", display, [], []
        if sub == "exec" and sub2 in {"rspec", "pytest", "rake"}:
            return "test", display, [], []
        if "--version" in args or sub == "version":
            return "read", display, [], []
        return "exec", display, [], []

    if cmd in {"bash", "sh", "zsh"}:
        inline = _shell_inline_script(args)
        if inline and depth < 2:
            sub_cat, sub_sum, _, sub_ed, sub_rd = _analyze_shell_command(inline, depth + 1)
            return sub_cat, sub_sum, sub_ed, sub_rd
        script_arg = next((a for a in args if not a.startswith("-")), "")
        if script_arg and TEST_SCRIPT_RE.search(script_arg):
            return "test", display, [], []

    if cmd == "git":
        sub = _git_subcommand(args)
        if sub in GIT_EDIT_SUBCMDS or (sub == "branch" and any(f in args for f in ("-d", "-D", "-m", "-M"))):
            return "edit", display, [], []
        if sub in GIT_READ_SUBCMDS or sub == "branch" or "--version" in args:
            return "read", display, [], []
        return "exec", display, [], []

    if cmd in {"sed", "perl"}:
        has_inplace = any(a == "-i" or a.startswith("-i") for a in args)
        file_args = _sed_file_args(args)
        if has_inplace:
            summary = f"改 {_display_path(file_args[-1])}" if file_args else display
            return "edit", summary, file_args, []
        return "read", display, [], file_args

    if cmd in EDIT_SHELL_CMDS:
        file_args = [_normalize_path(a) for a in args if _looks_like_file(a)]
        return "edit", display, _dedupe(file_args[-1:] if file_args else [], 12), []

    if cmd in {"pip", "pip3"} and args[:1] in (["list"], ["show"], ["freeze"]):
        return "read", display, [], []

    if cmd in READ_SHELL_CMDS or "--version" in args or "-V" in args:
        read_files: List[str] = []
        if cmd in FILE_READ_CMDS:
            read_files = _dedupe([_normalize_path(a) for a in args if _looks_like_file(a)], 12)
        return "read", display, [], read_files

    return "exec", display, [], []


def _classify_shell_segment(segment: str, full_cmd: str, depth: int = 0) -> Tuple[str, str, List[str], List[str]]:
    stages = _split_pipeline(segment)
    if not stages:
        return "read", _clip_text(segment, 36), [], []
    best_cat = "read"
    best_pri = 0
    best_summary = _clip_text(stages[0], 36)
    all_edited: List[str] = []
    all_read: List[str] = []
    for stage in stages:
        cat, summary, edited, read_files = _classify_shell_stage(stage, full_cmd, depth)
        all_edited.extend(edited)
        all_read.extend(read_files)
        pri = CATEGORY_PRIORITY.get(cat, 0)
        if pri > best_pri:
            best_pri = pri
            best_cat = cat
            best_summary = summary
    return best_cat, best_summary, _dedupe(all_edited, 12), _dedupe(all_read, 12)


def _analyze_shell_command(raw_cmd: str, depth: int = 0) -> Tuple[str, str, str, List[str], List[str]]:
    text = raw_cmd.strip()
    if not text:
        return "exec", "shell", "", [], []
    segments = _split_shell_segments(text)
    meaningful = []
    for seg in segments:
        cleaned, redirects = _extract_redirects(seg)
        tokens = _tokenize_command(cleaned)
        if not redirects and tokens and tokens[0].rsplit("/", 1)[-1].lower() in SETUP_CMDS:
            continue
        meaningful.append(seg)
    if not meaningful:
        meaningful = segments[:1]

    best_cat = "read"
    best_pri = 0
    best_summary = _clip_text(meaningful[0], 36) if meaningful else _clip_text(text, 36)
    best_target = _clip_text(meaningful[0], 140) if meaningful else _clip_text(text, 140)
    all_edited: List[str] = []
    all_read: List[str] = []

    for seg in meaningful:
        cat, summary, edited, read_files = _classify_shell_segment(seg, text, depth)
        all_edited.extend(edited)
        all_read.extend(read_files)
        pri = CATEGORY_PRIORITY.get(cat, 0)
        if pri > best_pri:
            best_pri = pri
            best_cat = cat
            best_summary = summary
            best_target = _clip_text(seg, 140)

    if best_cat == "read" and not meaningful:
        best_cat = "exec"
    return best_cat, best_summary, best_target, _dedupe(all_edited, 16), _dedupe(all_read, 16)


def _arg_str(parsed: Dict[str, Any], *keys: str) -> str:
    for key in keys:
        val = parsed.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return ""


def _analyze_tool_call_tuple(name: str, arguments: Any) -> Tuple[str, str, str, List[str], List[str]]:
    lower = str(name or "?").strip().lower()
    parsed, raw_text = _parse_arguments(arguments)

    if lower in data.SHELL_TOOLS:
        cmd = _arg_str(parsed, "cmd", "command", "input") or raw_text
        return _analyze_shell_command(cmd)

    if lower == "write_stdin":
        chars = _arg_str(parsed, "chars", "input") or raw_text
        if not chars:
            return "exec", "等待终端输出", "", [], []
        cat, summary, target, edited, read_files = _analyze_shell_command(chars)
        if cat == "exec":
            summary = "输入 " + _clip_text(chars, 26)
        return cat, summary, target or _clip_text(chars, 140), edited, read_files

    if lower in {"bashoutput", "bash_output"}:
        return "exec", "读取后台输出", _arg_str(parsed, "bash_id", "shell_id"), [], []

    if lower in {"killshell", "kill_shell"}:
        return "exec", "结束后台进程", _arg_str(parsed, "shell_id", "bash_id"), [], []

    if lower in data.EDIT_TOOLS or lower in EXTRA_EDIT_TOOLS:
        path = _arg_str(parsed, "file_path", "path", "filepath", "filename", "target_file")
        if not path and raw_text and not raw_text.startswith("{") and "\n" not in raw_text:
            path = raw_text
        patch_text = _arg_str(parsed, "patch", "diff", "input") or (raw_text if "***" in raw_text or "+++" in raw_text else "")
        if path:
            norm = _normalize_path(path)
            verb = "写" if lower in {"write", "write_file", "create_file"} else "改"
            return "edit", f"{verb} {_display_path(norm)}", norm, [norm] if norm else [], []
        if patch_text:
            files = _extract_patch_files(patch_text)
            if files:
                suffix = f" +{len(files) - 1}" if len(files) > 1 else ""
                return "edit", f"补丁 {_display_path(files[0])}{suffix}", ", ".join(files), files, []
        return "edit", str(name or "?").strip(), "", [], []

    if lower in READ_TOOLS:
        path = _arg_str(parsed, "file_path", "path", "filepath", "filename", "target_file")
        if not path and raw_text and not raw_text.startswith("{") and "\n" not in raw_text:
            path = raw_text
        if lower in {"ls", "list_dir", "list_files"}:
            norm = _normalize_path(path) if path else ""
            return "read", f"列 {_display_path(norm)}" if norm else "列目录", norm, [], []
        if path:
            norm = _normalize_path(path)
            return "read", f"读 {_display_path(norm)}", norm, [], [norm] if norm else []
        return "read", f"读 {str(name or '?').strip()}", "", [], []

    if lower in SEARCH_TOOLS:
        query = _arg_str(parsed, "pattern", "query", "glob", "url", "path") or (
            raw_text if raw_text and not raw_text.startswith("{") else ""
        )
        verb = (
            "找"
            if lower in {"glob", "find", "find_files"}
            else "查"
            if lower in {"websearch", "web_search", "webfetch", "web_fetch"}
            else "搜"
        )
        if query:
            return "read", f"{verb} {_clip_text(query, 28)}", _clip_text(query, 140), [], []
        return "read", verb, "", [], []

    if lower in PLAN_TOOLS:
        if lower == "skill":
            skill = _arg_str(parsed, "name")
            return "plan", f"Skill {_clip_text(skill, 24)}" if skill else "Skill", skill, [], []
        if lower in {"agent", "task", "taskbatch", "subagent"}:
            desc = _arg_str(parsed, "description", "prompt", "subject")
            return "plan", f"子代理 {_clip_text(desc, 22)}" if desc else "子代理", _clip_text(desc, 140), [], []
        subj = _arg_str(parsed, "subject", "description", "status")
        if subj:
            return "plan", f"计划 {_clip_text(subj, 24)}", _clip_text(subj, 140), [], []
        return "plan", "更新计划" if "update" in lower or "todo" in lower else str(name or "?").strip(), "", [], []

    fallback_arg = trace_cards.first_line(trace_cards.call_text(arguments or ""), 24)
    if fallback_arg and fallback_arg != "{}":
        return "exec", _clip_text(f"{str(name or '?').strip()} {fallback_arg}", 34), fallback_arg, [], []
    return "exec", str(name or "?").strip(), "", [], []


def analyze_tool_call(name: str, arguments: Any) -> Dict[str, Any]:
    cat, summary, target, files, read_files = _analyze_tool_call_tuple(name, arguments)
    return {
        "category": cat,
        "summary": summary,
        "target": target,
        "files": files,
        "read_files": read_files,
    }


def _call_action(call: Dict[str, Any]) -> Tuple[str, str, str, List[str], List[str]]:
    pre = call.get("action")
    if isinstance(pre, dict) and isinstance(pre.get("category"), str):
        return (
            pre["category"],
            str(pre.get("summary") or ""),
            str(pre.get("target") or ""),
            [str(f) for f in (pre.get("files") or []) if f],
            [str(f) for f in (pre.get("read_files") or []) if f],
        )
    return _analyze_tool_call_tuple(str(call.get("name") or "?"), call.get("arguments"))


def _step_outcome(observations: List[Dict[str, Any]]) -> str:
    ordered = [o for o in observations if o.get("is_error")] + [o for o in observations if not o.get("is_error")]
    for obs in ordered:
        text = trace_cards.output_summary(obs.get("content") or "")
        if text:
            return _clip_text(text, 90)
    return ""


def lane_spans(detail: Dict[str, Any]) -> List[Dict[str, Any]]:
    spans: List[Dict[str, Any]] = []
    seen_user = False
    for step in detail.get("steps") or []:
        if not isinstance(step, dict):
            continue
        tool_calls = [c for c in (step.get("tool_calls") or []) if isinstance(c, dict)]
        observations = [o for o in (step.get("observations") or []) if isinstance(o, dict)]
        tool_names = [str(c.get("name") or "?") for c in tool_calls]
        obs_by_call: Dict[str, List[Dict[str, Any]]] = {}
        unmatched_err = False
        for obs in observations:
            cid = obs.get("call")
            if cid is not None:
                obs_by_call.setdefault(str(cid), []).append(obs)
            elif obs.get("is_error"):
                unmatched_err = True
        obs_errors = sum(1 for o in observations if o.get("is_error"))
        call_errors = sum(1 for c in tool_calls if c.get("is_error"))
        errors = max(obs_errors, call_errors)
        error_kind = None
        if errors:
            if any(c.get("is_error") and c.get("error_kind") == "usage" for c in tool_calls):
                error_kind = "usage"
            elif any(c.get("is_error") and c.get("error_kind") == "command_exit" for c in tool_calls):
                error_kind = "command_exit"
        redundant = sum(1 for c in tool_calls if c.get("redundant"))
        recovered = any(c.get("is_error") and c.get("recovered") for c in tool_calls)
        timed = [c["elapsed_ms"] for c in tool_calls if isinstance(c.get("elapsed_ms"), (int, float))]
        elapsed_ms = sum(timed) if timed else None
        source = step.get("source")

        if errors:
            kind = "error"
        elif tool_names:
            kind = "tool"
        elif source == "user":
            kind = "user"
        else:
            kind = "think"

        files: List[str] = []
        attempted_files: List[str] = []
        read_files: List[str] = []
        has_edit = False
        has_test = False
        if tool_names:
            label = tool_names[0] if len(tool_names) == 1 else f"{tool_names[0]} ×{len(tool_names)}"
            best_cat = "exec"
            best_pri = 0
            primary_summary = label
            primary_target = ""
            for call in tool_calls:
                cid = call.get("id")
                call_obs = obs_by_call.get(str(cid), []) if cid is not None else []
                call_failed = (
                    bool(call.get("is_error"))
                    or any(o.get("is_error") for o in call_obs)
                    or (len(tool_calls) == 1 and unmatched_err)
                )
                cat, call_summary, call_target, edited, reads = _call_action(call)
                read_files.extend(reads)
                if cat == "edit" or edited:
                    if call_failed:
                        attempted_files.extend(edited)
                    else:
                        files.extend(edited)
                        has_edit = True
                if cat == "test" and not (call_failed and call.get("error_kind") == "usage"):
                    has_test = True
                pri = CATEGORY_PRIORITY.get(cat, 0)
                if pri > best_pri:
                    best_pri = pri
                    best_cat = cat
                    primary_summary = call_summary
                    primary_target = call_target
            category = best_cat
            summary = f"{primary_summary} +{len(tool_calls) - 1}" if len(tool_calls) > 1 else primary_summary
            target = primary_target
        elif source == "user":
            label = "任务"
            category = "user"
            msg = trace_cards.first_line(step.get("message") or "", 120)
            summary = f"提示 {_clip_text(msg, 22)}" if seen_user and msg else "任务"
            seen_user = True
            target = msg
        else:
            label = "思考" if step.get("reasoning") else "回复"
            category = "think"
            msg_line = trace_cards.first_line(step.get("message") or "", 28)
            reason_line = trace_cards.first_line(step.get("reasoning") or "", 28)
            if msg_line:
                summary = f"回复: {_clip_text(msg_line, 26)}"
                target = trace_cards.first_line(step.get("message") or "", 120)
            elif reason_line:
                summary = f"思考: {_clip_text(reason_line, 26)}"
                target = trace_cards.first_line(step.get("reasoning") or "", 120)
            else:
                summary = label
                target = ""

        applied_files = _dedupe(files, 16)
        applied_set = set(applied_files)
        failed_files = _dedupe([f for f in attempted_files if f not in applied_set], 16)

        spans.append({
            "id": step.get("id"),
            "source": source,
            "kind": kind,
            "label": label,
            "category": category,
            "summary": summary,
            "target": target,
            "outcome": _step_outcome(observations),
            "files": applied_files,
            "attempted_files": failed_files,
            "read_files": _dedupe(read_files, 16),
            "has_edit": has_edit,
            "has_test": has_test,
            "tools": tool_names,
            "tool_count": len(tool_calls),
            "errors": errors,
            "error_kind": error_kind,
            "redundant": redundant,
            "recovered": recovered,
            "elapsed_ms": elapsed_ms,
        })
    return spans


def trace_behavior(spans: List[Dict[str, Any]]) -> Dict[str, Any]:
    counts = {cat: 0 for cat in BEHAVIOR_CATEGORIES}
    error_steps = 0
    error_calls = 0
    redundant_calls = 0
    edited_files: List[str] = []
    edit_steps = 0
    test_steps = 0
    first_edit_step = None
    first_test_step = None
    first_error_step = None
    for span in spans:
        cat = span.get("category") or "think"
        if cat in counts:
            counts[cat] += 1
        span_files = span.get("files") or []
        if span_files:
            edited_files.extend(span_files)
        span_has_edit = bool(span["has_edit"]) if "has_edit" in span else (bool(span_files) or (cat == "edit" and not span.get("errors")))
        span_has_test = bool(span["has_test"]) if "has_test" in span else (cat == "test")
        if span_has_edit:
            edit_steps += 1
            if first_edit_step is None:
                first_edit_step = span.get("id")
        if span_has_test:
            test_steps += 1
            if first_test_step is None:
                first_test_step = span.get("id")
        errs = int(span.get("errors") or 0)
        if errs > 0:
            error_steps += 1
            error_calls += errs
            if first_error_step is None:
                first_error_step = span.get("id")
        redundant_calls += int(span.get("redundant") or 0)
    deduped_edited = _dedupe(edited_files, 32)
    return {
        "counts": counts,
        "error_steps": error_steps,
        "error_calls": error_calls,
        "redundant_calls": redundant_calls,
        "edited_files": deduped_edited,
        "edit_steps": edit_steps,
        "test_steps": test_steps,
        "has_edit": bool(deduped_edited) or edit_steps > 0,
        "has_test": test_steps > 0,
        "first_edit_step": first_edit_step,
        "first_test_step": first_test_step,
        "first_error_step": first_error_step,
    }
