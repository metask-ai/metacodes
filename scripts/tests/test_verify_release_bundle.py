from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import struct
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

from scripts import verify_release_bundle as vrb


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
        "<HHIQQQIHHHHHH", 2, 62, 1, 0, 0, section_offset, 0, 64, 0, 0, 64, len(names) + 1, 1
    )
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


def _pe(section_names: tuple[bytes, ...] = (b".text",), symtab_ptr: int = 0, num_symbols: int = 0) -> bytes:
    pe_offset = 0x40
    dos = b"MZ" + b"\0" * (0x3C - 2) + struct.pack("<I", pe_offset)
    coff = struct.pack("<HHIIIHH", 0x8664, len(section_names), 0, symtab_ptr, num_symbols, 0, 0x22)
    sections = b"".join(name.ljust(8, b"\0")[:8] + b"\0" * 32 for name in section_names)
    return dos + b"PE\0\0" + coff + sections


def _lean_members(
    coordinate: str,
    binary: bytes,
    is_windows: bool = False,
    bad_prov: bool = False,
    bad_receipt: bool = False,
    empty_license: bool = False,
    omit_member: str | None = None,
) -> dict[str, bytes]:
    suffix = ".exe" if is_windows else ""
    rel_bin = f"libexec/metacodes/metacodes-lean-kernel{suffix}"
    rel_prov = f"{rel_bin}.provenance.json"
    rel_receipt = f"{rel_bin}.build-receipt.json"
    digest = hashlib.sha256(binary).hexdigest()
    prov = json.dumps({"binary_sha256": ("0" * 64) if bad_prov else digest, "binary_bytes": len(binary)}).encode("utf-8")
    receipt_sha = ("f" * 64) if bad_receipt else hashlib.sha256(prov).hexdigest()
    receipt = json.dumps({"binary_sha256": digest, "artifact_manifest_sha256": receipt_sha}).encode("utf-8")
    members = {
        f"{coordinate}/{rel_bin}": binary,
        f"{coordinate}/{rel_prov}": prov,
        f"{coordinate}/{rel_receipt}": receipt,
    }
    for index, lic in enumerate(vrb.LEAN_RUNTIME_LICENSES):
        members[f"{coordinate}/share/licenses/{lic}"] = b"" if (empty_license and index == 0) else lic.encode("utf-8")
    if omit_member is not None:
        members.pop(f"{coordinate}/{omit_member}")
    return members


def _write_tar(path: Path, members: dict[str, bytes], mode: str) -> None:
    with tarfile.open(path, mode) as arc:
        for name, data in sorted(members.items()):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            arc.addfile(info, io.BytesIO(data))


def _write_zip(path: Path, members: dict[str, bytes]) -> None:
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as arc:
        for name, data in sorted(members.items()):
            arc.writestr(name, data)


class VerifyReleaseBundleTest(unittest.TestCase):
    def test_main_bundle_rejects_bundled_lean_and_checks_on_demand_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "bundle"
            manifest = vrb._fixture(root)
            vrb._write_manifest(root, manifest)
            self.assertEqual(vrb.verify(root, native=False), [])

            broken = json.loads(json.dumps(manifest))
            extra_rel = "libexec/metacodes/metacodes-lean-kernel"
            digest = vrb._write(root, extra_rel, b"bundled")
            broken["files"].append({"path": extra_rel, "sha256": digest})
            broken["files"].sort(key=lambda entry: entry["path"])
            vrb._write_manifest(root, broken)
            findings = vrb.verify(root, native=False)
            self.assertTrue(any("must not carry Lean kernel file" in item for item in findings), findings)

            (root / extra_rel).unlink()
            bad_pin = json.loads(json.dumps(manifest))
            bad_pin["components"][4]["archive"]["bytes"] = 0
            vrb._write_manifest(root, bad_pin)
            findings = vrb.verify(root, native=False)
            self.assertTrue(any("archive.bytes" in item for item in findings), findings)

            bad_delivery = json.loads(json.dumps(manifest))
            bad_delivery["components"][4]["delivery"] = "bundled"
            vrb._write_manifest(root, bad_delivery)
            findings = vrb.verify(root, native=False)
            self.assertTrue(any("on_demand" in item for item in findings), findings)

    def test_doctor_accepts_not_installed_and_rejects_corrupt_or_missing_state(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "bundle"
            manifest = vrb._fixture(root)
            healthy = vrb._doctor_report(root, manifest)
            not_installed = vrb._with(
                healthy, "project_kernel",
                resolved_path=None, state="not_installed", sha256=None, match=None, source=None, provenance=None,
            )
            vrb.evaluate_doctor_report(not_installed, root, manifest)
            for bad_state in (None, "corrupt", "digest_mismatch"):
                with self.subTest(state=bad_state):
                    report = vrb._with(
                        healthy, "formal_kernel",
                        resolved_path=None, state=bad_state, sha256=None, match=None, source=None, provenance=None,
                    )
                    with self.assertRaises(vrb.BundleError):
                        vrb.evaluate_doctor_report(report, root, manifest)

    def test_lean_archive_verifies_valid_tar_xz_tar_gz_and_zip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            linux_coord = "metacodes-lean-kernel-0.19.0-x86_64-linux-gnu"
            linux_members = _lean_members(linux_coord, _elf((".text", ".rodata")))
            tar_xz = base / f"{linux_coord}.tar.xz"
            tar_gz = base / f"{linux_coord}.tar.gz"
            _write_tar(tar_xz, linux_members, "w:xz")
            _write_tar(tar_gz, linux_members, "w:gz")
            self.assertEqual(vrb.verify_lean_archive(tar_xz, check_codesign=False), [])
            self.assertEqual(vrb.verify_lean_archive(tar_gz, check_codesign=False), [])

            win_coord = "metacodes-lean-kernel-0.19.0-x86_64-windows-gnu"
            win_members = _lean_members(win_coord, _pe(), is_windows=True)
            win_zip = base / f"{win_coord}.zip"
            _write_zip(win_zip, win_members)
            self.assertEqual(vrb.verify_lean_archive(win_zip, check_codesign=False), [])

            mac_coord = "metacodes-lean-kernel-0.19.0-aarch64-macos"
            mac_members = _lean_members(mac_coord, _macho((0x0F, 0x01, 0x3C)))
            mac_xz = base / f"{mac_coord}.tar.xz"
            _write_tar(mac_xz, mac_members, "w:xz")
            self.assertEqual(vrb.verify_lean_archive(mac_xz, check_codesign=False), [])

    def test_lean_archive_catches_missing_tampered_unstripped_and_local_symbols(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            coord = "metacodes-lean-kernel-0.19.0-x86_64-linux-gnu"
            arc = base / f"{coord}.tar.xz"

            for omitted in (
                "share/licenses/lean4-LICENSE",
                "libexec/metacodes/metacodes-lean-kernel",
                "libexec/metacodes/metacodes-lean-kernel.provenance.json",
                "libexec/metacodes/metacodes-lean-kernel.build-receipt.json",
            ):
                with self.subTest(omitted=omitted):
                    _write_tar(arc, _lean_members(coord, _elf((".text",)), omit_member=omitted), "w:xz")
                    findings = vrb.verify_lean_archive(arc, check_codesign=False)
                    self.assertTrue(any(f"missing member: {omitted}" in f for f in findings), findings)

            _write_tar(arc, _lean_members(coord, _elf((".text",)), bad_prov=True), "w:xz")
            self.assertTrue(any("provenance mismatch" in f for f in vrb.verify_lean_archive(arc, check_codesign=False)))

            _write_tar(arc, _lean_members(coord, _elf((".text",)), bad_receipt=True), "w:xz")
            self.assertTrue(any("build receipt mismatch" in f for f in vrb.verify_lean_archive(arc, check_codesign=False)))

            _write_tar(arc, _lean_members(coord, _elf((".text",)), empty_license=True), "w:xz")
            self.assertTrue(any("license is empty" in f for f in vrb.verify_lean_archive(arc, check_codesign=False)))

            _write_tar(arc, _lean_members(coord, _elf((".text", ".symtab"))), "w:xz")
            self.assertTrue(any("unstripped" in f for f in vrb.verify_lean_archive(arc, check_codesign=False)))

            mac_coord = "metacodes-lean-kernel-0.19.0-aarch64-macos"
            mac_arc = base / f"{mac_coord}.tar.xz"
            _write_tar(mac_arc, _lean_members(mac_coord, _macho((0x0F, 0x24, 0x3C))), "w:xz")
            self.assertTrue(any("unstripped" in f for f in vrb.verify_lean_archive(mac_arc, check_codesign=False)))

            _write_tar(mac_arc, _lean_members(mac_coord, _macho((0x0F, 0x0E))), "w:xz")
            self.assertTrue(any("local symbols" in f for f in vrb.verify_lean_archive(mac_arc, check_codesign=False)))

            _write_tar(mac_arc, _lean_members(mac_coord, _macho((0x02,))), "w:xz")
            self.assertTrue(any("local symbols" in f for f in vrb.verify_lean_archive(mac_arc, check_codesign=False)))

    def test_lean_archive_rejects_windows_zip_defects_and_malformed_or_unstripped_binaries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            linux_coord = "metacodes-lean-kernel-0.19.0-x86_64-linux-gnu"
            linux_arc = base / f"{linux_coord}.tar.xz"
            _write_tar(linux_arc, _lean_members(linux_coord, b"\x7fELF\x02\x01\x01" + b"\0" * 16), "w:xz")
            findings = vrb.verify_lean_archive(linux_arc, check_codesign=False)
            self.assertTrue(any("malformed or truncated ELF" in f for f in findings), findings)

            mac_coord = "metacodes-lean-kernel-0.19.0-aarch64-macos"
            mac_arc = base / f"{mac_coord}.tar.xz"
            _write_tar(mac_arc, _lean_members(mac_coord, b"\xcf\xfa\xed\xfe" + b"\0" * 12), "w:xz")
            findings = vrb.verify_lean_archive(mac_arc, check_codesign=False)
            self.assertTrue(any("malformed or truncated Mach-O" in f for f in findings), findings)

            win_coord = "metacodes-lean-kernel-0.19.0-x86_64-windows-gnu"
            win_zip = base / f"{win_coord}.zip"
            _write_zip(win_zip, _lean_members(win_coord, _pe(), is_windows=True, omit_member="libexec/metacodes/metacodes-lean-kernel.exe.build-receipt.json"))
            findings = vrb.verify_lean_archive(win_zip, check_codesign=False)
            self.assertTrue(any("missing member: libexec/metacodes/metacodes-lean-kernel.exe.build-receipt.json" in f for f in findings), findings)

            win_tar = base / f"{win_coord}.tar.xz"
            _write_tar(win_tar, _lean_members(win_coord, _pe(), is_windows=True), "w:xz")
            findings = vrb.verify_lean_archive(win_tar, check_codesign=False)
            self.assertTrue(any("windows Lean archive must be a .zip" in f for f in findings), findings)

            _write_zip(win_zip, _lean_members(win_coord, _pe(symtab_ptr=0x100, num_symbols=4), is_windows=True))
            findings = vrb.verify_lean_archive(win_zip, check_codesign=False)
            self.assertTrue(any("unstripped (COFF symbol table present)" in f for f in findings), findings)

            _write_zip(win_zip, _lean_members(win_coord, _pe(section_names=(b".text", b".debug_i")), is_windows=True))
            findings = vrb.verify_lean_archive(win_zip, check_codesign=False)
            self.assertTrue(any("unstripped (debug section .debug_i)" in f for f in findings), findings)

            _write_zip(win_zip, _lean_members(win_coord, b"MZshort", is_windows=True))
            findings = vrb.verify_lean_archive(win_zip, check_codesign=False)
            self.assertTrue(any("malformed or truncated PE" in f for f in findings), findings)

    def test_windows_authenticode_check_and_pe_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "bundle"
            manifest = vrb._fixture(root)
            rel = "bin/metacodes.exe"
            digest = vrb._write(root, rel, _pe())
            manifest["files"].append({"path": rel, "sha256": digest})
            manifest["files"].sort(key=lambda entry: entry["path"])
            self.assertTrue(vrb.is_pe_file(root / rel))
            self.assertFalse(vrb.is_pe_file(root / "bin/metacodes"))

            with mock.patch.object(vrb.os, "name", "posix"), mock.patch.object(vrb.shutil, "which", return_value=None):
                vrb.check_windows_authenticode(root, manifest, require=False)
                with self.assertRaisesRegex(vrb.BundleError, "osslsigncode is not installed"):
                    vrb.check_windows_authenticode(root, manifest, require=True)

            with (
                mock.patch.object(vrb.os, "name", "posix"),
                mock.patch.object(vrb.shutil, "which", return_value="/usr/bin/osslsigncode"),
                mock.patch.object(vrb.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "Succeeded", "")),
            ):
                vrb.check_windows_authenticode(root, manifest, require=True)

            with (
                mock.patch.object(vrb.os, "name", "posix"),
                mock.patch.object(vrb.shutil, "which", return_value="/usr/bin/osslsigncode"),
                mock.patch.object(vrb.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "No signature found", "")),
            ):
                vrb.check_windows_authenticode(root, manifest, require=False)
                with self.assertRaisesRegex(vrb.BundleError, "invalid Authenticode signature"):
                    vrb.check_windows_authenticode(root, manifest, require=True)

            with (
                mock.patch.object(vrb.os, "name", "nt"),
                mock.patch.object(vrb.shutil, "which", return_value="pwsh.exe"),
                mock.patch.object(vrb.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "Valid\n", "")),
            ):
                vrb.check_windows_authenticode(root, manifest, require=True)

            with (
                mock.patch.object(vrb.os, "name", "nt"),
                mock.patch.object(vrb.shutil, "which", return_value="pwsh.exe"),
                mock.patch.object(vrb.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "HashMismatch\n", "")),
            ):
                with self.assertRaisesRegex(vrb.BundleError, "HashMismatch"):
                    vrb.check_windows_authenticode(root, manifest, require=False)

    def test_build_lean_kernel_signtool_includes_timestamp_flags(self) -> None:
        script = (vrb.PROJECT_ROOT / "scripts" / "build-lean-kernel.sh").read_text(encoding="utf-8")
        self.assertIn('"$SIGNTOOL_PATH" sign /f "$SIGNTOOL_CERT" /fd SHA256 /tr "$timestamp_url" /td SHA256 "$output"', script)
        self.assertIn("SIGNTOOL_TIMESTAMP_URL", script)

    def test_verify_lean_archive_enforces_require_authenticode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            coordinate = "metacodes-lean-kernel-0.2.0-x86_64-windows-gnu"
            archive = Path(tmp) / f"{coordinate}.zip"
            _write_zip(archive, _lean_members(coordinate, _pe(), is_windows=True))
            with mock.patch.object(vrb, "os", wraps=os) as mock_os, mock.patch.object(vrb.shutil, "which", return_value=None):
                mock_os.name = "posix"
                self.assertEqual(vrb.verify_lean_archive(archive, require_authenticode=False), [])
                findings = vrb.verify_lean_archive(archive, require_authenticode=True)
                self.assertTrue(any("osslsigncode is not installed" in item for item in findings), findings)
            with (
                mock.patch.object(vrb, "os", wraps=os) as mock_os,
                mock.patch.object(vrb.shutil, "which", return_value="/usr/bin/osslsigncode"),
                mock.patch.object(vrb.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "Succeeded", "")),
            ):
                mock_os.name = "posix"
                self.assertEqual(vrb.verify_lean_archive(archive, require_authenticode=True), [])
            with mock.patch.object(vrb, "check_windows_authenticode") as mock_check:
                self.assertEqual(vrb.verify_lean_archive(archive, check_codesign=False, require_authenticode=False), [])
                mock_check.assert_not_called()
                self.assertEqual(vrb.verify_lean_archive(archive, check_codesign=False, require_authenticode=True), [])
                mock_check.assert_called_once()
                self.assertIs(mock_check.call_args.kwargs.get("require"), True)


if __name__ == "__main__":
    unittest.main()
