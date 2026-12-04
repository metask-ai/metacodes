#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Optional, Sequence, Tuple

import agentcore_contract as contract
import agentcore_release as release
import release_archive
from release_common import CutError

SCHEMA = "metacodes.cli-agentcore-lock/v1"
DEV_TARGETS = ("aarch64-macos", "x86_64-linux-gnu", "x86_64-windows-gnu")
SDK_FILES = ("build.zig", "build.zig.zon", "src/root.zig", "src/protocol.zig", "src/types.zig")


@dataclass(frozen=True)
class CliLock:
    bundles: Tuple[release.Lock, ...]

    def as_json(self) -> dict:
        return {"schema": SCHEMA, "bundles": [entry.as_json() for entry in self.bundles]}

    def for_target(self, target: str) -> release.Lock:
        for entry in self.bundles:
            if entry.pin.target == target:
                return entry
        raise CutError(f"CLI lock has no bundle for {target}; update the lock for this target")


def parse_lock(data: object) -> CliLock:
    if not isinstance(data, dict) or set(data) != {"schema", "bundles"} or data["schema"] != SCHEMA:
        raise CutError(f"CLI lock has exactly schema ({SCHEMA}) and bundles")
    if not isinstance(data["bundles"], list) or not data["bundles"]:
        raise CutError("CLI lock bundles is a nonempty array")
    entries = tuple(release.parse_lock(entry) for entry in data["bundles"])
    targets = [entry.pin.target for entry in entries]
    if len(targets) != len(set(targets)):
        raise CutError("CLI lock has duplicate targets")
    identities = {(entry.pin.repository, entry.pin.commit, entry.pin.version, entry.abi_revision) for entry in entries}
    if len(identities) != 1:
        raise CutError("CLI lock bundles must name one repository, commit or version, and ABI revision")
    return CliLock(tuple(sorted(entries, key=lambda entry: entry.pin.target)))


def write_lock(lock: CliLock, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(prefix=f".{destination.name}.", dir=destination.parent)
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(json.dumps(lock.as_json(), indent=2) + "\n")
        os.replace(temporary, destination)
    finally:
        temporary.unlink(missing_ok=True)


def bundle_inputs(bundle: Path, entry: release.Lock, expected_revision: int, local: bool) -> dict:
    loaded = release_archive.load_bundle(bundle, "agentcore")
    manifest = loaded.manifest
    contract.check_bundle_contents(manifest, lambda rel: (bundle / rel).read_bytes())
    if manifest["target"]["id"] != entry.pin.target:
        raise CutError(f"bundle target {manifest['target']['id']} does not match CLI target {entry.pin.target}")
    abi = manifest["contract"]
    if (type(abi.get("binary_abi_version")) is not int or abi["binary_abi_version"] != 1
            or type(abi["binary_abi_revision"]) is not int or abi["binary_abi_revision"] != expected_revision):
        raise CutError(f"bundle implements ABI v{abi.get('binary_abi_version')} revision {abi['binary_abi_revision']}; CLI requires ABI v1 revision {expected_revision}")
    shared = manifest["shared_library"]["path"]
    static = [item["path"] for item in manifest["files"]
              if item["path"].startswith("lib/") and item["path"].endswith((".a", ".lib")) and item["path"] != shared
              and not item["path"].endswith((".dll.a", ".dll.lib"))]
    if len(static) != 1:
        raise CutError(f"CLI bundle needs exactly one static library, found {len(static)}")
    suffix = ".exe" if loaded.target_os == "windows" else ""
    runner = f"bin/metacodes-runner{suffix}"
    runtime = (runner, f"bin/rg{suffix}", f"bin/metacodes-fs-helper{suffix}")
    required = {*runtime, *(f"bindings/zig/{rel}" for rel in SDK_FILES)}
    listed = {item["path"] for item in manifest["files"]}
    missing = sorted(required - listed)
    if missing:
        raise CutError(f"CLI bundle is missing required files: {', '.join(missing)}")
    if loaded.target_os != "windows":
        for rel in runtime:
            if not os.access(bundle / rel, os.X_OK):
                raise CutError(f"CLI bundle runtime file is not executable: {rel}")
    return {
        "bundle": str(bundle),
        "local_override": local,
        "version": manifest["version"],
        "source": manifest["source"],
        "target": entry.pin.target,
        "abi_revision": expected_revision,
        "static_library": str(bundle / static[0]),
        "sdk_root": str(bundle / "bindings/zig"),
        "runner": str(bundle / runner),
        "runtime_files": [str(bundle / rel) for rel in runtime],
    }


def prepare(lock: CliLock, target: str, out: Path, expected_revision: int,
            local_bundle: Optional[Path] = None, candidates: release.Candidates = release.gh_candidates) -> dict:
    if type(expected_revision) is not int or expected_revision < 1:
        raise CutError("CLI ABI revision must be a positive integer")
    entry = lock.for_target(target)
    if entry.abi_revision != expected_revision:
        raise CutError(f"CLI lock pins ABI revision {entry.abi_revision}; CLI requires revision {expected_revision}")
    bundle = local_bundle.resolve() if local_bundle is not None else release.fetch_bundle(entry, out.resolve(), candidates)
    return bundle_inputs(bundle, entry, expected_revision, local_bundle is not None)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Prepare the CLI's locked AgentCore bundle without compiling the CLI.")
    commands = parser.add_subparsers(dest="command", required=True)
    pin = commands.add_parser("lock")
    source = pin.add_mutually_exclusive_group(required=True)
    source.add_argument("--commit")
    source.add_argument("--version")
    source.add_argument("--entry", action="append", type=Path)
    pin.add_argument("--repository", default=release.REPOSITORY)
    pin.add_argument("--target", action="append")
    pin.add_argument("--out", required=True, type=Path)
    fetch = commands.add_parser("prepare")
    fetch.add_argument("--lock", required=True, type=Path)
    fetch.add_argument("--target", required=True)
    fetch.add_argument("--abi-revision", required=True, type=int)
    fetch.add_argument("--out", required=True, type=Path)
    fetch.add_argument("--bundle", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "lock":
            if args.entry:
                if args.target:
                    parser.error("--entry already names targets; do not combine it with --target")
                entries = [json.loads(path.read_text(encoding="utf-8")) for path in args.entry]
            else:
                entries = [release.lock_remote(release.make_pin(args.repository, target, args.commit, args.version)).as_json()
                           for target in (args.target or DEV_TARGETS)]
            lock = parse_lock({"schema": SCHEMA, "bundles": entries})
            write_lock(lock, args.out)
            print(args.out)
        else:
            lock = parse_lock(json.loads(args.lock.read_text(encoding="utf-8")))
            print(json.dumps(prepare(lock, args.target, args.out, args.abi_revision, args.bundle), indent=2))
    except (CutError, OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"cli_agentcore: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
