#!/usr/bin/env python3
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

VERSION_PATTERN = re.compile(r'\.version\s*=\s*"([^"]+)"')
HEX_40 = re.compile(r"^[0-9a-f]{40}$")


def declared_version(repo_root: Path) -> str:
    zon = repo_root / "build.zig.zon"
    text = zon.read_text(encoding="utf-8")
    match = VERSION_PATTERN.search(text)
    if match is None:
        raise ValueError(f"cannot find .version in {zon}")
    return match.group(1)


def resolve_version(repo_root: Path, declared: str | None = None) -> str:
    version = declared_version(repo_root) if declared is None else declared
    if "+" in version:
        raise ValueError(f"declared version must not contain build metadata: {version!r}")
    if "-" not in version:
        return version
    head = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "HEAD"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if head.returncode != 0:
        detail = head.stderr.strip() or head.stdout.strip() or f"exit {head.returncode}"
        raise ValueError(f"git rev-parse HEAD failed: {detail}")
    commit = head.stdout.strip()
    if not HEX_40.fullmatch(commit):
        raise ValueError(f"invalid HEAD commit: {commit!r}")
    status = subprocess.run(
        ["git", "-C", str(repo_root), "status", "--porcelain=v1", "-z", "--untracked-files=normal", "--", "."],
        capture_output=True,
        check=False,
    )
    if status.returncode != 0:
        raise ValueError("git status failed")
    suffix = f"+{commit[:12]}.dirty" if status.stdout else f"+{commit[:12]}"
    return f"{version}{suffix}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--declared", default=None)
    args = parser.parse_args()
    try:
        print(resolve_version(args.repo_root.resolve(), args.declared))
    except (OSError, ValueError) as exc:
        print(f"release_version: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
