from __future__ import annotations

import hashlib
import io
import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path

from scripts import npm_publish as npm

ROOT = Path(__file__).resolve().parents[2]
CLI_VERSION = "1.2.3"
AGENTCORE_VERSION = "0.4.5"
LIBRARIES = {"linux": "libmetask_agentcore.so", "macos": "libmetask_agentcore.dylib", "windows": "metask_agentcore.dll"}


def add_file(tar: tarfile.TarFile, name: str, data: bytes, mode: int) -> None:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    tar.addfile(info, io.BytesIO(data))


def node_tgz(path: Path, version: str, target: str, *, standalone_only: bool = False) -> None:
    manifest = {
        "name": "metacodes",
        "version": version,
        "main": "index.js",
        "types": "index.d.ts",
        "engines": {"node": ">=18"},
        "files": ["index.js", "index.d.ts", "prebuilds/", "README.md"],
        "keywords": ["agent"],
    }
    os_name, cpu = npm.NPM_PLATFORMS[target]
    with tarfile.open(path, "w:gz") as tar:
        add_file(tar, "package/package.json", json.dumps(manifest).encode(), 0o644)
        add_file(tar, "package/index.js", (ROOT / "sdk/node/index.js").read_bytes(), 0o644)
        add_file(tar, "package/index.d.ts", (ROOT / "sdk/node/index.d.ts").read_bytes(), 0o644)
        if not standalone_only:
            add_file(tar, "package/location.js", (ROOT / "sdk/node/location.js").read_bytes(), 0o644)
        add_file(tar, "package/README.md", b"readme\n", 0o644)
        add_file(tar, f"package/prebuilds/{os_name}-{cpu}/metacodes.node", b"addon", 0o755)
        add_file(tar, f"package/prebuilds/{os_name}-{cpu}/{LIBRARIES[target.split('-')[1]]}", b"library", 0o755)


def cli_archive(directory: Path, version: str, target: str) -> None:
    top = f"metacodes-{version}-{target}"
    if target.endswith("windows-gnu"):
        with zipfile.ZipFile(directory / f"{top}.zip", "w") as bundle:
            bundle.writestr(f"{top}/bin/metacodes.exe", b"exe")
            bundle.writestr(f"{top}/manifest.json", b"{}")
        return
    with tarfile.open(directory / f"{top}.tar.gz", "w:gz") as tar:
        add_file(tar, f"{top}/bin/metacodes", b"#!/bin/sh\n", 0o755)
        add_file(tar, f"{top}/manifest.json", b"{}", 0o644)


def sdk_archive(directory: Path, version: str, target: str, bundle_target: str | None = None, library: bytes = b"library") -> None:
    top = f"metask-agentcore-{version}-{target}"
    os_name = target.split("-")[1]
    shared = "lib/" + LIBRARIES[os_name]
    static = "lib/metask_agentcore.lib" if os_name == "windows" else "lib/libmetask_agentcore.a"
    members = {
        shared: (library, 0o755),
        static: (b"static", 0o644),
        "include/metask/agentcore.h": (b"header", 0o644),
        "bindings/zig/build.zig": (b"zig", 0o644),
        "bindings/rust/Cargo.toml": (b"rust", 0o644),
    }
    bundle = {
        "schema_version": 1, "vendor": "metask", "name": "agentcore", "version": version,
        "target": {"id": bundle_target or target, "os": os_name},
        "shared_library": {"path": shared},
        "files": [{"path": path, "sha256": hashlib.sha256(data).hexdigest()} for path, (data, _) in members.items()],
    }
    members["manifest.json"] = (json.dumps(bundle).encode(), 0o644)
    if "-windows-" in target:
        with zipfile.ZipFile(directory / f"{top}.zip", "w") as bundle:
            for name, (data, _) in members.items():
                bundle.writestr(f"{top}/{name}", data)
        return
    with tarfile.open(directory / f"{top}.tar.gz", "w:gz") as tar:
        for name, (data, mode) in members.items():
            add_file(tar, f"{top}/{name}", data, mode)


def fake_dist(directory: Path, cli=CLI_VERSION, agentcore=AGENTCORE_VERSION, agentcore_package=AGENTCORE_VERSION) -> None:
    for target in npm.AGENTCORE.targets:
        node_tgz(directory / f"metacodes-node-{agentcore}-{target}.tgz", agentcore_package, target)
        sdk_archive(directory, agentcore, target)
    for target in npm.METACODES.targets:
        cli_archive(directory, cli, target)
    with tarfile.open(directory / f"metacodes-{cli}-x86_64-linux-gnu-debug.tar.gz", "w:gz") as tar:
        add_file(tar, "debug/metacodes.debug", b"symbols", 0o644)


STAND_IN_CLI = """#!python3
import os
import signal
import sys
import time


def stop(number, frame):
    os.write(1, signal.Signals(number).name[3:].encode() + b"\\n")
    os._exit(128 + number)


signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
if sys.argv[1:] == ["status"]:
    sys.exit(7)
print("READY", flush=True)
while True:
    time.sleep(0.05)
"""

STAND_IN_UNREADY_CLI = """#!/bin/sh
printf 'PID %s\\n' "$$"
exec sleep 30
"""


def stop_group(pid: int) -> None:
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def host_target():
    machine = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64", "amd64": "x86_64"}.get(platform.machine().lower())
    system = {"darwin": "macos", "linux": "linux-gnu"}.get(sys.platform)
    target = f"{machine}-{system}" if machine and system else None
    return target if target in npm.METACODES.targets else None


def manifest(directory: Path) -> dict:
    return json.loads((directory / "package.json").read_text(encoding="utf-8"))


class Registry:
    def __init__(self, published=(), npm_version="11.6.0", deprecated=(), visible_after=0):
        self.published = set(published)
        self.deprecated = set(deprecated)
        self.npm_version = npm_version
        self.visible_after = visible_after
        self.hidden = {}
        self.calls = []

    def __call__(self, argv, cwd=None):
        args = list(argv[1:])
        self.calls.append(args)
        if args[0] == "--version":
            return subprocess.CompletedProcess(argv, 0, f"{self.npm_version}\n", "")
        if args[0] == "view":
            spec = args[1]
            if self.hidden.get(spec, 0) > 0:
                self.hidden[spec] -= 1
                return subprocess.CompletedProcess(argv, 1, "", "npm error code E404\n")
            if spec not in self.published:
                return subprocess.CompletedProcess(argv, 1, "", "npm error code E404\n")
            if args[2] == "deprecated":
                return subprocess.CompletedProcess(argv, 0, json.dumps("placeholder") if spec in self.deprecated else "", "")
            return subprocess.CompletedProcess(argv, 0, json.dumps(spec.rsplit("@", 1)[1]), "")
        if args[0] == "publish" and cwd is not None:
            spec = f"{manifest(Path(cwd))['name']}@{manifest(Path(cwd))['version']}"
            self.published.add(spec)
            self.hidden[spec] = self.visible_after
        if args[0] == "deprecate":
            if args[1] not in self.published or self.hidden.get(args[1], 0) > 0:
                return subprocess.CompletedProcess(argv, 1, "", "npm error code E404\n")
            self.deprecated.add(args[1])
        return subprocess.CompletedProcess(argv, 0, "", "")


class NpmPublishTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dist = Path(self.tmp.name) / "dist"
        self.dist.mkdir()
        self.work = Path(self.tmp.name) / "work"

    def test_names_are_platform_packages_before_their_main_package(self):
        names = npm.all_package_names()
        self.assertEqual(len(names), 13)
        self.assertEqual(names.index("@metask-labs/agentcore"), 6)
        self.assertEqual(names[-1], "@metask-labs/metacodes")
        self.assertIn("@metask-labs/metacodes-win32-x64", names)
        self.assertIn("@metask-labs/agentcore-win32-x64", names)
        self.assertIn("@metask-labs/agentcore-win32-arm64", names)
        self.assertNotIn("@metask-labs/metacodes-win32-arm64", names)

    def test_stage_builds_every_package_with_its_platform_and_version(self):
        fake_dist(self.dist)
        packages = npm.stage(self.dist, self.work, ROOT)
        self.assertEqual([package.name for package in packages], npm.all_package_names())
        linux = manifest(self.work / "agentcore-linux-x64")
        self.assertEqual((linux["version"], linux["os"], linux["cpu"]), (AGENTCORE_VERSION, ["linux"], ["x64"]))
        self.assertEqual(linux["repository"], npm.REPOSITORY)
        self.assertTrue(os.access(self.work / "agentcore-linux-x64/prebuilds/linux-x64/metacodes.node", os.X_OK))
        main = manifest(self.work / "agentcore")
        self.assertEqual(main["optionalDependencies"], {name: AGENTCORE_VERSION for name in npm.all_package_names()[:6]})
        cli = manifest(self.work / "metacodes")
        self.assertEqual(cli["version"], CLI_VERSION)
        self.assertEqual(cli["bin"], {"metacodes": "bin/metacodes.js"})
        self.assertEqual(sorted(cli["optionalDependencies"]), sorted(npm.all_package_names()[7:12]))
        self.assertTrue(os.access(self.work / "metacodes-darwin-arm64/unit/bin/metacodes", os.X_OK))
        self.assertTrue((self.work / "metacodes-win32-x64/unit/bin/metacodes.exe").is_file())
        self.assertEqual(manifest(self.work / "metacodes-win32-x64")["cpu"], ["x64"])

    def test_stage_leaves_the_separate_runner_archives_out(self):
        fake_dist(self.dist)
        before = npm.stage(self.dist, Path(self.tmp.name) / "before", ROOT)
        for target in npm.AGENTCORE.targets:
            suffix = ".zip" if "-windows-" in target else ".tar.gz"
            (self.dist / f"agentcore-runner-{AGENTCORE_VERSION}-{target}{suffix}").write_bytes(b"runner archive")
        after = npm.stage(self.dist, Path(self.tmp.name) / "after", ROOT)
        self.assertEqual([(package.name, package.version) for package in after], [(package.name, package.version) for package in before])
        files = [sorted((path.relative_to(package.directory).as_posix(), path.read_bytes()) for path in package.directory.rglob("*") if path.is_file())
                 for staged in (before, after) for package in staged]
        self.assertEqual(files[len(before):], files[:len(before)])

    def test_stage_maps_development_coordinates_to_npm_versions(self):
        fake_dist(self.dist, cli="1.2.4-dev+0123456789ab", agentcore="0.4.6-dev+0123456789ab", agentcore_package="0.4.6-dev.0")
        packages = npm.stage(self.dist, self.work, ROOT)
        versions = {package.name: package.version for package in packages}
        self.assertEqual(versions["@metask-labs/agentcore"], "0.4.6-dev.0")
        self.assertEqual(versions["@metask-labs/metacodes-linux-x64"], "1.2.4-dev.0")
        self.assertEqual(manifest(self.work / "metacodes")["optionalDependencies"]["@metask-labs/metacodes-win32-x64"], "1.2.4-dev.0")
        self.assertTrue((self.work / "metacodes-linux-x64/unit/bin/metacodes").is_file())

    def test_stage_combines_node_and_the_native_sdk_in_the_existing_packages(self):
        fake_dist(self.dist)
        packages = npm.stage(self.dist, self.work, ROOT, ("agentcore",))
        self.assertEqual([p.name for p in packages], npm.product_package_names(npm.AGENTCORE))
        linux = self.work / "agentcore-linux-x64"
        self.assertEqual(manifest(linux)["libc"], ["glibc"])
        self.assertIn("bundle/", manifest(linux)["files"])
        self.assertNotIn("prebuilds/", manifest(linux)["files"])
        for file in ("include/metask/agentcore.h", "lib/libmetask_agentcore.a", "lib/libmetask_agentcore.so", "bindings/zig/build.zig", "bindings/rust/Cargo.toml"):
            self.assertTrue((linux / "bundle" / file).is_file())
        self.assertTrue((self.work / "agentcore-win32-x64/bundle/lib/metask_agentcore.lib").is_file())
        arm = self.work / "agentcore-win32-arm64"
        self.assertEqual((manifest(arm)["os"], manifest(arm)["cpu"]), (["win32"], ["arm64"]))
        self.assertTrue((arm / "bundle/lib/metask_agentcore.lib").is_file())
        self.assertTrue((arm / "prebuilds/win32-arm64/metacodes.node").is_file())

    def test_stage_refuses_mismatched_sdk_and_node_versions(self):
        fake_dist(self.dist)
        for archive in self.dist.glob("metask-agentcore-*"):
            archive.unlink()
        for target in npm.AGENTCORE.targets:
            sdk_archive(self.dist, "0.4.4", target)
        with self.assertRaisesRegex(npm.NpmError, "must match Node release"):
            npm.stage(self.dist, self.work, ROOT)

    def test_stage_refuses_a_node_archive_that_hardcodes_the_standalone_layout(self):
        fake_dist(self.dist)
        target = "x86_64-linux-gnu"
        node_tgz(self.dist / f"metacodes-node-{AGENTCORE_VERSION}-{target}.tgz", AGENTCORE_VERSION, target, standalone_only=True)
        with self.assertRaisesRegex(npm.NpmError, "matching release tag"):
            npm.stage(self.dist, self.work, ROOT)

    def test_stage_refuses_a_different_shared_library_in_the_node_package(self):
        fake_dist(self.dist)
        sdk_archive(self.dist, AGENTCORE_VERSION, "x86_64-linux-gnu", library=b"not the Node library")
        with self.assertRaisesRegex(npm.NpmError, "different shared libraries"):
            npm.stage(self.dist, self.work, ROOT)

    def test_stage_refuses_an_sdk_archive_whose_bundle_is_for_another_target(self):
        fake_dist(self.dist)
        sdk_archive(self.dist, AGENTCORE_VERSION, "x86_64-linux-gnu", bundle_target="aarch64-linux-gnu")
        with self.assertRaisesRegex(npm.NpmError, "holds the bundle of"):
            npm.stage(self.dist, self.work, ROOT)

    @unittest.skipIf(shutil.which("node") is None, "needs node")
    def test_resolve_finds_the_installed_bundle_and_refuses_another_version(self):
        fake_dist(self.dist)
        npm.stage(self.dist, self.work, ROOT)
        app = Path(self.tmp.name) / "app"
        scope = app / "node_modules/@metask-labs"
        shutil.copytree(self.work / "agentcore", scope / "agentcore")
        platform_package = scope / "agentcore/node_modules/@metask-labs/agentcore-linux-x64"
        shutil.copytree(self.work / "agentcore-linux-x64", platform_package)
        fixture = app / "npm-agentcore.cjs"
        shutil.copyfile(ROOT / "sdk/fixtures/npm-agentcore.cjs", fixture)

        def resolve(options):
            result = subprocess.run(["node", str(fixture), json.dumps(options)], cwd=app, capture_output=True, text=True, check=True)
            return json.loads(result.stdout)

        bundle = resolve({"platform": "linux", "arch": "x64"})
        root = platform_package / "bundle"
        self.assertEqual(Path(bundle["addonPath"]).read_bytes(), b"addon")
        self.assertEqual(Path(bundle["root"]).resolve(), root.resolve())
        self.assertEqual(bundle["target"], "x86_64-linux-gnu")
        self.assertEqual(Path(bundle["includeDir"]).resolve(), (root / "include").resolve())
        self.assertEqual(Path(bundle["sharedLibrary"]).resolve(), (root / "lib/libmetask_agentcore.so").resolve())
        self.assertIn("is not installed", resolve({"platform": "darwin", "arch": "arm64"})["error"])
        platform_manifest = manifest(platform_package)
        npm.write_json(platform_package / "package.json", {**platform_manifest, "version": "9.9.9"})
        self.assertIn("does not match", resolve({"platform": "linux", "arch": "x64"})["error"])

    def test_stage_refuses_a_node_package_whose_version_disagrees_with_its_archive(self):
        fake_dist(self.dist, agentcore="0.4.6-dev+0123456789ab", agentcore_package="0.4.5-dev.0")
        with self.assertRaisesRegex(npm.NpmError, "0.4.5-dev.0"):
            npm.stage(self.dist, self.work, ROOT)

    @unittest.skipIf(shutil.which("node") is None or host_target() is None, "needs node on macOS or Linux")
    def test_launcher_passes_signals_sent_to_it_and_the_exit_status(self):
        fake_dist(self.dist)
        npm.stage(self.dist, self.work, ROOT)
        modules = Path(self.tmp.name) / "node_modules" / "@metask-labs"
        modules.mkdir(parents=True)
        shutil.copytree(self.work / "metacodes", modules / "metacodes")
        platform_package = npm.package_name(npm.METACODES, host_target()).split("/")[1]
        shutil.copytree(self.work / platform_package, modules / platform_package)
        executable = modules / platform_package / "unit/bin/metacodes"
        executable.write_text(STAND_IN_CLI.replace("#!python3", f"#!{sys.executable}"), encoding="utf-8")
        launcher = str(modules / "metacodes/bin/metacodes.js")
        self.assertEqual(subprocess.run(["node", launcher, "status"], timeout=30).returncode, 7)
        for sent, status in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
            process = subprocess.Popen(["node", launcher], stdout=subprocess.PIPE, text=True, start_new_session=True)
            self.addCleanup(process.stdout.close)
            self.addCleanup(stop_group, process.pid)
            self.assertEqual(process.stdout.readline().strip(), "READY")
            os.kill(process.pid, sent)
            try:
                self.assertEqual(process.wait(timeout=10), status)
            except subprocess.TimeoutExpired:
                self.fail(f"{sent.name} sent to the launcher did not reach the CLI")
            self.assertEqual(process.stdout.readline().strip(), sent.name[3:])

    @unittest.skipIf(shutil.which("node") is None or host_target() is None, "needs node on macOS or Linux")
    def test_launcher_stops_a_child_that_has_not_installed_its_signal_handlers(self):
        fake_dist(self.dist)
        npm.stage(self.dist, self.work, ROOT)
        modules = Path(self.tmp.name) / "node_modules" / "@metask-labs"
        modules.mkdir(parents=True)
        shutil.copytree(self.work / "metacodes", modules / "metacodes")
        platform_package = npm.package_name(npm.METACODES, host_target()).split("/")[1]
        shutil.copytree(self.work / platform_package, modules / platform_package)
        executable = modules / platform_package / "unit/bin/metacodes"
        executable.write_text(STAND_IN_UNREADY_CLI, encoding="utf-8")
        launcher = str(modules / "metacodes/bin/metacodes.js")
        for sent, status in ((signal.SIGINT, 130), (signal.SIGTERM, 143)):
            with self.subTest(signal=sent.name):
                process = subprocess.Popen(["node", launcher], stdout=subprocess.PIPE, text=True, start_new_session=True)
                self.addCleanup(process.stdout.close)
                self.addCleanup(stop_group, process.pid)
                child = int(process.stdout.readline().split()[1])
                os.kill(process.pid, sent)
                try:
                    self.assertEqual(process.wait(timeout=10), status)
                except subprocess.TimeoutExpired:
                    self.fail(f"{sent.name} sent to the launcher did not reach the CLI")
                with self.assertRaises(ProcessLookupError):
                    os.kill(child, 0)

    def test_stage_takes_only_the_product_this_tag_releases(self):
        fake_dist(self.dist)
        for path in self.dist.glob("metacodes-node-*"):
            path.unlink()
        packages = npm.stage(self.dist, self.work, ROOT, ("metacodes",))
        self.assertEqual([package.name for package in packages], npm.all_package_names()[7:])
        with self.assertRaisesRegex(npm.NpmError, "no agentcore asset"):
            npm.stage(self.dist, Path(self.tmp.name) / "work-agentcore", ROOT, ("agentcore",))

    def test_stage_refuses_a_missing_platform(self):
        fake_dist(self.dist)
        (self.dist / f"metacodes-{CLI_VERSION}-aarch64-linux-gnu.tar.gz").unlink()
        with self.assertRaisesRegex(npm.NpmError, "aarch64-linux-gnu"):
            npm.stage(self.dist, self.work, ROOT)

    def test_windows_node_package_accepts_legacy_archives_and_rejects_ambiguous_inputs(self):
        fake_dist(self.dist)
        msvc = self.dist / f"metacodes-node-{AGENTCORE_VERSION}-x86_64-windows-msvc.tgz"
        legacy = self.dist / f"metacodes-node-{AGENTCORE_VERSION}-x86_64-windows-gnu.tgz"
        shutil.copyfile(msvc, legacy)
        with self.assertRaisesRegex(npm.NpmError, "two agentcore assets"):
            npm.stage_agentcore(self.dist, self.work, ROOT)
        msvc.unlink()
        npm.stage_agentcore(self.dist, self.work, ROOT)
        self.assertEqual(manifest(self.work / "agentcore-win32-x64")["name"], "@metask-labs/agentcore-win32-x64")

    def test_stage_refuses_two_versions_of_one_product(self):
        fake_dist(self.dist)
        target = "x86_64-macos"
        (self.dist / f"metacodes-node-{AGENTCORE_VERSION}-{target}.tgz").unlink()
        node_tgz(self.dist / f"metacodes-node-0.4.6-{target}.tgz", "0.4.6", target)
        with self.assertRaisesRegex(npm.NpmError, "one AgentCore version"):
            npm.stage(self.dist, self.work, ROOT)

    def test_stage_refuses_an_archive_member_outside_its_unit(self):
        fake_dist(self.dist)
        target = "x86_64-macos"
        with tarfile.open(self.dist / f"metacodes-{CLI_VERSION}-{target}.tar.gz", "w:gz") as tar:
            add_file(tar, "../escape", b"x", 0o644)
        with self.assertRaisesRegex(npm.NpmError, "unsafe archive member"):
            npm.stage(self.dist, self.work, ROOT)

    def plan(self, version_of_cli=CLI_VERSION, names=None):
        directory = Path(tempfile.mkdtemp(dir=self.tmp.name))
        entries = []
        for name in names or npm.all_package_names():
            version = AGENTCORE_VERSION if "agentcore" in name else version_of_cli
            entries.append({"name": name, "version": version, "file": f"{name[1:].replace('/', '-')}-{version}.tgz"})
        npm.write_json(directory / npm.PLAN_FILE, {"packages": entries})
        return directory

    def test_publish_skips_what_the_registry_already_has(self):
        registry = Registry(published=[f"@metask-labs/agentcore-{suffix}@{AGENTCORE_VERSION}" for suffix in ("darwin-arm64", "darwin-x64", "linux-x64", "linux-arm64", "win32-x64", "win32-arm64")] + [f"@metask-labs/agentcore@{AGENTCORE_VERSION}"])
        lines = npm.publish(self.plan(), dry_run=False, runner=registry)
        self.assertEqual(sum(line.endswith("already published") for line in lines), 7)
        publishes = [call for call in registry.calls if call[0] == "publish"]
        self.assertEqual(len(publishes), 6)
        self.assertTrue(all("--provenance" in call and call[call.index("--tag") + 1] == "latest" for call in publishes))
        self.assertTrue(publishes[-1][1].endswith(f"metask-labs-metacodes-{CLI_VERSION}.tgz"))

    def test_publish_refuses_a_development_version_and_an_old_npm(self):
        with self.assertRaisesRegex(npm.NpmError, "only X.Y.Z"):
            npm.publish(self.plan("1.2.4-dev"), dry_run=False, runner=Registry())
        with self.assertRaisesRegex(npm.NpmError, "11.5.1"):
            npm.publish(self.plan(), dry_run=False, runner=Registry(npm_version="10.9.2"))

    def test_manual_publish_runs_npm_attached_without_provenance(self):
        registry = Registry(published=[f"@metask-labs/agentcore-darwin-arm64@{AGENTCORE_VERSION}"], npm_version="9.0.0")
        attached = Registry()
        lines = npm.publish(self.plan(), dry_run=False, runner=registry, manual=True, attached=attached)
        self.assertIn(f"@metask-labs/agentcore-darwin-arm64@{AGENTCORE_VERSION} already published", lines)
        self.assertEqual([call for call in registry.calls if call[0] == "publish"], [])
        publishes = [call for call in attached.calls if call[0] == "publish"]
        self.assertEqual(len(publishes), len(npm.all_package_names()) - 1)
        self.assertFalse(any("--provenance" in call for call in publishes))
        with self.assertRaisesRegex(npm.NpmError, "only X.Y.Z"):
            npm.publish(self.plan("1.2.4-dev"), dry_run=False, runner=Registry(), manual=True, attached=Registry())

    def test_fetch_downloads_each_tags_archives_and_checks_their_sums(self):
        calls = []

        def gh(argv, cwd=None):
            calls.append(list(argv))
            (self.dist / "metacodes-1.0.0-x86_64-windows-gnu.zip").write_bytes(b"unit")
            digest = hashlib.sha256(b"unit").hexdigest()
            (self.dist / "metacodes-1.0.0-x86_64-windows-gnu.zip.sha256").write_text(f"{digest}  metacodes-1.0.0-x86_64-windows-gnu.zip\n")
            return subprocess.CompletedProcess(argv, 0, None, None)

        lines = npm.fetch(["1.0.0", "0.9.0"], self.dist, attached=gh)
        self.assertEqual(lines, ["metacodes-1.0.0-x86_64-windows-gnu.zip sha256 ok"])
        self.assertEqual([call[3] for call in calls], ["1.0.0", "0.9.0"])
        self.assertIn("metacodes-[0-9]*-x86_64-windows-gnu.zip", calls[0])
        self.assertIn("metacodes-[0-9]*-aarch64-macos.tar.gz", calls[0])
        self.assertNotIn("metacodes-[0-9]*-x86_64-linux-gnu-debug.tar.gz", calls[0])
        (self.dist / "metacodes-1.0.0-x86_64-windows-gnu.zip").write_bytes(b"tampered")
        with self.assertRaisesRegex(npm.NpmError, "does not match"):
            npm.verify_checksums(self.dist)

    def test_fetch_refuses_an_agentcore_tag_before_downloading_anything(self):
        registry = Registry()
        with self.assertRaisesRegex(npm.NpmError, "npm-packages artifact"):
            npm.fetch(["1.0.0", "agentcore-v1.0.0"], self.dist, attached=registry)
        self.assertEqual(registry.calls, [])

    def test_dry_run_checks_every_package_without_the_registry(self):
        registry = Registry(npm_version="9.0.0")
        lines = npm.publish(self.plan("1.2.4-dev"), dry_run=True, runner=registry)
        self.assertEqual(len(lines), 13)
        self.assertFalse([call for call in registry.calls if call[0] in ("view", "--version")])
        cli = [call for call in registry.calls if call[1].endswith("metask-labs-metacodes-1.2.4-dev.tgz")][0]
        self.assertEqual((cli[cli.index("--tag") + 1], cli[-1]), ("next", "--dry-run"))

    def test_publish_takes_the_plan_of_one_product(self):
        for product in npm.PRODUCTS:
            names = npm.product_package_names(product)
            with self.subTest(product.name):
                lines = npm.publish(self.plan(names=names), dry_run=True, runner=Registry())
                self.assertEqual(len(lines), len(names))
        with self.assertRaisesRegex(npm.NpmError, "publishing order"):
            npm.publish(self.plan(names=npm.product_package_names(npm.AGENTCORE)[1:]), dry_run=True, runner=Registry())

    def test_publish_refuses_a_plan_out_of_order(self):
        directory = self.plan()
        entries = json.loads((directory / npm.PLAN_FILE).read_text(encoding="utf-8"))["packages"]
        npm.write_json(directory / npm.PLAN_FILE, {"packages": list(reversed(entries))})
        with self.assertRaisesRegex(npm.NpmError, "publishing order"):
            npm.publish(directory, dry_run=True, runner=Registry())

    def test_bootstrap_reserves_each_name_once_and_deprecates_the_placeholder(self):
        registry = Registry(published=[f"@metask-labs/metacodes@{npm.PLACEHOLDER_VERSION}"], deprecated=[f"@metask-labs/metacodes@{npm.PLACEHOLDER_VERSION}"])
        lines = npm.bootstrap(runner=registry, attached=registry, sleep=lambda seconds: None)
        self.assertIn("@metask-labs/metacodes already reserved", lines)
        publishes = [call for call in registry.calls if call[0] == "publish"]
        deprecations = [call for call in registry.calls if call[0] == "deprecate"]
        self.assertEqual((len(publishes), len(deprecations)), (12, 12))
        self.assertTrue(all(call[call.index("--tag") + 1] == "placeholder" for call in publishes))
        self.assertEqual(deprecations[0][1], f"@metask-labs/agentcore-darwin-arm64@{npm.PLACEHOLDER_VERSION}")

    def test_bootstrap_waits_for_the_registry_before_deprecating(self):
        registry = Registry(visible_after=3)
        sleeps = []
        npm.bootstrap(runner=registry, attached=registry, sleep=sleeps.append)
        self.assertEqual(registry.deprecated, {f"{name}@{npm.PLACEHOLDER_VERSION}" for name in npm.all_package_names()})
        self.assertEqual(len(sleeps), 3 * len(npm.all_package_names()))

    def test_bootstrap_rerun_deprecates_a_reserved_name_left_undeprecated(self):
        registry = Registry(published=[f"{name}@{npm.PLACEHOLDER_VERSION}" for name in npm.all_package_names()])
        npm.bootstrap(runner=registry, attached=registry, sleep=lambda seconds: None)
        self.assertEqual([call for call in registry.calls if call[0] == "publish"], [])
        self.assertEqual(len(registry.deprecated), len(npm.all_package_names()))

    def test_bootstrap_gives_up_when_the_registry_never_shows_the_placeholder(self):
        registry = Registry(visible_after=npm.REGISTRY_POLL_ATTEMPTS + 1)
        with self.assertRaisesRegex(npm.NpmError, "still not visible"):
            npm.bootstrap(runner=registry, attached=registry, sleep=lambda seconds: None)


if __name__ == "__main__":
    unittest.main()
