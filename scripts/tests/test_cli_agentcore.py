from __future__ import annotations

import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import agentcore_release as release  # noqa: E402
import cli_agentcore as cli  # noqa: E402
import release_archive  # noqa: E402


class CliBundleTest(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.bundle = self.make_bundle()
        self.archive = self.archive_of(self.bundle)
        self.entry = release.lock_of(self.archive, release.REPOSITORY).as_json()
        self.lock = self.parse(self.entry)
        self.downloads = []

    def make_bundle(self, target="x86_64-linux-gnu", commit=release_archive.COMMIT,
                    revision=26, missing=(), dirty=False) -> Path:
        windows = "-windows-" in target
        target_os = "windows" if windows else "macos" if target.endswith("-macos") else "linux"
        suffix = ".exe" if windows else ""
        library = "lib/metask_agentcore.lib" if windows else "lib/libmetask_agentcore.a"
        members = {library: f"static {commit}\n", "bindings/zig/build.zig": "build\n",
                   "bindings/zig/src/root.zig": "root\n", "bindings/zig/src/protocol.zig": "protocol\n"}
        for name in ("metacodes-runner", "rg", "metacodes-fs-helper"):
            members[f"bin/{name}{suffix}"] = f"#!/bin/sh\n# {name} {commit}\n"
        where = Path(tempfile.mkdtemp(dir=self.root))
        version = f"0.18.1-dev+{commit[:12]}" + (".dirty" if dirty else "")
        bundle = release_archive._sdk_fixture(where, target_os, target, version=version,
                                               commit=commit, revision=revision, overrides=members)
        manifest_path = bundle / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["source"]["dirty"] = dirty
        for rel in missing:
            (bundle / rel).unlink()
        manifest["files"] = [entry for entry in manifest["files"] if entry["path"] not in missing]
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        for path in (bundle / "bin").iterdir():
            path.chmod(0o755)
        return bundle

    def archive_of(self, bundle: Path) -> Path:
        return release_archive.write_archive(bundle, bundle.parent / "dist", "agentcore", None)[0]

    def parse(self, *entries) -> cli.CliLock:
        return cli.parse_lock({"schema": cli.SCHEMA, "bundles": list(entries)})

    def candidates(self, pin, work):
        self.downloads.append(pin)
        yield self.archive

    def prepare(self, **kwargs) -> dict:
        options = {"lock": self.lock, "target": self.entry["target"], "out": self.root / "out",
                   "expected_revision": 26, "candidates": self.candidates}
        options.update(kwargs)
        return cli.prepare(**options)

    def test_locked_download_selects_the_library_sdk_and_runner_and_repeats(self) -> None:
        result = self.prepare()
        self.assertEqual(Path(result["static_library"]).read_bytes(), (self.bundle / "lib/libmetask_agentcore.a").read_bytes())
        self.assertEqual(Path(result["runner"]).read_bytes(), (self.bundle / "bin/metacodes-runner").read_bytes())
        self.assertTrue((Path(result["sdk_root"]) / "src/root.zig").is_file())
        self.assertFalse(result["local_override"])
        self.assertEqual(self.prepare(), result)

    def test_windows_zip_selects_exe_and_the_static_library(self) -> None:
        bundle = self.make_bundle("x86_64-windows-gnu")
        self.archive = self.archive_of(bundle)
        entry = release.lock_of(self.archive, release.REPOSITORY).as_json()
        result = self.prepare(lock=self.parse(entry), target=entry["target"])
        self.assertTrue(result["runner"].endswith("metacodes-runner.exe"))
        self.assertTrue(result["static_library"].endswith("metask_agentcore.lib"))

    def test_a_local_bundle_can_use_another_commit_without_network_or_lock_changes(self) -> None:
        local = self.make_bundle(commit="f" * 40)
        before = self.lock.as_json()
        result = self.prepare(local_bundle=local)
        self.assertTrue(result["local_override"])
        self.assertEqual(result["source"]["commit"], "f" * 40)
        self.assertEqual(Path(result["runner"]).parent.parent, local)
        self.assertEqual(self.downloads, [])
        self.assertEqual(self.lock.as_json(), before)
        self.assertFalse((self.root / "out").exists())

    def test_a_missing_local_bundle_never_falls_back_to_download(self) -> None:
        with self.assertRaisesRegex(ValueError, "not a directory"):
            self.prepare(local_bundle=self.root / "missing")
        self.assertEqual(self.downloads, [])

    def test_a_dirty_local_bundle_is_explicit_and_does_not_change_the_lock(self) -> None:
        result = self.prepare(local_bundle=self.make_bundle(dirty=True))
        self.assertTrue(result["local_override"] and result["source"]["dirty"])
        self.assertTrue(result["version"].endswith(".dirty"))
        self.assertEqual(self.lock.as_json()["bundles"][0], self.entry)

    def test_an_unknown_target_and_an_incompatible_lock_fail_before_download(self) -> None:
        for arguments, message in (({"target": "aarch64-macos"}, "no bundle"),
                                   ({"expected_revision": 27}, "CLI requires revision 27")):
            with self.subTest(arguments), self.assertRaisesRegex(ValueError, message):
                self.prepare(**arguments)
        self.assertEqual(self.downloads, [])

    def test_local_override_still_checks_target_and_abi(self) -> None:
        for bundle, message in ((self.make_bundle("aarch64-macos"), "bundle target"),
                                (self.make_bundle(revision=27), "CLI requires ABI v1 revision 26")):
            with self.subTest(message), self.assertRaisesRegex(ValueError, message):
                self.prepare(local_bundle=bundle)

    def test_local_override_still_checks_the_abi_version(self) -> None:
        path = self.bundle / "manifest.json"
        for value in (2, True):
            manifest = json.loads(path.read_text(encoding="utf-8"))
            manifest["contract"]["binary_abi_version"] = value
            path.write_text(json.dumps(manifest), encoding="utf-8")
            with self.subTest(value), self.assertRaisesRegex(ValueError, "CLI requires ABI v1"):
                self.prepare(local_bundle=self.bundle)

    def test_local_override_still_checks_payload_digests(self) -> None:
        (self.bundle / "bin/metacodes-runner").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
            self.prepare(local_bundle=self.bundle)

    def test_a_different_archive_cannot_satisfy_the_lock(self) -> None:
        self.archive = self.archive_of(self.make_bundle(commit="e" * 40))
        with self.assertRaisesRegex(ValueError, "locked SHA-256"):
            self.prepare()

    def test_an_old_bundle_without_runner_and_a_bundle_without_sdk_are_rejected(self) -> None:
        for rel in ("bin/metacodes-runner", "bindings/zig/src/root.zig"):
            bundle = self.make_bundle(missing=(rel,))
            with self.subTest(rel), self.assertRaisesRegex(ValueError, rel):
                self.prepare(local_bundle=bundle)

    @unittest.skipIf(sys.platform == "win32", "POSIX executable mode")
    def test_a_nonexecutable_runner_is_rejected(self) -> None:
        (self.bundle / "bin/metacodes-runner").chmod(0o644)
        with self.assertRaisesRegex(ValueError, "not executable"):
            self.prepare(local_bundle=self.bundle)

    def test_a_lock_cannot_mix_targets_from_different_releases(self) -> None:
        for update in ({"commit": "f" * 40}, {"abi_revision": 27}, {"repository": "other/repo"}):
            other = dict(self.entry, target="aarch64-macos", **update)
            with self.subTest(update), self.assertRaisesRegex(ValueError, "one repository, commit or version, and ABI"):
                self.parse(self.entry, other)
        with self.assertRaisesRegex(ValueError, "duplicate targets"):
            self.parse(self.entry, self.entry)

    def test_lock_shape_and_individual_entry_validation_are_strict(self) -> None:
        for value in ([], {}, {"schema": cli.SCHEMA, "bundles": []},
                      {"schema": cli.SCHEMA, "bundles": [dict(self.entry, sha256="bad")]},
                      {"schema": cli.SCHEMA, "bundles": [self.entry], "extra": 1}):
            with self.subTest(value), self.assertRaises(ValueError):
                cli.parse_lock(value)

    def test_lock_command_combines_entries_and_prepare_command_runs_offline(self) -> None:
        entry_path = self.root / "entry.json"
        lock_path = self.root / "cli.lock.json"
        entry_path.write_text(json.dumps(self.entry), encoding="utf-8")
        with redirect_stdout(io.StringIO()):
            self.assertEqual(cli.main(["lock", "--entry", str(entry_path), "--out", str(lock_path)]), 0)
        args = [sys.executable, str(ROOT / "scripts/cli_agentcore.py"), "prepare", "--lock", str(lock_path),
                "--target", self.entry["target"], "--abi-revision", "26", "--bundle", str(self.bundle),
                "--out", str(self.root / "out")]
        result = subprocess.run(args, check=True, capture_output=True, text=True)
        self.assertEqual(json.loads(result.stdout)["runner"], str(self.bundle / "bin/metacodes-runner"))

    def test_a_failed_lock_update_preserves_the_previous_file(self) -> None:
        destination = self.root / "cli.lock.json"
        cli.write_lock(self.lock, destination)
        before = destination.read_bytes()
        with mock.patch.object(release, "lock_remote", side_effect=[release.parse_lock(self.entry), ValueError("not published")]), \
                redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            self.assertEqual(cli.main(["lock", "--commit", self.entry["commit"], "--out", str(destination)]), 1)
        self.assertEqual(destination.read_bytes(), before)

    def test_multiple_platforms_have_stable_order_and_keep_their_own_digests(self) -> None:
        other = release.lock_of(self.archive_of(self.make_bundle("aarch64-macos")), release.REPOSITORY).as_json()
        combined = self.parse(self.entry, other)
        self.assertEqual([entry.pin.target for entry in combined.bundles], ["aarch64-macos", self.entry["target"]])
        self.assertNotEqual(combined.bundles[0].sha256, combined.bundles[1].sha256)
        self.assertEqual(self.parse(other, self.entry), combined)

    def test_an_import_library_is_not_selected_as_the_static_library(self) -> None:
        bundle = self.make_bundle("x86_64-windows-gnu")
        path = bundle / "lib/metask_agentcore.dll.a"
        shutil.copyfile(bundle / "lib/metask_agentcore.lib", path)
        manifest_path = bundle / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["files"].append({"path": "lib/metask_agentcore.dll.a", "sha256": release_archive.sha256_file(path)})
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        entry = dict(self.entry, target="x86_64-windows-gnu")
        result = self.prepare(lock=self.parse(entry), target=entry["target"], local_bundle=bundle)
        self.assertTrue(result["static_library"].endswith("metask_agentcore.lib"))


if __name__ == "__main__":
    unittest.main()
