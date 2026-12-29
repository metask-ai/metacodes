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
import posixpath
import re
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path, PurePosixPath

PROJECT_ROOT = Path(__file__).resolve().parents[1]
SCHEMA_PATH = PROJECT_ROOT / "release" / "manifest.schema.json"
sys.path.insert(0, str(PROJECT_ROOT))
from scripts.stage_tinykg_binary import _parse_store_info  # noqa: E402
from scripts.verify_install_prefix import (  # noqa: E402
    check_build_strip as _check_build_strip_findings,
    elf_unstripped as _elf_unstripped,
    macho_has_local_symbols as _macho_has_local_symbols,
    macho_unstripped as _macho_unstripped,
)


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
    for relative in sorted(listed):
        if relative.startswith("libexec/metacodes/"):
            raise BundleError(f"main bundle must not carry Lean kernel file: {relative}")
        if relative in {f"share/licenses/{name}" for name in LEAN_RUNTIME_LICENSES}:
            raise BundleError(f"main bundle must not carry Lean runtime license: {relative}")
    for relative, expected in sorted(listed.items()):
        actual = sha256_file(present[relative])
        if actual != expected:
            raise BundleError(f"digest mismatch for {relative}: manifest {expected}, file {actual}")
    for component in manifest["components"]:
        if component["name"] == "lean_kernel":
            continue
        if listed.get(component["path"]) != component["sha256"]:
            raise BundleError(f"component {component['name']} digest disagrees with files[] for {component['path']}")


def _is_safe_archive_name(name: str) -> bool:
    if not name or len(name) > 255 or name[0] in "-." or ".." in name:
        return False
    return not any(ord(ch) < 0x20 or ord(ch) == 0x7F or ch in "/\\:?#" for ch in name)


def check_lean_on_demand(prefix: Path, manifest: dict) -> None:
    _ = prefix
    component = _component(manifest, "lean_kernel")
    if component.get("delivery") != "on_demand":
        raise BundleError(f"lean_kernel delivery must be 'on_demand', found {component.get('delivery')!r}")
    if component.get("provenance_path") is not None:
        raise BundleError("on-demand lean_kernel must not declare provenance_path in main manifest")
    archive = component.get("archive")
    if not isinstance(archive, dict):
        raise BundleError("on-demand lean_kernel is missing archive metadata")
    name = archive.get("name")
    digest = archive.get("sha256")
    size = archive.get("bytes")
    if not isinstance(name, str) or not _is_safe_archive_name(name):
        raise BundleError(f"lean_kernel archive.name is invalid: {name!r}")
    if not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest):
        raise BundleError(f"lean_kernel archive.sha256 is invalid: {digest!r}")
    if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
        raise BundleError(f"lean_kernel archive.bytes is invalid: {size!r}")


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
ON_DEMAND_KERNEL_STATES = frozenset(("not_installed", "disabled_by_config", "downloading"))
RECEIPT_CHECKS = ("tinykg", "tinykgd")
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
    bundled runtime asset resolves, adjacent, to the bundle file the manifest
    names, the executable pins it, and the digest is the manifest's; an
    on-demand Lean kernel may report not_installed/disabled_by_config/downloading."""
    checks = {check.get("name"): check for check in (report.get("checks") if isinstance(report, dict) else None) or [] if isinstance(check, dict)}
    for name in RUNTIME_ASSET_CHECKS:
        check = checks.get(name)
        if check is None:
            raise BundleError(f"doctor reports no {name} check")
        component = _component(manifest, "lean_kernel" if name in KERNEL_CHECKS else name)
        resolved = check.get("resolved_path")
        state = check.get("state")
        if name in KERNEL_CHECKS and resolved is None:
            if state in ON_DEMAND_KERNEL_STATES:
                if check.get("expected_sha256") != component["sha256"]:
                    raise BundleError(f"the executable pins {name} {check.get('expected_sha256')!r}, manifest expects {component['sha256']}")
                continue
            if state in ("corrupt", "digest_mismatch", "env_override"):
                raise BundleError(f"doctor reports {name} state={state!r}")
            raise BundleError(f"doctor did not resolve {name} and did not report an on-demand state")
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


def is_pe_file(path: Path) -> bool:
    if not path.is_file() or path.is_symlink():
        return False
    with path.open("rb") as handle:
        dos = handle.read(64)
        if len(dos) < 64 or dos[:2] != b"MZ":
            return False
        pe_offset = struct.unpack_from("<I", dos, 0x3C)[0]
        handle.seek(pe_offset)
        return handle.read(4) == b"PE\0\0"


def check_windows_authenticode(prefix: Path, manifest: dict, *, require: bool = False) -> None:
    pe_files = []
    for entry in manifest["files"]:
        rel = entry["path"]
        if rel.lower().endswith((".exe", ".dll")):
            candidate = prefix / rel
            if is_pe_file(candidate):
                pe_files.append((rel, candidate))
    if not pe_files:
        return
    if os.name == "nt":
        ps = shutil.which("pwsh") or shutil.which("powershell")
        if ps is None:
            if require:
                raise BundleError("PowerShell is unavailable to verify Windows Authenticode signatures")
            return
        for rel, candidate in pe_files:
            escaped = str(candidate).replace("'", "''")
            proc = subprocess.run(
                [ps, "-NoProfile", "-Command", f"(Get-AuthenticodeSignature -LiteralPath '{escaped}').Status"],
                capture_output=True,
                text=True,
                check=False,
            )
            status = proc.stdout.strip()
            if proc.returncode != 0 or not status:
                raise BundleError(f"Authenticode check failed for {rel}: {proc.stderr.strip() or proc.stdout.strip() or 'unknown error'}")
            if status == "Valid":
                continue
            if status == "NotSigned" and not require:
                continue
            raise BundleError(f"invalid Authenticode signature on {rel}: {status}")
        return
    osslsigncode = shutil.which("osslsigncode")
    if osslsigncode is None:
        if require:
            raise BundleError("cannot verify Windows Authenticode signatures on this host: osslsigncode is not installed")
        return
    for rel, candidate in pe_files:
        proc = subprocess.run(
            [osslsigncode, "verify", "-in", str(candidate)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            continue
        combined = f"{proc.stdout}\n{proc.stderr}"
        if not require and "No signature found" in combined:
            continue
        raise BundleError(f"invalid Authenticode signature on {rel}: {combined.strip()}")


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


def verify(prefix: Path, native: bool, *, require_authenticode: bool = False) -> list[str]:
    """Every finding, in check order; an empty list is a verified bundle."""
    findings: list[str] = []
    try:
        manifest = load_manifest(prefix)
    except BundleError as exc:
        return [f"check 1 (manifest): {exc}"]
    for label, check in (
        ("check 1 (files)", check_files),
        ("check 1 (lean_kernel)", check_lean_on_demand),
        ("check 1 (tui)", check_tui_layout),
        ("check 1 (build.strip)", check_build_strip),
        ("check 1 (authenticode)", lambda p, m: check_windows_authenticode(p, m, require=require_authenticode)),
        ("check 7 (licences)", check_licenses),
    ):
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


def _read_lean_archive_members(archive_path: Path) -> dict[str, bytes]:
    if archive_path.is_symlink() or not archive_path.is_file():
        raise BundleError(f"lean archive is missing or not a regular file: {archive_path}")
    members: dict[str, bytes] = {}
    seen: set[str] = set()
    seen_canonical: set[str] = set()
    try:
        if archive_path.name.endswith(".zip"):
            with zipfile.ZipFile(archive_path) as archive:
                for info in archive.infolist():
                    name = info.filename
                    if "\\" in name:
                        raise BundleError(f"lean archive member contains backslash: {name!r}")
                    canonical = posixpath.normpath(name)
                    mode = info.external_attr >> 16
                    file_type = stat.S_IFMT(mode)
                    is_dir = info.is_dir() or file_type == stat.S_IFDIR
                    if file_type not in (0, stat.S_IFREG, stat.S_IFDIR):
                        raise BundleError(f"lean archive has non-regular member {name!r}")
                    if canonical.startswith("/") or ".." in PurePosixPath(canonical).parts:
                        raise BundleError(f"lean archive has unsafe member path {name!r}")
                    if name in seen or canonical in seen_canonical:
                        raise BundleError(f"lean archive has duplicate member {name!r}")
                    seen.add(name)
                    seen_canonical.add(canonical)
                    if not is_dir:
                        members[canonical] = archive.read(info)
            return members
        if archive_path.name.endswith(".tar.xz"):
            mode_str = "r:xz"
        elif archive_path.name.endswith(".tar.gz"):
            mode_str = "r:gz"
        else:
            raise BundleError(f"unsupported lean archive extension: {archive_path.name}")
        with tarfile.open(archive_path, mode_str) as archive:
            for member in archive.getmembers():
                name = member.name
                if "\\" in name:
                    raise BundleError(f"lean archive member contains backslash: {name!r}")
                canonical = posixpath.normpath(name)
                if not member.isreg() and not member.isdir():
                    raise BundleError(f"lean archive has non-regular member {name!r}")
                if canonical.startswith("/") or ".." in PurePosixPath(canonical).parts:
                    raise BundleError(f"lean archive has unsafe member path {name!r}")
                if name in seen or canonical in seen_canonical:
                    raise BundleError(f"lean archive has duplicate member {name!r}")
                seen.add(name)
                seen_canonical.add(canonical)
                if member.isreg():
                    extracted = archive.extractfile(member)
                    if extracted is None:
                        raise BundleError(f"cannot read lean archive member {name!r}")
                    members[canonical] = extracted.read()
        return members
    except (tarfile.TarError, zipfile.BadZipFile, OSError) as exc:
        raise BundleError(f"unreadable lean archive {archive_path.name}: {exc}") from exc


def check_lean_archive_contents(
    label: str,
    coordinate: str,
    is_windows: bool,
    members: dict[str, bytes],
) -> tuple[list[str], bytes | None, str | None]:
    findings: list[str] = []
    roots = {path.split("/", 1)[0] for path in members}
    if roots != {coordinate}:
        return ([f"{label}: root directories must be exactly {{{coordinate!r}}}, found {sorted(roots)!r}"], None, None)
    relative_members = {path[len(coordinate) + 1 :]: data for path, data in members.items() if "/" in path}
    exe_suffix = ".exe" if is_windows else ""
    rel_bin = f"libexec/metacodes/metacodes-lean-kernel{exe_suffix}"
    rel_prov = f"{rel_bin}.provenance.json"
    rel_receipt = f"{rel_bin}.build-receipt.json"
    expected = {rel_bin, rel_prov, rel_receipt} | {f"share/licenses/{item}" for item in LEAN_RUNTIME_LICENSES}
    for missing in sorted(expected - set(relative_members)):
        findings.append(f"{label}: lean archive missing member: {missing}")
    for extra in sorted(set(relative_members) - expected):
        findings.append(f"{label}: lean archive unexpected member: {extra}")
    if findings:
        return (findings, None, None)
    for lic in LEAN_RUNTIME_LICENSES:
        rel_lic = f"share/licenses/{lic}"
        if len(relative_members[rel_lic]) == 0:
            findings.append(f"{label}: lean archive license is empty: {rel_lic}")
    binary = relative_members[rel_bin]
    prov_bytes = relative_members[rel_prov]
    receipt_bytes = relative_members[rel_receipt]
    actual_sha = hashlib.sha256(binary).hexdigest()
    try:
        prov = json.loads(prov_bytes.decode("utf-8"))
    except ValueError as exc:
        findings.append(f"{label}: lean archive provenance is invalid JSON: {exc}")
        prov = None
    try:
        receipt = json.loads(receipt_bytes.decode("utf-8"))
    except ValueError as exc:
        findings.append(f"{label}: lean archive build receipt is invalid JSON: {exc}")
        receipt = None
    if isinstance(prov, dict):
        if prov.get("binary_sha256") != actual_sha or prov.get("binary_bytes") != len(binary):
            findings.append(f"{label}: lean archive provenance mismatch for {rel_bin}")
    if isinstance(receipt, dict):
        manifest_sha = hashlib.sha256(prov_bytes).hexdigest()
        if receipt.get("binary_sha256") != actual_sha or receipt.get("artifact_manifest_sha256") != manifest_sha:
            findings.append(f"{label}: lean archive build receipt mismatch for {rel_bin}")
    return (findings, binary, rel_bin)


def _check_elf_binary(image: bytes, rel_bin: str) -> list[str]:
    if len(image) < 64 or image[:4] != b"\x7fELF" or image[4] != 2 or image[5] != 1:
        return [f"lean archive binary is malformed or truncated ELF: {rel_bin}"]
    (section_offset,) = struct.unpack_from("<Q", image, 0x28)
    entry_size, count, names_index = struct.unpack_from("<HHH", image, 0x3A)
    if entry_size < 64 or count == 0 or names_index >= count or section_offset + count * entry_size > len(image):
        return [f"lean archive binary is malformed or truncated ELF section table: {rel_bin}"]
    names_header = section_offset + names_index * entry_size
    names_offset, names_size = struct.unpack_from("<QQ", image, names_header + 0x18)
    if names_offset + names_size > len(image):
        return [f"lean archive binary is malformed or truncated ELF string table: {rel_bin}"]
    names = image[names_offset : names_offset + names_size]
    for index in range(count):
        (name_offset,) = struct.unpack_from("<I", image, section_offset + index * entry_size)
        if name_offset >= len(names):
            return [f"lean archive binary is malformed or truncated ELF section name: {rel_bin}"]
    if _elf_unstripped(image):
        return [f"lean archive binary is unstripped: {rel_bin}"]
    return []


def _check_macho_binary(image: bytes, rel_bin: str, check_codesign: bool) -> list[str]:
    if len(image) < 32 or image[:4] != b"\xcf\xfa\xed\xfe":
        return [f"lean archive binary is malformed or truncated Mach-O: {rel_bin}"]
    (command_count,) = struct.unpack_from("<I", image, 16)
    offset = 32
    saw_symtab = False
    for _ in range(command_count):
        if offset + 8 > len(image):
            return [f"lean archive binary is malformed or truncated Mach-O load commands: {rel_bin}"]
        command, size = struct.unpack_from("<II", image, offset)
        if size < 8 or offset + size > len(image):
            return [f"lean archive binary is malformed or truncated Mach-O load command: {rel_bin}"]
        if command == 0x2:
            if size < 24:
                return [f"lean archive binary is malformed or truncated Mach-O symtab command: {rel_bin}"]
            symbol_offset, symbol_count = struct.unpack_from("<II", image, offset + 8)
            if symbol_offset + symbol_count * 16 > len(image):
                return [f"lean archive binary is malformed or truncated Mach-O symtab: {rel_bin}"]
            saw_symtab = True
        offset += size
    findings: list[str] = []
    if saw_symtab:
        if _macho_unstripped(image):
            findings.append(f"lean archive binary is unstripped (STAB symbols): {rel_bin}")
        if _macho_has_local_symbols(image):
            findings.append(f"lean archive binary carries local symbols: {rel_bin}")
    if check_codesign and sys.platform == "darwin":
        with tempfile.TemporaryDirectory() as tmp:
            probe = Path(tmp) / Path(rel_bin).name
            probe.write_bytes(image)
            probe.chmod(0o755)
            proc = subprocess.run(["codesign", "--verify", "--strict", str(probe)], capture_output=True, text=True)
            if proc.returncode != 0:
                detail = (proc.stderr or proc.stdout).strip()[:200]
                findings.append(f"lean archive binary failed codesign --verify --strict: {detail}")
    return findings


def _check_pe_binary(image: bytes, rel_bin: str) -> list[str]:
    if len(image) < 0x40 or image[:2] != b"MZ":
        return [f"lean archive binary is malformed or truncated PE: {rel_bin}"]
    (pe_offset,) = struct.unpack_from("<I", image, 0x3C)
    if pe_offset + 24 > len(image) or image[pe_offset : pe_offset + 4] != b"PE\0\0":
        return [f"lean archive binary is malformed or truncated PE header: {rel_bin}"]
    num_sections = struct.unpack_from("<H", image, pe_offset + 6)[0]
    symtab_ptr = struct.unpack_from("<I", image, pe_offset + 12)[0]
    num_symbols = struct.unpack_from("<I", image, pe_offset + 16)[0]
    opt_header_size = struct.unpack_from("<H", image, pe_offset + 20)[0]
    sec_table = pe_offset + 24 + opt_header_size
    if sec_table + num_sections * 40 > len(image):
        return [f"lean archive binary is malformed or truncated PE section table: {rel_bin}"]
    if symtab_ptr != 0 or num_symbols != 0:
        return [f"lean archive binary is unstripped (COFF symbol table present): {rel_bin}"]
    for index in range(num_sections):
        raw_name = image[sec_table + index * 40 : sec_table + index * 40 + 8].split(b"\0", 1)[0]
        sec_name = raw_name.decode("ascii", "replace").lower()
        if sec_name.startswith(".debug") or sec_name in (".stab", ".stabstr", ".dwarf"):
            return [f"lean archive binary is unstripped (debug section {sec_name}): {rel_bin}"]
    return []


def verify_lean_archive(
    archive_path: Path,
    check_codesign: bool = True,
    *,
    require_authenticode: bool = False,
) -> list[str]:
    name = archive_path.name
    match = re.fullmatch(r"(metacodes-lean-kernel-[0-9A-Za-z._+-]+)\.(tar\.xz|tar\.gz|zip)", name)
    if match is None:
        return [f"lean archive name does not match metacodes-lean-kernel-<version>-<target>.(tar.xz|tar.gz|zip): {name}"]
    coordinate, suffix = match.group(1), match.group(2)
    is_windows = suffix == "zip"
    if not is_windows and "windows" in coordinate:
        return [f"windows Lean archive must be a .zip: {name}"]
    try:
        members = _read_lean_archive_members(archive_path)
    except BundleError as exc:
        return [str(exc)]
    findings, binary, rel_bin = check_lean_archive_contents(name, coordinate, is_windows, members)
    if binary is None or rel_bin is None:
        return findings
    if is_windows or binary[:2] == b"MZ":
        findings.extend(_check_pe_binary(binary, rel_bin))
        if not findings and (check_codesign or require_authenticode):
            with tempfile.TemporaryDirectory() as tmp:
                tmp_root = Path(tmp)
                extracted = tmp_root / rel_bin
                extracted.parent.mkdir(parents=True, exist_ok=True)
                extracted.write_bytes(binary)
                try:
                    check_windows_authenticode(
                        tmp_root,
                        {"files": [{"path": rel_bin, "sha256": ""}]},
                        require=require_authenticode,
                    )
                except BundleError as exc:
                    findings.append(str(exc))
    elif "macos" in coordinate or binary[:4] in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe"):
        findings.extend(_check_macho_binary(binary, rel_bin, check_codesign))
    elif "linux" in coordinate or binary[:4] == b"\x7fELF":
        findings.extend(_check_elf_binary(binary, rel_bin))
    else:
        findings.append(f"lean archive binary has unrecognized format: {rel_bin}")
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
                "sha256": "e" * 64, "version": "metacodes-lean-kernel-artifact-v1",
                "license": KERNEL_LICENSE, "license_path": "share/licenses/THIRD_PARTY_NOTICES.md",
                "delivery": "on_demand",
                "archive": {
                    "name": "metacodes-lean-kernel-0.1.0-x86_64-linux-gnu.tar.xz",
                    "sha256": "f" * 64,
                    "bytes": 123456,
                },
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
        absent_ok = _with(healthy, "project_kernel", resolved_path=None, state="not_installed", sha256=None, match=None, source=None, provenance=None)
        evaluate_doctor_report(absent_ok, root, manifest)
        _expect_bundle_error(lambda: evaluate_doctor_report({"checks": []}, root, manifest), "no ripgrep check")
        without_kernels = json.loads(json.dumps(healthy))
        without_kernels["checks"] = [check for check in without_kernels["checks"] if check["name"] not in KERNEL_CHECKS]
        _expect_bundle_error(lambda: evaluate_doctor_report(without_kernels, root, manifest), "no formal_kernel check")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "project_kernel", resolved_path=None, state=None), root, manifest), "did not resolve project_kernel")
        _expect_bundle_error(lambda: evaluate_doctor_report(_with(healthy, "project_kernel", resolved_path=None, state="corrupt"), root, manifest), "state='corrupt'")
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
    parser.add_argument("--lean-archive", type=Path, help="verify a standalone Lean kernel archive (.tar.xz/.tar.gz/.zip)")
    parser.add_argument("--skip-codesign", action="store_true", help="skip macOS codesign --verify --strict on --lean-archive")
    parser.add_argument("--require-authenticode", action="store_true", help="require valid Authenticode signatures on Windows PE binaries")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    if args.lean_archive is not None:
        findings = verify_lean_archive(
            args.lean_archive,
            check_codesign=not args.skip_codesign,
            require_authenticode=args.require_authenticode,
        )
        for finding in findings:
            print(finding)
        if not findings:
            print(f"verify_release_bundle: ok (lean-archive) {args.lean_archive}")
        return 1 if findings else 0
    if args.prefix is None:
        parser.error("prefix is required unless --self-test or --lean-archive is given")
    findings = verify(args.prefix, args.native, require_authenticode=args.require_authenticode)
    for finding in findings:
        print(finding)
    if not findings:
        mode = "native" if args.native else "static"
        print(f"verify_release_bundle: ok ({mode}) {args.prefix}")
    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main())
