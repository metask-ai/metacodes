#!/usr/bin/env python3
"""Create one immutable release archive and its SHA-256 sidecar (#81).

The archive core `package_agentcore.py` grew for the AgentCore SDK — sanitized
tar members, epoch-dated zip entries, the manifest whitelist as the only source
of members, a `.sha256` sidecar — serves both release units; `--kind` picks the
manifest identity:

  agentcore  `metask-agentcore-<version>-<target-id>` from the SDK bundle manifest
  cli        `metacodes-<version>-<target-id>`        from the CLI release manifest
             (release/manifest.schema.json)
  symbols    `metacodes-<version>-<target-id>-debug`  a Linux CLI unit's debug
             symbols (`--debug-file`, from `-Drelease-symbols`), held as
             `bin/metacodes.debug`. The executable must name its file:
             the same GNU build ID, and a `.gnu_debuglink` whose file name
             and CRC-32 match. The symbols are never part of the unit itself.

`package_agentcore.py --runner` also packs `agentcore-runner-<version>-<target-id>`
here: the runner built for one AgentCore bundle, with a `runner-manifest.json`
that names that bundle by the SHA-256 of its `manifest.json`.

Channels gate what may be archived (#47 Q1/Q3): a pre-release version
(`X.Y.Z-<pre>+<commit12>`) archives from any commit that is not itself a release;
a stable version requires a clean source tree and a tag. For the CLI that is the
bare `X.Y.Z` tag on HEAD. AgentCore has its own version and no tag of its own
(`0.13.0` may one day name a main-project release): a stable SDK archive requires
the main-project tag on HEAD, HEAD at `manifest.source.commit`, and the ledger
(`sdk/agentcore-releases.json`) saying this main release is the one that builds
this AgentCore version. A later main release reuses those artifacts instead, so
it cannot produce a second, different archive under the same version.
Every AgentCore archive also passes `agentcore_contract.check_bundle_contents`.

Two runs over the same bundle produce byte-identical archives: no timestamps,
owners or host names enter the members. Python 3.9, stdlib only; `--self-test`
covers both kinds, the gate, and reproducibility.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import lzma
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
import zlib
from dataclasses import dataclass
from functools import partial
from pathlib import Path, PurePosixPath

SAFE_COORDINATE = re.compile(r"^[0-9A-Za-z._+-]+$")
ZIP_EPOCH = (1980, 1, 1, 0, 0, 0)
ZIP_COMPRESSION_LEVEL = 9
XZ_PRESET = 9 | lzma.PRESET_EXTREME
KINDS = ("agentcore", "cli")
RUNNER_PREFIX = "agentcore-runner-"
RUNNER_SCHEMA = "metacodes.agentcore-runner/v1"
RUNNER_MANIFEST = "runner-manifest.json"
RUNNER_LICENSES = ("licenses/metacodes-LICENSE", "licenses/quickjs-LICENSE")

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract  # noqa: E402  (same directory, stdlib only)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def is_program(path: Path) -> bool:
    with path.open("rb") as source:
        header = source.read(18)
    if header.startswith(b"#!"):
        return True
    if len(header) >= 18 and header[:4] == b"\x7fELF":
        byte_order = {1: "little", 2: "big"}.get(header[5])
        return byte_order is not None and int.from_bytes(header[16:18], byte_order) in (2, 3)
    byte_order = {
        b"\xfe\xed\xfa\xce": "big", b"\xce\xfa\xed\xfe": "little",
        b"\xfe\xed\xfa\xcf": "big", b"\xcf\xfa\xed\xfe": "little",
    }.get(header[:4])
    if byte_order is not None:
        return len(header) >= 16 and int.from_bytes(header[12:16], byte_order) in (2, 6)
    return header[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca")


def sanitized_tar_info(info: tarfile.TarInfo, mode: int = 0o644) -> tarfile.TarInfo:
    """Remove build-host identity and timestamps from a tar member."""
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = 0
    info.pax_headers = {}
    info.mode = 0o755 if info.isdir() else mode
    return info


def write_zip_file(archive: zipfile.ZipFile, source: Path, archive_name: str) -> None:
    """Write a regular file without copying its host timestamp into the zip."""
    info = zipfile.ZipInfo(archive_name, date_time=ZIP_EPOCH)
    archive.writestr(
        info,
        source.read_bytes(),
        compress_type=zipfile.ZIP_DEFLATED,
        compresslevel=ZIP_COMPRESSION_LEVEL,
    )


@dataclass(frozen=True)
class GitFacts:
    """What the channel gate asks of the repository; tests build it directly."""

    head_tag: str | None
    head_commit: str | None = None
    # The tag the ledger says builds this AgentCore version.
    agentcore_tag: str | None = None


def collect_git_facts(repo_root: Path, agentcore_version: str | None = None) -> GitFacts:
    def git(*argv: str) -> str | None:
        completed = subprocess.run(
            ["git", "-C", str(repo_root), *argv],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        if completed.returncode != 0:
            return None
        return completed.stdout.strip() or None

    agentcore_tag = None
    if agentcore_version is not None:
        entry = agentcore_contract.load_ledger(repo_root).by_version(agentcore_version)
        agentcore_tag = None if entry is None else entry.tag
    return GitFacts(
        head_tag=git("describe", "--tags", "--exact-match", "HEAD"),
        head_commit=git("rev-parse", "HEAD"),
        agentcore_tag=agentcore_tag,
    )


@dataclass(frozen=True)
class Bundle:
    manifest: dict
    kind: str
    version: str
    channel: str
    target_os: str
    coordinate: str
    archive_paths: tuple[str, ...]


def load_bundle(bundle_root: Path, kind: str) -> Bundle:
    if kind not in KINDS:
        raise ValueError(f"unknown archive kind: {kind}")
    if not bundle_root.is_dir():
        raise ValueError(f"bundle root is not a directory: {bundle_root}")
    manifest_path = bundle_root / "manifest.json"
    if manifest_path.is_symlink() or not manifest_path.is_file():
        raise ValueError("manifest.json is not a regular file")
    label = "AgentCore" if kind == "agentcore" else "metacodes CLI"
    expected_name = "agentcore" if kind == "agentcore" else "metacodes-cli"
    # The CLI unit is manifest v2 since it ships the TinyKG daemon and the Lean
    # kernels (release/LAYOUT.md); the AgentCore unit is still v1.
    expected_schema = 1 if kind == "agentcore" else 2
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        schema_version = manifest["schema_version"]
        vendor = manifest["vendor"]
        name = manifest["name"]
    except (OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise ValueError(f"invalid {kind} manifest: {error}") from error
    # Identity before shape: a manifest of the other unit is refused by name,
    # not by whichever field it happens to lack.
    if schema_version != expected_schema or vendor != "metask" or name != expected_name:
        raise ValueError(f"manifest is not metask {label} schema {expected_schema}")
    try:
        target_id = manifest["target"]["id"]
        target_os = manifest["target"]["os"]
        files = manifest["files"]
        if kind == "agentcore":
            version = manifest["version"]
            channel = "pre" if "-" in version.partition("+")[0] else "stable"
            coordinate_prefix = "metask-agentcore"
        else:
            version = manifest["release"]["version"]
            channel = manifest["release"]["channel"]
            coordinate_prefix = "metacodes"
    except (KeyError, TypeError) as error:
        raise ValueError(f"invalid {kind} manifest: {error}") from error

    if channel not in ("stable", "pre"):
        raise ValueError(f"manifest channel is not stable or pre: {channel!r}")
    for field_name, value in (("version", version), ("target.id", target_id)):
        if not isinstance(value, str) or not SAFE_COORDINATE.fullmatch(value):
            raise ValueError(f"manifest {field_name} is not archive-name safe")
    if target_os not in ("windows", "linux", "macos"):
        raise ValueError(f"unsupported archive OS: {target_os}")
    if not isinstance(files, list):
        raise ValueError("manifest files must be an array")

    expected_paths = {"manifest.json"}
    for entry in files:
        try:
            relative_text = entry["path"]
            expected_hash = entry["sha256"]
        except (KeyError, TypeError) as error:
            raise ValueError("invalid manifest file entry") from error
        if not isinstance(relative_text, str) or not isinstance(expected_hash, str):
            raise ValueError("invalid manifest file entry")
        relative = PurePosixPath(relative_text)
        if (
            relative.is_absolute()
            or ".." in relative.parts
            or "\\" in relative_text
            or ":" in relative_text
            or relative_text != relative.as_posix()
        ):
            raise ValueError(f"unsafe manifest path: {relative_text}")
        payload = bundle_root
        for part in relative.parts:
            payload /= part
            if payload.is_symlink():
                raise ValueError(f"manifest payload traverses a symlink: {relative_text}")
        if not payload.is_file():
            raise ValueError(f"manifest payload is not a regular file: {relative_text}")
        if sha256_file(payload) != expected_hash:
            raise ValueError(f"manifest SHA-256 mismatch: {relative_text}")
        if relative_text in expected_paths:
            raise ValueError(f"duplicate manifest path: {relative_text}")
        expected_paths.add(relative_text)

    return Bundle(
        manifest=manifest,
        kind=kind,
        version=version,
        channel=channel,
        target_os=target_os,
        coordinate=f"{coordinate_prefix}-{version}-{target_id}",
        archive_paths=tuple(sorted(expected_paths)),
    )


def enforce_channel(bundle: Bundle, git_facts: GitFacts | None) -> None:
    """A pre-release archives from any commit but a release; a stable one only
    from a clean, tagged tree."""
    if bundle.channel == "pre":
        head_tag = None if git_facts is None else git_facts.head_tag
        if bundle.kind == "agentcore" and head_tag is not None and agentcore_contract.RELEASE_TAG_RE.match(head_tag):
            raise ValueError(
                f"AgentCore development version {bundle.version} on release tag {head_tag}: "
                "a formal release carries a final AgentCore version (scripts/release_cut.py --agentcore finalizes it)"
            )
        return
    source = bundle.manifest.get("source") or {}
    dirty = source.get("dirty")
    commit = source.get("commit")
    head_tag = None if git_facts is None else git_facts.head_tag
    if bundle.kind == "agentcore":
        head_commit = None if git_facts is None else git_facts.head_commit
        agentcore_tag = None if git_facts is None else git_facts.agentcore_tag
        if dirty is not False or not isinstance(commit, str) or commit != head_commit:
            raise ValueError(
                f"stable AgentCore archives require a clean source tree at the manifest's commit "
                f"(tree dirty={dirty!r}, manifest commit={commit!r}, HEAD={head_commit!r})"
            )
        if agentcore_tag is None:
            raise ValueError(f"{agentcore_contract.LEDGER} has no AgentCore {bundle.version}; a stable archive is a released version")
        if head_tag != agentcore_tag:
            raise ValueError(
                f"stable AgentCore {bundle.version} archives only at its tag {agentcore_tag} "
                f"(the ledger's), not at HEAD tag {head_tag!r}"
            )
        return
    if dirty is not False or head_tag != bundle.version:
        raise ValueError(
            f"stable metacodes archives require a clean source tree tagged {bundle.version} "
            f"(tree dirty={dirty!r}, HEAD tag={head_tag!r})"
        )


def write_archive(bundle_root: Path, output_dir: Path, kind: str, git_facts: GitFacts | None) -> tuple[Path, Path]:
    bundle_root = bundle_root.resolve()
    output_dir = output_dir.resolve()
    if output_dir == bundle_root or bundle_root in output_dir.parents:
        raise ValueError("archive output directory must not be inside the bundle root")
    bundle = load_bundle(bundle_root, kind)
    if kind == "agentcore":
        agentcore_contract.check_bundle_contents(
            bundle.manifest,
            lambda relative: bundle_root.joinpath(*PurePosixPath(relative).parts).read_bytes(),
        )
    enforce_channel(bundle, git_facts)
    members = [(bundle_root.joinpath(*PurePosixPath(relative).parts), relative) for relative in bundle.archive_paths]
    return write_immutable(output_dir, bundle.coordinate, members, as_zip=bundle.target_os == "windows", also_xz=kind == "cli")


# ── Debug symbols (`--kind symbols`) ─────────────────────────────────────────


def elf_sections(path: Path) -> dict[str, bytes]:
    """Section name -> contents of a 64-bit little-endian ELF file (both Linux
    release targets are)."""
    data = path.read_bytes()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError(f"not a 64-bit little-endian ELF file: {path.name}")
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    headers = [struct.unpack_from("<IIQQQQ", data, shoff + i * shentsize) for i in range(shnum)]
    names = headers[shstrndx]
    sections = {}
    for name_offset, sh_type, _, _, offset, size in headers:
        start = names[4] + name_offset
        name = data[start:data.index(b"\0", start)].decode("ascii", "replace")
        sections[name] = b"" if sh_type == 8 else data[offset:offset + size]  # SHT_NOBITS
    return sections


def gnu_build_id(sections: dict[str, bytes], label: str) -> str:
    note = sections.get(".note.gnu.build-id")
    if note is None or len(note) < 16:
        raise ValueError(f"{label} carries no GNU build ID")
    namesz, descsz, note_type = struct.unpack_from("<III", note, 0)
    name_end = 12 + ((namesz + 3) & ~3)
    if note_type != 3 or note[12:12 + namesz] != b"GNU\0":
        raise ValueError(f"{label} carries no GNU build ID")
    return note[name_end:name_end + descsz].hex()


def write_symbols_archive(bundle_root: Path, debug_file: Path, output_dir: Path, git_facts: GitFacts | None) -> tuple[Path, Path]:
    bundle_root = bundle_root.resolve()
    output_dir = output_dir.resolve()
    if output_dir == bundle_root or bundle_root in output_dir.parents:
        raise ValueError("archive output directory must not be inside the bundle root")
    bundle = load_bundle(bundle_root, "cli")
    if bundle.target_os != "linux":
        raise ValueError(f"debug symbols are archived for Linux units only, not {bundle.target_os}")
    enforce_channel(bundle, git_facts)
    validate_symbols(bundle_root, "metacodes", debug_file)
    return write_immutable(output_dir, f"{bundle.coordinate}-debug",
                           [(debug_file, "bin/metacodes.debug")], as_zip=False, file_mode=0o644)


def validate_symbols(bundle_root: Path, name: str, debug_file: Path) -> None:
    executable = bundle_root / "bin" / name
    exe_sections = elf_sections(executable)
    debug_sections = elf_sections(debug_file)
    if any(name.startswith(".debug_") for name in exe_sections):
        raise ValueError(f"bin/{name} still carries DWARF; the unit must ship the stripped executable")
    if ".debug_info" not in debug_sections:
        raise ValueError(f"{debug_file.name} carries no .debug_info")
    exe_id = gnu_build_id(exe_sections, f"bin/{name}")
    debug_id = gnu_build_id(debug_sections, debug_file.name)
    if exe_id != debug_id:
        raise ValueError(f"build ID mismatch: bin/{name} {exe_id}, {debug_file.name} {debug_id}")
    link = exe_sections.get(".gnu_debuglink")
    if link is None:
        raise ValueError(f"bin/{name} has no .gnu_debuglink")
    link_name = link[:link.index(b"\0")].decode("ascii", "replace")
    link_crc, = struct.unpack_from("<I", link, len(link) - 4)
    if link_name != f"{name}.debug":
        raise ValueError(f"bin/{name} links to {link_name!r}, not {name}.debug")
    actual_crc = zlib.crc32(debug_file.read_bytes()) & 0xFFFFFFFF
    if link_crc != actual_crc:
        raise ValueError(f"{debug_file.name} CRC-32 {actual_crc:08x} is not the {link_crc:08x} bin/{name} links to")


LEAN_DOCUMENTS_KEY = "lean_kernel_files"


def load_lean_license_members(repo_root: Path) -> list[tuple[Path, str]]:
    docs = json.loads((repo_root / "release" / "documents.json").read_text(encoding="utf-8"))
    rows = docs.get(LEAN_DOCUMENTS_KEY)
    if not isinstance(rows, list) or not rows:
        raise ValueError("release/documents.json lacks lean_kernel_files")
    members: list[tuple[Path, str]] = []
    for row in rows:
        src = repo_root.joinpath(*PurePosixPath(row["source"]).parts)
        dst = row["destination"]
        if src.is_symlink() or not src.is_file():
            raise ValueError(f"Lean license source is missing or not a regular file: {row['source']}")
        members.append((src, dst))
    return members


def write_lean_kernel_archive(
    lean_prefix: Path,
    output_dir: Path,
    version: str,
    target_id: str,
    target_os: str,
    repo_root: Path,
) -> tuple[Path, Path]:
    lean_prefix = lean_prefix.resolve()
    output_dir = output_dir.resolve()
    if output_dir == lean_prefix or lean_prefix in output_dir.parents:
        raise ValueError("archive output directory must not be inside the Lean prefix")
    for field_name, value in (("version", version), ("target_id", target_id)):
        if not SAFE_COORDINATE.fullmatch(value):
            raise ValueError(f"Lean archive {field_name} is not archive-name safe: {value!r}")
    if target_os not in ("windows", "linux", "macos"):
        raise ValueError(f"unsupported Lean archive OS: {target_os}")
    suffix = ".exe" if target_os == "windows" else ""
    rel_bin = f"libexec/metacodes/metacodes-lean-kernel{suffix}"
    rel_prov = f"{rel_bin}.provenance.json"
    rel_receipt = f"{rel_bin}.build-receipt.json"
    bin_path = lean_prefix / rel_bin
    prov_path = lean_prefix / rel_prov
    receipt_path = lean_prefix / rel_receipt
    for label, path in (("binary", bin_path), ("provenance", prov_path), ("build receipt", receipt_path)):
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Lean {label} is missing or not a regular file: {path}")
    prov_bytes = prov_path.read_bytes()
    receipt_bytes = receipt_path.read_bytes()
    try:
        prov = json.loads(prov_bytes.decode("utf-8"))
        receipt = json.loads(receipt_bytes.decode("utf-8"))
    except ValueError as error:
        raise ValueError(f"invalid Lean sidecar JSON: {error}") from error
    actual_sha = sha256_file(bin_path)
    actual_bytes = bin_path.stat().st_size
    if prov.get("binary_sha256") != actual_sha or prov.get("binary_bytes") != actual_bytes:
        raise ValueError("Lean provenance sidecar does not match the staged binary")
    manifest_sha = hashlib.sha256(prov_bytes).hexdigest()
    if receipt.get("binary_sha256") != actual_sha or receipt.get("artifact_manifest_sha256") != manifest_sha:
        raise ValueError("Lean build receipt does not match the provenance sidecar or binary")
    members: list[tuple[Path, str]] = [
        (bin_path, rel_bin),
        (prov_path, rel_prov),
        (receipt_path, rel_receipt),
    ]
    members.extend(load_lean_license_members(repo_root))
    members.sort(key=lambda item: item[1])
    coordinate = f"metacodes-lean-kernel-{version}-{target_id}"
    return write_immutable(output_dir, coordinate, members, as_zip=target_os == "windows", also_xz=True)


def runner_executable(target_os: str) -> str:
    return f"bin/metacodes-runner{'.exe' if target_os == 'windows' else ''}"


def runner_files(target_os: str) -> tuple[str, ...]:
    return (runner_executable(target_os), *RUNNER_LICENSES)


def runner_manifest(runner_root: Path, bundle_root: Path, optimize: str) -> dict:
    bundle = load_bundle(bundle_root, "agentcore")
    source = bundle.manifest["source"]
    files = []
    for relative in runner_files(bundle.target_os):
        payload = runner_root.joinpath(*PurePosixPath(relative).parts)
        if payload.is_symlink() or not payload.is_file():
            raise ValueError(f"runner payload is not a regular file: {payload}")
        files.append({"path": relative, "sha256": sha256_file(payload)})
    return {
        "schema": RUNNER_SCHEMA,
        "version": bundle.version,
        "target": bundle.manifest["target"]["id"],
        "source": {"commit": source["commit"], "dirty": source["dirty"]},
        "build": {"optimize": optimize},
        "agentcore": {
            "version": bundle.version,
            "abi_revision": bundle.manifest["contract"]["binary_abi_revision"],
            "manifest_sha256": sha256_file(bundle_root / "manifest.json"),
        },
        "files": files,
    }


def write_runner_manifest(runner_root: Path, bundle_root: Path, optimize: str) -> Path:
    path = runner_root / RUNNER_MANIFEST
    text = json.dumps(runner_manifest(runner_root, bundle_root, optimize), indent=2) + "\n"
    path.write_bytes(text.encode("utf-8"))
    return path


def write_runner_archive(runner_root: Path, bundle_root: Path, output_dir: Path, git_facts: GitFacts | None) -> tuple[Path, Path]:
    runner_root = runner_root.resolve()
    output_dir = output_dir.resolve()
    for root in (runner_root, bundle_root.resolve()):
        if output_dir == root or root in output_dir.parents:
            raise ValueError("archive output directory must not be inside the runner or bundle root")
    bundle = load_bundle(bundle_root, "agentcore")
    enforce_channel(bundle, git_facts)
    try:
        stated = json.loads((runner_root / RUNNER_MANIFEST).read_text(encoding="utf-8"))
        optimize = stated["build"]["optimize"]
    except (OSError, KeyError, TypeError, ValueError) as error:
        raise ValueError(f"invalid {RUNNER_MANIFEST}: {error}") from error
    if stated != runner_manifest(runner_root, bundle_root, optimize):
        raise ValueError(f"{RUNNER_MANIFEST} does not describe this runner and this AgentCore bundle")
    names = sorted((RUNNER_MANIFEST, *runner_files(bundle.target_os)))
    members = [(runner_root.joinpath(*PurePosixPath(name).parts), name) for name in names]
    coordinate = f"{RUNNER_PREFIX}{bundle.version}-{bundle.manifest['target']['id']}"
    return write_immutable(output_dir, coordinate, members, as_zip=bundle.target_os == "windows")


def write_immutable(output_dir: Path, coordinate: str, members: list[tuple[Path, str]], as_zip: bool,
                    file_mode: int | None = None, also_xz: bool = False) -> tuple[Path, Path]:
    """`<coordinate>.zip|.tar.gz` holding each (file, path) under
    `<coordinate>/`, plus its `.sha256` sidecar; never replaced once written."""
    output_dir.mkdir(parents=True, exist_ok=True)
    archive_path = output_dir / f"{coordinate}{'.zip' if as_zip else '.tar.gz'}"
    outputs = [archive_path] + ([output_dir / f"{coordinate}.tar.xz"] if also_xz and not as_zip else [])

    with tempfile.TemporaryDirectory(prefix=f".{coordinate}.", dir=output_dir) as scratch:
        scratch_dir = Path(scratch)
        built: dict[Path, Path] = {}
        if as_zip:
            built[archive_path] = scratch_dir / "archive.zip"
            with zipfile.ZipFile(built[archive_path], "w", zipfile.ZIP_DEFLATED, compresslevel=ZIP_COMPRESSION_LEVEL) as archive:
                for path, relative in members:
                    write_zip_file(archive, path, f"{coordinate}/{relative}")
        else:
            tar_path = scratch_dir / "archive.tar"
            with tarfile.open(tar_path, mode="w", format=tarfile.PAX_FORMAT) as archive:
                for path, relative in members:
                    mode = file_mode if file_mode is not None else (0o755 if path.is_file() and is_program(path) else 0o644)
                    archive.add(path, arcname=f"{coordinate}/{relative}", recursive=False, filter=partial(sanitized_tar_info, mode=mode))
            built[archive_path] = scratch_dir / "archive.tar.gz"
            # A gzip header carries a file name and an mtime; `tarfile`'s "w:gz"
            # would write the temporary's name and the current time, and two
            # runs would differ. Fixed empty name, epoch mtime.
            with tar_path.open("rb") as source, built[archive_path].open("wb") as raw, gzip.GzipFile(
                filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=ZIP_COMPRESSION_LEVEL
            ) as compressed:
                shutil.copyfileobj(source, compressed, 1024 * 1024)
            for xz_path in outputs[1:]:
                built[xz_path] = scratch_dir / "archive.tar.xz"
                with tar_path.open("rb") as source, lzma.open(
                    built[xz_path], "wb", format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64, preset=XZ_PRESET
                ) as compressed:
                    shutil.copyfileobj(source, compressed, 1024 * 1024)

        digests = {final: sha256_file(temporary) for final, temporary in built.items()}
        sidecars = {final: final.with_name(f"{final.name}.sha256") for final in built}
        if any(final.exists() or sidecars[final].exists() for final in built):
            # Immutable, not merely write-once: the build graph re-runs this
            # step (release:sums depends on it), so an existing archive is
            # accepted when it is byte-identical to what would be written now
            # — a reproducibility check for free — and never replaced.
            if all(
                final.is_file()
                and sidecars[final].is_file()
                and sha256_file(final) == digests[final]
                and sidecars[final].read_text(encoding="ascii") == f"{digests[final]}  {final.name}\n"
                for final in built
            ):
                return archive_path, sidecars[archive_path]
            raise FileExistsError(f"archive coordinate already exists with different bytes: {coordinate}")
        created: list[Path] = []
        try:
            for final, temporary in built.items():
                with final.open("xb") as destination, temporary.open("rb") as source:
                    created.append(final)
                    shutil.copyfileobj(source, destination, 1024 * 1024)
                with sidecars[final].open("x", encoding="ascii", newline="\n") as checksum:
                    created.append(sidecars[final])
                    checksum.write(f"{digests[final]}  {final.name}\n")
        except BaseException:
            for path in created:
                path.unlink(missing_ok=True)
            raise
    return archive_path, sidecars[archive_path]


# ── self-test ─────────────────────────────────────────────────────────────────

COMMIT = "0123456789abcdef0123456789abcdef01234567"


def _sdk_fixture(root: Path, target_os: str, target_id: str, version: str = "0.1.0-dev+0123456789ab", revision: int = 26,
                 commit: str = COMMIT, overrides: dict[str, str | bytes] | None = None, architecture: str = "x86_64", abi: str = "gnu",
                 include_lean_kernels: bool = True) -> Path:
    """A bundle whose every member describes one release; `overrides` replaces a
    member's text afterwards, with the manifest digest following it, so a test
    states exactly which file disagrees."""
    bundle = root / "sdk-bundle"
    library = ("metask_agentcore.dll" if target_os == "windows" else
               "libmetask_agentcore.dylib" if target_os == "macos" else "libmetask_agentcore.so")
    members: dict[str, str | bytes] = {
        "include/metask/agentcore.h": f"#define METASK_AGENTCORE_ABI_REVISION {revision}u\n",
        "bindings/zig/src/types.zig": f"pub const ABI_REVISION: u32 = {revision};\n",
        "bindings/rust/src/raw.rs": f"pub const METASK_AGENTCORE_ABI_REVISION: u32 = {revision};\n",
        "bindings/zig/build.zig.zon": f'.{{\n    .version = "{version}",\n}}\n',
        "bindings/rust/Cargo.toml": f'[package]\nversion = "{version}"\n',
        "bindings/rust/Cargo.lock": f'version = 4\n\n[[package]]\nversion = "{version}"\n',
        "README.md": f"# metask-agentcore {version}\n\nRevision {revision} exposes the tables.\n",
        f"lib/{library}": _program_fixture(target_os, shared=True),
    }
    if include_lean_kernels:
        suffix = ".exe" if target_os == "windows" else ""
        kernel_bin = _program_fixture(target_os)
        kernel_hash = hashlib.sha256(kernel_bin).hexdigest()
        members.update({
            f"libexec/metacodes/metacodes-lean-kernel{suffix}": kernel_bin,
            f"libexec/metacodes/metacodes-lean-kernel{suffix}.provenance.json": json.dumps({"binary_sha256": kernel_hash}) + "\n",
            f"libexec/metacodes/metacodes-lean-kernel{suffix}.build-receipt.json": '{"schema_version": 1}\n',
            "licenses/lean4-LICENSE": "Apache-2.0\n",
            "licenses/gmp-COPYINGv2": "GPL-2.0\n",
            "licenses/gmp-COPYINGv3": "GPL-3.0\n",
            "licenses/gmp-COPYING.LESSERv3": "LGPL-3.0\n",
            "licenses/libuv-LICENSE": "MIT\n",
            "licenses/libuv-LICENSE-extra": "BSD\n",
        })
    members.update(overrides or {})
    files = []
    for relative, content in members.items():
        payload = bundle.joinpath(*PurePosixPath(relative).parts)
        payload.parent.mkdir(parents=True, exist_ok=True)
        payload.write_bytes(content.encode("utf-8") if isinstance(content, str) else content)
        files.append({"path": relative, "sha256": sha256_file(payload)})
    manifest = {
        "schema_version": 1,
        "vendor": "metask",
        "name": "agentcore",
        "version": version,
        "source": {"commit": commit, "dirty": False},
        "target": {"id": target_id, "os": target_os, "architecture": architecture, "abi": abi, "zig_target": target_id},
        "contract": {"binary_abi_version": 1, "binary_abi_revision": revision},
        "shared_library": {"path": f"lib/{library}"},
        "files": files,
    }
    (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    return bundle


def _runner_fixture(root: Path, bundle: Path, optimize: str = "ReleaseSafe", executable: bytes | None = None) -> Path:
    target_os = load_bundle(bundle, "agentcore").target_os
    runner = root / "runner"
    for relative in runner_files(target_os):
        payload = runner.joinpath(*PurePosixPath(relative).parts)
        payload.parent.mkdir(parents=True, exist_ok=True)
        payload.write_bytes((executable or _program_fixture(target_os)) if relative.startswith("bin/") else b"license\n")
    write_runner_manifest(runner, bundle, optimize)
    return runner


def _cli_fixture(root: Path, target_os: str, target_id: str, version: str, channel: str, dirty: bool = False,
                 executable_bytes: bytes | None = None) -> Path:
    bundle = root / "cli-bundle"
    executable = bundle / "bin" / ("metacodes.exe" if target_os == "windows" else "metacodes")
    executable.parent.mkdir(parents=True)
    executable.write_bytes(_program_fixture(target_os) if executable_bytes is None else executable_bytes)
    manifest = {
        "schema_version": 2,
        "vendor": "metask",
        "name": "metacodes-cli",
        "release": {"version": version, "channel": channel, "tag": version if channel == "stable" else None},
        "source": {"commit": COMMIT, "dirty": dirty},
        "target": {"id": target_id, "os": target_os},
        "files": [{"path": f"bin/{executable.name}", "sha256": sha256_file(executable)}],
    }
    (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    return bundle


def _elf(sections: dict[str, bytes], elf_type: int = 2, byte_order: str = "<") -> bytes:
    """A 64-bit ELF holding exactly `sections` (plus the null
    section and .shstrtab), enough for elf_sections()."""
    names = list(sections) + [".shstrtab"]
    shstrtab = b"\0" + b"".join(name.encode() + b"\0" for name in names)
    offsets, cursor, body = [], 64, b""
    for name in names:
        content = shstrtab if name == ".shstrtab" else sections[name]
        offsets.append((cursor + len(body), len(content)))
        body += content
    shoff = 64 + len(body)
    headers = struct.pack(f"{byte_order}IIQQQQIIQQ", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    name_offset = 1
    for name, (offset, size) in zip(names, offsets):
        headers += struct.pack(f"{byte_order}IIQQQQIIQQ", name_offset, 3 if name == ".shstrtab" else 1, 0, 0, offset, size, 0, 0, 1, 0)
        name_offset += len(name) + 1
    ident = b"\x7fELF" + bytes([2, 1 if byte_order == "<" else 2, 1]) + bytes(9)
    header = ident + struct.pack(f"{byte_order}HHIQQQIHHHHHH", elf_type, 62, 1, 0, 0, shoff, 0, 64, 0, 0, 64, len(names) + 1, len(names))
    return header + body + headers


def _macho(filetype: int = 2, byte_order: str = "<", is_64: bool = True) -> bytes:
    return struct.pack(f"{byte_order}7I", 0xFEEDFACF if is_64 else 0xFEEDFACE,
                       0x0100000C if is_64 else 12, 0, filetype, 0, 0, 0) + (bytes(4) if is_64 else b"")


def _program_fixture(target_os: str, shared: bool = False) -> bytes:
    if target_os == "windows":
        return b"MZfixture"
    return _macho(filetype=6 if shared else 2) if target_os == "macos" else _elf({}, elf_type=3 if shared else 2)


def _build_id_note(build_id: bytes) -> bytes:
    return struct.pack("<III", 4, len(build_id), 3) + b"GNU\0" + build_id


def _debuglink(name: str, crc: int) -> bytes:
    encoded = name.encode() + b"\0"
    encoded += b"\0" * (-len(encoded) % 4)
    return encoded + struct.pack("<I", crc)


def _symbols_fixture(root: Path, target_os: str = "linux", channel: str = "pre", version: str = "0.2.0-dev+0123456789ab",
                     exe_id: bytes = b"\x11" * 20, debug_id: bytes = b"\x11" * 20, link_name: str = "metacodes.debug",
                     exe_dwarf: bool = False) -> tuple[Path, Path]:
    debug = _elf({".note.gnu.build-id": _build_id_note(debug_id), ".debug_info": b"dwarf"})
    exe_sections = {".note.gnu.build-id": _build_id_note(exe_id), ".gnu_debuglink": _debuglink(link_name, zlib.crc32(debug))}
    if exe_dwarf:
        exe_sections[".debug_info"] = b"dwarf"
    target_id = "x86_64-linux-gnu" if target_os == "linux" else "aarch64-macos"
    bundle = _cli_fixture(root, target_os, target_id, version, channel, executable_bytes=_elf(exe_sections))
    debug_file = root / "split" / "metacodes.debug"
    debug_file.parent.mkdir(parents=True)
    debug_file.write_bytes(debug)
    return bundle, debug_file


class ArchiveTests(unittest.TestCase):
    def test_tar_modes_follow_contents_at_new_paths_independently_of_host_modes(self) -> None:
        cases = {
            "new-tool": (_elf({}), 0o755),
            "script": (b"#!/bin/sh\nexit 0\n", 0o755),
            "static-library": (b"!<arch>\n", 0o644),
            "text": (b"release notes\n", 0o644),
            "empty": (b"", 0o644),
            "pe": (b"MZfixture", 0o644),
            "short-elf": (_elf({})[:17], 0o644),
            "short-macho": (_macho()[:15], 0o644),
            "invalid-elf-endian": (b"\x7fELF\x02\x00" + _elf({})[6:], 0o644),
        }
        for byte_order in ("<", ">"):
            endian = "little" if byte_order == "<" else "big"
            for elf_type in (1, 2, 3):
                cases[f"elf-{endian}-{elf_type}"] = (_elf({}, elf_type, byte_order), 0o644 if elf_type == 1 else 0o755)
            for is_64 in (False, True):
                for filetype in (1, 2, 6, 10):
                    cases[f"macho-{endian}-{is_64}-{filetype}"] = (
                        _macho(filetype, byte_order, is_64), 0o755 if filetype in (2, 6) else 0o644,
                    )
                thin = _macho()
                fat = struct.pack(f"{byte_order}II", 0xCAFEBABF if is_64 else 0xCAFEBABE, 1)
                fat += (struct.pack(f"{byte_order}IIQQII", 0x0100000C, 0, 40, len(thin), 0, 0) if is_64 else
                        struct.pack(f"{byte_order}IIIII", 0x0100000C, 0, 28, len(thin), 0))
                cases[f"fat-{endian}-{is_64}"] = (fat + thin, 0o755)
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _cli_fixture(root, "linux", "x86_64-linux-gnu", "0.2.0-dev+0123456789ab", "pre")
            manifest_path = bundle / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            for name, (content, _) in cases.items():
                path = bundle / "bin" / name
                path.write_bytes(content)
                manifest["files"].append({"path": f"bin/{name}", "sha256": sha256_file(path)})
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            archives = []
            coordinate = load_bundle(bundle, "cli").coordinate
            for host_mode in (0o644, 0o755):
                for path in bundle.rglob("*"):
                    if path.is_file():
                        path.chmod(host_mode)
                archive, _ = write_archive(bundle, root / str(host_mode), "cli", None)
                archives.append(archive.read_bytes())
                with tarfile.open(archive, "r:gz") as opened:
                    for name, (content, mode) in cases.items():
                        with self.subTest(name=name, host_mode=host_mode):
                            member = opened.getmember(f"{coordinate}/bin/{name}")
                            self.assertEqual(member.mode, mode)
                            self.assertEqual(opened.extractfile(member).read(), content)
            self.assertEqual(*archives)
            directory = tarfile.TarInfo(f"{coordinate}/bin")
            directory.type = tarfile.DIRTYPE
            directory.mode = 0o700
            self.assertEqual(sanitized_tar_info(directory).mode, 0o755)

    def test_sdk_runner_runtime_is_archived_with_hashes_and_executable_modes(self) -> None:
        for target_os, target in (("windows", "x86_64-windows-gnu"), ("linux", "x86_64-linux-gnu"), ("macos", "aarch64-macos")):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                suffix = ".exe" if target_os == "windows" else ""
                library = ("metask_agentcore.dll" if target_os == "windows" else
                           "libmetask_agentcore.dylib" if target_os == "macos" else "libmetask_agentcore.so")
                binaries = [
                    f"bin/metacodes-runner{suffix}",
                    f"vendor/tinykg/tinykg{suffix}",
                    f"vendor/tinykg/tinykgd{suffix}",
                    f"libexec/metacodes/metacodes-lean-kernel{suffix}",
                    f"lib/{library}",
                ]
                members = {name: _program_fixture(target_os, shared=name.startswith("lib/")) for name in binaries}
                members.update({
                    "vendor/tinykg/tinykg.provenance.json": "client receipt\n",
                    "vendor/tinykg/tinykgd.provenance.json": "daemon receipt\n",
                    "licenses/tinykg-LICENSE": "license\n",
                    f"libexec/metacodes/metacodes-lean-kernel{suffix}.provenance.json": json.dumps(
                        {"binary_sha256": hashlib.sha256(members[f"libexec/metacodes/metacodes-lean-kernel{suffix}"]).hexdigest()}
                    ) + "\n",
                    f"libexec/metacodes/metacodes-lean-kernel{suffix}.build-receipt.json": '{"schema_version": 1}\n',
                    "licenses/lean4-LICENSE": "Apache-2.0\n",
                    "licenses/gmp-COPYINGv2": "GPL-2.0\n",
                    "licenses/gmp-COPYINGv3": "GPL-3.0\n",
                    "licenses/gmp-COPYING.LESSERv3": "LGPL-3.0\n",
                    "licenses/libuv-LICENSE": "MIT\n",
                    "licenses/libuv-LICENSE-extra": "BSD\n",
                })
                if target_os in ("windows", "linux"):
                    binaries.append(f"bin/busybox{suffix}")
                    members[binaries[-1]] = _program_fixture(target_os)
                    members["licenses/busybox-LICENSE"] = "license\n"
                bundle = _sdk_fixture(root, target_os, target, overrides=members, include_lean_kernels=False)
                for name in binaries:
                    (bundle / name).chmod(0o644)
                for name in members.keys() - set(binaries):
                    (bundle / name).chmod(0o755)
                archive, _ = write_archive(bundle, root / "dist", "agentcore", None)
                coordinate = load_bundle(bundle, "agentcore").coordinate
                if target_os == "windows":
                    with zipfile.ZipFile(archive) as opened:
                        for name, content in members.items():
                            self.assertEqual(opened.read(f"{coordinate}/{name}"), content.encode() if isinstance(content, str) else content)
                else:
                    with tarfile.open(archive, "r:gz") as opened:
                        for name, content in members.items():
                            self.assertEqual(opened.extractfile(f"{coordinate}/{name}").read(), content.encode() if isinstance(content, str) else content)
                        for name in members:
                            self.assertEqual(opened.getmember(f"{coordinate}/{name}").mode, 0o755 if name in binaries else 0o644)
                runner = bundle / binaries[0]
                runner.write_bytes(b"tampered runner")
                with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                    write_archive(bundle, root / "other", "agentcore", None)
                runner.unlink()
                with self.assertRaisesRegex(ValueError, "not a regular file"):
                    write_archive(bundle, root / "other", "agentcore", None)

    def test_the_runner_archive_names_the_bundle_it_was_built_with(self) -> None:
        for target_os, target in (("windows", "x86_64-windows-msvc"), ("linux", "x86_64-linux-gnu"), ("macos", "aarch64-macos")):
            with self.subTest(target=target), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                bundle = _sdk_fixture(root, target_os, target)
                runner = _runner_fixture(root, bundle)
                archive, checksum = write_runner_archive(runner, bundle, root / "dist", None)
                version = "0.1.0-dev+0123456789ab"
                coordinate = f"agentcore-runner-{version}-{target}"
                self.assertEqual(archive.name, coordinate + (".zip" if target_os == "windows" else ".tar.gz"))
                self.assertEqual(checksum.read_text(encoding="ascii"), f"{sha256_file(archive)}  {archive.name}\n")
                executable = runner_executable(target_os)
                if target_os == "windows":
                    with zipfile.ZipFile(archive) as opened:
                        members = {name: opened.read(name) for name in opened.namelist()}
                else:
                    with tarfile.open(archive, "r:gz") as opened:
                        members = {member.name: opened.extractfile(member).read() for member in opened.getmembers()}
                        modes = {member.name: member.mode for member in opened.getmembers()}
                    self.assertEqual({name for name, mode in modes.items() if mode == 0o755}, {f"{coordinate}/{executable}"})
                    self.assertEqual(set(modes.values()), {0o755, 0o644})
                self.assertEqual(set(members), {f"{coordinate}/{name}" for name in (RUNNER_MANIFEST, *runner_files(target_os))})
                manifest = json.loads(members[f"{coordinate}/{RUNNER_MANIFEST}"])
                self.assertEqual((manifest["schema"], manifest["version"], manifest["target"]), (RUNNER_SCHEMA, version, target))
                self.assertEqual(manifest["source"], {"commit": COMMIT, "dirty": False})
                self.assertEqual(manifest["build"], {"optimize": "ReleaseSafe"})
                self.assertEqual(manifest["agentcore"], {
                    "version": version, "abi_revision": 26, "manifest_sha256": sha256_file(bundle / "manifest.json"),
                })
                self.assertEqual(
                    {item["path"]: item["sha256"] for item in manifest["files"]},
                    {name: hashlib.sha256(members[f"{coordinate}/{name}"]).hexdigest() for name in runner_files(target_os)},
                )
                again, _ = write_runner_archive(runner, bundle, root / "again", None)
                self.assertEqual(again.read_bytes(), archive.read_bytes())

    def test_a_runner_that_left_its_manifest_or_its_bundle_is_not_archived(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "linux", "x86_64-linux-gnu")
            runner = _runner_fixture(root, bundle)
            executable = runner / runner_executable("linux")
            built = executable.read_bytes()
            executable.write_bytes(built + b"tampered")
            with self.assertRaisesRegex(ValueError, "does not describe this runner"):
                write_runner_archive(runner, bundle, root / "dist", None)
            executable.write_bytes(built)
            other = _sdk_fixture(root / "other", "linux", "x86_64-linux-gnu", overrides={"bin/rg": "another build"})
            with self.assertRaisesRegex(ValueError, "does not describe this runner"):
                write_runner_archive(runner, other, root / "dist", None)
            with self.assertRaisesRegex(ValueError, "must not be inside"):
                write_runner_archive(runner, bundle, runner / "dist", None)
            executable.unlink()
            with self.assertRaisesRegex(ValueError, "not a regular file"):
                write_runner_archive(runner, bundle, root / "dist", None)
            (runner / RUNNER_MANIFEST).unlink()
            with self.assertRaisesRegex(ValueError, "invalid runner-manifest.json"):
                write_runner_archive(runner, bundle, root / "dist", None)
            self.assertFalse((root / "dist").exists())

    def test_a_stable_runner_follows_the_sdk_channel_gate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "linux", "x86_64-linux-gnu", version="0.13.0")
            runner = _runner_fixture(root, bundle)
            with self.assertRaisesRegex(ValueError, "archives only at its tag"):
                write_runner_archive(runner, bundle, root / "dist", GitFacts(head_tag="0.10.0", head_commit=COMMIT, agentcore_tag="agentcore-v0.13.0"))
            facts = GitFacts(head_tag="agentcore-v0.13.0", head_commit=COMMIT, agentcore_tag="agentcore-v0.13.0")
            archive, _ = write_runner_archive(runner, bundle, root / "dist", facts)
            self.assertEqual(archive.name, "agentcore-runner-0.13.0-x86_64-linux-gnu.tar.gz")

    def test_symbols_archive_holds_the_linked_debug_file_reproducibly(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle, debug_file = _symbols_fixture(root)
            first, checksum = write_symbols_archive(bundle, debug_file, root / "one", None)
            second, _ = write_symbols_archive(bundle, debug_file, root / "two", None)
            self.assertEqual(first.name, "metacodes-0.2.0-dev+0123456789ab-x86_64-linux-gnu-debug.tar.gz")
            self.assertEqual(first.read_bytes(), second.read_bytes())
            self.assertEqual(checksum.read_text(encoding="ascii"), f"{sha256_file(first)}  {first.name}\n")
            self.assertEqual(sorted(path.name for path in (root / "one").iterdir()), sorted([first.name, checksum.name]))
            with tarfile.open(first, "r:gz") as opened:
                self.assertEqual(opened.getnames(), ["metacodes-0.2.0-dev+0123456789ab-x86_64-linux-gnu-debug/bin/metacodes.debug"])
                member = opened.getmembers()[0]
                self.assertEqual(member.mode, 0o644)
                self.assertEqual((member.uid, member.gid, member.uname, member.gname, member.mtime), (0, 0, "", "", 0))
                self.assertEqual(opened.extractfile(member).read(), debug_file.read_bytes())
            # The CLI archive of the same unit is untouched by the symbols.
            cli, _ = write_archive(bundle, root / "one", "cli", None)
            with tarfile.open(cli, "r:gz") as opened:
                self.assertFalse(any(name.endswith(".debug") for name in opened.getnames()))

    def test_symbols_archive_requires_debug_file(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle, debug_file = _symbols_fixture(root)
            debug_file.unlink()
            with self.assertRaises(OSError):
                write_symbols_archive(bundle, debug_file, root / "out", None)

    def test_symbols_archive_refuses_a_debug_file_the_executable_does_not_name(self) -> None:
        cases = (
            ({"debug_id": b"\x22" * 20}, "build ID mismatch"),
            ({"link_name": "other.debug"}, "links to 'other.debug'"),
            ({"exe_dwarf": True}, "still carries DWARF"),
            ({"target_os": "macos"}, "Linux units only"),
        )
        for overrides, message in cases:
            with self.subTest(**{key: str(value) for key, value in overrides.items()}), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                bundle, debug_file = _symbols_fixture(root, **overrides)
                with self.assertRaisesRegex(ValueError, re.escape(message)):
                    write_symbols_archive(bundle, debug_file, root / "out", None)
                self.assertFalse((root / "out").exists() and any((root / "out").iterdir()))
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle, debug_file = _symbols_fixture(root)
            debug_file.write_bytes(debug_file.read_bytes() + b"\0")  # not the file the link names
            with self.assertRaisesRegex(ValueError, "CRC-32"):
                write_symbols_archive(bundle, debug_file, root / "out", None)

    def test_stable_symbols_follow_the_cli_channel_gate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle, debug_file = _symbols_fixture(root, channel="stable", version="0.2.0")
            with self.assertRaisesRegex(ValueError, "tagged 0.2.0"):
                write_symbols_archive(bundle, debug_file, root / "out", GitFacts(head_tag=None))
            archive, _ = write_symbols_archive(bundle, debug_file, root / "out", GitFacts(head_tag="0.2.0"))
            self.assertEqual(archive.name, "metacodes-0.2.0-x86_64-linux-gnu-debug.tar.gz")

    def test_sdk_windows_zip_has_coordinate_root_and_refuses_overwrite(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "windows", "x86_64-windows-msvc")
            stale = bundle / "sdk" / "old-agentcore.zig"
            stale.parent.mkdir()
            stale.write_text("// ignored local residue\n", encoding="utf-8")
            archive, checksum = write_archive(bundle, root / "out", "agentcore", None)
            self.assertEqual(archive.suffix, ".zip")
            with zipfile.ZipFile(archive) as opened:
                self.assertIn("metask-agentcore-0.1.0-dev+0123456789ab-x86_64-windows-msvc/manifest.json", opened.namelist())
                self.assertTrue(all(info.date_time == ZIP_EPOCH for info in opened.infolist()))
                self.assertFalse(any(name.endswith("sdk/old-agentcore.zig") for name in opened.namelist()))
            self.assertTrue(checksum.read_text(encoding="ascii").startswith(sha256_file(archive)))
            # Re-running over the unchanged bundle is a no-op that proves the
            # bytes reproduce; a changed bundle may not replace the archive.
            self.assertEqual(write_archive(bundle, root / "out", "agentcore", None), (archive, checksum))
            payload = bundle / "lib" / "metask_agentcore.dll"
            payload.write_text("/* changed */\n", encoding="utf-8")
            manifest_path = bundle / "manifest.json"
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            next(entry for entry in manifest["files"] if entry["path"] == "lib/metask_agentcore.dll")["sha256"] = sha256_file(payload)
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(FileExistsError, "different bytes"):
                write_archive(bundle, root / "out", "agentcore", None)

    def test_cli_tar_gz_is_reproducible_and_named_after_the_release(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _cli_fixture(root, "linux", "x86_64-linux-gnu", "0.2.0-dev+0123456789ab", "pre")
            executable = bundle / "bin" / "metacodes"
            executable.chmod(0o644)
            first, _ = write_archive(bundle, root / "one", "cli", None)
            executable.chmod(0o755)
            second, _ = write_archive(bundle, root / "two", "cli", None)
            self.assertEqual(first.name, "metacodes-0.2.0-dev+0123456789ab-x86_64-linux-gnu.tar.gz")
            self.assertEqual(first.read_bytes(), second.read_bytes())
            with tarfile.open(first, "r:gz") as opened:
                self.assertIn("metacodes-0.2.0-dev+0123456789ab-x86_64-linux-gnu/bin/metacodes", opened.getnames())
                self.assertEqual(opened.getmember("metacodes-0.2.0-dev+0123456789ab-x86_64-linux-gnu/bin/metacodes").mode, 0o755)
                for member in opened.getmembers():
                    self.assertEqual((member.uid, member.gid, member.uname, member.gname, member.mtime), (0, 0, "", "", 0))

    def test_cli_tar_xz_beside_the_tar_gz_holds_the_same_members_reproducibly(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for target_os, target in (("linux", "x86_64-linux-gnu"), ("macos", "aarch64-macos")):
                with self.subTest(target=target):
                    bundle = _cli_fixture(root / target, target_os, target, "0.2.0-dev+0123456789ab", "pre")
                    gz, gz_sidecar = write_archive(bundle, root / target / "one", "cli", None)
                    xz = gz.with_name(f"metacodes-0.2.0-dev+0123456789ab-{target}.tar.xz")
                    xz_sidecar = xz.with_name(xz.name + ".sha256")
                    self.assertEqual(sorted(path.name for path in gz.parent.iterdir()), sorted([gz.name, gz_sidecar.name, xz.name, xz_sidecar.name]))
                    self.assertEqual(xz_sidecar.read_text(encoding="ascii"), f"{sha256_file(xz)}  {xz.name}\n")
                    self.assertEqual(xz.read_bytes()[:6], b"\xfd7zXZ\x00")
                    write_archive(bundle, root / target / "two", "cli", None)
                    self.assertEqual(xz.read_bytes(), (root / target / "two" / xz.name).read_bytes())

                    def members(path: Path, mode: str) -> list:
                        with tarfile.open(path, mode) as opened:
                            return [(member.name, member.type, member.mode, member.uid, member.mtime,
                                     opened.extractfile(member).read() if member.isfile() else None) for member in opened.getmembers()]

                    self.assertEqual(members(gz, "r:gz"), members(xz, "r:xz"))
                    self.assertEqual(write_archive(bundle, root / target / "one", "cli", None), (gz, gz_sidecar))
                    xz.write_bytes(b"other bytes")
                    with self.assertRaisesRegex(FileExistsError, "different bytes"):
                        write_archive(bundle, root / target / "one", "cli", None)
            windows = _cli_fixture(root / "windows", "windows", "x86_64-windows-gnu", "0.2.0-dev+0123456789ab", "pre")
            archive, sidecar = write_archive(windows, root / "windows" / "out", "cli", None)
            self.assertEqual(sorted(path.name for path in archive.parent.iterdir()), sorted([archive.name, sidecar.name]))
            sdk = _sdk_fixture(root / "sdk", "linux", "x86_64-linux-gnu")
            archive, sidecar = write_archive(sdk, root / "sdk" / "out", "agentcore", None)
            self.assertEqual(sorted(path.name for path in archive.parent.iterdir()), sorted([archive.name, sidecar.name]))

    def test_stable_cli_requires_clean_tree_and_head_tag(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _cli_fixture(root, "macos", "aarch64-macos", "0.2.0", "stable")
            with self.assertRaisesRegex(ValueError, "require a clean source tree tagged 0.2.0"):
                write_archive(bundle, root / "out", "cli", GitFacts(head_tag=None))
            with self.assertRaisesRegex(ValueError, "tagged 0.2.0"):
                write_archive(bundle, root / "out", "cli", GitFacts(head_tag="0.1.0"))
            archive, _ = write_archive(bundle, root / "out", "cli", GitFacts(head_tag="0.2.0"))
            self.assertEqual(archive.name, "metacodes-0.2.0-aarch64-macos.tar.gz")
            dirty = _cli_fixture(root / "dirty", "macos", "aarch64-macos", "0.2.0", "stable", dirty=True)
            with self.assertRaisesRegex(ValueError, "dirty=True"):
                write_archive(dirty, root / "out-dirty", "cli", GitFacts(head_tag="0.2.0"))

    def test_stable_sdk_archives_only_at_its_own_tag(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "linux", "x86_64-linux-gnu", version="0.13.0")
            for facts, message in (
                (None, "clean source tree"),
                (GitFacts(head_tag="agentcore-v0.13.0", head_commit="f" * 40, agentcore_tag="agentcore-v0.13.0"), "clean source tree"),
                (GitFacts(head_tag=None, head_commit=COMMIT, agentcore_tag="agentcore-v0.13.0"), "only at its tag"),
                (GitFacts(head_tag="agentcore-v0.13.0", head_commit=COMMIT, agentcore_tag=None), "released version"),
                (GitFacts(head_tag="0.10.0", head_commit=COMMIT, agentcore_tag="agentcore-v0.13.0"), "only at its tag"),
            ):
                with self.assertRaisesRegex(ValueError, message):
                    write_archive(bundle, root / "out", "agentcore", facts)
            archive, _ = write_archive(bundle, root / "out", "agentcore", GitFacts(head_tag="agentcore-v0.13.0", head_commit=COMMIT, agentcore_tag="agentcore-v0.13.0"))
            self.assertEqual(archive.name, "metask-agentcore-0.13.0-x86_64-linux-gnu.tar.gz")

    def test_a_development_sdk_refuses_an_agentcore_release_tag(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "linux", "x86_64-linux-gnu")
            with self.assertRaisesRegex(ValueError, "development version"):
                write_archive(bundle, root / "out", "agentcore", GitFacts(head_tag="agentcore-v0.13.0"))
            write_archive(bundle, root / "out", "agentcore", GitFacts(head_tag="0.10.0"))
            write_archive(bundle, root / "out2", "agentcore", GitFacts(head_tag=None))

    def test_rejects_payload_hash_mismatch_and_wrong_identity(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            bundle = _sdk_fixture(root, "linux", "x86_64-linux-gnu")
            (bundle / "include" / "metask" / "agentcore.h").write_text("changed", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                write_archive(bundle, root / "out", "agentcore", None)
            cli = _cli_fixture(root, "linux", "x86_64-linux-gnu", "0.2.0-dev+0123456789ab", "pre")
            with self.assertRaisesRegex(ValueError, "not metask AgentCore"):
                write_archive(cli, root / "out", "agentcore", None)
            with self.assertRaisesRegex(ValueError, "must not be inside"):
                write_archive(cli, cli / "archives", "cli", None)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundle_root", nargs="?", type=Path)
    parser.add_argument("output_dir", nargs="?", type=Path)
    parser.add_argument("--kind", choices=KINDS + ("symbols", "lean-kernel"), default="cli")
    parser.add_argument("--debug-file", type=Path, help="--kind symbols: the unit's split symbol file (metacodes.debug)")
    parser.add_argument("--version", help="--kind lean-kernel: release version coordinate")
    parser.add_argument("--resolve-version", action="store_true", help="--kind lean-kernel: compute version coordinate from build.zig.zon and git HEAD")
    parser.add_argument("--target-id", help="--kind lean-kernel: target id (e.g. aarch64-macos, x86_64-linux-gnu)")
    parser.add_argument("--os", dest="target_os", choices=("linux", "macos", "windows"), help="--kind lean-kernel: target OS")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1], help="repository the channel gate asks git about")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(ArchiveTests)
        return 0 if unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful() else 1
    if args.bundle_root is None or args.output_dir is None:
        parser.error("bundle_root and output_dir are required")
    if (args.kind == "symbols") != (args.debug_file is not None):
        parser.error("--debug-file goes with --kind symbols, and only with it")
    if args.kind == "lean-kernel":
        if bool(args.version) == args.resolve_version or not args.target_id or not args.target_os:
            parser.error("--kind lean-kernel requires exactly one of --version or --resolve-version, plus --target-id and --os")
        try:
            version = args.version
            if args.resolve_version:
                sys.path.insert(0, str(Path(__file__).resolve().parent))
                import release_version
                version = release_version.resolve_version(args.repo_root.resolve())
            archive, checksum = write_lean_kernel_archive(
                args.bundle_root.resolve(),
                args.output_dir.resolve(),
                version,
                args.target_id,
                args.target_os,
                args.repo_root.resolve(),
            )
        except (FileExistsError, OSError, ValueError) as error:
            print(f"release archive: {error}", file=sys.stderr)
            return 1
        print(archive)
        print(checksum)
        if archive.name.endswith(".tar.gz"):
            xz = archive.with_name(archive.name[: -len(".tar.gz")] + ".tar.xz")
            print(xz)
            print(xz.with_name(f"{xz.name}.sha256"))
        return 0
    try:
        bundle = load_bundle(args.bundle_root.resolve(), "cli" if args.kind == "symbols" else args.kind)
        git_facts = collect_git_facts(args.repo_root, bundle.version if args.kind == "agentcore" and bundle.channel == "stable" else None)
        if args.kind == "symbols":
            archive, checksum = write_symbols_archive(args.bundle_root.resolve(), args.debug_file.resolve(), args.output_dir.resolve(), git_facts)
        else:
            archive, checksum = write_archive(args.bundle_root.resolve(), args.output_dir.resolve(), args.kind, git_facts)
    except (FileExistsError, OSError, ValueError) as error:
        print(f"release archive: {error}", file=sys.stderr)
        return 1
    print(archive)
    print(checksum)
    if args.kind == "cli" and archive.name.endswith(".tar.gz"):
        xz = archive.with_name(archive.name[: -len(".tar.gz")] + ".tar.xz")
        print(xz)
        print(xz.with_name(f"{xz.name}.sha256"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
