#!/usr/bin/env python3

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import shutil
import stat
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts.stage_ripgrep_binary import (  # noqa: E402
    ARCHITECTURES,
    SHA256_RE,
    BundleArtifact,
    StageError,
    _validate_format,
    sha256_file,
)

PROJECT_ROOT = Path(__file__).resolve().parents[1]
BUNDLE_SCHEMA = "metacodes.busybox-bundle/v1"
LICENSE = "GPL-2.0-only"
TARGET_CONTRACTS = {
    "x86_64-linux": ("elf-static", "x86_64"),
    "aarch64-linux": ("elf-static", "aarch64"),
    "x86_64-windows": ("pe", "x86_64"),
    "aarch64-windows": ("pe", "x86_64"),
}
ARTIFACT_FIELDS = {
    "architectures",
    "format",
    "key",
    "package",
    "package_sha256",
    "path",
    "revision",
    "sha256",
    "source",
    "targets",
    "upstream",
    "version",
}


@dataclass(frozen=True)
class BusyboxArtifact:
    binary: BundleArtifact
    version: str
    revision: str
    upstream: str
    package: str
    package_sha256: str
    source: str


@dataclass(frozen=True)
class BusyboxBundle:
    license: str
    artifacts: tuple[BusyboxArtifact, ...]

    @classmethod
    def load(cls, path: Path) -> "BusyboxBundle":
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeError, json.JSONDecodeError) as exc:
            raise StageError(f"cannot read busybox bundle manifest: {exc}") from exc
        if not isinstance(raw, dict) or set(raw) != {"artifacts", "bundle_schema", "license"}:
            raise StageError("busybox bundle manifest has missing or unknown fields")
        if raw["bundle_schema"] != BUNDLE_SCHEMA:
            raise StageError("unsupported busybox bundle schema")
        if raw["license"] != LICENSE:
            raise StageError(f"busybox bundle license must be {LICENSE}")
        if not isinstance(raw["artifacts"], list) or not raw["artifacts"]:
            raise StageError("busybox bundle artifacts must be a non-empty array")
        artifacts = tuple(_load_artifact(entry) for entry in raw["artifacts"])
        keys = [artifact.binary.key for artifact in artifacts]
        if len(keys) != len(set(keys)):
            raise StageError("busybox bundle artifact keys must be unique")
        targets = [target for artifact in artifacts for target in artifact.binary.targets]
        if len(targets) != len(set(targets)):
            raise StageError("busybox bundle artifact targets must be unique")
        return cls(license=raw["license"], artifacts=artifacts)

    def artifact_for_target(self, target: str) -> BusyboxArtifact | None:
        for artifact in self.artifacts:
            if target in artifact.binary.targets:
                return artifact
        if target in TARGET_CONTRACTS:
            raise StageError(f"busybox bundle declares no artifact for target '{target}'")
        return None


def _non_empty(entry: dict, field: str) -> str:
    value = entry[field]
    if not isinstance(value, str) or not value:
        raise StageError(f"busybox artifact {field} must be a non-empty string")
    return value


def _load_artifact(entry: object) -> BusyboxArtifact:
    if not isinstance(entry, dict) or set(entry) != ARTIFACT_FIELDS:
        raise StageError("busybox bundle artifact has missing or unknown fields")
    for field in ("sha256", "package_sha256"):
        if not isinstance(entry[field], str) or not SHA256_RE.fullmatch(entry[field]):
            raise StageError(f"busybox artifact {field} must be 64 lowercase hex characters")
    for field in ("package", "source", "upstream"):
        if not _non_empty(entry, field).startswith("https://"):
            raise StageError(f"busybox artifact {field} must be an https URL")
    path = _non_empty(entry, "path")
    name = path[len("bin/") :]
    if not path.startswith("bin/") or "/" in name or "\\" in path or ".." in path or not name.startswith("busybox"):
        raise StageError("busybox artifact path must name a bin/busybox* file directly under bin/")
    architectures = entry["architectures"]
    if not isinstance(architectures, list) or not architectures or not set(architectures) <= ARCHITECTURES:
        raise StageError("busybox artifact architectures are invalid")
    targets = entry["targets"]
    if not isinstance(targets, list) or not targets or not all(
        isinstance(target, str) and target in TARGET_CONTRACTS for target in targets
    ):
        raise StageError("busybox artifact targets are invalid")
    for target in targets:
        expected_format, expected_arch = TARGET_CONTRACTS[target]
        if entry["format"] != expected_format or expected_arch not in architectures:
            raise StageError(f"busybox artifact does not satisfy target contract '{target}'")
    return BusyboxArtifact(
        binary=BundleArtifact(
            key=_non_empty(entry, "key"),
            path=path,
            sha256=entry["sha256"],
            binary_format=entry["format"],
            architectures=tuple(architectures),
            targets=tuple(targets),
        ),
        version=_non_empty(entry, "version"),
        revision=_non_empty(entry, "revision"),
        upstream=entry["upstream"],
        package=entry["package"],
        package_sha256=entry["package_sha256"],
        source=entry["source"],
    )


def validate_artifact_bytes(bundle_dir: Path, artifact: BusyboxArtifact) -> Path:
    path = bundle_dir / artifact.binary.path
    if path.is_symlink() or not path.is_file():
        raise StageError(f"busybox artifact is not a regular file: {artifact.binary.path}")
    observed = sha256_file(path)
    if observed != artifact.binary.sha256:
        raise StageError(
            f"busybox artifact hash mismatch for {artifact.binary.path}: "
            f"manifest={artifact.binary.sha256} observed={observed}"
        )
    _validate_format(artifact.binary, path.read_bytes()[:64])
    return path


def stage(
    architecture: str,
    target_os: str,
    dest_dir: Path,
    bundle_dir: Path = PROJECT_ROOT / "vendor" / "busybox",
) -> Path | None:
    target = f"{architecture}-{target_os}"
    bundle = BusyboxBundle.load(bundle_dir / "manifest.json")
    artifact = bundle.artifact_for_target(target)
    if artifact is None:
        print(f"no busybox for {target}: nothing staged")
        return None
    source = validate_artifact_bytes(bundle_dir, artifact)
    dest_dir.mkdir(parents=True, exist_ok=True)
    dest = dest_dir / ("busybox.exe" if target_os == "windows" else "busybox")
    shutil.copyfile(source, dest)
    dest.chmod(
        stat.S_IRUSR
        | stat.S_IWUSR
        | stat.S_IXUSR
        | stat.S_IRGRP
        | stat.S_IXGRP
        | stat.S_IROTH
        | stat.S_IXOTH
    )
    staged = sha256_file(dest)
    if staged != artifact.binary.sha256:
        raise StageError(f"staged busybox copy hash drifted: {staged}")
    print(f"staged busybox {artifact.version} ({artifact.revision}) {artifact.binary.key} sha256={staged} -> {dest}")
    return dest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Stage the vendored BusyBox for one target.")
    parser.add_argument("architecture", choices=sorted(ARCHITECTURES))
    parser.add_argument("os", choices=("linux", "macos", "windows"))
    parser.add_argument("dest_dir", type=Path)
    args = parser.parse_args(argv)
    try:
        stage(args.architecture, args.os, args.dest_dir)
    except StageError as error:
        print(f"stage_busybox_binary: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
