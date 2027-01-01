#!/usr/bin/env python3
"""AgentCore's own release: choose and finalize its version, package its
language SDKs, and refuse a release whose deliverables are not one consistent
AgentCore, or a main-project release that carries any of them.

Design: doc/RELEASE_AUTOMATION_DESIGN.md §2a. The AgentCore cut
(`release_cut.py --agentcore`) calls `plan_cut` and `apply_cut`, its reopen
`apply_reopen`, and the fast path (`release_fast_path.py`) `apply_cut` /
`apply_reopen` again to regenerate the same bytes from the base. `release.yml`
drives the subcommands:

  package-languages       wheel and Node package from a built bundle
  fetch-published-sums    every published release's SHA256SUMS
  verify-dist             the door: nothing is drafted unless this passes
  check-runner            doctor of the separate runner archive's runner, put in
                          place of the one a copy of the bundle carries

`agentcore-dev.yml` and AgentCore's consumers use the locked-bundle commands
(§2b): `lock` prints the lock entry of an archive or a published bundle, and
`fetch-bundle` downloads the bundle a lock entry pins, verifies it and unpacks it.
`check_version_state.py` calls `state_findings` on every PR; `release-check`
refuses a tree whose inputs moved past the ledger entry of a release, before
`release-tag.yml` tags it and on every open AgentCore release PR merged with a
new `main` (`agentcore-release-base.yml`); `rehearse` builds and
checks a formal release of the current tree in a scratch worktree, tagged locally
and never pushed. Python 3.9, stdlib only; every external command is an argv list.
Tests: scripts/tests/test_agentcore_release.py.
"""
from __future__ import annotations

import argparse
import functools
import hashlib
import http.server
import json
import os
import posixpath
import re
import shutil
import socketserver
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Callable, Dict, Iterable, List, Optional, Sequence, Set, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract as contract  # noqa: E402  (same directory, stdlib only)
import kernel_pins  # noqa: E402
import npm_publish  # noqa: E402
import release_archive  # noqa: E402
import release_common as common  # noqa: E402
import verify_install_prefix  # noqa: E402
import verify_release_bundle  # noqa: E402
from release_common import CutError  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
# What AgentCore is built from. `src/` whole, on purpose: the library's module root
# is `src/lib.zig`, which reaches nearly every file, and Zig's lazy analysis decides
# what is compiled only during a build. Claiming less could keep a version over
# changed code; claiming more costs a patch version. The rest is the build graph,
# the packaging, and what the bundle ships beside the library.
INPUT_FILES = {
    "LICENSE",
    "build.zig",
    "build.zig.zon",
    "scripts/agentcore_binary.zig",
    "scripts/agentcore_manifest.zig",
    "scripts/agentcore_symbol_gate.zig",
    "scripts/build-lean-kernel.sh",
    "scripts/check_kernel_self_contained.py",
    "scripts/kernel_pins.py",
    "scripts/manifest_common.zig",
    "scripts/package_agentcore.py",
    "scripts/release_archive.py",
    "scripts/repack_agentcore_macos_archive.sh",
    "scripts/stage_quickjs_sources.py",
    "scripts/stage_ripgrep_binary.py",
    "scripts/stage_tinykg_binary.py",
    "scripts/stage_busybox_binary.py",
    "tests/agentcore_artifact_consumer/manifest_contract.zig",
}
INPUT_PREFIXES = ("build/", "src/", "packages/", "lib/", "sdk/", "control-plane/lean/", "vendor/ripgrep/", "vendor/quickjs/", "vendor/tinykg/", "vendor/busybox/", "vendor/lean-runtime/", "deps/")
LEAN_RUNTIME_LICENSES = (
    "licenses/lean4-LICENSE",
    "licenses/gmp-COPYINGv2",
    "licenses/gmp-COPYINGv3",
    "licenses/gmp-COPYING.LESSERv3",
    "licenses/libuv-LICENSE",
    "licenses/libuv-LICENSE-extra",
)


def lean_kernel_files(target_os: str) -> Tuple[str, ...]:
    suffix = ".exe" if target_os == "windows" else ""
    return (
        f"libexec/metacodes/metacodes-lean-kernel{suffix}",
        f"libexec/metacodes/metacodes-lean-kernel{suffix}.provenance.json",
        f"libexec/metacodes/metacodes-lean-kernel{suffix}.build-receipt.json",
        *LEAN_RUNTIME_LICENSES,
    )
# What moves on every release without changing what AgentCore is: its own version
# records, documents that ship nowhere, the package tests, and the main project's
# version mirror, which the library compiles but no ABI call reports.
NOT_INPUTS = {contract.SDK_VERSION, contract.SDK_CHANGELOG, contract.LEDGER, "sdk/README.md", common.VERSION_ZIG}
NOT_INPUT_PREFIXES = ("sdk/python/tests/", "sdk/node/test/", f"{contract.SDK_FRAGMENTS_DIR}/")
# Files that are inputs apart from their version line, which is blanked before
# hashing: the same package with a new number is the same AgentCore.
VERSION_LINES = {
    contract.PY_PROJECT: contract.PY_PROJECT_VERSION_RE,
    contract.PY_INIT: contract.PY_INIT_VERSION_RE,
    contract.NODE_PACKAGE: contract.NODE_VERSION_RE,
    common.ZON: common.ZON_VERSION_RE,
}
MIGRATION_HEADING = "### Migration"
RUNNER_OPTIMIZE = "ReleaseSafe"
PRODUCTS = ("agentcore", "metacodes")

CHECKSUM_SUFFIX = ".sha256"
BASE_ARCHIVE_PREFIX = "metacodes_base-"
BASE_PACKAGE_ROOT = "packages/base"
BASE_ROOT_LICENSE = "LICENSE"
BASE_VENDOR_HL = "vendor/highlight-zig"
BASE_CONSUMER_DIR = "tests/base_package_consumer"
BASE_EXCLUDED_PREFIXES = ("packages/base/src/code/",)
BASE_HL_ROOT = "lib/highlight-zig"
BASE_HL_EXCLUDED = {"lib/highlight-zig/.gitignore"}
BASE_HL_DEP_RE = re.compile(r'(\.hl\s*=\s*\.\{\s*\.path\s*=\s*")\.\./\.\./lib/highlight-zig("\s*,?\s*\})')
BASE_PATHS_BLOCK_RE = re.compile(r'(\.paths\s*=\s*\.\{)(.*?)(\},)', re.DOTALL)
BASE_CONSUMER_DEP_RE = re.compile(r'\.metacodes_base\s*=\s*\.\{\s*\.path\s*=\s*"[^"]+"\s*,?\s*\},')
ZON_PATH_DEP_RE = re.compile(r'\.path\s*=\s*"([^"]+)"')


# ---------------------------------------------------------------- inputs


def tracked_files(root: Path) -> Set[str]:
    proc = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=False)
    if proc.returncode != 0:
        raise CutError(f"cannot list the tracked files of {root}: {proc.stderr.decode('utf-8', 'replace').strip()}")
    return {name for name in proc.stdout.decode("utf-8").split("\0") if name}


def input_paths(root: Path) -> List[str]:
    selected = []
    for rel in tracked_files(root):
        if rel in NOT_INPUTS or rel.startswith(NOT_INPUT_PREFIXES):
            continue
        if rel in INPUT_FILES or rel.startswith(INPUT_PREFIXES):
            selected.append(rel)
    return sorted(selected)


def input_digest(root: Path) -> str:
    """A digest of what AgentCore is built from. Tracked content only, so a build
    output never moves it, and line endings normalized, so a Windows checkout
    agrees with the POSIX one that cut the release."""
    digest = hashlib.sha256()
    for rel in input_paths(root):
        data = (root / rel).read_bytes()
        if b"\0" not in data:
            data = data.replace(b"\r\n", b"\n")
        pattern = VERSION_LINES.get(rel)
        if pattern is not None:
            data = pattern.sub(lambda m: m.group(1) + "<version>" + m.group(3), data.decode("utf-8")).encode("utf-8")
        digest.update(rel.encode("utf-8") + b"\0" + hashlib.sha256(data).digest())
    return digest.hexdigest()


# ---------------------------------------------------------------- the cut


@dataclass(frozen=True)
class CutPlan:
    version: str
    abi_revision: int
    level: str
    reason: str


def changed_abi(ledger: contract.Ledger, revision: int) -> bool:
    latest = ledger.latest
    return latest is not None and latest.abi_revision != revision


def plan_cut(root: Path, level_arg: str = "auto", force: bool = False, messages: Optional[Callable[[str], Sequence[str]]] = None) -> CutPlan:
    """Select the version. `messages(tag)` returns the commits touching the
    inputs since the tag that built the latest release; the level comes from them
    as it does for the main project, and a change no commit type explains is still
    a patch, because new bytes may never reuse an old version."""
    ledger = contract.load_ledger(root)
    revision = contract.abi_revision(root)
    floor_text = contract.sdk_version(root)
    if not contract.is_dev(floor_text):
        raise CutError(f"{contract.SDK_VERSION} carries {floor_text} without -dev: a release is mid-flight, reopen first")
    floor = contract.parse(floor_text)
    latest = ledger.latest
    if latest is None:
        if level_arg != "auto" and not force:
            raise CutError(f"no AgentCore release yet: the first one is the {floor_text} floor; --agentcore-level needs --force-level")
        return CutPlan(common.fmt(floor), revision, "first", "first formal release, at the -dev floor")
    if input_digest(root) == latest.input_digest:
        raise CutError(f"AgentCore is unchanged since {latest.version}; there is nothing to release")
    derived, _ = common.derive_level(list(messages(latest.tag)) if messages else [])
    if common.LEVELS.index(derived) < common.LEVELS.index("patch"):
        derived = "patch"
    if changed_abi(ledger, revision) and common.LEVELS.index(derived) < common.LEVELS.index("minor"):
        derived = "minor"
    level = derived if level_arg == "auto" else level_arg
    if level_arg != "auto" and not force and common.LEVELS.index(level_arg) < common.LEVELS.index(derived):
        raise CutError(f"--level {level_arg} is below the derived level {derived}; add --force-level to override")
    version = common.fmt(max(common.bump(contract.parse(latest.version), level), floor))
    return CutPlan(version, revision, level, f"inputs changed since {latest.version}")


def apply_cut(root: Path, version: str, date: str) -> List[str]:
    """Finalize AgentCore in a checkout that carries `-dev`: the packages, the
    ledger and its changelog. Refuses every version the rules forbid, so a
    hand-made bump cannot regenerate through the fast path."""
    if not contract.BARE_RE.match(version):
        raise CutError(f"a formal AgentCore release needs a final X.Y.Z, not {version!r}")
    floor_text = contract.sdk_version(root)
    if not contract.is_dev(floor_text):
        raise CutError(f"{contract.SDK_VERSION} carries {floor_text} without -dev: a release is mid-flight, reopen first")
    ledger = contract.load_ledger(root)
    revision = contract.abi_revision(root)
    digest = input_digest(root)
    latest = ledger.latest
    if latest is not None and digest == latest.input_digest:
        raise CutError(f"AgentCore is unchanged since {latest.version}; there is nothing to release")
    if ledger.by_version(version) is not None:
        raise CutError(f"AgentCore {version} is already released with other inputs; a changed AgentCore needs a new version")
    if contract.parse(version) < contract.parse(floor_text):
        raise CutError(f"AgentCore {version} is below the {floor_text} floor")
    release = contract.Release(version, contract.abi_version(root), revision, digest, contract.release_tag(version))
    updated = ledger.appended(release)
    fragments, consumed = common.collect_fragments(root, contract.SDK_FRAGMENTS_DIR, contract.SDK_SUBSECTIONS)
    text, section = common.fold_fragments(
        common.read(root, contract.SDK_CHANGELOG),
        version,
        date,
        fragments,
        contract.SDK_CHANGELOG,
        contract.SDK_SUBSECTIONS,
        contract.SDK_FRAGMENTS_DIR,
    )
    if changed_abi(ledger, revision) and not has_migration(section):
        raise CutError(
            f"{contract.SDK_CHANGELOG}: AgentCore {version} moves the ABI revision "
            f"({latest.abi_revision} -> {revision}), so {contract.SDK_FRAGMENTS_DIR}/ needs a "
            f"*.migration.md fragment telling Hosts what to change"
        )
    common.write(root, contract.SDK_CHANGELOG, text)
    common.remove_fragments(root, consumed)
    contract.set_sdk_version(root, version)
    common.write(root, contract.LEDGER, contract.dump_ledger(updated))
    return consumed


def has_migration(section: str) -> bool:
    lines = section.splitlines()
    if MIGRATION_HEADING not in lines:
        return False
    start = lines.index(MIGRATION_HEADING) + 1
    end = next((i for i in range(start, len(lines)) if lines[i].startswith("#")), len(lines))
    return any(line.startswith("- ") for line in lines[start:end])


def reopen_target(root: Path, level: str = "patch") -> str:
    """The next `-dev` above the latest release (`sdk/VERSION` itself on a tree
    with no release, which the state gate would have refused anyway)."""
    latest = contract.load_ledger(root).latest
    if latest is None:
        raise CutError(f"{contract.LEDGER} has no AgentCore release to reopen after")
    return common.fmt(common.bump(contract.parse(latest.version), level)) + "-dev"


def apply_reopen(root: Path, target: str) -> None:
    if contract.is_dev(contract.sdk_version(root)):
        raise CutError(f"{contract.SDK_VERSION} already carries -dev; nothing to reopen")
    if target not in (reopen_target(root, "patch"), reopen_target(root, "minor")):
        raise CutError(f"AgentCore reopens at {reopen_target(root, 'patch')} or {reopen_target(root, 'minor')}, not {target}")
    contract.set_sdk_version(root, target)
    common.write(root, contract.SDK_CHANGELOG, common.ensure_unreleased(common.read(root, contract.SDK_CHANGELOG), contract.SDK_CHANGELOG))


# ---------------------------------------------------------------- the state gate


def ledger_at(root: Path, rev: str) -> Optional[contract.Ledger]:
    proc = subprocess.run(["git", "-C", str(root), "show", f"{rev}:{contract.LEDGER}"], capture_output=True, check=False)
    if proc.returncode != 0:
        return None  # a tag older than the ledger
    return contract.parse_ledger(proc.stdout.decode("utf-8"))


def state_findings(root: Path, last_tags: Sequence[str]) -> List[str]:
    """The AgentCore half of the version state, on every PR: the same facts a
    release needs, checked long before one is cut. The ABI revision is read, not
    pinned, so a bump on `main` is legal until the cut records it. The ledger at
    each of `last_tags` must be a prefix of this one."""
    try:
        ledger = contract.load_ledger(root)
        version = contract.sdk_version(root)
        contract.abi_revision(root)
        findings = contract.package_version_findings(root)
    except CutError as exc:
        return [str(exc)]
    if contract.is_dev(version):
        latest = ledger.latest
        if latest is not None and contract.parse(version) <= contract.parse(latest.version):
            findings.append(f"{contract.SDK_VERSION} {version} is not above the released AgentCore {latest.version}")
    else:
        findings.extend(release_state_findings(root, ledger, version))
    for tag in last_tags:
        try:
            older = ledger_at(root, tag)
        except CutError as exc:
            older = None
            findings.append(f"at tag {tag}: {exc}")
        if older is not None:
            rewritten = contract.is_prefix_of(older, ledger)
            if rewritten:
                findings.append(f"{rewritten} (since tag {tag}); released entries are immutable")
    return findings


def release_state_findings(root: Path, ledger: contract.Ledger, version: str) -> List[str]:
    entry = ledger.by_version(version)
    if entry is None:
        return [f"{contract.LEDGER} has no AgentCore {version}, which {contract.SDK_VERSION} says this release is"]
    findings = []
    revision = contract.abi_revision(root)
    if entry.abi_revision != revision:
        findings.append(f"{contract.LEDGER} maps AgentCore {entry.version} to ABI revision {entry.abi_revision}, but {contract.ABI_AUTHORITY} says {revision}")
    if input_digest(root) != entry.input_digest:
        findings.append(f"the AgentCore inputs differ from what {contract.LEDGER} records for {entry.version}: a changed AgentCore needs a new version")
    return findings


def tag_findings(root: Path, version: str) -> List[str]:
    try:
        declared = contract.sdk_version(root)
        ledger = contract.load_ledger(root)
    except CutError as exc:
        return [str(exc)]
    if declared != version:
        return [f"{contract.SDK_VERSION} says {declared}, not the released {version}"]
    return release_state_findings(root, ledger, version)


# ---------------------------------------------------------------- language packages


def probe_library_abi(library: Path) -> Tuple[int, int]:
    """(abi_version, abi_revision) a shared library itself reports."""
    import ctypes

    handle = ctypes.CDLL(str(library))
    entry = handle.metask_agentcore_get_api
    entry.restype = ctypes.c_void_p
    entry.argtypes = [ctypes.c_uint32]
    api = entry(1)
    if not api:
        raise CutError(f"{library.name} refused ABI v1")
    words = (ctypes.c_uint32 * 3).from_address(api)
    return int(words[1]), int(words[2])


def host_runs(target: dict) -> bool:
    """Whether this interpreter can load a library built for `target`."""
    import platform

    machine = {"amd64": "x86_64", "arm64": "aarch64"}.get(platform.machine().lower(), platform.machine().lower())
    system = {"darwin": "macos"}.get(platform.system().lower(), platform.system().lower())
    return target.get("architecture") == machine and target.get("os") == system


def verify_package_inputs(
    bundle_root: Path,
    root: Path = ROOT,
    formal: bool = False,
    probe: Callable[[Path], Tuple[int, int]] = probe_library_abi,
    head: Optional[str] = None,
) -> dict:
    """Refuse to put this bundle's library under this checkout's package metadata
    unless both are one AgentCore release. Returns the manifest.

    The file digests, the bundle's own consistency, the version and ABI against
    the checkout, then the source: a development bundle must come from this very
    commit, and a release from a tree the ledger records for its version. Where
    this host can load the library, the library itself must report the revision."""
    bundle = release_archive.load_bundle(bundle_root, "agentcore")
    manifest = bundle.manifest
    contract.check_bundle_contents(manifest, lambda rel: bundle_root.joinpath(*PurePosixPath(rel).parts).read_bytes())
    if formal and bundle.channel != "stable":
        raise CutError(f"development version {bundle.version} cannot go into a formal release package")
    findings = contract.correspondence_findings(manifest, root)
    if bundle.channel == "stable":
        entry = contract.load_ledger(root).by_version(bundle.version)
        if entry is None:
            findings.append(f"{contract.LEDGER} has no AgentCore {bundle.version}")
        else:
            if entry.abi_revision != manifest["contract"]["binary_abi_revision"]:
                findings.append(f"{contract.LEDGER} maps AgentCore {bundle.version} to ABI revision {entry.abi_revision}, the bundle says {manifest['contract']['binary_abi_revision']}")
            if entry.input_digest != input_digest(root):
                findings.append(f"this checkout is not the source of AgentCore {bundle.version}: its inputs differ from {contract.LEDGER}")
    else:
        current = head if head is not None else git_head(root)
        if manifest["source"]["commit"] != current:
            findings.append(f"the bundle was built from {manifest['source']['commit']}, but this checkout is {current}")
    if findings:
        raise CutError("; ".join(findings))
    library = bundle_root.joinpath(*PurePosixPath(manifest["shared_library"]["path"]).parts)
    if host_runs(manifest["target"]) or probe is not probe_library_abi:
        version, revision = probe(library)
        expected = (manifest["contract"]["binary_abi_version"], manifest["contract"]["binary_abi_revision"])
        if (version, revision) != expected:
            raise CutError(f"{library.name} reports ABI v{version} revision {revision}, but its manifest says v{expected[0]} revision {expected[1]}")
    return manifest


def git_head(root: Path) -> str:
    return common.run(["git", "rev-parse", "HEAD"], root).strip()


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def write_sidecar(path: Path) -> Path:
    sidecar = path.with_name(path.name + CHECKSUM_SUFFIX)
    with sidecar.open("w", encoding="ascii", newline="\n") as handle:
        handle.write(f"{release_archive.sha256_file(path)}  {path.name}\n")
    return sidecar


def node_package_name(version: str, target_id: str) -> str:
    """One package per platform: each carries one platform's prebuilt addon."""
    return f"metacodes-node-{version}-{target_id}.tgz"


def load_build_wheel():
    import importlib.util

    spec = importlib.util.spec_from_file_location("build_wheel", ROOT / "sdk" / "python" / "build_wheel.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def single_bundle(sdk_prefix: Path) -> Path:
    bundles = sorted(p for p in (sdk_prefix / "agentcore").glob("*") if (p / "manifest.json").is_file())
    if len(bundles) != 1:
        raise CutError(f"expected one AgentCore bundle under {sdk_prefix}, found {[p.name for p in bundles]}")
    return bundles[0]


def package_languages(sdk_prefix: Path, dist: Path, node: bool, formal: bool, root: Path = ROOT) -> List[Path]:
    """The Python wheel and the Node package from the bundle the job just
    archived, each with its `.sha256`. The Node package is assembled outside
    the checkout: a `prebuilds/` inside it would mark the tree dirty for the
    release steps that follow."""
    bundle = single_bundle(sdk_prefix)
    manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
    made = []
    wheel = load_build_wheel().build(bundle, dist, "", formal=formal, root=root)
    write_sidecar(wheel)
    made.append(wheel)
    if node:
        with tempfile.TemporaryDirectory() as scratch:
            package = Path(scratch) / "node"
            shutil.copytree(root / "sdk" / "node", package, ignore=shutil.ignore_patterns("prebuilds", "test", "node_modules"))
            platform_dir = npm_publish.platform_suffix(manifest["target"]["id"])
            build = ["node", str(root / "sdk" / "node" / "scripts" / "build.js"), "--bundle", str(bundle), "--out", str(package / "prebuilds" / platform_dir)]
            if formal:
                build.append("--release")
            subprocess.run(build, check=True, cwd=str(root))
            npm = shutil.which("npm") or "npm"
            packed = subprocess.run([npm, "pack", "--silent", "--pack-destination", scratch], cwd=str(package), capture_output=True, check=True)
            source = Path(scratch) / packed.stdout.decode("utf-8").strip().splitlines()[-1]
            target = dist / node_package_name(manifest["version"], manifest["target"]["id"])
            shutil.copyfile(source, target)
        write_sidecar(target)
        made.append(target)
    return made


def base_archive_name(version: str) -> str:
    return f"{BASE_ARCHIVE_PREFIX}{version}.tar.gz"


def dev_base_artifact_name(commit: str) -> str:
    return f"{BASE_ARCHIVE_PREFIX}dev-{commit}"


def _escaping_zon_paths(zon: str) -> List[str]:
    bad: List[str] = []
    for match in ZON_PATH_DEP_RE.finditer(zon):
        dep_path = match.group(1)
        parts = PurePosixPath(dep_path).parts
        if PurePosixPath(dep_path).is_absolute() or re.match(r"^[A-Za-z]:", dep_path) or "\\" in dep_path or ".." in parts:
            bad.append(dep_path)
    return bad


def rewrite_base_zon(zon: str) -> str:
    rewritten, count = BASE_HL_DEP_RE.subn(rf"\g<1>{BASE_VENDOR_HL}\g<2>", zon, count=1)
    if count != 1:
        raise CutError("packages/base/build.zig.zon: expected one .hl path dependency on ../../lib/highlight-zig")
    paths_match = BASE_PATHS_BLOCK_RE.search(rewritten)
    if paths_match is None:
        raise CutError("packages/base/build.zig.zon: missing .paths block")
    body = paths_match.group(2)
    existing_paths = set(re.findall(r'"([^"]*)"', body))
    missing_paths = [item for item in (BASE_ROOT_LICENSE, BASE_VENDOR_HL) if item not in existing_paths]
    if missing_paths:
        indent = "        "
        for line in body.splitlines():
            stripped = line.lstrip()
            if stripped.startswith('"'):
                indent = line[: len(line) - len(stripped)]
                break
        head = body.rstrip(" \t")
        tail = body[len(head) :]
        if not head.endswith("\n"):
            head = head + "\n"
        added = "".join(f'{indent}"{item}",\n' for item in missing_paths)
        updated_body = f"{head}{added}{tail}"
        rewritten = rewritten[: paths_match.start(2)] + updated_body + rewritten[paths_match.end(2) :]
    bad = _escaping_zon_paths(rewritten)
    if bad:
        raise CutError(f"packages/base/build.zig.zon still has non-self-contained .path dependencies: {', '.join(bad)}")
    return rewritten


def base_package_entries(root: Path) -> List[Tuple[str, bytes]]:
    tracked = sorted(tracked_files(root))
    base_prefix = f"{BASE_PACKAGE_ROOT}/"
    hl_prefix = f"{BASE_HL_ROOT}/"
    entries: Dict[str, bytes] = {}
    for rel in tracked:
        if rel == BASE_ROOT_LICENSE:
            member = BASE_ROOT_LICENSE
        elif rel.startswith(base_prefix):
            if rel.startswith(BASE_EXCLUDED_PREFIXES):
                continue
            member = rel[len(base_prefix) :]
        elif rel.startswith(hl_prefix):
            if rel in BASE_HL_EXCLUDED:
                continue
            member = f"{BASE_VENDOR_HL}/{rel[len(hl_prefix) :]}"
        else:
            continue
        if member in entries:
            raise CutError(f"base package has duplicate member path {member} (from {rel})")
        source = root / rel
        if source.is_symlink():
            raise CutError(f"base package cannot archive symlink {rel}")
        data = source.read_bytes()
        if b"\0" not in data:
            data = data.replace(b"\r\n", b"\n")
        if rel == f"{BASE_PACKAGE_ROOT}/build.zig.zon":
            data = rewrite_base_zon(data.decode("utf-8")).encode("utf-8")
        entries[member] = data
    required = (BASE_ROOT_LICENSE, "build.zig", "build.zig.zon", f"{BASE_VENDOR_HL}/build.zig.zon")
    for rel in required:
        if rel not in entries:
            raise CutError(f"base package is missing required file {rel}")
    hl_zon = entries[f"{BASE_VENDOR_HL}/build.zig.zon"].decode("utf-8")
    bad_hl = _escaping_zon_paths(hl_zon)
    if bad_hl:
        raise CutError(f"{BASE_HL_ROOT}/build.zig.zon has non-self-contained .path dependencies: {', '.join(bad_hl)}")
    return sorted(entries.items())


def base_package_version(root: Path, sdk_prefix: Optional[Path] = None, version: Optional[str] = None) -> str:
    if version is not None:
        return version
    if sdk_prefix is not None:
        manifest = json.loads((single_bundle(sdk_prefix) / "manifest.json").read_text(encoding="utf-8"))
        return manifest["version"]
    sdk_ver = contract.sdk_version(root)
    if contract.is_dev(sdk_ver):
        head = common.run(["git", "rev-parse", "HEAD"], root).strip()
        return f"{sdk_ver}+{head[:12]}"
    return sdk_ver


def package_base(root: Path, dist: Path, sdk_prefix: Optional[Path] = None, version: Optional[str] = None) -> Path:
    archive_version = base_package_version(root, sdk_prefix=sdk_prefix, version=version)
    coordinate = f"{BASE_ARCHIVE_PREFIX}{archive_version}"
    entries = base_package_entries(root)
    with tempfile.TemporaryDirectory() as scratch:
        staging = Path(scratch)
        members: List[Tuple[Path, str]] = []
        for rel, data in entries:
            staged = staging / rel
            staged.parent.mkdir(parents=True, exist_ok=True)
            staged.write_bytes(data)
            members.append((staged, rel))
        archive, _ = release_archive.write_immutable(dist, coordinate, members, as_zip=False, file_mode=0o644)
    return archive


class _QuietArchiveHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format: str, *args: object) -> None:
        return


def verify_base_consumer(root: Path, archive: Path, work: Path, zig: str = "zig") -> str:
    if not archive.is_file():
        raise CutError(f"base package archive does not exist: {archive}")
    consumer_source = root / BASE_CONSUMER_DIR
    if not consumer_source.is_dir():
        raise CutError(f"base package consumer directory does not exist: {consumer_source}")
    if work.exists():
        shutil.rmtree(work)
    serve_dir = work / "serve"
    consumer_dir = work / "consumer"
    fetch_work = work / "fetch-work"
    fetch_cache = work / "fetch-cache"
    consumer_cache = work / "consumer-cache"
    local_cache = work / "local-cache"
    serve_dir.mkdir(parents=True, exist_ok=True)
    fetch_work.mkdir(parents=True, exist_ok=True)
    (fetch_work / "build.zig").write_text("", encoding="utf-8")
    served_archive = serve_dir / archive.name
    shutil.copyfile(archive, served_archive)
    fetched = subprocess.run(
        [zig, "fetch", "--global-cache-dir", str(fetch_cache), str(served_archive)],
        cwd=str(fetch_work),
        capture_output=True,
        text=True,
        check=True,
    )
    lines = [line.strip() for line in fetched.stdout.splitlines() if line.strip()]
    if not lines or not lines[-1].startswith(BASE_ARCHIVE_PREFIX):
        raise CutError(f"unexpected zig fetch hash for {archive.name}: {fetched.stdout!r}")
    package_hash = lines[-1]
    cached_license = next(
        (
            candidate
            for candidate in (
                fetch_work / "zig-pkg" / package_hash / BASE_ROOT_LICENSE,
                fetch_cache / "p" / package_hash / BASE_ROOT_LICENSE,
            )
            if candidate.is_file()
        ),
        None,
    )
    expected_license = (root / BASE_ROOT_LICENSE).read_bytes().replace(b"\r\n", b"\n")
    if cached_license is None or cached_license.read_bytes().replace(b"\r\n", b"\n") != expected_license:
        raise CutError(f"zig fetch did not retain root {BASE_ROOT_LICENSE} for {archive.name}")
    shutil.copytree(consumer_source, consumer_dir)
    handler = functools.partial(_QuietArchiveHandler, directory=str(serve_dir))
    class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
        def server_bind(self) -> None:
            socketserver.TCPServer.server_bind(self)
            host, port = self.server_address[:2]
            self.server_name = str(host)
            self.server_port = int(port)

    server = _LoopbackHTTPServer(("127.0.0.1", 0), handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        url = f"http://127.0.0.1:{port}/{archive.name}"
        zon_path = consumer_dir / "build.zig.zon"
        zon = zon_path.read_text(encoding="utf-8")
        replacement = (
            ".metacodes_base = .{\n"
            f'            .url = "{url}",\n'
            f'            .hash = "{package_hash}",\n'
            "        },"
        )
        rewritten, count = BASE_CONSUMER_DEP_RE.subn(lambda _: replacement, zon, count=1)
        if count != 1:
            raise CutError(f"{BASE_CONSUMER_DIR}/build.zig.zon: expected one .metacodes_base path dependency")
        zon_path.write_text(rewritten, encoding="utf-8")
        env = {
            key: value
            for key, value in os.environ.items()
            if key.lower() not in {"http_proxy", "https_proxy", "all_proxy"}
        }
        env["NO_PROXY"] = "127.0.0.1,localhost"
        env["no_proxy"] = "127.0.0.1,localhost"
        subprocess.run(
            [zig, "build", "run", "--global-cache-dir", str(consumer_cache), "--cache-dir", str(local_cache)],
            cwd=str(consumer_dir),
            env=env,
            check=True,
        )
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)
    return package_hash


# ---------------------------------------------------------------- published releases


def sums_name(tag: str) -> str:
    return f"metacodes-{tag}-SHA256SUMS"


def parse_sums(text: str) -> Dict[str, str]:
    entries = {}
    for line in text.splitlines():
        digest, separator, name = line.partition("  ")
        if not separator or not contract.DIGEST_RE.match(digest) or not name or name in entries:
            raise CutError(f"malformed SHA256SUMS line: {line!r}")
        entries[name] = digest
    return entries


Downloader = Callable[[str, str, Path], None]


def gh_download(release: str, name: str, directory: Path) -> None:
    subprocess.run(["gh", "release", "download", release, "--pattern", name, "--dir", str(directory), "--clobber"], check=True)


def gh_json(argv: Sequence[str]):
    return json.loads(subprocess.run(["gh", *argv], capture_output=True, check=True).stdout.decode("utf-8"))


def fetch_published_sums(out: Path, skip: str, query: Callable[[Sequence[str]], object] = gh_json, download: Downloader = gh_download) -> List[Path]:
    """Every published (not draft) release's SHA256SUMS. A failed command stops
    the release: the conflict check cannot pass by not looking. The early releases
    that predate SHA256SUMS have nothing to compare, and are named in the log."""
    out.mkdir(parents=True, exist_ok=True)
    fetched = []
    for release in query(["release", "list", "--limit", "1000", "--json", "tagName,isDraft"]):
        tag = release["tagName"]
        if release["isDraft"] or tag == skip:
            continue
        assets = query(["release", "view", tag, "--json", "assets"])["assets"]
        if sums_name(tag) not in [asset["name"] for asset in assets]:
            print(f"release {tag} has no {sums_name(tag)}; nothing to compare with it")
            continue
        download(tag, sums_name(tag), out)
        fetched.append(out / sums_name(tag))
    return fetched


# ---------------------------------------------------------------- locked bundles


LOCK_SCHEMA = "metacodes.agentcore-lock/v1"
LOCK_KEYS = {"schema", "repository", "target", "abi_revision", "sha256"}
REPOSITORY = "metask-ai/metacodes"
REPOSITORY_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")
DEV_WORKFLOW = "agentcore-dev.yml"
CONSUMER_BUILD = "tests/agentcore_artifact_consumer/build.zig"


@dataclass(frozen=True)
class Pin:
    repository: str
    target: str
    commit: Optional[str] = None
    version: Optional[str] = None

    @property
    def label(self) -> str:
        return f"AgentCore {self.commit or self.version} for {self.target} from {self.repository}"


@dataclass(frozen=True)
class Lock:
    pin: Pin
    abi_revision: int
    sha256: str

    def as_json(self) -> dict:
        source = {"commit": self.pin.commit} if self.pin.commit else {"version": self.pin.version}
        return {
            "schema": LOCK_SCHEMA,
            "repository": self.pin.repository,
            **source,
            "target": self.pin.target,
            "abi_revision": self.abi_revision,
            "sha256": self.sha256,
        }


def make_pin(repository: str, target: str, commit: Optional[str], version: Optional[str]) -> Pin:
    if not isinstance(repository, str) or not REPOSITORY_RE.match(repository):
        raise CutError(f"lock repository {repository!r} is not OWNER/NAME")
    if not isinstance(target, str) or not release_archive.SAFE_COORDINATE.fullmatch(target):
        raise CutError(f"lock target {target!r} is not a target id")
    if (commit is None) == (version is None):
        raise CutError("a lock names exactly one of commit or version")
    if commit is not None and not (isinstance(commit, str) and COMMIT_RE.match(commit)):
        raise CutError(f"lock commit {commit!r} is not a full 40-hex commit")
    if version is not None and not (isinstance(version, str) and contract.BARE_RE.match(version)):
        raise CutError(f"lock version {version!r} is not a released X.Y.Z")
    return Pin(repository, target, commit, version)


def parse_lock(data: object) -> Lock:
    if not isinstance(data, dict) or data.get("schema") != LOCK_SCHEMA:
        raise CutError(f"a lock entry is a JSON object with schema {LOCK_SCHEMA}")
    if set(data) not in (LOCK_KEYS | {"commit"}, LOCK_KEYS | {"version"}):
        raise CutError(f"a lock entry has exactly {', '.join(sorted(LOCK_KEYS))} and one of commit or version")
    pin = make_pin(data["repository"], data["target"], data.get("commit"), data.get("version"))
    revision = data["abi_revision"]
    if type(revision) is not int or revision < 1:
        raise CutError(f"lock abi_revision {revision!r} is not a positive integer")
    if not isinstance(data["sha256"], str) or not contract.DIGEST_RE.match(data["sha256"]):
        raise CutError("lock sha256 is not 64 lowercase hex digits")
    return Lock(pin, revision, data["sha256"])


def archive_suffix(target: str) -> str:
    return ".zip" if "-windows-" in target else ".tar.gz"


def dev_artifact_name(commit: str, target: str) -> str:
    return f"metask-agentcore-dev-{commit}-{target}"


Candidates = Callable[[Pin, Path], Iterable[Path]]


class DownloadRefused(CutError):
    """An artifact is listed but `gh run download` refused it."""


class NothingPublished(CutError):
    """No candidate archive was found at all."""


def gh_candidates(pin: Pin, work: Path, root: Path = ROOT) -> Iterable[Path]:
    if pin.version is not None:
        entry = contract.load_ledger(root).by_version(pin.version)
        if entry is None:
            raise CutError(f"{contract.LEDGER} has no AgentCore {pin.version}")
        name = f"metask-agentcore-{pin.version}-{pin.target}{archive_suffix(pin.target)}"
        subprocess.run(["gh", "release", "download", entry.tag, "-R", pin.repository, "--pattern", name, "--dir", str(work), "--clobber"], check=True)
        yield work / name
        return
    query = f"repos/{pin.repository}/actions/workflows/{DEV_WORKFLOW}/runs?head_sha={pin.commit}&per_page=100"
    name = dev_artifact_name(pin.commit, pin.target)
    refusals = []
    for run in gh_json(["api", query])["workflow_runs"]:
        listed = gh_json(["api", f"repos/{pin.repository}/actions/runs/{run['id']}/artifacts?name={name}"])["artifacts"]
        if not any(not artifact["expired"] for artifact in listed):
            continue
        directory = work / str(run["id"])
        downloaded = subprocess.run(["gh", "run", "download", str(run["id"]), "-R", pin.repository, "--name", name, "--dir", str(directory)], capture_output=True)
        if downloaded.returncode != 0:
            refusals.append(f"run {run['id']}: {downloaded.stderr.decode('utf-8', 'replace').strip()}")
            continue
        yield from sorted(p for p in directory.iterdir() if p.name.endswith((".zip", ".tar.gz")))
    if refusals:
        raise DownloadRefused(
            f"{name} is published but could not be downloaded ({'; '.join(refusals)}); "
            "downloading an artifact needs an authenticated gh (GH_TOKEN or gh auth login)"
        )


def archive_manifest(archive: Path) -> Tuple[str, dict, Dict[str, bytes]]:
    suffix = ".zip" if archive.name.endswith(".zip") else ".tar.gz"
    coordinate = archive.name[: -len(suffix)]
    members = read_archive(archive)
    manifest_bytes = members.get(f"{coordinate}/manifest.json")
    if manifest_bytes is None:
        raise CutError(f"{archive.name} has no manifest.json at its root")
    return coordinate, json.loads(manifest_bytes.decode("utf-8")), members


def single_archive(path: Path) -> Path:
    if not path.is_dir():
        return path
    archives = sorted(p for p in path.glob("metask-agentcore-*") if p.name.endswith((".zip", ".tar.gz")))
    if len(archives) != 1:
        raise CutError(f"{path} holds {len(archives)} AgentCore archives, not one")
    return archives[0]


def lock_of(archive: Path, repository: str) -> Lock:
    archive = single_archive(archive)
    _, manifest, _ = archive_manifest(archive)
    version = manifest["version"]
    commit = manifest["source"]["commit"] if contract.base_of_built(version)[1] else None
    pin = make_pin(repository, manifest["target"]["id"], commit, None if commit else version)
    return Lock(pin, manifest["contract"]["binary_abi_revision"], release_archive.sha256_file(archive))


def lock_findings(manifest: dict, coordinate: str, lock: Lock) -> List[str]:
    findings = []
    version = manifest["version"]
    if manifest["target"]["id"] != lock.pin.target:
        findings.append(f"the bundle is for {manifest['target']['id']}, the lock for {lock.pin.target}")
    if coordinate != f"metask-agentcore-{version}-{manifest['target']['id']}":
        findings.append(f"{coordinate} does not match its manifest ({version}, {manifest['target']['id']})")
    if manifest["contract"]["binary_abi_revision"] != lock.abi_revision:
        findings.append(f"the bundle implements ABI revision {manifest['contract']['binary_abi_revision']}, the lock pins revision {lock.abi_revision}")
    if manifest["source"]["dirty"] is not False:
        findings.append("the bundle was built from a dirty tree")
    if lock.pin.commit is not None and (not contract.base_of_built(version)[1] or manifest["source"]["commit"] != lock.pin.commit):
        findings.append(f"the bundle is {version} from {manifest['source']['commit']}, not the development build of {lock.pin.commit}")
    if lock.pin.version is not None and version != lock.pin.version:
        findings.append(f"the bundle is {version}, the lock pins {lock.pin.version}")
    return findings


def executable_members(archive: Path) -> Set[str]:
    if archive.name.endswith((".zip", ".whl")):
        with zipfile.ZipFile(archive) as opened:
            return {info.filename for info in opened.infolist() if (info.external_attr >> 16) & 0o111}
    with tarfile.open(archive, "r:gz") as opened:
        return {member.name for member in opened.getmembers() if member.isfile() and member.mode & 0o111}


def safe_member_path(rel: str) -> PurePosixPath:
    path = PurePosixPath(rel)
    if path.is_absolute() or ".." in path.parts or "\\" in rel or ":" in rel or rel != path.as_posix():
        raise CutError(f"unsafe bundle path {rel!r}")
    return path


def unpack_locked(archive: Path, lock: Lock, out: Path) -> Path:
    coordinate, manifest, members = archive_manifest(archive)
    findings = lock_findings(manifest, coordinate, lock)
    try:
        contract.check_bundle_contents(manifest, lambda rel: members[f"{coordinate}/{rel}"])
    except KeyError as exc:
        findings.append(f"the bundle lacks {exc}")
    except CutError as exc:
        findings.append(str(exc))
    listed = {"manifest.json"} | {item["path"] for item in manifest["files"]}
    findings.extend(f"{name} is not listed in the manifest" for name in sorted(set(members) - {f"{coordinate}/{rel}" for rel in listed}))
    if findings:
        raise CutError(f"{archive.name}: " + "; ".join(findings))
    out.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=f".{coordinate}.", dir=out))
    try:
        staging.chmod(0o755)
        executable = executable_members(archive)
        for rel in sorted(listed):
            data = members.get(f"{coordinate}/{rel}")
            if data is None:
                continue
            path = staging.joinpath(*safe_member_path(rel).parts)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            path.chmod(0o755 if f"{coordinate}/{rel}" in executable else 0o644)
        release_archive.load_bundle(staging, "agentcore")
        destination = out / coordinate
        if destination.exists():
            shutil.rmtree(destination)
        staging.rename(destination)
    finally:
        if staging.exists():
            shutil.rmtree(staging)
    return destination


def fetch_bundle(
    lock: Lock,
    out: Path,
    candidates: Candidates = gh_candidates,
    wait: float = 0.0,
    sleep: Callable[[float], None] = time.sleep,
    clock: Callable[[], float] = time.monotonic,
) -> Path:
    """`wait` > 0 is for the job that just uploaded the bundle: GitHub lists a
    finalized artifact a few seconds late, so nothing published (or a listed
    artifact that will not download yet) is asked again until `wait` seconds have
    passed. Bytes other than the locked ones still fail at once."""
    deadline = clock() + wait
    delay = 2.0
    while True:
        try:
            return _fetch_bundle_once(lock, out, candidates)
        except (NothingPublished, DownloadRefused) as exc:
            left = deadline - clock()
            if left <= 0:
                raise
            pause = min(delay, left)
            print(f"agentcore_release: {exc}; asking again in {pause:.0f}s", file=sys.stderr)
            sleep(pause)
            delay *= 2


def _fetch_bundle_once(lock: Lock, out: Path, candidates: Candidates) -> Path:
    seen = []
    with tempfile.TemporaryDirectory() as scratch:
        try:
            for archive in candidates(lock.pin, Path(scratch)):
                digest = release_archive.sha256_file(archive)
                if digest == lock.sha256:
                    return unpack_locked(archive, lock, out)
                seen.append(f"{archive.name} has {digest}")
        except DownloadRefused as exc:
            if not seen:
                raise
            seen.append(str(exc))
    if not seen:
        raise NothingPublished(f"no {lock.pin.label} has the locked SHA-256 {lock.sha256}: nothing was published")
    raise CutError(f"no {lock.pin.label} has the locked SHA-256 {lock.sha256}: {'; '.join(seen)}")


def lock_remote(pin: Pin, candidates: Candidates = gh_candidates) -> Lock:
    with tempfile.TemporaryDirectory() as scratch:
        for archive in candidates(pin, Path(scratch)):
            lock = lock_of(archive, pin.repository)
            if lock.pin != pin:
                raise CutError(f"{archive.name} is {lock.pin.label}, not {pin.label}")
            unpack_locked(archive, lock, Path(scratch) / "check")
            return lock
    raise CutError(f"no {pin.label} is published")


def consumer_link_argv(bundle: Path, zig: str = "zig", root: Path = ROOT) -> List[str]:
    manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
    shared = manifest["shared_library"]["path"]
    static = [item["path"] for item in manifest["files"] if item["path"].startswith("lib/") and item["path"] != shared]
    if len(static) != 1:
        raise CutError(f"{bundle.name} pins {len(static)} static libraries beside {shared}, not one")
    present_files = {item["path"] for item in manifest["files"]}
    has_lean = set(lean_kernel_files(manifest["target"]["os"])).issubset(present_files)
    return [
        zig,
        "build",
        "--build-file",
        str(root / CONSUMER_BUILD),
        "link",
        f"-Dtarget={manifest['target']['zig_target']}",
        f"-Doptimize={manifest['build']['optimize']}",
        f"-Dbundle-root={bundle}",
        f"-Dlibrary-file={PurePosixPath(static[0]).name}",
        f"-Dshared-library-file={PurePosixPath(shared).name}",
        f"-Dexpected-strip={'true' if manifest['build']['strip'] is True else 'false'}",
        f"-Dexpect-lean-kernels={'true' if has_lean else 'false'}",
    ]


# ---------------------------------------------------------------- the door


def _inspect_archive(path: Path, allow_dirs: bool = True) -> Tuple[Dict[str, bytes], List[str]]:
    members: Dict[str, bytes] = {}
    problems: List[str] = []
    seen: Set[str] = set()
    seen_canonical: Set[str] = set()
    try:
        if path.name.endswith((".zip", ".whl")):
            with zipfile.ZipFile(path) as archive:
                for info in archive.infolist():
                    name = info.filename
                    canonical = posixpath.normpath(name.replace("\\", "/"))
                    mode = info.external_attr >> 16
                    file_type = stat.S_IFMT(mode)
                    is_dir = info.is_dir() or file_type == stat.S_IFDIR
                    if file_type not in (0, stat.S_IFREG, stat.S_IFDIR):
                        problems.append(f"{path.name}: unexpected zip member {name!r} (mode {oct(mode)})")
                    elif is_dir and not allow_dirs:
                        problems.append(f"{path.name}: unexpected directory member {name!r}")
                    if name in seen or canonical in seen_canonical:
                        problems.append(f"{path.name}: duplicate member {name!r}")
                    seen.add(name)
                    seen_canonical.add(canonical)
                    if not allow_dirs and (
                        name != canonical or name.startswith("/") or "\\" in name or ".." in PurePosixPath(name).parts
                    ):
                        problems.append(f"{path.name}: non-canonical member path {name!r}")
                    if not is_dir and file_type in (0, stat.S_IFREG) and name not in members:
                        members[name] = archive.read(info)
            return members, problems
        with tarfile.open(path, "r:xz" if path.name.endswith(".tar.xz") else "r:gz") as archive:
            for member in archive.getmembers():
                name = member.name
                canonical = posixpath.normpath(name.replace("\\", "/"))
                is_reg = member.isreg()
                is_dir = member.isdir()
                if not is_reg and not (allow_dirs and is_dir):
                    problems.append(f"{path.name}: unexpected tar member {name!r} (type {member.type!r})")
                if name in seen or canonical in seen_canonical:
                    problems.append(f"{path.name}: duplicate member {name!r}")
                seen.add(name)
                seen_canonical.add(canonical)
                if not allow_dirs and (
                    name != canonical or name.startswith("/") or "\\" in name or ".." in PurePosixPath(name).parts
                ):
                    problems.append(f"{path.name}: non-canonical member path {name!r}")
                if is_reg and name not in members:
                    extracted = archive.extractfile(member)
                    if extracted is None:
                        problems.append(f"{path.name}: cannot read tar member {name!r}")
                    else:
                        members[name] = extracted.read()
    except (tarfile.TarError, zipfile.BadZipFile, OSError) as exc:
        problems.append(f"{path.name}: unreadable archive ({exc})")
    return members, problems


def read_archive(path: Path) -> Dict[str, bytes]:
    """Every regular member by name; nothing is written to disk."""
    members, problems = _inspect_archive(path, allow_dirs=True)
    if problems:
        raise CutError("; ".join(problems))
    return members


def assets_in(dist: Path) -> List[Path]:
    return sorted(p for p in dist.rglob("*") if p.is_file() and not p.name.endswith(CHECKSUM_SUFFIX) and not p.name.endswith("-SHA256SUMS"))


def check_published(dist: Path, published_sums: Iterable[Path]) -> List[str]:
    """A published artifact keeps its bytes: the same asset name with another
    digest anywhere in the published history is a conflict. Covers every asset,
    so a rebuilt AgentCore under a released version cannot get past it."""
    published: Dict[str, Tuple[str, str]] = {}
    for sums_path in published_sums:
        for name, digest in parse_sums(sums_path.read_text(encoding="ascii")).items():
            known = published.get(name)
            if known is not None and known[0] != digest:
                raise CutError(f"{name} already differs between {known[1]} and {sums_path.name}; resolve that by hand before releasing")
            published[name] = (digest, sums_path.name)
    findings = []
    for path in assets_in(dist):
        known = published.get(path.name)
        if known is not None and known[0] != release_archive.sha256_file(path):
            findings.append(f"{path.name} is already published in {known[1]} with different contents; a published artifact is never replaced")
    return findings


def _check_agentcore_archive(path: Path, entry: contract.Release, expected_commit: Optional[str]) -> Tuple[dict, Dict[str, bytes], List[str]]:
    findings: List[str] = []
    suffix = ".zip" if path.name.endswith(".zip") else ".tar.gz"
    coordinate = path.name[: -len(suffix)]
    members, archive_problems = _inspect_archive(path, allow_dirs=True)
    if archive_problems:
        return {}, members, archive_problems
    manifest_bytes = members.get(f"{coordinate}/manifest.json")
    if manifest_bytes is None:
        return {}, members, [f"{path.name} has no manifest.json at its root"]
    manifest = json.loads(manifest_bytes.decode("utf-8"))

    def reader(rel: str) -> bytes:
        return members[f"{coordinate}/{rel}"]

    try:
        contract.check_bundle_contents(manifest, reader)
    except (CutError, KeyError) as exc:
        return manifest, members, [f"{path.name}: {exc}"]
    for item in manifest["files"]:
        data = members.get(f"{coordinate}/{item['path']}")
        if data is None or sha256_bytes(data) != item["sha256"]:
            findings.append(f"{path.name}: {item['path']} is not the file its manifest pins")
    target_os = manifest["target"]["os"]
    files_by_path = {item["path"]: item["sha256"] for item in manifest["files"]}
    for rel in lean_kernel_files(target_os):
        if rel not in files_by_path:
            findings.append(f"{path.name}: missing Lean governance kernel asset {rel}")
    exe_suffix = ".exe" if target_os == "windows" else ""
    for stem in ("metacodes-lean-kernel",):
        binary_rel = f"libexec/metacodes/{stem}{exe_suffix}"
        prov_rel = f"{binary_rel}.provenance.json"
        if binary_rel in files_by_path and prov_rel in files_by_path:
            prov_bytes = members.get(f"{coordinate}/{prov_rel}")
            try:
                recorded = json.loads(prov_bytes.decode("utf-8")).get("binary_sha256") if prov_bytes is not None else None
            except (UnicodeDecodeError, ValueError):
                recorded = None
            if recorded != files_by_path[binary_rel]:
                findings.append(
                    f"{path.name}: {prov_rel} records binary_sha256={recorded!r}, expected {files_by_path[binary_rel]}"
                )
    if manifest["version"] != entry.version:
        findings.append(f"{path.name} carries version {manifest['version']}, but the ledger says AgentCore {entry.version}")
    if f"metask-agentcore-{manifest['version']}-{manifest['target']['id']}" != coordinate:
        findings.append(f"{path.name} does not match its manifest ({manifest['version']}, {manifest['target']['id']})")
    pinned = (manifest["contract"]["binary_abi_version"], manifest["contract"]["binary_abi_revision"])
    if pinned != (entry.abi_version, entry.abi_revision):
        findings.append(f"{path.name} implements ABI v{pinned[0]} revision {pinned[1]}, but the ledger maps AgentCore {entry.version} to v{entry.abi_version} revision {entry.abi_revision}")
    if manifest["source"]["dirty"] is not False:
        findings.append(f"{path.name} was built from a dirty tree")
    if expected_commit is not None and manifest["source"]["commit"] != expected_commit:
        findings.append(f"{path.name} was built from {manifest['source']['commit']}, but AgentCore {entry.version} is built by {entry.tag} at {expected_commit}")
    return manifest, members, findings


def runner_findings(name: str, members: Dict[str, bytes], bundle_manifest: bytes) -> List[str]:
    stated_bytes = members.get(release_archive.RUNNER_MANIFEST)
    if stated_bytes is None:
        return [f"{name} has no {release_archive.RUNNER_MANIFEST}"]
    bundle = json.loads(bundle_manifest.decode("utf-8"))
    try:
        stated = json.loads(stated_bytes.decode("utf-8"))
        facts = (
            ("schema", stated["schema"], release_archive.RUNNER_SCHEMA),
            ("version", stated["version"], bundle["version"]),
            ("AgentCore version", stated["agentcore"]["version"], bundle["version"]),
            ("target", stated["target"], bundle["target"]["id"]),
            ("source commit", stated["source"]["commit"], bundle["source"]["commit"]),
            ("source dirty state", stated["source"]["dirty"], bundle["source"]["dirty"]),
            ("ABI revision", stated["agentcore"]["abi_revision"], bundle["contract"]["binary_abi_revision"]),
            ("AgentCore manifest SHA-256", stated["agentcore"]["manifest_sha256"], sha256_bytes(bundle_manifest)),
        )
        optimize = stated["build"]["optimize"]
        listed = {item["path"]: item["sha256"] for item in stated["files"]}
    except (KeyError, TypeError, ValueError) as exc:
        return [f"{name}: invalid {release_archive.RUNNER_MANIFEST} ({exc!r})"]
    findings = [f"{name}: {what} is {actual!r}, the AgentCore bundle needs {wanted!r}" for what, actual, wanted in facts if actual != wanted]
    if not isinstance(optimize, str):
        findings.append(f"{name}: build.optimize is {optimize!r}")
    expected = set(release_archive.runner_files(bundle["target"]["os"]))
    if set(listed) != expected or len(stated["files"]) != len(expected):
        findings.append(f"{name}: {release_archive.RUNNER_MANIFEST} lists {sorted(listed)}, not {sorted(expected)}")
    actual_members = set(members) - {release_archive.RUNNER_MANIFEST}
    findings.extend(f"{name}: unexpected member {rel}" for rel in sorted(actual_members - expected))
    findings.extend(f"{name}: missing member {rel}" for rel in sorted(expected - actual_members))
    for rel in sorted(expected & actual_members & set(listed)):
        if sha256_bytes(members[rel]) != listed[rel]:
            findings.append(f"{name}: {rel} is not the file {release_archive.RUNNER_MANIFEST} pins")
    return findings


def runner_mode_findings(archive: Path, target_os: str) -> List[str]:
    if not archive.name.endswith(".tar.gz"):
        return []
    executable = release_archive.runner_executable(target_os)
    if f"{archive.name[: -len('.tar.gz')]}/{executable}" in executable_members(archive):
        return []
    return [f"{archive.name}: {executable} is not executable"]


def _check_runner_archive(path: Path, entry: contract.Release, expected_commit: Optional[str], bundle_manifests: Dict[str, bytes]) -> Tuple[Optional[str], List[str]]:
    suffix = ".zip" if path.name.endswith(".zip") else ".tar.gz"
    prefix = f"{release_archive.RUNNER_PREFIX}{entry.version}-"
    if not path.name.startswith(prefix) or not path.name.endswith(suffix):
        return None, [f"{path.name} is not a runner archive of AgentCore {entry.version}"]
    coordinate = path.name[: -len(suffix)]
    target = coordinate[len(prefix) :]
    if suffix != archive_suffix(target):
        return None, [f"{path.name}: a runner archive for {target} is a {archive_suffix(target)}"]
    bundle_manifest = bundle_manifests.get(target)
    if bundle_manifest is None:
        return target, [f"{path.name}: no AgentCore archive in this release for target {target}"]
    archived, findings = _inspect_archive(path, allow_dirs=False)
    if findings:
        return target, findings
    outside = [name for name in sorted(archived) if not name.startswith(f"{coordinate}/")]
    findings.extend(f"{path.name}: member {name!r} is outside {coordinate}/" for name in outside)
    members = {name[len(coordinate) + 1 :]: data for name, data in archived.items() if name not in outside}
    findings.extend(runner_findings(path.name, members, bundle_manifest))
    if findings:
        return target, findings
    findings.extend(runner_mode_findings(path, json.loads(bundle_manifest.decode("utf-8"))["target"]["os"]))
    stated = json.loads(members[release_archive.RUNNER_MANIFEST].decode("utf-8"))
    if expected_commit is not None and stated["source"]["commit"] != expected_commit:
        findings.append(f"{path.name} was built from {stated['source']['commit']}, but AgentCore {entry.version} is built by {entry.tag} at {expected_commit}")
    if stated["source"]["dirty"] is not False:
        findings.append(f"{path.name} was built from a dirty tree")
    if stated["agentcore"]["abi_revision"] != entry.abi_revision:
        findings.append(f"{path.name} speaks ABI revision {stated['agentcore']['abi_revision']}, but the ledger maps AgentCore {entry.version} to revision {entry.abi_revision}")
    if stated["build"]["optimize"] != RUNNER_OPTIMIZE:
        findings.append(f"{path.name} holds a {stated['build']['optimize']} runner, not a {RUNNER_OPTIMIZE} one")
    return target, findings


def runner_members(source: Path) -> Dict[str, bytes]:
    if source.is_dir():
        names = {path.relative_to(source).as_posix(): path for path in source.rglob("*") if not path.is_dir() or path.is_symlink()}
        irregular = sorted(name for name, path in names.items() if path.is_symlink() or not path.is_file())
        if irregular:
            raise CutError(f"{source}: not regular files: {', '.join(irregular)}")
        return {name: path.read_bytes() for name, path in names.items()}
    suffix = ".zip" if source.name.endswith(".zip") else ".tar.gz"
    coordinate = source.name[: -len(suffix)]
    archived, problems = _inspect_archive(source, allow_dirs=False)
    problems.extend(f"{source.name}: member {name!r} is outside {coordinate}/" for name in sorted(archived) if not name.startswith(f"{coordinate}/"))
    if problems:
        raise CutError("; ".join(problems))
    return {name[len(coordinate) + 1 :]: data for name, data in archived.items()}


def install_runner(bundle_root: Path, members: Dict[str, bytes], installed: Path) -> Path:
    shutil.copytree(bundle_root, installed)
    target_os = json.loads((installed / "manifest.json").read_text(encoding="utf-8"))["target"]["os"]
    executable = installed.joinpath(*PurePosixPath(release_archive.runner_executable(target_os)).parts)
    executable.unlink(missing_ok=True)
    for rel, data in sorted(members.items()):
        path = installed.joinpath(*safe_member_path(rel).parts)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    executable.chmod(0o755)
    return executable


def runner_identity(executable: Path) -> dict:
    env = {key: value for key, value in os.environ.items() if key not in verify_install_prefix.DOCTOR_ENV_OVERRIDES}
    completed = subprocess.run([str(executable), "--version", "--json"], cwd=str(executable.parent), env=env, capture_output=True, timeout=120)
    if completed.returncode != 0:
        raise CutError(f"{executable.name} --version --json exited {completed.returncode}: {completed.stderr.decode('utf-8', 'replace').strip()[:200]}")
    try:
        document = json.loads(completed.stdout.decode("utf-8"))
        return {
            "source commit": document["commit"],
            "source dirty state": document["dirty"],
            "optimize mode": document["optimize"],
            "ABI revision": document["contract"]["binary_abi_revision"],
        }
    except (KeyError, TypeError, ValueError) as exc:
        raise CutError(f"{executable.name} --version --json printed no build identity ({exc!r})") from None


def check_runner(bundle_root: Path, runner: Path, work: Path) -> List[str]:
    bundle = release_archive.load_bundle(bundle_root, "agentcore")
    members = runner_members(runner)
    findings = runner_findings(runner.name, members, (bundle_root / "manifest.json").read_bytes())
    if not findings and runner.is_file():
        findings = runner_mode_findings(runner, bundle.target_os)
    if findings:
        return findings
    stated = json.loads(members[release_archive.RUNNER_MANIFEST].decode("utf-8"))
    installed = work / "with-runner"
    executable = install_runner(bundle_root, members, installed)
    expected = {
        "source commit": stated["source"]["commit"],
        "source dirty state": stated["source"]["dirty"],
        "optimize mode": stated["build"]["optimize"],
        "ABI revision": stated["agentcore"]["abi_revision"],
    }
    reported = runner_identity(executable)
    findings = [f"{runner.name}: the runner reports {what} {reported[what]!r}, its manifest says {wanted!r}" for what, wanted in expected.items() if reported[what] != wanted]
    return findings + verify_install_prefix.run_doctor(installed, release=True, executable="metacodes-runner")


def _library_digest(manifest: dict) -> str:
    shared = manifest["shared_library"]["path"]
    return next(item["sha256"] for item in manifest["files"] if item["path"] == shared)


WHEEL_PROGRAMS = ("rg", "metacodes-fs-helper")


def _check_wheel(path: Path, entry: contract.Release, libraries: Dict[str, str]) -> List[str]:
    expected = contract.python_version(entry.version)
    prefix = f"metacodes-{expected}-py3-none-"
    if not path.name.startswith(prefix) or not path.name.endswith(".whl"):
        return [f"{path.name} is not a wheel of AgentCore {entry.version} ({expected})"]
    tag = path.name[len(prefix) : -len(".whl")]
    members, archive_problems = _inspect_archive(path, allow_dirs=True)
    if archive_problems:
        return archive_problems
    findings = []
    metadata = contract.text_of(members.get(f"metacodes-{expected}.dist-info/METADATA", b""))
    if f"\nVersion: {expected}\n" not in metadata:
        findings.append(f"{path.name}: METADATA does not say Version: {expected}")
    if f"\nTag: py3-none-{tag}\n" not in contract.text_of(members.get(f"metacodes-{expected}.dist-info/WHEEL", b"")):
        findings.append(f"{path.name}: WHEEL does not carry its tag {tag}")
    init = contract.PY_INIT_VERSION_RE.findall(contract.text_of(members.get("metacodes/__init__.py", b"")))
    if [item[1] for item in init] != [expected]:
        findings.append(f"{path.name}: metacodes.__version__ is not {expected}")
    native = contract.ABI_MIRRORS["sdk/python/src/metacodes/_native.py"].findall(contract.text_of(members.get("metacodes/_native.py", b"")))
    if native != [str(entry.abi_revision)]:
        findings.append(f"{path.name}: the binding speaks ABI revision {native}, but AgentCore {entry.version} is {entry.abi_revision}")
    findings.extend(_check_packaged_library(path.name, members, "metacodes/_lib/", libraries.get(tag), f"platform tag {tag}"))
    if tag.startswith("win_"):
        if "metacodes/_lib/rg.exe" not in members:
            findings.append(f"{path.name}: missing metacodes/_lib/rg.exe")
    else:
        executable = executable_members(path)
        for name in WHEEL_PROGRAMS:
            member = f"metacodes/_lib/{name}"
            if member not in members:
                findings.append(f"{path.name}: missing {member}")
            elif member not in executable:
                findings.append(f"{path.name}: {member} is not executable")
    return findings


def _check_node(path: Path, entry: contract.Release, libraries: Dict[str, str]) -> List[str]:
    prefix = f"metacodes-node-{entry.version}-"
    if not path.name.startswith(prefix):
        return [f"{path.name} is not a Node package of AgentCore {entry.version}"]
    target_id = path.name[len(prefix) : -len(".tgz")]
    members, archive_problems = _inspect_archive(path, allow_dirs=True)
    if archive_problems:
        return archive_problems
    findings = []
    try:
        declared = json.loads(members["package/package.json"].decode("utf-8"))["version"]
    except (KeyError, ValueError) as exc:
        return [f"{path.name}: no package version ({exc})"]
    if declared != contract.node_version(entry.version):
        findings.append(f"{path.name}: package.json says {declared}, but AgentCore is {entry.version}")
    binding = contract.ABI_MIRRORS["sdk/node/index.js"].findall(contract.text_of(members.get("package/index.js", b"")))
    if binding != [str(entry.abi_revision)]:
        findings.append(f"{path.name}: the binding speaks ABI revision {binding}, but AgentCore {entry.version} is {entry.abi_revision}")
    findings.extend(_check_packaged_library(path.name, members, "package/prebuilds/", libraries.get(target_id), f"target {target_id}"))
    return findings


def _check_packaged_library(asset: str, members: Dict[str, bytes], prefix: str, expected: Optional[str], label: str) -> List[str]:
    if expected is None:
        return [f"{asset}: no AgentCore archive in this release for {label}"]
    found = [data for name, data in members.items() if name.startswith(prefix) and re.search(r"(^|/)(lib)?metask_agentcore\.(so|dylib|dll)$", name)]
    if len(found) != 1:
        return [f"{asset}: expected one AgentCore library, found {len(found)}"]
    if sha256_bytes(found[0]) != expected:
        return [f"{asset}: its library is not the one in the AgentCore archive for {label}"]
    return []


def _check_base_archive(path: Path, root: Path, entry: contract.Release) -> List[str]:
    expected_name = base_archive_name(entry.version)
    if path.name != expected_name:
        return [f"{path.name}: expected {expected_name} for AgentCore {entry.version}"]
    coordinate = f"{BASE_ARCHIVE_PREFIX}{entry.version}"
    prefix = f"{coordinate}/"
    members, archive_problems = _inspect_archive(path, allow_dirs=False)
    findings: List[str] = list(archive_problems)
    actual: Dict[str, bytes] = {}
    for name, data in members.items():
        if not name.startswith(prefix):
            findings.append(f"{path.name}: member {name!r} is outside {prefix}")
            continue
        actual[name[len(prefix) :]] = data
    try:
        expected = dict(base_package_entries(root))
    except CutError as exc:
        return [f"{path.name}: {exc}"]
    for rel in sorted(set(actual) - set(expected)):
        findings.append(f"{path.name}: unexpected member {rel}")
    for rel in sorted(set(expected) - set(actual)):
        findings.append(f"{path.name}: missing member {rel}")
    for rel in sorted(set(actual) & set(expected)):
        if actual[rel] != expected[rel]:
            findings.append(f"{path.name}: member {rel} does not match the tagged tree")
    for zon_rel in ("build.zig.zon", f"{BASE_VENDOR_HL}/build.zig.zon"):
        zon_bytes = actual.get(zon_rel)
        if zon_bytes is None:
            continue
        bad = _escaping_zon_paths(zon_bytes.decode("utf-8", "replace"))
        if bad:
            findings.append(f"{path.name}: {zon_rel} has non-self-contained .path dependencies: {', '.join(bad)}")
    return findings


def is_agentcore_asset(path: Path) -> bool:
    return path.name.startswith(("metask-agentcore-", "metacodes-node-", BASE_ARCHIVE_PREFIX, release_archive.RUNNER_PREFIX)) or path.name.endswith(".whl")


def verify_dist(
    root: Path,
    dist: Path,
    version: str,
    commit_of: Callable[[str], Optional[str]],
    published_sums: Iterable[Path] = (),
    platform_tag: Optional[Callable[[dict], str]] = None,
) -> List[str]:
    """Every deliverable of a formal AgentCore release, read back from the files
    about to be drafted: no development identifier, one AgentCore version with one
    ABI across every archive and package, each package around the very library of
    its archive, the source the ledger names, nothing of the main project, and
    nothing that contradicts a published artifact. Returns the findings."""
    if not contract.BARE_RE.match(version):
        return [f"AgentCore version {version!r} is not a final X.Y.Z; development builds are never drafted"]
    entry = contract.load_ledger(root).by_version(version)
    if entry is None:
        return [f"{contract.LEDGER} has no AgentCore {version}"]
    findings = []
    for rel, problem in ((contract.SDK_VERSION, contract.sdk_version(root) != entry.version), (contract.ABI_AUTHORITY, contract.abi_revision(root) != entry.abi_revision)):
        if problem:
            findings.append(f"{rel} disagrees with the ledger entry of AgentCore {entry.version}")
    findings.extend(contract.package_version_findings(root))
    if input_digest(root) != entry.input_digest:
        findings.append(f"this tree's AgentCore inputs differ from what {contract.LEDGER} records for {entry.version}")
    assets = assets_in(dist)
    for path in assets:
        if "-dev" in path.name or ".dev0" in path.name or "+" in path.name:
            findings.append(f"{path.name} carries a development version or a commit hash; a formal release does not")
        if not is_agentcore_asset(path):
            findings.append(f"{path.name} is not an AgentCore deliverable; an AgentCore release carries nothing else")
    sdk_archives = [p for p in assets if p.name.startswith("metask-agentcore-")]
    if not sdk_archives:
        findings.append("this release has no AgentCore archive")
    expected_commit = commit_of(entry.tag)
    if expected_commit is None:
        findings.append(f"no tag {entry.tag}, the release that builds AgentCore {entry.version}")
    tag_of = platform_tag or load_build_wheel().platform_tag
    wheel_libraries: Dict[str, str] = {}
    node_libraries: Dict[str, str] = {}
    sdk_targets = set()
    bundle_manifests: Dict[str, bytes] = {}
    for path in sdk_archives:
        manifest, archived, problems = _check_agentcore_archive(path, entry, expected_commit)
        findings.extend(problems)
        if not manifest or problems:
            continue
        sdk_targets.add(manifest["target"]["id"])
        bundle_manifests[manifest["target"]["id"]] = archived[f"metask-agentcore-{manifest['version']}-{manifest['target']['id']}/manifest.json"]
        wheel_libraries[tag_of(manifest["target"])] = _library_digest(manifest)
        node_libraries[manifest["target"]["id"]] = _library_digest(manifest)
    wheels = [p for p in assets if p.name.endswith(".whl")]
    nodes = [p for p in assets if p.name.startswith("metacodes-node-")]
    for path in wheels:
        findings.extend(_check_wheel(path, entry, wheel_libraries))
    for path in nodes:
        findings.extend(_check_node(path, entry, node_libraries))
    wheel_tags = {p.name[: -len(".whl")].rpartition("-")[2] for p in wheels}
    for tag in sorted(set(wheel_libraries) - wheel_tags):
        findings.append(f"this release has no Python wheel for {tag}")
    node_targets = {p.name[len(f"metacodes-node-{entry.version}-") : -len(".tgz")] for p in nodes}
    for target in sorted(sdk_targets - node_targets):
        findings.append(f"this release has no Node package for {target}")
    runner_targets = []
    for path in assets:
        if path.name.startswith(release_archive.RUNNER_PREFIX):
            runner_target, problems = _check_runner_archive(path, entry, expected_commit, bundle_manifests)
            findings.extend(problems)
            if runner_target is not None:
                runner_targets.append(runner_target)
    for target in sorted(sdk_targets - set(runner_targets)):
        findings.append(f"this release has no runner archive for {target}")
    for target in sorted({t for t in runner_targets if runner_targets.count(t) > 1}):
        findings.append(f"this release has {runner_targets.count(target)} runner archives for {target}")
    base_archives = [p for p in assets if p.name.startswith(BASE_ARCHIVE_PREFIX)]
    if len(base_archives) != 1:
        findings.append(f"this release must carry exactly one {BASE_ARCHIVE_PREFIX}<version>.tar.gz archive, found {len(base_archives)}")
    else:
        findings.extend(_check_base_archive(base_archives[0], root, entry))
    findings.extend(check_published(dist, published_sums))
    return findings


def _check_lean_archive(path: Path, expected_coordinate: str, is_windows: bool, members: Dict[str, bytes]) -> List[str]:
    findings, _, _ = verify_release_bundle.check_lean_archive_contents(path.name, expected_coordinate, is_windows, members)
    return findings


def verify_main_dist(root: Path, dist: Path, main_version: str, published_sums: Iterable[Path] = ()) -> List[str]:
    if not contract.BARE_RE.match(main_version):
        return [f"main-project version {main_version!r} is not a final X.Y.Z; development builds are never drafted"]
    revision = contract.abi_revision(root)
    findings = []
    prefix = f"metacodes-{main_version}-"
    lean_prefix = f"metacodes-lean-kernel-{main_version}-"
    assets = assets_in(dist)
    lean_assets: Dict[str, Path] = {}
    for path in assets:
        if is_agentcore_asset(path):
            findings.append(f"{path.name} is an AgentCore deliverable; AgentCore is released under its own tag")
        elif path.name.startswith(lean_prefix) and path.name.endswith((".tar.gz", ".tar.xz", ".zip")):
            lean_assets[path.name] = path
        elif not path.name.startswith(prefix):
            findings.append(f"{path.name} is not a metacodes {main_version} deliverable")
    units = [p for p in assets if p.name.startswith(prefix) and p.name.endswith((".tar.gz", ".tar.xz", ".zip")) and not p.name.endswith("-debug.tar.gz")]
    if not units:
        findings.append(f"this release has no metacodes {main_version} unit")
    expected_lean: Set[str] = set()
    for path in units:
        suffix = next(suffix for suffix in (".zip", ".tar.gz", ".tar.xz") if path.name.endswith(suffix))
        coordinate = path.name[: -len(suffix)]
        target_id = coordinate[len(prefix) :]
        expected_lean.add(f"{lean_prefix}{target_id}{suffix}")
        members, archive_problems = _inspect_archive(path, allow_dirs=True)
        if archive_problems:
            findings.extend(archive_problems)
            continue
        if suffix == ".tar.xz":
            sibling = path.with_name(f"{coordinate}.tar.gz")
            if not sibling.is_file():
                findings.append(f"{path.name} has no {sibling.name} beside it; installed versions read only the .tar.gz")
            elif _inspect_archive(sibling, allow_dirs=True)[0] != members:
                findings.append(f"{path.name} does not hold the files of {sibling.name}")
        manifest_bytes = members.get(f"{coordinate}/manifest.json")
        if manifest_bytes is None:
            findings.append(f"{path.name} has no manifest.json at its root")
            continue
        manifest = json.loads(manifest_bytes.decode("utf-8"))
        stated = (manifest.get("contract") or {}).get("binary_abi_revision")
        if stated != revision:
            findings.append(f"{path.name} states ABI revision {stated}, but {contract.ABI_AUTHORITY} at this release says {revision}")
    for name in sorted(expected_lean - set(lean_assets)):
        findings.append(f"this release is missing Lean kernel archive {name}")
    for name in sorted(set(lean_assets) - expected_lean):
        findings.append(f"unexpected Lean kernel archive with no matching CLI unit: {name}")
    for name, path in sorted(lean_assets.items()):
        suffix = next(suffix for suffix in (".zip", ".tar.gz", ".tar.xz") if name.endswith(suffix))
        coordinate = name[: -len(suffix)]
        members, archive_problems = _inspect_archive(path, allow_dirs=True)
        if archive_problems:
            findings.extend(archive_problems)
            continue
        if suffix == ".tar.xz":
            sibling = path.with_name(f"{coordinate}.tar.gz")
            if not sibling.is_file():
                findings.append(f"{path.name} has no {sibling.name} beside it")
            elif _inspect_archive(sibling, allow_dirs=True)[0] != members:
                findings.append(f"{path.name} does not hold the files of {sibling.name}")
        findings.extend(_check_lean_archive(path, coordinate, suffix == ".zip", members))
    findings.extend(check_published(dist, published_sums))
    return findings


# ---------------------------------------------------------------- rehearsal

REHEARSAL_PLACEHOLDER = "- Rehearsal placeholder (not a formal release)."


def _seed_rehearsal_changelog(root: Path, needs_migration: bool) -> None:
    text = common.read(root, contract.SDK_CHANGELOG)
    lines = text.splitlines()
    heads = [i for i, line in enumerate(lines) if line == common.UNRELEASED]
    if len(heads) != 1:
        return
    start = heads[0]
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    if any(line.strip() for line in lines[start + 1 : end]):
        return
    fragments, _ = common.collect_fragments(root, contract.SDK_FRAGMENTS_DIR, contract.SDK_SUBSECTIONS)
    frag_dir = root / contract.SDK_FRAGMENTS_DIR
    if not fragments:
        frag_dir.mkdir(parents=True, exist_ok=True)
        common.write(root, f"{contract.SDK_FRAGMENTS_DIR}/rehearsal.changed.md", REHEARSAL_PLACEHOLDER + "\n")
    if needs_migration and not fragments.get("Migration"):
        frag_dir.mkdir(parents=True, exist_ok=True)
        common.write(root, f"{contract.SDK_FRAGMENTS_DIR}/rehearsal.migration.md", REHEARSAL_PLACEHOLDER + "\n")


def _rehearsal_zig_env(root: Path) -> dict[str, str]:
    env = dict(os.environ)
    if env.get("WARM_CACHE") == "true":
        return env
    for key in ("ZIG_LOCAL_CACHE_DIR", "ZIG_GLOBAL_CACHE_DIR"):
        value = env.get(key)
        if value and not Path(value).is_absolute():
            env[key] = str((root / value).resolve())
    if not env.get("ZIG_LOCAL_CACHE_DIR") and (root / ".zig-cache").is_dir():
        env["ZIG_LOCAL_CACHE_DIR"] = str((root / ".zig-cache").resolve())
    return env


def rehearse(root: Path, target: str, work: Path, zig: str = "zig", optimize: str = "ReleaseSafe") -> str:
    """Prove the formal path on the real build without releasing anything: in a
    scratch worktree, finalize AgentCore as a cut would, commit and tag locally,
    build the stable archive through the real `agentcore:archive`, package the
    languages, and pass the door. Nothing leaves the scratch directory, and the
    worktree and the local tag are removed. Returns what happened: a tree that is
    already a release, or whose AgentCore is unchanged, has nothing to build."""
    if not contract.is_dev(contract.sdk_version(root)):
        return f"nothing to rehearse: this tree already carries AgentCore {contract.sdk_version(root)}"
    tree = work / "tree"
    dist = work / "dist"
    tag = None
    common.run(["git", "worktree", "add", "--detach", "--quiet", str(tree), "HEAD"], root)
    try:
        ledger = contract.load_ledger(tree)
        if ledger.latest is not None and input_digest(tree) == ledger.latest.input_digest:
            return f"nothing to rehearse: AgentCore is unchanged since {ledger.latest.version}"
        plan = plan_cut(tree)
        _seed_rehearsal_changelog(tree, changed_abi(ledger, plan.abi_revision))
        apply_cut(tree, plan.version, "2000-01-01")
        common.run(["git", "-c", "user.name=rehearsal", "-c", "user.email=rehearsal@metacodes.invalid", "commit", "-q", "-am", "rehearsal: formal AgentCore"], tree)
        tag = contract.release_tag(plan.version)
        common.run(["git", "tag", tag], tree)
        prefix = work / "sdk"
        kernels_prefix = work / "kernels"
        zig_env = _rehearsal_zig_env(root)
        subprocess.run(
            [zig, "build", "kernels:stage", "-Dlean-kernels=on", f"-Doptimize={optimize}", "--prefix", str(kernels_prefix)],
            cwd=str(tree),
            env=zig_env,
            check=True,
        )
        pins = kernel_pins.pins(kernels_prefix)
        subprocess.run(
            [zig, "build", "agentcore:archive", "agentcore:runner-archive", f"-Dtarget={target}", f"-Doptimize={optimize}", "--prefix", str(prefix), f"-Dagentcore-archive-dir={dist}", *pins],
            cwd=str(tree),
            env=zig_env,
            check=True,
        )
        package_languages(prefix, dist, node=True, formal=True, root=tree)
        package_base(tree, dist, version=plan.version)
        findings = verify_dist(
            tree,
            dist,
            plan.version,
            lambda name: common.run(["git", "rev-parse", f"{name}^{{commit}}"], tree).strip(),
        )
        if findings:
            raise CutError("the rehearsed release was refused:\n  " + "\n  ".join(findings))
        bundle_archives = [p for p in assets_in(dist) if p.name.startswith("metask-agentcore-")]
        if len(bundle_archives) == 1:
            bundle_root = unpack_locked(bundle_archives[0], lock_of(bundle_archives[0], REPOSITORY), work / "unpacked")
            doctor_findings = verify_install_prefix.run_doctor(bundle_root, release=True, executable="metacodes-runner")
            if doctor_findings:
                raise CutError("the rehearsed AgentCore runner failed doctor:\n  " + "\n  ".join(doctor_findings))
            runner_archives = [p for p in assets_in(dist) if p.name.startswith(release_archive.RUNNER_PREFIX)]
            if len(runner_archives) != 1:
                raise CutError(f"the rehearsed release has {len(runner_archives)} runner archives, not one")
            checked = work / "runner-check"
            checked.mkdir()
            runner_problems = check_runner(bundle_root, runner_archives[0], checked)
            if runner_problems:
                raise CutError("the rehearsed runner archive failed its check:\n  " + "\n  ".join(runner_problems))
        base_archives = [p for p in assets_in(dist) if p.name.startswith(BASE_ARCHIVE_PREFIX)]
        if len(base_archives) == 1:
            verify_base_consumer(tree, base_archives[0], work / "base-consumer", zig=zig)
        return f"rehearsed a formal AgentCore {plan.version} for {target}: {len(assets_in(dist))} deliverables passed"
    finally:
        subprocess.run(["git", "-C", str(root), "worktree", "remove", "--force", str(tree)], capture_output=True, check=False)
        if tag is not None:
            subprocess.run(["git", "-C", str(root), "tag", "-d", tag], capture_output=True, check=False)


# ---------------------------------------------------------------- command line


def main_version_of(root: Path) -> str:
    match = common.ZON_VERSION_RE.search(common.read(root, common.ZON))
    if match is None:
        raise CutError(f"{common.ZON}: no .version declaration")
    return match.group(2)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo-root", type=Path, default=ROOT)
    commands = parser.add_subparsers(dest="command", required=True)
    package = commands.add_parser("package-languages")
    package.add_argument("--sdk-prefix", type=Path, required=True)
    package.add_argument("--dist", type=Path, required=True)
    package.add_argument("--node", action="store_true")
    base_pkg = commands.add_parser("package-base")
    base_pkg.add_argument("--dist", type=Path, required=True)
    base_pkg.add_argument("--sdk-prefix", type=Path)
    base_pkg.add_argument("--version")
    base_pkg.add_argument("--verify-consumer", action="store_true")
    base_pkg.add_argument("--zig", default="zig")
    sums = commands.add_parser("fetch-published-sums")
    sums.add_argument("--out", type=Path, required=True)
    sums.add_argument("--skip", required=True, help="the tag being released, whose draft is not yet published")
    door = commands.add_parser("verify-dist")
    door.add_argument("--product", choices=PRODUCTS, required=True)
    door.add_argument("--dist", type=Path, required=True)
    door.add_argument("--published-sums", type=Path)
    runner_check = commands.add_parser("check-runner", help="run doctor with a separate runner in place of the one a copy of the bundle carries")
    runner_check.add_argument("--bundle", type=Path, required=True, help="unpacked AgentCore bundle; it is copied, never changed")
    runner_check.add_argument("--runner", type=Path, required=True, help="agentcore-runner archive, or the directory agentcore:runner stages")
    run_it = commands.add_parser("rehearse")
    run_it.add_argument("--target", required=True)
    run_it.add_argument("--work", type=Path, required=True)
    commands.add_parser("digest", help="print the AgentCore input digest of this tree")
    tagged = commands.add_parser("release-check", help="refuse a tree whose AgentCore inputs or version are not the ledger's entry for --version")
    tagged.add_argument("--version", required=True)
    locked = commands.add_parser("fetch-bundle", help="download the bundle a lock entry pins, verify it and unpack it")
    locked.add_argument("--lock", type=Path, required=True)
    locked.add_argument("--out", type=Path, required=True)
    locked.add_argument("--link-consumer", action="store_true", help=f"then link {CONSUMER_BUILD} against it")
    locked.add_argument("--zig", default="zig")
    locked.add_argument("--wait-published", type=float, default=0.0, metavar="SECONDS",
                        help="ask again for up to SECONDS while the bundle is not listed or not downloadable yet (the job that just uploaded it)")
    pin = commands.add_parser("lock", help="print the lock entry of a local archive or of a published bundle")
    source = pin.add_mutually_exclusive_group(required=True)
    source.add_argument("--archive", type=Path)
    source.add_argument("--commit")
    source.add_argument("--version")
    pin.add_argument("--target")
    pin.add_argument("--repository", default=REPOSITORY)
    args = parser.parse_args(argv)
    root = args.repo_root
    try:
        if args.command == "digest":
            print(input_digest(root))
        elif args.command == "release-check":
            findings = tag_findings(root, args.version)
            if findings:
                for finding in findings:
                    print(f"agentcore_release: {finding}", file=sys.stderr)
                return 1
            print(f"the AgentCore inputs are what {contract.LEDGER} records for {args.version}")
        elif args.command == "package-languages":
            args.dist.mkdir(parents=True, exist_ok=True)
            formal = not contract.is_dev(contract.sdk_version(root))
            for path in package_languages(args.sdk_prefix, args.dist, args.node, formal=formal, root=root):
                print(path)
        elif args.command == "package-base":
            args.dist.mkdir(parents=True, exist_ok=True)
            archive = package_base(root, args.dist, sdk_prefix=args.sdk_prefix, version=args.version)
            print(archive)
            if args.verify_consumer:
                with tempfile.TemporaryDirectory() as scratch:
                    package_hash = verify_base_consumer(root, archive, Path(scratch) / "base-consumer", zig=args.zig)
                print(package_hash)
        elif args.command == "fetch-published-sums":
            for path in fetch_published_sums(args.out, args.skip):
                print(path)
        elif args.command == "verify-dist":
            published = sorted(args.published_sums.glob("*-SHA256SUMS")) if args.published_sums else []
            if args.product == "agentcore":
                findings = verify_dist(
                    root,
                    args.dist,
                    contract.sdk_version(root),
                    lambda tag: common.run(["git", "rev-parse", "--verify", "--quiet", f"{tag}^{{commit}}"], root, check=False).strip() or None,
                    published,
                )
            else:
                findings = verify_main_dist(root, args.dist, main_version_of(root), published)
            if findings:
                for finding in findings:
                    print(f"agentcore_release: {finding}", file=sys.stderr)
                return 1
            print(f"{len(assets_in(args.dist))} deliverables are one consistent release")
        elif args.command == "check-runner":
            with tempfile.TemporaryDirectory() as scratch:
                findings = check_runner(args.bundle.resolve(), args.runner.resolve(), Path(scratch))
            if findings:
                for finding in findings:
                    print(f"agentcore_release: {finding}", file=sys.stderr)
                return 1
            print(f"{args.runner.name} passes doctor in {args.bundle.resolve().name}")
        elif args.command == "rehearse":
            args.work.mkdir(parents=True, exist_ok=True)
            print(rehearse(root, args.target, args.work))
        elif args.command == "fetch-bundle":
            lock = parse_lock(json.loads(args.lock.read_text(encoding="utf-8")))
            bundle = fetch_bundle(lock, args.out.resolve(), lambda pin, work: gh_candidates(pin, work, root), args.wait_published)
            print(bundle)
            if args.link_consumer:
                subprocess.run(consumer_link_argv(bundle, args.zig, root), cwd=str(root), check=True)
        elif args.command == "lock":
            if args.archive is not None:
                lock = lock_of(args.archive, args.repository)
            elif args.target is None:
                parser.error("lock --commit or --version needs --target")
            else:
                lock = lock_remote(make_pin(args.repository, args.target, args.commit, args.version), lambda pin, work: gh_candidates(pin, work, root))
            print(json.dumps(lock.as_json(), indent=2))
    except (CutError, OSError, subprocess.CalledProcessError, ValueError) as exc:
        print(f"agentcore_release: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
