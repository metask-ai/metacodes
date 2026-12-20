#!/usr/bin/env python3
from __future__ import annotations

import argparse
import subprocess
import sys
from collections import Counter
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract  # noqa: E402
import release_common  # noqa: E402

CHANGELOG = release_common.CHANGELOG
UNRELEASED = release_common.UNRELEASED
PRODUCTS: Tuple[Tuple[str, str, Tuple[str, ...]], ...] = (
    (release_common.CHANGELOG, release_common.FRAGMENTS_DIR, release_common.SUBSECTIONS),
    (agentcore_contract.SDK_CHANGELOG, agentcore_contract.SDK_FRAGMENTS_DIR, agentcore_contract.SDK_SUBSECTIONS),
)


def sections(text: str) -> Dict[str, List[str]]:
    result: Dict[str, List[str]] = {}
    current: Optional[List[str]] = None
    for line in text.splitlines():
        if line.startswith("## "):
            current = result.setdefault(line.rstrip(), [])
        elif current is not None:
            current.append(line)
    return result


def entries(lines: Sequence[str]) -> List[str]:
    return [line for line in lines if line.startswith("- ")]


def unreleased_additions(base: str, candidate: str) -> List[str]:
    before = Counter(line for line in sections(base).get(UNRELEASED, []) if line.strip())
    after = Counter(line for line in sections(candidate).get(UNRELEASED, []) if line.strip())
    return list((after - before).elements())


def misplaced(base: str, candidate: str) -> List[Tuple[str, str]]:
    before = sections(base)
    found: List[Tuple[str, str]] = []
    for heading, lines in sections(candidate).items():
        if heading == UNRELEASED or heading not in before:
            continue
        old = entries(before[heading])
        new = entries(lines)
        if len(new) > len(old):
            added = list((Counter(new) - Counter(old)).elements())
            found.extend((heading, line) for line in added)
    return found


def parse_name_status_z(raw: bytes) -> List[Tuple[str, str]]:
    parts = raw.decode("utf-8").split("\0")
    rows: List[Tuple[str, str]] = []
    i = 0
    while i < len(parts):
        status = parts[i]
        if not status:
            i += 1
            continue
        rows.append((status, parts[i + 1]))
        i += 2
    return rows


def check_fragments(
    root: Path,
    base: str,
    frag_dir: str,
    subsections: Sequence[str],
) -> List[str]:
    errors: List[str] = []
    dir_path = root / frag_dir
    if dir_path.is_symlink():
        return [f"{frag_dir}: fragment directory must not be a symlink"]
    proc = subprocess.run(
        ["git", "diff", "--name-status", "--no-renames", "-z", base, "--", frag_dir],
        cwd=str(root),
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return [f"{frag_dir}: git diff against {base} failed: {proc.stderr.decode('utf-8', 'replace').strip()}"]
    prefix = frag_dir.rstrip("/") + "/"
    for status, rel in parse_name_status_z(proc.stdout):
        if status == "D":
            continue
        if not rel.startswith(prefix):
            continue
        name = rel[len(prefix):]
        path = root / rel
        if "/" in name:
            errors.append(f"{rel}: subdirectories are not allowed in {frag_dir}/")
            continue
        if path.is_symlink():
            errors.append(f"{rel}: symlinks are not allowed in {frag_dir}/")
            continue
        if not path.is_file():
            errors.append(f"{rel}: only regular fragment files are allowed in {frag_dir}/")
            continue
        if name == release_common.FRAGMENTS_README:
            continue
        try:
            release_common.validate_fragment(name, path.read_bytes(), subsections, rel)
        except release_common.CutError as exc:
            errors.append(str(exc))
    return errors


def check_product(
    root: Path,
    base: str,
    changelog: str,
    frag_dir: str,
    subsections: Sequence[str],
) -> List[str]:
    errors: List[str] = []
    shown = subprocess.run(
        ["git", "show", f"{base}:{changelog}"],
        cwd=str(root),
        capture_output=True,
        check=False,
    )
    if shown.returncode != 0:
        stderr = shown.stderr.decode("utf-8", "replace").strip()
        return [f"{changelog}: cannot read it at {base}: {stderr}"]
    try:
        base_text = shown.stdout.decode("utf-8")
    except UnicodeDecodeError as exc:
        return [f"{changelog}: base file at {base} is not valid UTF-8: {exc}"]
    cand_path = root / changelog
    if cand_path.is_symlink() or not cand_path.is_file():
        return [f"{changelog}: must be a regular file"]
    candidate_text = cand_path.read_text(encoding="utf-8")
    for line in unreleased_additions(base_text, candidate_text):
        errors.append(
            f"{changelog}: do not add entries directly under '{UNRELEASED}'; "
            f"add a fragment file under '{frag_dir}/' instead: {line[:100]}"
        )
    for heading, entry in misplaced(base_text, candidate_text):
        errors.append(
            f"{changelog}: a new entry is under the released section '{heading}'; "
            f"add a fragment file under '{frag_dir}/' instead: {entry[:100]}"
        )
    errors.extend(check_fragments(root, base, frag_dir, subsections))
    return errors


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Validate changelog.d fragments and guard CHANGELOG files.")
    parser.add_argument("--base", required=True, help="commit the change is measured against")
    parser.add_argument("--repo-root", default=".", help="repository root directory")
    args = parser.parse_args(argv)
    root = Path(args.repo_root)
    errors: List[str] = []
    for changelog, frag_dir, subsections in PRODUCTS:
        errors.extend(check_product(root, args.base, changelog, frag_dir, subsections))
    for message in errors:
        print(message)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
