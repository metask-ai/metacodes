#!/usr/bin/env python3
from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Callable, Dict, List, Optional, Sequence, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract as contract  # noqa: E402  (same directory, stdlib only)
from release_common import CutError  # noqa: E402  (same directory, stdlib only)

SCOPE = "@metask-labs"
GITHUB_REPOSITORY = "metask-ai/metacodes"
REPOSITORY = {"type": "git", "url": "git+https://github.com/metask-ai/metacodes.git"}
HOMEPAGE = "https://github.com/metask-ai/metacodes"
AUTHOR = "Metask Lab"
LICENSE = "MIT"
PLACEHOLDER_VERSION = "0.0.0-placeholder"
REGISTRY_POLL_SECONDS = 10
REGISTRY_POLL_ATTEMPTS = 60
MINIMUM_NPM = (11, 5, 1)
STABLE_VERSION = re.compile(r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")
NPM_PLATFORMS: Dict[str, Tuple[str, str]] = {
    "aarch64-macos": ("darwin", "arm64"),
    "x86_64-macos": ("darwin", "x64"),
    "x86_64-linux-gnu": ("linux", "x64"),
    "aarch64-linux-gnu": ("linux", "arm64"),
    "x86_64-windows-gnu": ("win32", "x64"),
    "x86_64-windows-msvc": ("win32", "x64"),
}
POSIX_TARGETS = ("aarch64-macos", "x86_64-macos", "x86_64-linux-gnu", "aarch64-linux-gnu")
PLAN_FILE = "packages.json"

AGENTCORE_LOADER = """'use strict';

const name = `@metask-labs/agentcore-${process.platform}-${process.arch}`;
let platformPackage;
try {
  platformPackage = require.resolve(name);
} catch {
  throw new Error(`@metask-labs/agentcore: no build for ${process.platform}-${process.arch} (${name} is not installed; it is an optional dependency, so check that optional dependencies were not omitted)`);
}
module.exports = require(platformPackage);
"""

METACODES_LAUNCHER = """#!/usr/bin/env node
'use strict';

const { spawn } = require('node:child_process');
const os = require('node:os');
const path = require('node:path');

const name = `@metask-labs/metacodes-${process.platform}-${process.arch}`;
let root;
try {
  root = path.dirname(require.resolve(`${name}/package.json`));
} catch {
  console.error(`metacodes: no build for ${process.platform}-${process.arch} (${name} is not installed; it is an optional dependency, so check that optional dependencies were not omitted)`);
  process.exit(1);
}
const executable = path.join(root, 'unit', 'bin', process.platform === 'win32' ? 'metacodes.exe' : 'metacodes');
let requested = null;
for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) {
  process.on(signal, () => {
    requested ??= signal;
    child.kill(signal);
  });
}
const child = spawn(executable, process.argv.slice(2), { stdio: 'inherit' });
child.on('error', (error) => {
  console.error(`metacodes: cannot start ${executable}: ${error.message}`);
  process.exit(1);
});
child.on('exit', (code, signal) => {
  if (signal && requested === null) {
    process.removeAllListeners(signal);
    process.kill(process.pid, signal);
    return;
  }
  if (signal) {
    process.exit(128 + os.constants.signals[signal]);
  }
  process.exit(code === null ? 1 : code);
});
"""


class NpmError(Exception):
    pass


@dataclass(frozen=True)
class Product:
    name: str
    description: str
    targets: Tuple[str, ...]


AGENTCORE = Product("agentcore", "Embed the metacodes agent runtime (AgentCore C ABI) in Node.js", POSIX_TARGETS + ("x86_64-windows-msvc",))
AGENTCORE_SDK = Product("agentcore-sdk", "The AgentCore C ABI SDK bundle for C, Zig and Rust hosts", AGENTCORE.targets)
METACODES = Product("metacodes", "metacodes, the coding agent CLI", POSIX_TARGETS + ("x86_64-windows-gnu",))
PRODUCTS = (AGENTCORE, AGENTCORE_SDK, METACODES)
RELEASES = ((AGENTCORE, AGENTCORE_SDK), (METACODES,))


@dataclass(frozen=True)
class Package:
    name: str
    version: str
    directory: Path


def platform_suffix(target: str) -> str:
    os_name, cpu = NPM_PLATFORMS[target]
    return f"{os_name}-{cpu}"


def package_name(product: Product, target: Optional[str] = None) -> str:
    base = f"{SCOPE}/{product.name}"
    return base if target is None else f"{base}-{platform_suffix(target)}"


def product_package_names(product: Product) -> List[str]:
    return [package_name(product, target) for target in product.targets] + [package_name(product)]


def all_package_names() -> List[str]:
    return [name for product in PRODUCTS for name in product_package_names(product)]


def release_package_names(products: Sequence[Product]) -> List[str]:
    return [name for product in products for name in product_package_names(product)]


def safe_member(name: str, strip: str) -> Optional[PurePosixPath]:
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or "\\" in name:
        raise NpmError(f"unsafe archive member: {name!r}")
    if not path.parts or path.parts[0] != strip:
        raise NpmError(f"archive member {name!r} is outside {strip}/")
    inner = path.parts[1:]
    return PurePosixPath(*inner) if inner else None


def write_member(destination: Path, relative: PurePosixPath, data: bytes, executable: bool) -> None:
    target = destination.joinpath(*relative.parts)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(data)
    target.chmod(0o755 if executable else 0o644)


def extract_tar(archive: Path, strip: str, destination: Path) -> None:
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar.getmembers():
            relative = safe_member(member.name, strip)
            if relative is None or member.isdir():
                continue
            if not member.isfile():
                raise NpmError(f"{archive.name}: {member.name} is not a regular file")
            data = tar.extractfile(member).read()
            write_member(destination, relative, data, bool(member.mode & stat.S_IXUSR))


def extract_zip(archive: Path, strip: str, destination: Path) -> None:
    with zipfile.ZipFile(archive) as bundle:
        for info in bundle.infolist():
            relative = safe_member(info.filename, strip)
            if relative is None or info.is_dir():
                continue
            write_member(destination, relative, bundle.read(info), info.filename.endswith(".exe"))


def write_json(path: Path, value: dict) -> None:
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def common_fields(name: str, version: str, description: str) -> dict:
    return {
        "name": name,
        "version": version,
        "description": description,
        "license": LICENSE,
        "author": AUTHOR,
        "homepage": HOMEPAGE,
        "repository": REPOSITORY,
    }


def one_version(found: Dict[str, Tuple[str, Path]], kind: str) -> str:
    versions = sorted({version for version, _ in found.values()})
    if len(versions) != 1:
        raise NpmError(f"expected one {kind} version in the release assets, found {versions}")
    return versions[0]


def npm_package_version(coordinate: str) -> str:
    try:
        base, development = contract.base_of_built(coordinate)
    except CutError as error:
        raise NpmError(str(error)) from error
    return contract.node_version(f"{base}-dev" if development else base)


def find_assets(dist: Path, prefix: str, suffixes: Sequence[str], product: Product) -> Dict[str, Tuple[str, Path]]:
    found: Dict[str, Tuple[str, Path]] = {}
    for target in product.targets:
        target_pattern = r"x86_64-windows-(?:msvc|gnu)" if target == "x86_64-windows-msvc" else re.escape(target)
        pattern = re.compile(rf"^{re.escape(prefix)}(?P<version>[0-9][0-9A-Za-z.+-]*)-{target_pattern}(?:{'|'.join(map(re.escape, suffixes))})$")
        matches = [(m.group("version"), path) for path in sorted(dist.iterdir()) for m in [pattern.match(path.name)] if m]
        if not matches:
            raise NpmError(f"no {product.name} asset for {target} in {dist}")
        if len(matches) > 1:
            raise NpmError(f"two {product.name} assets for {target}: {', '.join(path.name for _, path in matches)}")
        found[target] = matches[0]
    return found


def stage_agentcore(dist: Path, out: Path) -> List[Package]:
    found = find_assets(dist, "metacodes-node-", [".tgz"], AGENTCORE)
    version = npm_package_version(one_version(found, "AgentCore"))
    packages = []
    for target in AGENTCORE.targets:
        os_name, cpu = NPM_PLATFORMS[target]
        name = package_name(AGENTCORE, target)
        directory = out / name.split("/")[1]
        extract_tar(found[target][1], "package", directory)
        original = json.loads((directory / "package.json").read_text(encoding="utf-8"))
        if original.get("version") != version:
            raise NpmError(f"{found[target][1].name} declares version {original.get('version')}, not {version}")
        manifest = common_fields(name, version, f"{AGENTCORE.description} ({os_name}-{cpu} build)")
        manifest.update({
            "main": original["main"],
            "types": original["types"],
            "engines": original["engines"],
            "os": [os_name],
            "cpu": [cpu],
            "files": original["files"],
            "keywords": original.get("keywords", []),
        })
        write_json(directory / "package.json", manifest)
        packages.append(Package(name, version, directory))
    main = out / AGENTCORE.name
    main.mkdir(parents=True)
    first = packages[0].directory
    shutil.copyfile(first / "index.d.ts", main / "index.d.ts")
    shutil.copyfile(first / "README.md", main / "README.md")
    (main / "index.js").write_text(AGENTCORE_LOADER, encoding="utf-8")
    manifest = common_fields(package_name(AGENTCORE), version, AGENTCORE.description)
    manifest.update({
        "main": "index.js",
        "types": "index.d.ts",
        "engines": json.loads((first / "package.json").read_text(encoding="utf-8"))["engines"],
        "os": sorted({NPM_PLATFORMS[target][0] for target in AGENTCORE.targets}),
        "files": ["index.js", "index.d.ts", "README.md"],
        "optionalDependencies": {package.name: version for package in packages},
    })
    write_json(main / "package.json", manifest)
    packages.append(Package(package_name(AGENTCORE), version, main))
    return packages


def stage_agentcore_sdk(dist: Path, out: Path, root: Path) -> List[Package]:
    found = find_assets(dist, "metask-agentcore-", [".tar.gz", ".zip"], AGENTCORE_SDK)
    coordinate = one_version(found, "AgentCore SDK")
    version = npm_package_version(coordinate)
    packages = []
    for target in AGENTCORE_SDK.targets:
        os_name, cpu = NPM_PLATFORMS[target]
        name = package_name(AGENTCORE_SDK, target)
        directory = out / name.split("/")[1]
        archive = found[target][1]
        if archive.name.endswith(".zip"):
            extract_zip(archive, archive.name[: -len(".zip")], directory / "bundle")
        else:
            extract_tar(archive, archive.name[: -len(".tar.gz")], directory / "bundle")
        bundle = json.loads((directory / "bundle" / "manifest.json").read_text(encoding="utf-8"))
        identity = (bundle.get("version"), bundle.get("target", {}).get("id"))
        if identity != (coordinate, target):
            raise NpmError(f"{archive.name} holds the bundle of {identity[0]} for {identity[1]}, not {coordinate} for {target}")
        (directory / "README.md").write_text(f"The {os_name}-{cpu} bundle of `{package_name(AGENTCORE_SDK)}`. Install that package instead.\n", encoding="utf-8")
        manifest = common_fields(name, version, f"{AGENTCORE_SDK.description} ({os_name}-{cpu} bundle)")
        manifest.update({"os": [os_name], "cpu": [cpu], "files": ["bundle/", "README.md"]})
        write_json(directory / "package.json", manifest)
        packages.append(Package(name, version, directory))
    source = root / "sdk" / "npm" / AGENTCORE_SDK.name
    template = json.loads((source / "package.json").read_text(encoding="utf-8"))
    main = out / AGENTCORE_SDK.name
    main.mkdir(parents=True)
    for file in template["files"]:
        shutil.copyfile(source / file, main / file)
    manifest = common_fields(package_name(AGENTCORE_SDK), version, template["description"])
    manifest.update({key: template[key] for key in ("main", "types", "files", "engines", "keywords")})
    manifest.update({
        "os": sorted({NPM_PLATFORMS[target][0] for target in AGENTCORE_SDK.targets}),
        "optionalDependencies": {package.name: version for package in packages},
    })
    write_json(main / "package.json", manifest)
    packages.append(Package(package_name(AGENTCORE_SDK), version, main))
    return packages


def stage_metacodes(dist: Path, out: Path, root: Path) -> List[Package]:
    found = find_assets(dist, "metacodes-", [".tar.gz", ".zip"], METACODES)
    coordinate = one_version(found, "metacodes")
    version = npm_package_version(coordinate)
    packages = []
    for target in METACODES.targets:
        os_name, cpu = NPM_PLATFORMS[target]
        name = package_name(METACODES, target)
        directory = out / name.split("/")[1]
        archive = found[target][1]
        strip = f"metacodes-{coordinate}-{target}"
        if archive.name.endswith(".zip"):
            extract_zip(archive, strip, directory / "unit")
        else:
            extract_tar(archive, strip, directory / "unit")
        executable = "metacodes.exe" if os_name == "win32" else "metacodes"
        if not (directory / "unit" / "bin" / executable).is_file():
            raise NpmError(f"{archive.name} has no bin/{executable}")
        (directory / "README.md").write_text(f"The {os_name}-{cpu} build of `{package_name(METACODES)}`. Install that package instead.\n", encoding="utf-8")
        manifest = common_fields(name, version, f"{METACODES.description} ({os_name}-{cpu} build)")
        manifest.update({"os": [os_name], "cpu": [cpu], "files": ["unit/", "README.md"], "preferUnplugged": True})
        write_json(directory / "package.json", manifest)
        packages.append(Package(name, version, directory))
    main = out / METACODES.name
    (main / "bin").mkdir(parents=True)
    (main / "bin" / "metacodes.js").write_text(METACODES_LAUNCHER, encoding="utf-8")
    (main / "bin" / "metacodes.js").chmod(0o755)
    shutil.copyfile(root / "README.md", main / "README.md")
    manifest = common_fields(package_name(METACODES), version, METACODES.description)
    manifest.update({
        "bin": {"metacodes": "bin/metacodes.js"},
        "engines": {"node": ">=18"},
        "os": sorted({NPM_PLATFORMS[target][0] for target in METACODES.targets}),
        "files": ["bin/", "README.md"],
        "optionalDependencies": {package.name: version for package in packages},
    })
    write_json(main / "package.json", manifest)
    packages.append(Package(package_name(METACODES), version, main))
    return packages


def stage(dist: Path, out: Path, root: Path, products: Sequence[str] = ("agentcore", "metacodes")) -> List[Package]:
    if out.exists() and any(out.iterdir()):
        raise NpmError(f"{out} is not empty")
    out.mkdir(parents=True, exist_ok=True)
    packages = []
    if "agentcore" in products:
        packages += stage_agentcore(dist, out)
        packages += stage_agentcore_sdk(dist, out, root)
    if "metacodes" in products:
        packages += stage_metacodes(dist, out, root)
    return packages


Runner = Callable[[Sequence[str], Optional[Path]], subprocess.CompletedProcess]


def run(argv: Sequence[str], cwd: Optional[Path] = None) -> subprocess.CompletedProcess:
    return subprocess.run(list(argv), cwd=None if cwd is None else str(cwd), capture_output=True, text=True)


def run_attached(argv: Sequence[str], cwd: Optional[Path] = None) -> subprocess.CompletedProcess:
    return subprocess.run(list(argv), cwd=None if cwd is None else str(cwd))


def npm() -> str:
    return shutil.which("npm") or "npm"


def pack(packages: Sequence[Package], out: Path, runner: Runner = run) -> List[dict]:
    out.mkdir(parents=True, exist_ok=True)
    plan = []
    for package in packages:
        result = runner([npm(), "pack", "--json", "--pack-destination", str(out.resolve())], package.directory)
        if result.returncode != 0:
            raise NpmError(f"npm pack {package.name} failed: {result.stderr.strip()}")
        report = json.loads(result.stdout)
        entries = report if isinstance(report, list) else list(report.values())
        filename = entries[0]["filename"]
        plan.append({"name": package.name, "version": package.version, "file": Path(filename).name})
    write_json(out / PLAN_FILE, {"packages": plan})
    return plan


def read_plan(directory: Path) -> List[dict]:
    plan = json.loads((directory / PLAN_FILE).read_text(encoding="utf-8"))["packages"]
    publishing_orders = [all_package_names()] + [product_package_names(product) for product in PRODUCTS] + [release_package_names(release) for release in RELEASES]
    if [entry["name"] for entry in plan] not in publishing_orders:
        raise NpmError(f"{PLAN_FILE} does not list the npm packages in publishing order")
    return plan


def npm_version(runner: Runner = run) -> Tuple[int, ...]:
    result = runner([npm(), "--version"], None)
    match = re.match(r"^(\d+)\.(\d+)\.(\d+)", result.stdout.strip())
    if result.returncode != 0 or match is None:
        raise NpmError(f"cannot read the npm version: {result.stderr.strip() or result.stdout.strip()}")
    return tuple(int(part) for part in match.groups())


def published(name: str, version: str, runner: Runner = run) -> bool:
    result = runner([npm(), "view", f"{name}@{version}", "version", "--json"], None)
    if result.returncode == 0:
        return bool(result.stdout.strip())
    if "E404" in result.stderr:
        return False
    raise NpmError(f"npm view {name}@{version} failed: {result.stderr.strip()}")


def dist_tag(version: str) -> str:
    return "latest" if STABLE_VERSION.match(version) else "next"


def publish(directory: Path, dry_run: bool, runner: Runner = run, manual: bool = False, attached: Runner = run_attached) -> List[str]:
    plan = read_plan(directory)
    if not dry_run:
        if not manual and npm_version(runner) < MINIMUM_NPM:
            raise NpmError(f"trusted publishing needs npm {'.'.join(map(str, MINIMUM_NPM))} or newer")
        unstable = [f"{entry['name']}@{entry['version']}" for entry in plan if not STABLE_VERSION.match(entry["version"])]
        if unstable:
            raise NpmError(f"only X.Y.Z versions are published: {', '.join(unstable)}")
    done = []
    for entry in plan:
        spec = f"{entry['name']}@{entry['version']}"
        if not dry_run and published(entry["name"], entry["version"], runner):
            done.append(f"{spec} already published")
            continue
        argv = [npm(), "publish", str((directory / entry["file"]).resolve()), "--access", "public", "--tag", dist_tag(entry["version"])]
        if dry_run:
            argv.append("--dry-run")
        elif not manual:
            argv.append("--provenance")
        result = (attached if manual and not dry_run else runner)(argv, None)
        if result.returncode != 0:
            raise NpmError(f"npm publish {spec} failed: {(result.stderr or '').strip()}")
        done.append(f"{spec} {'checked' if dry_run else 'published'}")
    return done


def release_patterns(tag: str) -> List[str]:
    if tag.startswith("agentcore-v"):
        names = [f"metacodes-node-*-{target}.tgz" for target in AGENTCORE.targets]
        names.append("metacodes-node-*-x86_64-windows-gnu.tgz")
        names += [f"metask-agentcore-[0-9]*-{target}{'.zip' if '-windows-' in target else '.tar.gz'}" for target in AGENTCORE_SDK.targets]
    else:
        names = [f"metacodes-[0-9]*-{target}{'.zip' if target.endswith('windows-gnu') else '.tar.gz'}" for target in METACODES.targets]
    return [pattern for name in names for pattern in (name, name + ".sha256")]


def verify_checksums(dist: Path) -> List[str]:
    checked = []
    for sidecar in sorted(dist.glob("*.sha256")):
        target = dist / sidecar.name[: -len(".sha256")]
        if not target.is_file():
            continue
        expected = sidecar.read_text(encoding="utf-8").split()[0]
        if hashlib.sha256(target.read_bytes()).hexdigest() != expected:
            raise NpmError(f"{target.name} does not match {sidecar.name}")
        checked.append(f"{target.name} sha256 ok")
    return checked


def fetch(tags: Sequence[str], dist: Path, attached: Runner = run_attached) -> List[str]:
    dist.mkdir(parents=True, exist_ok=True)
    for tag in tags:
        argv = [shutil.which("gh") or "gh", "release", "download", tag, "-R", GITHUB_REPOSITORY, "-D", str(dist), "--skip-existing"]
        for pattern in release_patterns(tag):
            argv += ["-p", pattern]
        if attached(argv, None).returncode != 0:
            raise NpmError(f"gh release download {tag} failed")
    return verify_checksums(dist)


def deprecated(name: str, version: str, runner: Runner = run) -> bool:
    result = runner([npm(), "view", f"{name}@{version}", "deprecated", "--json"], None)
    if result.returncode != 0:
        raise NpmError(f"npm view {name}@{version} deprecated failed: {result.stderr.strip()}")
    return bool(result.stdout.strip())


def wait_until_published(name: str, version: str, runner: Runner = run, sleep: Callable[[float], None] = time.sleep) -> None:
    for _ in range(REGISTRY_POLL_ATTEMPTS):
        if published(name, version, runner):
            return
        sleep(REGISTRY_POLL_SECONDS)
    raise NpmError(f"{name}@{version} is still not visible on the registry after {REGISTRY_POLL_ATTEMPTS * REGISTRY_POLL_SECONDS} seconds; run bootstrap again later")


def bootstrap(runner: Runner = run, attached: Runner = run_attached, sleep: Callable[[float], None] = time.sleep) -> List[str]:
    done = []
    for name in all_package_names():
        if published(name, PLACEHOLDER_VERSION, runner):
            done.append(f"{name} already reserved")
            continue
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            write_json(directory / "package.json", common_fields(name, PLACEHOLDER_VERSION, "Reserved for a metacodes release published from GitHub Actions"))
            (directory / "README.md").write_text(f"`{name}` is published by https://github.com/metask-ai/metacodes. This placeholder holds no code.\n", encoding="utf-8")
            if attached([npm(), "publish", "--access", "public", "--tag", "placeholder"], directory).returncode != 0:
                raise NpmError(f"npm publish {name} failed")
        done.append(f"{name} reserved")
    for name in all_package_names():
        wait_until_published(name, PLACEHOLDER_VERSION, runner, sleep)
        if deprecated(name, PLACEHOLDER_VERSION, runner):
            continue
        if attached([npm(), "deprecate", f"{name}@{PLACEHOLDER_VERSION}", "Placeholder with no code; install a released version"], None).returncode != 0:
            raise NpmError(f"npm deprecate {name} failed")
        done.append(f"{name}@{PLACEHOLDER_VERSION} deprecated")
    return done


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="npm_publish.py")
    commands = parser.add_subparsers(dest="command", required=True)
    stage_parser = commands.add_parser("stage")
    stage_parser.add_argument("--dist", type=Path, required=True)
    stage_parser.add_argument("--work", type=Path, required=True)
    stage_parser.add_argument("--out", type=Path, required=True)
    stage_parser.add_argument("--product", choices=("agentcore", "metacodes", "all"), default="all")
    publish_parser = commands.add_parser("publish")
    publish_parser.add_argument("--packages", type=Path, required=True)
    publish_parser.add_argument("--dry-run", action="store_true")
    publish_parser.add_argument("--manual", action="store_true")
    fetch_parser = commands.add_parser("fetch")
    fetch_parser.add_argument("--tag", action="append", required=True)
    fetch_parser.add_argument("--dist", type=Path, required=True)
    commands.add_parser("bootstrap")
    commands.add_parser("names")
    args = parser.parse_args(argv)
    root = Path(__file__).resolve().parents[1]
    try:
        if args.command == "stage":
            lines = [f"{entry['name']}@{entry['version']} {entry['file']}" for entry in pack(stage(args.dist, args.work, root, ("agentcore", "metacodes") if args.product == "all" else (args.product,)), args.out)]
        elif args.command == "publish":
            lines = publish(args.packages, args.dry_run, manual=args.manual)
        elif args.command == "fetch":
            lines = fetch(args.tag, args.dist)
        elif args.command == "bootstrap":
            lines = bootstrap()
        else:
            lines = all_package_names()
    except NpmError as error:
        print(f"npm_publish.py: {error}", file=sys.stderr)
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
