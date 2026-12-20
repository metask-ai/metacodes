#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, List, Optional, Sequence, Tuple

ROOT = Path(__file__).resolve().parents[1]
TARGET = ROOT / "packages/ai/src/provider/profiles/chatgpt_codex_models.zig"
UPSTREAM_REPO = "openai/codex"
UPSTREAM_PATH = "codex-rs/models-manager/models.json"
UPSTREAM_BRANCH = "main"
REJECTED_FOR_CHATGPT_ACCOUNTS = frozenset({"gpt-5.5"})
U32_MAX = 0xFFFFFFFF

DISPLAY_PREFIX_RE = re.compile(r"^(GPT-\d+(?:\.\d+)?)-")
SHA_RE = re.compile(r"^[0-9a-f]{7,40}$")
ZIG_COMMIT_RE = re.compile(r'pub const source_commit:\s*\[\]const u8\s*=\s*"([^"]+)";')
ZIG_ENTRIES_BLOCK_RE = re.compile(
    r"pub const entries\s*=\s*\[_\]Entry\s*\{(.*?)\};", re.DOTALL
)
ZIG_ENTRY_RE = re.compile(
    r'^\.\{\s*\.request_model_id\s*=\s*"([^"]+)",\s*\.display_name\s*=\s*"([^"]+)",\s*\.context_window\s*=\s*([0-9_]+),?\s*\},?$'
)


@dataclass(frozen=True)
class ModelSpec:
    request_model_id: str
    display_name: str
    context_window: int


def normalize_display_name(raw: str) -> str:
    return DISPLAY_PREFIX_RE.sub(r"\1 ", raw)


def validate_zig_string(value: Any, field: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"invalid {field}: expected non-empty string")
    for ch in value:
        code = ord(ch)
        if code < 0x20 or code > 0x7E or ch in ('"', "\\"):
            raise ValueError(f"invalid character in {field}: {value!r}")
    return value


def parse_catalog(data: Any) -> List[ModelSpec]:
    if not isinstance(data, dict):
        raise ValueError("models catalog root must be a JSON object")
    raw_models = data.get("models")
    if not isinstance(raw_models, list):
        raise ValueError("models catalog must contain a 'models' array")

    selected: List[Tuple[int, str, ModelSpec]] = []
    seen_slugs = set()
    for idx, item in enumerate(raw_models):
        if not isinstance(item, dict):
            raise ValueError(f"models[{idx}] must be a JSON object")
        slug = validate_zig_string(item.get("slug"), f"models[{idx}].slug")
        visibility = item.get("visibility")
        if not isinstance(visibility, str):
            raise ValueError(f"models[{idx}].visibility must be a string")
        if visibility != "list" or slug in REJECTED_FOR_CHATGPT_ACCOUNTS:
            continue
        if slug in seen_slugs:
            raise ValueError(f"duplicate visible model slug: {slug}")
        seen_slugs.add(slug)

        priority = item.get("priority")
        if isinstance(priority, bool) or not isinstance(priority, int):
            raise ValueError(f"models[{idx}].priority must be an integer")
        display_raw = validate_zig_string(
            item.get("display_name"), f"models[{idx}].display_name"
        )
        context_window = item.get("context_window")
        if (
            isinstance(context_window, bool)
            or not isinstance(context_window, int)
            or context_window <= 0
            or context_window > U32_MAX
        ):
            raise ValueError(
                f"models[{idx}].context_window must be a positive u32 integer"
            )
        spec = ModelSpec(
            request_model_id=slug,
            display_name=normalize_display_name(display_raw),
            context_window=context_window,
        )
        selected.append((priority, slug, spec))

    if not selected:
        raise ValueError("filtered chatgpt-codex model catalog is empty")

    selected.sort(key=lambda row: (row[0], row[1]))
    return [row[2] for row in selected]


def render_zig(source_commit: str, models: Sequence[ModelSpec]) -> str:
    commit = validate_zig_string(source_commit, "source_commit")
    if not models:
        raise ValueError("cannot render empty chatgpt-codex model catalog")
    lines = [
        "pub const Entry = struct {",
        "    request_model_id: []const u8,",
        "    display_name: []const u8,",
        "    context_window: u32,",
        "};",
        "",
        f'pub const source_commit: []const u8 = "{commit}";',
        "",
        "pub const entries = [_]Entry{",
    ]
    for m in models:
        lines.append(
            f'    .{{ .request_model_id = "{m.request_model_id}", '
            f'.display_name = "{m.display_name}", '
            f".context_window = {m.context_window:_} }},"
        )
    lines.append("};")
    return "\n".join(lines) + "\n"


def parse_existing_zig(text: str) -> Tuple[str, List[ModelSpec]]:
    commit_match = ZIG_COMMIT_RE.search(text)
    if commit_match is None:
        raise ValueError("existing Zig file is missing source_commit")
    block_match = ZIG_ENTRIES_BLOCK_RE.search(text)
    if block_match is None:
        raise ValueError("existing Zig file is missing entries table")

    models: List[ModelSpec] = []
    for raw_line in block_match.group(1).splitlines():
        line = raw_line.strip()
        if not line:
            continue
        match = ZIG_ENTRY_RE.match(line)
        if match is None:
            raise ValueError(f"unrecognized entry in existing Zig file: {line}")
        models.append(
            ModelSpec(
                request_model_id=match.group(1),
                display_name=match.group(2),
                context_window=int(match.group(3).replace("_", "")),
            )
        )
    if not models:
        raise ValueError("existing Zig file has an empty entries table")
    return commit_match.group(1), models


def describe_diff(
    current: Sequence[ModelSpec], upstream: Sequence[ModelSpec]
) -> List[str]:
    cur_map = {m.request_model_id: m for m in current}
    up_map = {m.request_model_id: m for m in upstream}
    lines: List[str] = []

    added = [m for m in upstream if m.request_model_id not in cur_map]
    removed = [m for m in current if m.request_model_id not in up_map]
    if added:
        lines.append(
            "Added: "
            + ", ".join(
                f"{m.request_model_id} ({m.display_name}, {m.context_window:_})"
                for m in added
            )
        )
    if removed:
        lines.append("Removed: " + ", ".join(m.request_model_id for m in removed))

    for m in upstream:
        old = cur_map.get(m.request_model_id)
        if old is None:
            continue
        if old.display_name != m.display_name:
            lines.append(
                f"Renamed {m.request_model_id}: {old.display_name!r} -> {m.display_name!r}"
            )
        if old.context_window != m.context_window:
            lines.append(
                f"Context window {m.request_model_id}: "
                f"{old.context_window:_} -> {m.context_window:_}"
            )

    cur_order = [m.request_model_id for m in current]
    up_order = [m.request_model_id for m in upstream]
    if cur_order != up_order:
        lines.append(f"Order: {cur_order} -> {up_order}")
        if current and upstream and cur_order[0] != up_order[0]:
            lines.append(f"Default model changes: {cur_order[0]} -> {up_order[0]}")

    return lines


def format_issue_body(
    current_commit: Optional[str],
    upstream_commit: str,
    diff_lines: Sequence[str],
) -> str:
    cur_label = current_commit or "unknown"
    body = [
        f"Upstream `{UPSTREAM_REPO}` (`{UPSTREAM_PATH}` at `{upstream_commit[:12]}`) differs from `packages/ai/src/provider/profiles/chatgpt_codex_models.zig` (currently pinned at `{cur_label[:12]}`).",
        "",
        "### Differences",
    ]
    for line in diff_lines:
        body.append(f"- {line}")
    body.extend(
        [
            "",
            "### How to update",
            "```sh",
            "python3 scripts/sync_codex_models.py",
            "```",
            "Then update any affected contract snapshots (`tests/contract/*/check-providers-empty.txt`) and add a `changelog.d/` fragment, run the PR gate, and open a PR.",
        ]
    )
    return "\n".join(body) + "\n"


def github_get(url: str, accept: str, *, send_auth: bool = False) -> bytes:
    headers = {
        "User-Agent": "metacodes-sync-codex-models",
        "Accept": accept,
    }
    if send_auth:
        token = os.environ.get("GITHUB_TOKEN")
        if token:
            headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read()


def fetch_upstream() -> Tuple[str, Any]:
    commits_url = (
        f"https://api.github.com/repos/{UPSTREAM_REPO}/commits"
        f"?path={UPSTREAM_PATH}&sha={UPSTREAM_BRANCH}&per_page=1"
    )
    commits = json.loads(
        github_get(commits_url, "application/vnd.github+json", send_auth=True).decode(
            "utf-8"
        )
    )
    if not isinstance(commits, list) or not commits or not isinstance(commits[0], dict):
        raise ValueError("unexpected GitHub commits response for openai/codex")
    sha = validate_zig_string(commits[0].get("sha"), "upstream commit sha")
    if not SHA_RE.fullmatch(sha):
        raise ValueError(f"unexpected upstream commit sha: {sha!r}")
    raw_url = f"https://raw.githubusercontent.com/{UPSTREAM_REPO}/{sha}/{UPSTREAM_PATH}"
    catalog = json.loads(
        github_get(raw_url, "application/json", send_auth=False).decode("utf-8")
    )
    return sha, catalog


def load_source(
    source_path: Optional[Path], commit_override: Optional[str]
) -> Tuple[str, Any]:
    if source_path is not None:
        data = json.loads(source_path.read_text(encoding="utf-8"))
        return commit_override or "local", data
    sha, data = fetch_upstream()
    return commit_override or sha, data


def run(args: argparse.Namespace) -> int:
    source_commit, raw_data = load_source(args.source, args.commit)
    upstream_models = parse_catalog(raw_data)
    rendered = render_zig(source_commit, upstream_models)

    if args.check:
        if not args.target.exists():
            raise FileNotFoundError(f"target file missing: {args.target}")
        existing_text = args.target.read_text(encoding="utf-8")
        current_commit, current_models = parse_existing_zig(existing_text)
        diff_lines = describe_diff(current_models, upstream_models)
        if diff_lines:
            if args.issue_text:
                sys.stdout.write(
                    format_issue_body(current_commit, source_commit, diff_lines)
                )
            else:
                for line in diff_lines:
                    print(line, file=sys.stderr)
            return 1
        return 0

    with args.target.open("w", encoding="utf-8", newline="\n") as fh:
        fh.write(rendered)
    print(f"wrote {args.target} ({len(upstream_models)} models, commit {source_commit[:12]})")
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Sync chatgpt-codex models from openai/codex models.json."
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="compare target against upstream without writing; exit 1 on diff",
    )
    parser.add_argument(
        "--issue-text",
        action="store_true",
        help="with --check, print markdown issue body when out of sync",
    )
    parser.add_argument(
        "--source",
        type=Path,
        default=None,
        help="local models.json path instead of fetching from GitHub",
    )
    parser.add_argument(
        "--commit",
        default=None,
        help="override recorded source_commit (useful with --source)",
    )
    parser.add_argument(
        "--target",
        type=Path,
        default=TARGET,
        help="output Zig file path",
    )
    args = parser.parse_args(argv)
    try:
        return run(args)
    except (OSError, ValueError, urllib.error.URLError, json.JSONDecodeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
