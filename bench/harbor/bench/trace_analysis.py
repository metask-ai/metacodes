from __future__ import annotations

import json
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
PATCH_FILE_RE = re.compile(r"(?:\*\*\*\s+(?:Update|Add|Delete)\s+File:\s*|\+\+\+\s+(?:b/)?)([^\s\r\n]+)")
QUOTED_STR_RE = re.compile(r"'[^']*'|\"(?:[^\"\\]|\\.)*\"")
REDIRECT_FILE_RE = re.compile(r"(?:^|[\s;|&])(?:\d?>>?)\s*(?!&)(['\"]?)([^\s;&|'\")]+)\1")
TEE_FILE_RE = re.compile(r"\btee\s+(?:-[a-zA-Z]+\s+)*(['\"]?)([^\s;&|'\")]+)\1")
NOISE_REDIRECT_RE = re.compile(r"\s+\d?>>?\s*(?:&\d+|/dev/null)\b")
PY_WRITE_RE = re.compile(r"(?:\.write_text\(|\.write_bytes\(|open\([^)]*['\"][wax+])")
PY_TEST_RE = re.compile(r"\b(?:pytest|unittest|assert)\b")
TEST_SCRIPT_RE = re.compile(r"(?:^|[/._-])(?:test|tests|verify|check)(?:[/._-]|$)", re.I)
WORKSPACE_PREFIXES = ("/workspace/", "/work/", "/app/", "/repo/", "/root/", "./")
GIT_VALUE_FLAGS = frozenset({"-C", "-c", "--git-dir", "--work-tree", "--namespace"})
CATEGORY_PRIORITY = {"test": 5, "edit": 4, "exec": 3, "read": 2, "plan": 1}
BEHAVIOR_CATEGORIES = ("read", "edit", "test", "exec", "plan", "think", "user")


def _clip_text(text: str, limit: int) -> str:
    clean = " ".join(text.split())
    return clean if len(clean) <= limit else clean[: limit - 1] + "…"


def _short_path(raw: str) -> str:
    text = raw.strip().strip("'\"")
    if not text:
        return ""
    for prefix in WORKSPACE_PREFIXES:
        if text.startswith(prefix):
            text = text[len(prefix):]
            break
    text = text.lstrip("./") if text.startswith("./") else text
    parts = [part for part in text.split("/") if part]
    if not parts:
        return text
    short = "/".join(parts[-2:]) if len(parts) > 2 else "/".join(parts)
    return _clip_text(short, 34)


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
    found = []
    for match in PATCH_FILE_RE.finditer(text):
        candidate = match.group(1).strip()
        if candidate and candidate != "/dev/null":
            found.append(_short_path(candidate))
    return _dedupe(found, 8)


def _extract_redirect_files(segment: str) -> List[str]:
    unquoted = QUOTED_STR_RE.sub(" ", segment)
    found = []
    for match in REDIRECT_FILE_RE.finditer(unquoted):
        candidate = match.group(2).strip()
        if candidate and not candidate.startswith("/dev/") and not candidate.isdigit():
            found.append(_short_path(candidate))
    for match in TEE_FILE_RE.finditer(unquoted):
        candidate = match.group(2).strip()
        if candidate and not candidate.startswith("/dev/") and not candidate.isdigit():
            found.append(_short_path(candidate))
    return _dedupe(found, 8)


def _clean_display(segment: str) -> str:
    return _clip_text(NOISE_REDIRECT_RE.sub("", segment).strip(), 36)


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
            files.append(_short_path(tok))
        idx += 1
    return _dedupe(files, 8)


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
        hd = re.search(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", stripped)
        if hd:
            heredoc_end = hd.group(1)
            segments.append(stripped)
            continue
        for part in re.split(r"\s*(?:&&|\|\||;)\s*", stripped):
            part = part.strip()
            if part and not part.startswith("#"):
                segments.append(part)
    return segments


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


def _classify_shell_segment(segment: str, full_cmd: str) -> Tuple[str, str, List[str], List[str]]:
    pipe_parts = [p.strip() for p in re.split(r"(?<!\|)\|(?!\|)", segment) if p.strip()]
    head_part = pipe_parts[0] if pipe_parts else segment
    display = _clean_display(head_part)
    tokens = _tokenize_command(head_part)
    if not tokens:
        return "read", _clean_display(segment), [], []
    cmd = tokens[0].rsplit("/", 1)[-1].lower()
    args = tokens[1:]
    edited = _extract_redirect_files(segment)
    read_files: List[str] = []

    if cmd == "apply_patch" or "apply_patch" in head_part:
        patched = _extract_patch_files(full_cmd)
        summary = f"补丁 {patched[0]}" + (f" +{len(patched) - 1}" if len(patched) > 1 else "") if patched else "apply_patch"
        return "edit", summary, patched, []

    if cmd in TEST_SHELL_CMDS:
        return "test", display, edited, []

    if cmd in {"python", "python3", "pypy3"} or (cmd == "uv" and args[:1] == ["run"]):
        py_args = args[1:] if cmd == "uv" else args
        if py_args and py_args[0].rsplit("/", 1)[-1].lower() in {"python", "python3"}:
            py_args = py_args[1:]
        if "--version" in py_args or "-V" in py_args:
            return "read", display, [], []
        if len(py_args) >= 2 and py_args[0] == "-m" and py_args[1].lower() in {"pytest", "unittest", "doctest", "mypy", "ruff", "flake8", "compileall", "py_compile"}:
            return "test", display, edited, []
        if len(py_args) >= 2 and py_args[0] == "-c":
            snippet = py_args[1]
            if PY_WRITE_RE.search(snippet):
                return "edit", display, edited, []
            if PY_TEST_RE.search(snippet):
                return "test", display, edited, []
        script_arg = next((a for a in py_args if not a.startswith("-")), "")
        if script_arg and TEST_SCRIPT_RE.search(script_arg):
            return "test", display, edited, []
        if edited:
            return "edit", f"写 {edited[0]}", edited, []
        return "exec", display, [], []

    if cmd in {"cargo", "go", "zig", "npm", "yarn", "pnpm", "bun", "mvn", "gradle", "gradlew", "dotnet", "bundle"}:
        sub = args[0].lower() if args else ""
        sub2 = args[1].lower() if len(args) > 1 else ""
        if sub in {"test", "check", "clippy", "build", "vet", "lint", "verify", "typecheck"}:
            return "test", display, edited, []
        if sub == "run" and any(k in sub2 for k in ("test", "build", "lint", "check", "typecheck")):
            return "test", display, edited, []
        if sub == "exec" and sub2 in {"rspec", "pytest", "rake"}:
            return "test", display, edited, []
        if "--version" in args or sub == "version":
            return "read", display, [], []
        return "exec", display, edited, []

    if cmd in {"bash", "sh", "zsh"}:
        script_arg = next((a for a in args if not a.startswith("-")), "")
        if script_arg and TEST_SCRIPT_RE.search(script_arg):
            return "test", display, edited, []

    if cmd == "git":
        sub = _git_subcommand(args)
        if sub in GIT_EDIT_SUBCMDS or (sub == "branch" and any(f in args for f in ("-d", "-D", "-m", "-M"))):
            return "edit", display, edited, []
        if sub in GIT_READ_SUBCMDS or sub == "branch" or "--version" in args:
            return "read", display, [], []
        return "exec", display, edited, []

    if cmd in {"sed", "perl"}:
        has_inplace = any(a == "-i" or a.startswith("-i") for a in args)
        file_args = _sed_file_args(args)
        if has_inplace:
            targets = _dedupe(file_args + edited, 8)
            summary = f"改 {targets[-1]}" if targets else display
            return "edit", summary, targets, []
        return "read", display, [], file_args

    if edited:
        return "edit", f"写 {edited[0]}", edited, []

    if cmd in EDIT_SHELL_CMDS:
        file_args = [_short_path(a) for a in args if _looks_like_file(a)]
        return "edit", display, _dedupe(file_args[-1:] if file_args else [], 8), []

    if cmd in {"pip", "pip3"} and args[:1] in (["list"], ["show"], ["freeze"]):
        return "read", display, [], []

    if cmd in READ_SHELL_CMDS or "--version" in args or "-V" in args:
        if cmd in FILE_READ_CMDS:
            read_files = _dedupe([_short_path(a) for a in args if _looks_like_file(a)], 8)
        return "read", display, [], read_files

    return "exec", display, [], []


def _analyze_shell_command(raw_cmd: str) -> Tuple[str, str, str, List[str], List[str]]:
    text = raw_cmd.strip()
    if not text:
        return "exec", "shell", "", [], []
    segments = _split_shell_segments(text)
    meaningful = []
    for seg in segments:
        tokens = _tokenize_command(seg)
        if tokens and tokens[0].rsplit("/", 1)[-1].lower() in SETUP_CMDS:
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
        cat, summary, edited, read_files = _classify_shell_segment(seg, text)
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
    return best_cat, best_summary, best_target, _dedupe(all_edited, 12), _dedupe(all_read, 12)


def _arg_str(parsed: Dict[str, Any], *keys: str) -> str:
    for key in keys:
        val = parsed.get(key)
        if isinstance(val, str) and val.strip():
            return val.strip()
    return ""


def _analyze_tool_call(call: Dict[str, Any]) -> Tuple[str, str, str, List[str], List[str]]:
    name = str(call.get("name") or "?").strip()
    lower = name.lower()
    parsed, raw_text = _parse_arguments(call.get("arguments"))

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
            short = _short_path(path)
            verb = "写" if lower in {"write", "write_file", "create_file"} else "改"
            return "edit", f"{verb} {short}", path, [short], []
        if patch_text:
            files = _extract_patch_files(patch_text)
            if files:
                suffix = f" +{len(files) - 1}" if len(files) > 1 else ""
                return "edit", f"补丁 {files[0]}{suffix}", ", ".join(files), files, []
        return "edit", name, "", [], []

    if lower in READ_TOOLS:
        path = _arg_str(parsed, "file_path", "path", "filepath", "filename", "target_file")
        if not path and raw_text and not raw_text.startswith("{") and "\n" not in raw_text:
            path = raw_text
        if lower in {"ls", "list_dir", "list_files"}:
            short = _short_path(path) if path else ""
            return "read", f"列 {short}" if short else "列目录", path, [], []
        if path:
            short = _short_path(path)
            return "read", f"读 {short}", path, [], [short]
        return "read", f"读 {name}", "", [], []

    if lower in SEARCH_TOOLS:
        query = _arg_str(parsed, "pattern", "query", "glob", "url", "path") or (raw_text if raw_text and not raw_text.startswith("{") else "")
        verb = "找" if lower in {"glob", "find", "find_files"} else "查" if lower in {"websearch", "web_search", "webfetch", "web_fetch"} else "搜"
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
        return "plan", "更新计划" if "update" in lower or "todo" in lower else name, "", [], []

    fallback_arg = trace_cards.first_line(trace_cards.call_text(call.get("arguments") or ""), 24)
    if fallback_arg and fallback_arg != "{}":
        return "exec", _clip_text(f"{name} {fallback_arg}", 34), fallback_arg, [], []
    return "exec", name, "", [], []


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
        read_files: List[str] = []
        if tool_names:
            label = tool_names[0] if len(tool_names) == 1 else f"{tool_names[0]} ×{len(tool_names)}"
            best_cat = "exec"
            best_pri = 0
            primary_summary = label
            primary_target = ""
            for call in tool_calls:
                cat, call_summary, call_target, edited, reads = _analyze_tool_call(call)
                files.extend(edited)
                read_files.extend(reads)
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

        spans.append({
            "id": step.get("id"),
            "source": source,
            "kind": kind,
            "label": label,
            "category": category,
            "summary": summary,
            "target": target,
            "outcome": _step_outcome(observations),
            "files": _dedupe(files, 12),
            "read_files": _dedupe(read_files, 12),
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
        if first_edit_step is None and (cat == "edit" or span_files):
            first_edit_step = span.get("id")
        if first_test_step is None and cat == "test":
            first_test_step = span.get("id")
        errs = int(span.get("errors") or 0)
        if errs > 0:
            error_steps += 1
            error_calls += errs
            if first_error_step is None:
                first_error_step = span.get("id")
        redundant_calls += int(span.get("redundant") or 0)
    return {
        "counts": counts,
        "error_steps": error_steps,
        "error_calls": error_calls,
        "redundant_calls": redundant_calls,
        "edited_files": _dedupe(edited_files, 24),
        "first_edit_step": first_edit_step,
        "first_test_step": first_test_step,
        "first_error_step": first_error_step,
    }
