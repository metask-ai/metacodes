#!/usr/bin/env python3
"""Verify a staged metacodes CLI release unit against its manifest (#80).

Implements the fail-closed checks of the release review (#47 §5.4). The static
checks run anywhere, for any target:

  1. manifest self-consistency — the document matches release/manifest.schema.json,
     every listed file exists as a regular file with the listed SHA-256, the
     prefix holds nothing the manifest does not name (symlinks are refused),
     and ELF/Mach-O `bin/metacodes` matches `manifest.build.strip` (PE and
     non-ELF/Mach-O files are skipped);
  7. licences — every component's license_path exists and is non-empty, and the
     third-party notices name every runtime asset.

With `--native` the executables are run as well, always from a temporary
working directory outside the prefix (check 5: nothing may depend on a
repository-relative path) and with `RG_BIN` / `METACODES_KG_BIN` removed:

  2. `bin/metacodes --version --json` agrees with the manifest field by field,
     and `bin/metacodes runner --version --json` prints the same bytes;
  3. `vendor/tinykg/tinykg version` names the declared version and a fresh store
     reports the declared storage format and store schema;
  4. `bin/metacodes doctor --json --strict` exits 0 and resolves every runtime
     asset of the v2 unit (ripgrep, the TinyKG CLI and daemon, both Lean
     kernels) to the file inside the prefix that the manifest names, adjacent,
     pinned by the executable, with the manifest's digest; each kernel's
     provenance sidecar must satisfy that kernel's own loader. The kernel
     environment pairs are stripped like `RG_BIN` so the bundle is judged on
     its own contents.

Check 6 (byte-identical archives) belongs to `release:archive` (#81).

`--self-test` builds a fixture bundle in a temporary directory and proves the
static checks accept it and name each deviation. Python 3.9, stdlib only.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = PROJECT_ROOT / "release" / "manifest.schema.json"
sys.path.insert(0, str(PROJECT_ROOT))
from scripts.stage_tinykg_binary import _parse_store_info  # noqa: E402
from scripts.verify_install_prefix import check_build_strip as _check_build_strip_findings  # noqa: E402


class BundleError(Exception):
    """One named deviation; the message is the finding."""


# ── schema (a small draft-07 subset, enough for release/manifest.schema.json) ──


def validate_schema(instance: object, schema: dict, root: dict, path: str = "$") -> None:
    if "$ref" in schema:
        target = root
        for part in schema["$ref"].lstrip("#/").split("/"):
            target = target[part]
        validate_schema(instance, target, root, path)
        return
    if "const" in schema and instance != schema["const"]:
        raise BundleError(f"{path}: expected {schema['const']!r}, found {instance!r}")
    if "enum" in schema and instance not in schema["enum"]:
        raise BundleError(f"{path}: {instance!r} is not one of {schema['enum']!r}")
    if "type" in schema:
        allowed = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        if not any(_is_type(instance, kind) for kind in allowed):
            raise BundleError(f"{path}: expected {allowed!r}, found {type(instance).__name__}")
    if isinstance(instance, dict):
        for key in schema.get("required", []):
            if key not in instance:
                raise BundleError(f"{path}: missing required key {key!r}")
        properties = schema.get("properties", {})
        if schema.get("additionalProperties") is False:
            for key in instance:
                if key not in properties:
                    raise BundleError(f"{path}: unexpected key {key!r}")
        for key, value in instance.items():
            if key in properties:
                validate_schema(value, properties[key], root, f"{path}.{key}")
    if isinstance(instance, list):
        if "minItems" in schema and len(instance) < schema["minItems"]:
            raise BundleError(f"{path}: fewer than {schema['minItems']} items")
        if "maxItems" in schema and len(instance) > schema["maxItems"]:
            raise BundleError(f"{path}: more than {schema['maxItems']} items")
        if "items" in schema:
            for index, item in enumerate(instance):
                validate_schema(item, schema["items"], root, f"{path}[{index}]")
    if isinstance(instance, str) and "pattern" in schema and re.search(schema["pattern"], instance) is None:
        raise BundleError(f"{path}: {instance!r} does not match {schema['pattern']!r}")
    if isinstance(instance, int) and not isinstance(instance, bool) and "minimum" in schema and instance < schema["minimum"]:
        raise BundleError(f"{path}: {instance} is below {schema['minimum']}")


def _is_type(instance: object, kind: str) -> bool:
    if kind == "object":
        return isinstance(instance, dict)
    if kind == "array":
        return isinstance(instance, list)
    if kind == "string":
        return isinstance(instance, str)
    if kind == "integer":
        return isinstance(instance, int) and not isinstance(instance, bool)
    if kind == "boolean":
        return isinstance(instance, bool)
    if kind == "null":
        return instance is None
    raise BundleError(f"schema uses an unsupported type {kind!r}")


# ── static checks ─────────────────────────────────────────────────────────────


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 16), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_manifest(prefix: Path, schema_path: Path = SCHEMA_PATH) -> dict:
    manifest_path = prefix / "manifest.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        raise BundleError("manifest.json is missing or not a regular file")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise BundleError(f"manifest.json is not valid JSON: {exc}") from exc
    schema = json.loads(schema_path.read_text(encoding="utf-8"))
    validate_schema(manifest, schema, schema)
    return manifest


def check_files(prefix: Path, manifest: dict) -> None:
    """Check 1: the listed files are exactly the prefix, digests included."""
    listed = {entry["path"]: entry["sha256"] for entry in manifest["files"]}
    if [entry["path"] for entry in manifest["files"]] != sorted(listed):
        raise BundleError("files[] is not sorted by path, or lists a path twice")
    present: dict[str, Path] = {}
    for path in sorted(prefix.rglob("*")):
        relative = path.relative_to(prefix).as_posix()
        if path.is_symlink():
            raise BundleError(f"symlink inside the bundle: {relative}")
        if path.is_dir():
            continue
        if not path.is_file():
            raise BundleError(f"non-regular entry inside the bundle: {relative}")
        if relative == "manifest.json":
            continue
        present[relative] = path
    for relative in sorted(set(present) - set(listed)):
        raise BundleError(f"file not named by the manifest: {relative}")
    for relative in sorted(set(listed) - set(present)):
        raise BundleError(f"manifest names a missing file: {relative}")
    for relative, expected in sorted(listed.items()):
        actual = sha256_file(present[relative])
        if actual != expected:
            raise BundleError(f"digest mismatch for {relative}: manifest {expected}, file {actual}")
    for component in manifest["components"]:
        if listed.get(component["path"]) != component["sha256"]:
            raise BundleError(f"component {component['name']} digest disagrees with files[] for {component['path']}")


def check_licenses(prefix: Path, manifest: dict) -> None:
    """Check 7: licence texts ship and the notices cover every runtime asset."""
    for component in manifest["components"]:
        license_path = component.get("license_path")
        if component["role"] == "runtime_asset" and license_path is None:
            raise BundleError(f"runtime asset {component['name']} declares no license_path")
        if license_path is not None:
            candidate = prefix / license_path
            if not candidate.is_file() or candidate.stat().st_size == 0:
                raise BundleError(f"licence for {component['name']} is missing or empty: {license_path}")
    notices = prefix / "share" / "licenses" / "THIRD_PARTY_NOTICES.md"
    if not notices.is_file():
        raise BundleError("share/licenses/THIRD_PARTY_NOTICES.md is missing")
    text = notices.read_text(encoding="utf-8").lower()
    for component in manifest["components"]:
        if component["role"] != "runtime_asset":
            continue
        # A component is named either by its manifest name or by its file
        # (`tinykgd`, `metacodes-lean-kernel`), as a person reads the notices.
        stem = Path(component["path"]).name.lower()
        if stem.endswith(".exe"):
            stem = stem[: -len(".exe")]
        if component["name"].lower() not in text and stem not in text:
            raise BundleError(f"third-party notices do not mention {component['name']}")
    if manifest["release"]["channel"] == "stable" and not (prefix / "share" / "licenses" / "metacodes-LICENSE").is_file():
        raise BundleError("a stable release ships share/licenses/metacodes-LICENSE")


# ── native checks ─────────────────────────────────────────────────────────────


def _component(manifest: dict, name: str) -> dict:
    for component in manifest["components"]:
        if component["name"] == name:
            return component
    raise BundleError(f"manifest has no component {name!r}")


# Everything the executables read from the environment to find a runtime asset
# or a kernel; stripped so the bundle is judged on its own contents.
NEUTRALIZED_ENV = (
    "METACODES_SANDBOX_HELPER",
    "RG_BIN",
    "METACODES_KG_BIN",
    "METACODES_KGD_BIN",
    "METACODES_LEAN_KERNEL_PATH",
    "METACODES_LEAN_KERNEL_SHA256",
    "METACODES_LEAN_KERNEL_TIMEOUT_MS",
    "METACODES_FORMAL_KERNEL_PATH",
    "METACODES_FORMAL_KERNEL_SHA256",
    "METACODES_FORMAL_KERNEL_TIMEOUT_MS",
    "METACODES_PROJECT_KERNEL_PATH",
    "METACODES_PROJECT_KERNEL_SHA256",
    "METACODES_PROJECT_KERNEL_TIMEOUT_MS",
)


def _run(argv: list[str], cwd: Path) -> subprocess.CompletedProcess[str]:
    env = {key: value for key, value in os.environ.items() if key not in NEUTRALIZED_ENV}
    return subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, encoding="utf-8", timeout=120)


def check_version_identity(prefix: Path, manifest: dict, cwd: Path) -> None:
    """Check 2: the executable describes itself exactly as the manifest does."""
    executable = prefix / _component(manifest, "metacodes")["path"]
    completed = _run([str(executable), "--version", "--json"], cwd)
    if completed.returncode != 0:
        raise BundleError(f"--version --json exited {completed.returncode}: {completed.stderr.strip()[:200]}")
    try:
        identity = json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        raise BundleError(f"--version --json is not JSON: {completed.stdout[:200]!r}") from exc
    expectations = {
        "version": manifest["release"]["version"],
        "commit": manifest["source"]["commit"],
        "dirty": manifest["source"]["dirty"],
        "zig": manifest["toolchain"]["zig_version"],
        "target": manifest["target"]["zig_target"],
        "optimize": manifest["build"]["optimize"],
        "release_layout": True,
    }
    for key, expected in expectations.items():
        if identity.get(key) != expected:
            raise BundleError(f"--version --json {key}={identity.get(key)!r}, manifest says {expected!r}")
    contract = identity.get("contract") or {}
    for key in ("binary_abi_version", "binary_abi_revision", "config_schema_version"):
        if contract.get(key) != manifest["contract"][key]:
            raise BundleError(f"--version --json contract.{key}={contract.get(key)!r}, manifest says {manifest['contract'][key]!r}")
    assets = {asset["name"]: asset for asset in identity.get("expected_runtime_assets") or []}
    for name in ("ripgrep", "tinykg"):
        component = _component(manifest, "lean_kernel" if name in KERNEL_CHECKS else name)
        if assets.get(name, {}).get("sha256") != component["sha256"]:
            raise BundleError(f"--version --json expects {name} {assets.get(name, {}).get('sha256')!r}, manifest ships {component['sha256']}")
        if assets.get(name, {}).get("version") != component["version"]:
            raise BundleError(f"--version --json expects {name} {assets.get(name, {}).get('version')!r}, manifest ships {component['version']}")
    ran = _run([str(executable), "runner", "--version", "--json"], cwd)
    if ran.returncode != 0 or ran.stdout != completed.stdout:
        raise BundleError(f"{executable.name} runner --version --json exited {ran.returncode} and differs from {executable.name}'s: {ran.stdout[:200]!r}")


def check_tinykg(prefix: Path, manifest: dict, cwd: Path) -> None:
    """Check 3: the shipped TinyKG is the declared version with the declared store contract."""
    component = _component(manifest, "tinykg")
    binary = prefix / component["path"]
    version = _run([str(binary), "version"], cwd)
    if version.returncode != 0 or version.stdout.strip() != f"tinykg {component['version']}":
        raise BundleError(f"tinykg version reported {version.stdout.strip()!r}, manifest says {component['version']!r}")
    with tempfile.TemporaryDirectory() as directory:
        store = Path(directory) / "probe.kg"
        initialized = _run([str(binary), "init", str(store)], cwd)
        if initialized.returncode != 0:
            raise BundleError(f"tinykg init failed: {initialized.stdout.strip()[:200]}")
        inspected = _run([str(binary), "store-info", str(store)], cwd)
        if inspected.returncode != 0:
            raise BundleError(f"tinykg store-info failed: {inspected.stdout.strip()[:200]}")
        fields = _parse_store_info(inspected.stdout)
    compat = component["compat"]
    # store-info prints the store schema as `schema_version` (stage_tinykg_binary.py reads the same key)
    observed = (fields.get("storage_format_version"), fields.get("schema_version"))
    declared = (compat["storage_format_version"], compat["store_schema_version"])
    if observed != declared:
        raise BundleError(f"tinykg fresh store reports {observed!r}, manifest declares {declared!r}")


KERNEL_CHECKS = ("formal_kernel", "project_kernel")
# The TinyKG pair ships with its staging receipts, which doctor validates.
RECEIPT_CHECKS = ("tinykg", "tinykgd")
# Every runtime asset of a v2 unit, by its doctor check name (= component name).
RUNTIME_ASSET_CHECKS = ("ripgrep", "tinykg", "tinykgd") + KERNEL_CHECKS


def check_doctor(prefix: Path, manifest: dict, cwd: Path) -> None:
    """Check 4: doctor resolves every runtime asset inside the prefix, digests matching."""
    executable = prefix / _component(manifest, "metacodes")["path"]
    completed = _run([str(executable), "doctor", "--json", "--strict"], cwd)
    try:
        report = json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        if completed.returncode != 0:
            raise BundleError(f"doctor --strict exited {completed.returncode}: {completed.stdout.strip()[:200]}") from exc
        raise BundleError(f"doctor --json is not JSON: {completed.stdout[:200]!r}") from exc
    if completed.returncode != 0:
        # The report precedes the exit code: name the check that failed strict.
        try:
            evaluate_doctor_report(report, prefix, manifest)
        except BundleError as exc:
            raise BundleError(f"doctor --strict exited {completed.returncode}: {exc}") from exc
        raise BundleError(f"doctor --strict exited {completed.returncode} on a check this verifier does not evaluate: {completed.stdout.strip()[:200]}")
    evaluate_doctor_report(report, prefix, manifest)


def evaluate_doctor_report(report: object, prefix: Path, manifest: dict) -> None:
    """The judgement of check 4 over a parsed `doctor --json` document: each
    runtime asset resolves, adjacent, to the bundle file the manifest names,
    the executable pins it, and the digest is the manifest's."""
    checks = {check.get("name"): check for check in (report.get("checks") if isinstance(report, dict) else None) or [] if isinstance(check, dict)}
    for name in RUNTIME_ASSET_CHECKS:
        check = checks.get(name)
        if check is None:
            raise BundleError(f"doctor reports no {name} check")
        component = _component(manifest, "lean_kernel" if name in KERNEL_CHECKS else name)
        resolved = check.get("resolved_path")
        if not isinstance(resolved, str):
            raise BundleError(f"doctor did not resolve {name}; the bundle ships it at {component['path']}")
        expected_path = (prefix / component["path"]).resolve()
        if Path(resolved).resolve() != expected_path:
            raise BundleError(f"doctor resolved {name} to {resolved}, outside the bundle ({expected_path})")
        if check.get("source") != "adjacent":
            raise BundleError(f"doctor resolved {name} from {check.get('source')!r}, expected the adjacent bundle copy")
        if check.get("expected_sha256") != component["sha256"]:
            raise BundleError(f"the executable pins {name} {check.get('expected_sha256')!r}, the bundle ships {component['sha256']}")
        if check.get("sha256") != component["sha256"] or check.get("match") is not True:
            raise BundleError(f"doctor sees {name} digest {check.get('sha256')!r}, manifest ships {component['sha256']}")
        if name in KERNEL_CHECKS and check.get("provenance") is not True:
            raise BundleError(f"doctor rejects the {name} provenance sidecar (provenance={check.get('provenance')!r}); it must satisfy the {name} loader")
        if name in RECEIPT_CHECKS and check.get("provenance") is not True:
            raise BundleError(f"doctor does not accept the {name} staging receipt (provenance={check.get('provenance')!r}); the bundle ships one that must describe this binary")


def check_build_strip(prefix: Path, manifest: dict) -> None:
    findings = _check_build_strip_findings(prefix, manifest)
    if findings:
        raise BundleError("; ".join(findings))


def check_tui_layout(prefix: Path, manifest: dict) -> None:
    tui = manifest["build"]["tui"]
    listed = {entry["path"] for entry in manifest["files"]}
    notices_rel = "share/licenses/metacodes-tui-NOTICES.md"
    for legacy in ("bin/metacodes-tui", "bin/metacodes-tui.exe"):
        if legacy in listed:
            raise BundleError(f"manifest lists unexpected separate binary: {legacy}")
        if (prefix / legacy).exists():
            raise BundleError(f"unexpected separate binary: {legacy}")
    if tui == "embedded":
        if notices_rel not in listed:
            raise BundleError(f"embedded tui layout missing {notices_rel} in manifest files[]")
        notices = prefix / notices_rel
        if not notices.is_file() or notices.stat().st_size == 0:
            raise BundleError(f"embedded tui layout missing or empty {notices_rel}")
    elif tui == "off":
        if notices_rel in listed:
            raise BundleError(f"off tui layout lists unexpected {notices_rel} in manifest files[]")
        if (prefix / notices_rel).exists():
            raise BundleError(f"off tui layout carries unexpected {notices_rel}")
    else:
        raise BundleError(f"invalid build.tui value: {tui!r}")


def verify(prefix: Path, native: bool) -> list[str]:
    """Every finding, in check order; an empty list is a verified bundle."""
    findings: list[str] = []
    try:
        manifest = load_manifest(prefix)
    except BundleError as exc:
        return [f"check 1 (manifest): {exc}"]
    for label, check in (("check 1 (files)", check_files), ("check 1 (tui)", check_tui_layout), ("check 1 (build.strip)", check_build_strip), ("check 7 (licences)", check_licenses)):
        try:
            check(prefix, manifest)
        except BundleError as exc:
            findings.append(f"{label}: {exc}")
    if native and not findings:
        with tempfile.TemporaryDirectory() as outside:
            cwd = Path(outside)
            for label, check in (
                ("check 2 (--version --json)", check_version_identity),
                ("check 3 (tinykg)", check_tinykg),
                ("check 4 (doctor)", check_doctor),
            ):
                try:
                    check(prefix, manifest, cwd)
                except BundleError as exc:
                    findings.append(f"{label}, run from outside the bundle: {exc}")
    return findings


# ── self-test ─────────────────────────────────────────────────────────────────


def _write(root: Path, relative: str, data: bytes) -> str:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return hashlib.sha256(data).hexdigest()


KERNEL_LICENSE = "MIT AND Apache-2.0 AND (LGPL-3.0-or-later OR GPL-2.0-or-later)"
LEAN_RUNTIME_LICENSES = (
    "gmp-COPYING.LESSERv3", "gmp-COPYINGv2", "gmp-COPYINGv3", "lean4-LICENSE", "libuv-LICENSE", "libuv-LICENSE-extra",
)
NOTICES = b"ripgrep, BusyBox, TinyKG (tinykg CLI and tinykgd daemon), metacodes-lean-kernel"


def _fixture(root: Path) -> dict:
    commit = "0123456789abcdef0123456789abcdef01234567"
    contents = {
        "bin/metacodes": b"metacodes",
        "bin/metacodes-fs-helper": b"sandbox-helper",
        "bin/rg": b"rg",
        "bin/busybox": b"busybox",
        "libexec/metacodes/metacodes-lean-kernel": b"lean-kernel",
        "libexec/metacodes/metacodes-lean-kernel.provenance.json": b"{}",
        "libexec/metacodes/metacodes-lean-kernel.build-receipt.json": b"{}",
        "vendor/tinykg/tinykg": b"tinykg",
        "vendor/tinykg/tinykg.provenance.json": b"{}",
        "vendor/tinykg/tinykgd": b"tinykgd",
        "vendor/tinykg/tinykgd.provenance.json": b"{}",
        "share/licenses/metacodes-LICENSE": b"MIT",
        "share/licenses/ripgrep-LICENSE-MIT": b"MIT",
        "share/licenses/busybox-LICENSE": b"GPL-2.0",
        "share/licenses/tinykg-LICENSE": b"Apache",
        "share/licenses/THIRD_PARTY_NOTICES.md": NOTICES,
        "share/doc/README.md": b"# metacodes",
        "share/doc/CHANGELOG-0.1.0.md": b"# changelog",
    }
    for name in LEAN_RUNTIME_LICENSES:
        contents["share/licenses/" + name] = name.encode()
    digests = {path: _write(root, path, data) for path, data in contents.items()}
    tinykg_common = {
        "version": "0.2.0", "source_commit": commit, "upstream": "https://github.com/metask-ai/tinykg",
        "license": "Apache-2.0", "license_path": "share/licenses/tinykg-LICENSE",
    }
    manifest = {
        "schema_version": 2,
        "vendor": "metask",
        "name": "metacodes-cli",
        "release": {"version": "0.1.0", "channel": "stable", "tag": "0.1.0"},
        "source": {"commit": commit, "dirty": False},
        "toolchain": {"zig_version": "0.16.0"},
        "target": {"id": "x86_64-linux-gnu", "architecture": "x86_64", "os": "linux", "abi": "gnu", "zig_target": "x86_64-linux-gnu"},
        "build": {"optimize": "ReleaseSafe", "strip": True, "tui": "off"},
        "contract": {"cli_surface_version": 1, "binary_abi_status": "experimental", "binary_abi_version": 1, "binary_abi_revision": 28, "config_schema_version": 1},
        "components": [
            {"role": "primary_executable", "name": "metacodes", "path": "bin/metacodes", "sha256": digests["bin/metacodes"], "version": "0.1.0"},
            {
                "role": "runtime_asset", "name": "ripgrep", "path": "bin/rg", "sha256": digests["bin/rg"], "version": "15.2.0",
                "revision": "e89fff89ac", "upstream": "https://github.com/BurntSushi/ripgrep", "license": "MIT OR Unlicense",
                "license_path": "share/licenses/ripgrep-LICENSE-MIT", "purpose": "bundled workspace search executable",
            },
            dict(tinykg_common, role="runtime_asset", name="tinykg", path="vendor/tinykg/tinykg", sha256=digests["vendor/tinykg/tinykg"],
                 provenance_path="vendor/tinykg/tinykg.provenance.json", compat={"storage_format_version": "3", "store_schema_version": "3"},
                 purpose="memory / task control plane"),
            dict(tinykg_common, role="runtime_asset", name="tinykgd", path="vendor/tinykg/tinykgd", sha256=digests["vendor/tinykg/tinykgd"],
                 provenance_path="vendor/tinykg/tinykgd.provenance.json", purpose="shared TinyKG store service"),
            {
                "role": "runtime_asset", "name": "lean_kernel", "path": "libexec/metacodes/metacodes-lean-kernel",
                "sha256": digests["libexec/metacodes/metacodes-lean-kernel"], "version": "metacodes-lean-kernel-artifact-v1",
                "license": KERNEL_LICENSE, "license_path": "share/licenses/THIRD_PARTY_NOTICES.md",
                "provenance_path": "libexec/metacodes/metacodes-lean-kernel.provenance.json",
                "purpose": "Lean formal and project-harness governance kernel",
            },
            {
                "role": "runtime_asset", "name": "busybox", "path": "bin/busybox", "sha256": digests["bin/busybox"], "version": "1.37.0",
                "revision": "1:1.37.0-6+b9", "upstream": "https://salsa.debian.org/installer-team/busybox", "license": "GPL-2.0-only",
                "license_path": "share/licenses/busybox-LICENSE", "purpose": "fallback shell for the Bash tool",
            },
        ],
        "compatibility": {
            "requires": [{"component": "tinykg", "cli_version": "0.2.x", "storage_format_version": "3", "store_schema_version": "3"}],
            "fails_without": [{"component": "ripgrep", "effect": "bundled rg unavailable"}],
            "degraded_without": [
                {"component": "tinykg", "effect": "KG memory/task degrade; agent loop unaffected"},
                {"component": "tinykgd", "effect": "no shared KG service; sessions use the exclusive TinyKG CLI store"},
                {"component": "lean_kernel", "effect": "formal task audit, governed memory migration, and promoted project rules fail closed"},
            ],
        },
        "files": [{"path": path, "sha256": digest} for path, digest in sorted(digests.items())],
    }
    return manifest


def _write_manifest(root: Path, manifest: dict) -> None:
    (root / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _expect(findings: list[str], needle: str) -> None:
    if not any(needle in finding for finding in findings):
        raise SystemExit(f"self-test: expected a finding containing {needle!r}, got {findings!r}")


def _expect_bundle_error(action, needle: str) -> None:
    try:
        action()
    except BundleError as exc:
        if needle in str(exc):
            return
        raise SystemExit(f"self-test: expected an error containing {needle!r}, got {exc!r}")
    raise SystemExit(f"self-test: expected an error containing {needle!r}, got none")


def _doctor_report(root: Path, manifest: dict) -> dict:
    """The `doctor --json` document a healthy v2 bundle produces."""
    checks = []
    for name in RUNTIME_ASSET_CHECKS:
        component = _component(manifest, "lean_kernel" if name in KERNEL_CHECKS else name)
        checks.append({
            "name": name, "resolved_path": str(root / component["path"]), "sha256": component["sha256"],
            "expected_sha256": component["sha256"], "match": True, "source": "adjacent",
            "provenance": True if name in KERNEL_CHECKS or name in RECEIPT_CHECKS else None,
        })
    return {"checks": checks}


def _with(report: dict, name: str, **changes) -> dict:
    copy = json.loads(json.dumps(report))
    for check in copy["checks"]:
        if check["name"] == name:
            check.update(changes)
    return copy


def self_test() -> int:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory) / "bundle"
        manifest = _fixture(root)
        _write_manifest(root, manifest)
        findings = verify(root, native=False)
        if findings:
            raise SystemExit(f"self-test: the fixture bundle must verify, got {findings!r}")

        (root / "share" / "doc" / "EXTRA.md").write_bytes(b"x")
        _expect(verify(root, native=False), "file not named by the manifest: share/doc/EXTRA.md")
        (root / "share" / "doc" / "EXTRA.md").unlink()

        (root / "bin" / "rg").write_bytes(b"tampered")
        _expect(verify(root, native=False), "digest mismatch for bin/rg")
        _write(root, "bin/rg", b"rg")

        (root / "share" / "licenses" / "tinykg-LICENSE").unlink()
        _expect(verify(root, native=False), "manifest names a missing file: share/licenses/tinykg-LICENSE")
        _write(root, "share/licenses/tinykg-LICENSE", b"Apache")

        _write(root, "share/licenses/tinykg-LICENSE", b"")
        _expect(verify(root, native=False), "licence for tinykg is missing or empty")
        _write(root, "share/licenses/tinykg-LICENSE", b"Apache")
        # digest of the licence changed with its content; restore the manifest entry
        _write_manifest(root, manifest)

        broken = json.loads(json.dumps(manifest))
        broken["files"][0], broken["files"][1] = broken["files"][1], broken["files"][0]
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "not sorted by path")

        broken = json.loads(json.dumps(manifest))
        broken["release"]["channel"] = "nightly"
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "$.release.channel")

        broken = json.loads(json.dumps(manifest))
        broken["schema_version"] = 1
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "$.schema_version")

        broken = json.loads(json.dumps(manifest))
        broken["unexpected"] = 1
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "unexpected key 'unexpected'")

        broken = json.loads(json.dumps(manifest))
        del broken["build"]["tui"]
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "missing required key 'tui'")

        broken = json.loads(json.dumps(manifest))
        broken["build"]["tui"] = "separate"
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "$.build.tui")

        notices_rel = "share/licenses/metacodes-tui-NOTICES.md"
        notices_digest = _write(root, notices_rel, b"tui notices")
        embedded_manifest = json.loads(json.dumps(manifest))
        embedded_manifest["build"]["tui"] = "embedded"
        embedded_manifest["files"].append({"path": notices_rel, "sha256": notices_digest})
        embedded_manifest["files"].sort(key=lambda entry: entry["path"])
        _write_manifest(root, embedded_manifest)
        if verify(root, native=False):
            raise SystemExit("self-test: embedded fixture bundle with notices must verify")

        off_with_notices = json.loads(json.dumps(embedded_manifest))
        off_with_notices["build"]["tui"] = "off"
        _write_manifest(root, off_with_notices)
        _expect(verify(root, native=False), f"off tui layout lists unexpected {notices_rel}")

        (root / notices_rel).unlink()
        _write_manifest(root, embedded_manifest)
        _expect(verify(root, native=False), f"embedded tui layout missing or empty {notices_rel}")

        embedded_missing_entry = json.loads(json.dumps(manifest))
        embedded_missing_entry["build"]["tui"] = "embedded"
        _write_manifest(root, embedded_missing_entry)
        _expect(verify(root, native=False), f"embedded tui layout missing {notices_rel} in manifest files[]")

        _write(root, notices_rel, b"tui notices")
        _write(root, "bin/metacodes-tui", b"legacy")
        _write_manifest(root, embedded_manifest)
        _expect(verify(root, native=False), "unexpected separate binary: bin/metacodes-tui")
        (root / "bin/metacodes-tui").unlink()
        (root / notices_rel).unlink()

        _write(root, "bin/metacodes-tui", b"legacy")
        _write_manifest(root, manifest)
        _expect(verify(root, native=False), "unexpected separate binary: bin/metacodes-tui")
        (root / "bin/metacodes-tui").unlink()

        broken = json.loads(json.dumps(manifest))
        broken["components"][1]["sha256"] = "0" * 64
        _write_manifest(root, broken)
        _expect(verify(root, native=False), "component ripgrep digest disagrees")

        _write_manifest(root, manifest)
        _write(root, "share/licenses/THIRD_PARTY_NOTICES.md", b"ripgrep and TinyKG")
        _expect(verify(root, native=False), "third-party notices do not mention tinykgd")
        _write(root, "share/licenses/THIRD_PARTY_NOTICES.md", b"ripgrep, TinyKG and tinykgd")
        _expect(verify(root, native=False), "third-party notices do not mention lean_kernel")
        _write(root, "share/licenses/THIRD_PARTY_NOTICES.md", NOTICES)

        # Check 4's judgement over the report shape doctor prints: every
        # runtime asset ships, adjacent, pinned, with the manifest's digest.
        healthy = _doctor_report(root, manifest)
        evaluate_doctor_report(healthy, root, manifest)
        _expect_bundle_error(lambda: evaluate_doctor_report({"checks": []}, root, manifest), "no ripgrep check")
        without_kernels = json.loads(json.dumps(healthy))
        without_kernels["checks"] = [check for check in without_kernels["checks"] if check["name"] not in KERNEL_CHECKS]
        _expect_bundle_error(lambda: evaluate_doctor_report(without_kernels, root, manifest), "no formal_kernel check")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "project_kernel", resolved_path=None), root, manifest), "did not resolve project_kernel")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "project_kernel", resolved_path="/elsewhere/metacodes-lean-kernel"), root, manifest), "outside the bundle")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "project_kernel", provenance=False), root, manifest), "rejects the project_kernel provenance sidecar")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "tinykgd", provenance=False), root, manifest), "does not accept the tinykgd staging receipt")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "tinykg", provenance=None), root, manifest), "does not accept the tinykg staging receipt")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "formal_kernel", match=False), root, manifest), "doctor sees formal_kernel digest")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "tinykgd", expected_sha256=None), root, manifest), "the executable pins tinykgd None")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "tinykgd", source="env"), root, manifest), "expected the adjacent bundle copy")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "tinykg", sha256="ab" * 32), root, manifest), "doctor sees tinykg digest")

        def _elf(section_names: tuple[str, ...]) -> bytes:
            names = [".shstrtab", *section_names]
            table = b"\0"
            offsets = []
            for item in names:
                offsets.append(len(table))
                table += item.encode() + b"\0"
            table += b"\0" * (-len(table) % 8)
            section_offset = 64 + len(table)
            header = b"\x7fELF\x02\x01\x01" + b"\0" * 9 + struct.pack(
                "<HHIQQQIHHHHHH", 2, 62, 1, 0, 0, section_offset, 0, 64, 0, 0, 64, len(names) + 1, 1)
            sections = b"\0" * 64 + struct.pack("<IIQQQQIIQQ", offsets[0], 3, 0, 0, 64, len(table), 0, 0, 1, 0)
            for off in offsets[1:]:
                sections += struct.pack("<IIQQQQIIQQ", off, 1, 0, 0, 0, 0, 0, 0, 1, 0)
            return header + table + sections

        def _macho(symbol_types: tuple[int, ...]) -> bytes:
            symtab_offset = 32 + 24
            symbols = b"".join(struct.pack("<IBBHQ", 1, kind, 1, 0, 0) for kind in symbol_types)
            strings = b"\0_s\0"
            header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
            command = struct.pack("<IIIIII", 2, 24, symtab_offset, len(symbol_types), symtab_offset + len(symbols), len(strings))
            return header + command + symbols + strings

        def _with_bins(entries: dict[str, bytes], strip_flag: bool) -> dict:
            updated = json.loads(json.dumps(manifest))
            updated["build"]["strip"] = strip_flag
            for rel, data in entries.items():
                digest = _write(root, rel, data)
                for entry in updated["files"]:
                    if entry["path"] == rel:
                        entry["sha256"] = digest
                for comp in updated["components"]:
                    if comp["path"] == rel:
                        comp["sha256"] = digest
            _write_manifest(root, updated)
            return updated

        elf_stripped = _elf((".text", ".rodata"))
        elf_unstripped_img = _elf((".text", ".symtab"))
        macho_stripped = _macho((0x0F, 0x01, 0x3C))
        macho_unstripped_img = _macho((0x0F, 0x24, 0x3C))

        _with_bins({"bin/metacodes": elf_stripped}, True)
        if verify(root, native=False):
            raise SystemExit("self-test: stripped ELF with build.strip=true must verify")
        _with_bins({"bin/metacodes": elf_unstripped_img}, True)
        _expect(verify(root, native=False), "build.strip mismatch for bin/metacodes: manifest says true, binary is unstripped")
        _with_bins({"bin/metacodes": elf_unstripped_img}, False)
        if verify(root, native=False):
            raise SystemExit("self-test: unstripped ELF with build.strip=false must verify")
        _with_bins({"bin/metacodes": elf_stripped}, False)
        _expect(verify(root, native=False), "build.strip mismatch for bin/metacodes: manifest says false, binary is stripped")
        _with_bins({"bin/metacodes": macho_stripped}, True)
        if verify(root, native=False):
            raise SystemExit("self-test: Mach-O with N_OPT (0x3c) and build.strip=true must verify")
        _with_bins({"bin/metacodes": macho_stripped}, False)
        _expect(verify(root, native=False), "build.strip mismatch for bin/metacodes: manifest says false, binary is stripped")
        _with_bins({"bin/metacodes": macho_unstripped_img}, True)
        _expect(verify(root, native=False), "build.strip mismatch for bin/metacodes: manifest says true, binary is unstripped")
        _with_bins({"bin/metacodes": macho_unstripped_img}, False)
        if verify(root, native=False):
            raise SystemExit("self-test: Mach-O with STAB and build.strip=false must verify")
    print("verify_release_bundle: self-test ok")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("prefix", nargs="?", type=Path, help="staged release prefix (holds manifest.json)")
    parser.add_argument("--native", action="store_true", help="also run the executables (native target only)")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if args.prefix is None:
        parser.error("prefix is required unless --self-test is given")
    findings = verify(args.prefix, args.native)
    for finding in findings:
        print(finding)
    if not findings:
        mode = "native" if args.native else "static"
        print(f"verify_release_bundle: ok ({mode}) {args.prefix}")
    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main())
