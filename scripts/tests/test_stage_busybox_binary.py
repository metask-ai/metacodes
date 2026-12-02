from __future__ import annotations

import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest

from scripts.stage_busybox_binary import BusyboxBundle, StageError, stage
from scripts.verify_busybox_binary import verify

PROJECT_ROOT = Path(__file__).resolve().parents[2]

ELF_X86_64 = b"\x7fELF" + b"\x02\x01\x01" + b"\x00" * 9 + struct.pack("<HH", 2, 62) + b"\x00" * 44
ELF_AARCH64 = b"\x7fELF" + b"\x02\x01\x01" + b"\x00" * 9 + struct.pack("<HH", 2, 183) + b"\x00" * 44
PE_STUB = b"MZ" + b"\x00" * 62


def _entry(key: str, path: str, payload: bytes, *, fmt: str, arch: str, targets: list[str]) -> dict:
    digest = hashlib.sha256(payload).hexdigest()
    return {
        "architectures": [arch],
        "format": fmt,
        "key": key,
        "package": f"https://example.org/{key}.pkg",
        "package_sha256": digest,
        "path": path,
        "revision": "r1",
        "sha256": digest,
        "source": f"https://example.org/{key}.src",
        "targets": targets,
        "upstream": "https://example.org/busybox",
        "version": "1.37.0",
    }


class BusyboxBundleTest(unittest.TestCase):
    def fixture(self, root: Path) -> Path:
        (root / "bin").mkdir(parents=True)
        files = {
            "bin/busybox-linux-x86_64": (ELF_X86_64, "elf-static", "x86_64", ["x86_64-linux"]),
            "bin/busybox-linux-aarch64": (ELF_AARCH64, "elf-static", "aarch64", ["aarch64-linux"]),
            "bin/busybox-windows-x86_64.exe": (PE_STUB, "pe", "x86_64", ["aarch64-windows", "x86_64-windows"]),
        }
        artifacts = []
        for path, (payload, fmt, arch, targets) in files.items():
            (root / path).write_bytes(payload)
            artifacts.append(_entry(Path(path).name, path, payload, fmt=fmt, arch=arch, targets=targets))
        manifest = {"artifacts": artifacts, "bundle_schema": "metacodes.busybox-bundle/v1", "license": "GPL-2.0-only"}
        (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        (root / "LICENSE").write_text("GPL", encoding="utf-8")
        (root / "README.md").write_text("readme", encoding="utf-8")
        return root

    def test_the_checked_in_bundle_verifies(self) -> None:
        bundle = verify(PROJECT_ROOT / "vendor" / "busybox")
        self.assertEqual(3, len(bundle.artifacts))

    def test_linux_and_windows_stage_under_their_runtime_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            dest = Path(tmp) / "out"
            self.assertEqual(dest / "busybox", stage("x86_64", "linux", dest, root))
            self.assertEqual(ELF_X86_64, (dest / "busybox").read_bytes())
            self.assertEqual(dest / "busybox.exe", stage("aarch64", "windows", dest, root))
            self.assertEqual(PE_STUB, (dest / "busybox.exe").read_bytes())

    def test_macos_stages_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            dest = Path(tmp) / "out"
            self.assertIsNone(stage("aarch64", "macos", dest, root))
            self.assertFalse(dest.exists())

    def test_a_tampered_binary_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            (root / "bin" / "busybox-linux-x86_64").write_bytes(ELF_X86_64 + b"x")
            with self.assertRaisesRegex(StageError, "hash mismatch"):
                stage("x86_64", "linux", Path(tmp) / "out", root)

    def test_a_binary_for_the_wrong_machine_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            manifest = json.loads((root / "manifest.json").read_text(encoding="utf-8"))
            (root / "bin" / "busybox-linux-x86_64").write_bytes(ELF_AARCH64)
            manifest["artifacts"][0]["sha256"] = hashlib.sha256(ELF_AARCH64).hexdigest()
            (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
            with self.assertRaisesRegex(StageError, "ELF machine"):
                stage("x86_64", "linux", Path(tmp) / "out", root)

    def test_an_undeclared_binary_fails_verification(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            (root / "bin" / "busybox-extra").write_bytes(b"x")
            with self.assertRaisesRegex(StageError, "undeclared"):
                verify(root)

    def test_manifest_fields_are_closed_and_typed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.fixture(Path(tmp) / "bundle")
            path = root / "manifest.json"
            original = json.loads(path.read_text(encoding="utf-8"))
            cases = [
                ("license", "GPL-2.0-or-later", "license must be"),
                ("artifacts.0.source", "http://example.org/src", "https URL"),
                ("artifacts.0.path", "bin/rg", "bin/busybox"),
                ("artifacts.0.extra", "x", "missing or unknown"),
                ("artifacts.1.key", "busybox-linux-x86_64", "keys must be unique"),
            ]
            for field, value, message in cases:
                manifest = json.loads(json.dumps(original))
                parts = field.split(".")
                holder = manifest
                for part in parts[:-1]:
                    holder = holder[int(part)] if part.isdigit() else holder[part]
                holder[parts[-1]] = value
                path.write_text(json.dumps(manifest), encoding="utf-8")
                with self.subTest(field=field), self.assertRaisesRegex(StageError, message):
                    BusyboxBundle.load(path)


if __name__ == "__main__":
    unittest.main()
