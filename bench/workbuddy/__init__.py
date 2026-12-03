from __future__ import annotations

import os
import re
import shutil
import subprocess
import uuid
from pathlib import Path
from typing import List, Optional

WORKBUDDY_REPOSITORY = "https://github.com/metask-ai/workbuddy-bench.git"
WORKBUDDY_PINNED_COMMIT = "7060fc5d74c9ffae400cac2c010361f6c48ec7b5"
WORKBUDDY_VERIFIER = "workbuddy_bench.judge:CompositeVerifier"
SOURCE_PREFIX = "workbuddy-bench-"
PACKAGE_ROOTS = ("pyproject.toml", "LICENSE", "src")
DATASET_PATCHES = "scripts/dataset/patches"
SOURCE_COMPLETE = ".complete"
INSTALLED = re.compile(re.escape(SOURCE_PREFIX) + r"([0-9a-f]{40})")


def source_name(commit: str = WORKBUDDY_PINNED_COMMIT) -> str:
    return SOURCE_PREFIX + commit


def source(state_root: Path, run=subprocess.run) -> Path:
    target = Path(state_root) / "workbuddy" / source_name()
    if (target / SOURCE_COMPLETE).is_file():
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    scratch = target.with_name(target.name + ".tmp-" + uuid.uuid4().hex[:8])
    git = ["git", "-C", str(scratch)]
    try:
        for argv in (["git", "init", "-q", str(scratch)],
                     git + ["fetch", "-q", "--depth", "1", WORKBUDDY_REPOSITORY, WORKBUDDY_PINNED_COMMIT],
                     git + ["checkout", "-q", "--detach", WORKBUDDY_PINNED_COMMIT]):
            try:
                done = run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=900)
            except (OSError, subprocess.TimeoutExpired) as exc:
                raise ValueError(f"获取 WorkBuddy-Bench {WORKBUDDY_PINNED_COMMIT[:12]} 失败：{exc}") from None
            if done.returncode != 0:
                detail = ((done.stderr or "") + (done.stdout or "")).strip()[-300:]
                raise ValueError(f"获取 WorkBuddy-Bench {WORKBUDDY_PINNED_COMMIT[:12]} 失败：{detail}")
        shutil.rmtree(scratch / ".git")
        (scratch / SOURCE_COMPLETE).touch()
        if target.exists():
            shutil.rmtree(target)
        os.replace(scratch, target)
    finally:
        if scratch.exists():
            shutil.rmtree(scratch, ignore_errors=True)
    return target


def package_files(root: Path) -> List[str]:
    names = []
    for entry in PACKAGE_ROOTS:
        path = Path(root) / entry
        paths = sorted(path.rglob("*")) if path.is_dir() else [path]
        names += [p.relative_to(root).as_posix() for p in paths
                  if p.is_file() and not p.is_symlink() and "__pycache__" not in p.parts]
    return names


def dataset_patches(root: Path, archive: str) -> List[Path]:
    return sorted((Path(root) / DATASET_PATCHES).glob(archive + "-*.patch"))


def installed_commit(receipt: str) -> Optional[str]:
    found = INSTALLED.findall(receipt or "")
    return found[-1] if found else None


def harbor_receipt(harbor: Optional[str]) -> str:
    if not harbor:
        return ""
    resolved = shutil.which(harbor) or harbor
    try:
        return (Path(resolved).resolve().parent.parent / "uv-receipt.toml").read_text(encoding="utf-8")
    except OSError:
        return ""
