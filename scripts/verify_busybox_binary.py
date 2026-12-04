#!/usr/bin/env python3

from __future__ import annotations

from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts.stage_busybox_binary import (  # noqa: E402
    TARGET_CONTRACTS,
    BusyboxBundle,
    StageError,
    validate_artifact_bytes,
)

PROJECT_ROOT = Path(__file__).resolve().parents[1]


def validate_bundle_inventory(bundle_dir: Path, bundle: BusyboxBundle) -> None:
    bin_dir = (bundle_dir / "bin").resolve()
    declared = {(bundle_dir / artifact.binary.path).resolve() for artifact in bundle.artifacts}
    present: set[Path] = set()
    for entry in sorted((bundle_dir / "bin").iterdir()):
        if entry.is_symlink() or not entry.is_file():
            raise StageError(f"bundle bin directory contains a non-regular entry: {entry.name}")
        present.add(entry.resolve())
    if any(path.parent != bin_dir for path in declared):
        raise StageError("manifest artifact escapes the bundle bin directory")
    extras = sorted(p.name for p in present - declared)
    missing = sorted(p.name for p in declared - present)
    if extras or missing:
        raise StageError(f"bundle inventory drift: undeclared={extras or 'none'} missing={missing or 'none'}")


def verify(bundle_dir: Path) -> BusyboxBundle:
    bundle = BusyboxBundle.load(bundle_dir / "manifest.json")
    for artifact in bundle.artifacts:
        validate_artifact_bytes(bundle_dir, artifact)
    validate_bundle_inventory(bundle_dir, bundle)
    for required in ("LICENSE", "README.md"):
        candidate = bundle_dir / required
        if candidate.is_symlink() or not candidate.is_file():
            raise StageError(f"vendored busybox is missing {required}")
    covered = {target for artifact in bundle.artifacts for target in artifact.binary.targets}
    uncovered = sorted(set(TARGET_CONTRACTS) - covered)
    if uncovered:
        raise StageError(f"no artifact for targets {uncovered}")
    return bundle


def main() -> int:
    try:
        bundle = verify(PROJECT_ROOT / "vendor" / "busybox")
    except StageError as error:
        print(f"verify_busybox_binary: {error}", file=sys.stderr)
        return 1
    print(f"verify_busybox_binary: ok artifacts={len(bundle.artifacts)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
