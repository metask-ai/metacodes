"""The default install carries the CLI, filesystem helper and pinned tools;
`verify_install_prefix.py` checks the complete prefix in CI."""
from __future__ import annotations

import json
import struct
import tempfile
import unittest
from pathlib import Path

from scripts.verify_install_prefix import (
    check,
    check_build_strip,
    evaluate_daemon,
    evaluate_doctor,
    evaluate_kernels,
    macho_has_local_symbols,
    macho_unstripped,
)

# The doctor always reports both kernels and the daemon; unpinned and absent is
# the development-install shape.
KERNELS_ABSENT = [
    {"name": "formal_kernel", "resolved_path": None, "expected_sha256": None, "match": None, "source": None, "provenance": None},
    {"name": "project_kernel", "resolved_path": None, "expected_sha256": None, "match": None, "source": None, "provenance": None},
    {"name": "tinykgd", "resolved_path": None, "expected_sha256": None, "match": None, "source": None, "provenance": None},
]


DEFAULT_FILES = (
    "bin/metacodes", "bin/metacodes-fs-helper", "bin/rg", "share/licenses/ripgrep-LICENSE-MIT",
    "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.provenance.json",
)

RELEASE_FILES = (
    "bin/metacodes", "bin/metacodes-fs-helper", "bin/rg", "share/licenses/ripgrep-LICENSE-MIT", "share/licenses/metacodes-LICENSE",
    "share/licenses/tinykg-LICENSE", "share/licenses/THIRD_PARTY_NOTICES.md", "share/doc/README.md",
    "share/doc/CHANGELOG-0.2.0-dev.md", "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.provenance.json",
    "vendor/tinykg/tinykgd", "vendor/tinykg/tinykgd.provenance.json",
)


def release_report(root, **overrides):
    shipped = {
        "ripgrep": "bin/rg",
        "tinykg": "vendor/tinykg/tinykg",
        "tinykgd": "vendor/tinykg/tinykgd",
    }
    checks = []
    for name, path in shipped.items():
        check = {"name": name, "resolved_path": str(root / path), "sha256": "ab" * 32, "expected_sha256": "ab" * 32,
                 "match": True, "source": "adjacent", "provenance": None if name == "ripgrep" else True}
        check.update(overrides.get(name, {}))
        checks.append(check)
    for name in ("formal_kernel", "project_kernel"):
        check = {"name": name, "resolved_path": None, "sha256": None, "expected_sha256": "ab" * 32,
                 "match": None, "source": None, "provenance": None, "state": "not_installed"}
        check.update(overrides.get(name, {}))
        checks.append(check)
    return {"checks": checks}


def elf_image(section_names):
    names = [".shstrtab", *section_names]
    table = b"\0"
    name_offsets = []
    for name in names:
        name_offsets.append(len(table))
        table += name.encode() + b"\0"
    table += b"\0" * (-len(table) % 8)
    section_offset = 64 + len(table)
    header = b"\x7fELF\x02\x01\x01" + b"\0" * 9 + struct.pack(
        "<HHIQQQIHHHHHH", 2, 62, 1, 0, 0, section_offset, 0, 64, 0, 0, 64, len(names) + 1, 1)
    sections = b"\0" * 64 + struct.pack("<IIQQQQIIQQ", name_offsets[0], 3, 0, 0, 64, len(table), 0, 0, 1, 0)
    for offset in name_offsets[1:]:
        sections += struct.pack("<IIQQQQIIQQ", offset, 1, 0, 0, 0, 0, 0, 0, 1, 0)
    return header + table + sections


def macho_image(symbol_types):
    symtab_offset = 32 + 24
    symbols = b"".join(struct.pack("<IBBHQ", 1, kind, 1, 0, 0) for kind in symbol_types)
    strings = b"\0_s\0"
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
    command = struct.pack("<IIIIII", 2, 24, symtab_offset, len(symbol_types), symtab_offset + len(symbols), len(strings))
    return header + command + symbols + strings


def encode_uleb128(value: int) -> bytes:
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def macho_export_trie(names: tuple[str, ...]) -> bytes:
    if not names:
        return b""
    nodes: list[bytes] = [encode_uleb128(2) + b"\x00\x00\x00" for _ in names]
    offsets: list[int] = []
    root_size = 2 + sum(len(name.encode("ascii")) + 1 + 4 for name in names)
    while True:
        pos = root_size
        offsets = []
        for node in nodes:
            offsets.append(pos)
            pos += len(node)
        root = bytearray(b"\x00" + bytes([len(names)]))
        for name, off in zip(names, offsets):
            root.extend(name.encode("ascii") + b"\x00" + encode_uleb128(off))
        if len(root) == root_size:
            return bytes(root) + b"".join(nodes)
        root_size = len(root)


def pe_image(export_names: tuple[bytes, ...] = (), stack_reserve: int = 16 * 1024 * 1024) -> bytes:
    pe_off = 0x40
    opt_size = 240
    sec_off = pe_off + 24 + opt_size
    raw_ptr = 0x200
    exp_rva = 0x1000
    if not export_names:
        buf = bytearray(raw_ptr)
        buf[0:2] = b"MZ"
        struct.pack_into("<I", buf, 0x3C, pe_off)
        buf[pe_off:pe_off + 4] = b"PE\x00\x00"
        struct.pack_into("<H", buf, pe_off + 6, 0)
        struct.pack_into("<H", buf, pe_off + 20, opt_size)
        struct.pack_into("<H", buf, pe_off + 24, 0x20B)
        struct.pack_into("<QQ", buf, pe_off + 24 + 72, stack_reserve, 4096)
        return bytes(buf)
    names_rva = exp_rva + 40
    name_data = bytearray()
    name_rvas = []
    cursor = names_rva + 4 * len(export_names)
    for name in export_names:
        name_rvas.append(cursor)
        encoded = name + b"\x00"
        name_data.extend(encoded)
        cursor += len(encoded)
    exp_dir = bytearray(40)
    struct.pack_into("<I", exp_dir, 24, len(export_names))
    struct.pack_into("<I", exp_dir, 32, names_rva)
    sec_data = bytes(exp_dir) + b"".join(struct.pack("<I", rva) for rva in name_rvas) + bytes(name_data)
    buf = bytearray(raw_ptr + len(sec_data))
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 0x3C, pe_off)
    buf[pe_off:pe_off + 4] = b"PE\x00\x00"
    struct.pack_into("<H", buf, pe_off + 6, 1)
    struct.pack_into("<H", buf, pe_off + 20, opt_size)
    struct.pack_into("<H", buf, pe_off + 24, 0x20B)
    struct.pack_into("<QQ", buf, pe_off + 24 + 72, stack_reserve, 4096)
    struct.pack_into("<II", buf, pe_off + 24 + 112, exp_rva, len(sec_data))
    struct.pack_into("<IIII", buf, sec_off + 8, len(sec_data), exp_rva, len(sec_data), raw_ptr)
    buf[raw_ptr:raw_ptr + len(sec_data)] = sec_data
    return bytes(buf)


class VerifyInstallPrefixTest(unittest.TestCase):
    def _make(self, names):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        for name in names:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        return root

    def test_matching_prefix(self):
        root = self._make(DEFAULT_FILES)
        self.assertEqual(check(root), [])

    def test_a_missing_sandbox_helper_is_named(self):
        root = self._make(DEFAULT_FILES)
        (root / "bin/metacodes-fs-helper").unlink()
        self.assertEqual(check(root), ["missing: bin/metacodes-fs-helper"])

    def test_an_elf_sandbox_helper_with_debug_sections_or_a_symbol_table_is_named(self):
        root = self._make(DEFAULT_FILES)
        helper = root / "bin/metacodes-fs-helper"
        helper.write_bytes(elf_image((".text", ".rodata")))
        self.assertEqual(check(root), [])
        helper.write_bytes(elf_image((".text", ".debug_info", ".debug_line")))
        self.assertEqual(check(root), ["unstripped: bin/metacodes-fs-helper"])
        helper.write_bytes(elf_image((".text", ".symtab", ".strtab")))
        self.assertEqual(check(root), ["unstripped: bin/metacodes-fs-helper"])

    def test_a_mach_o_sandbox_helper_with_debugging_symbols_is_named(self):
        root = self._make(DEFAULT_FILES)
        helper = root / "bin/metacodes-fs-helper"
        helper.write_bytes(macho_image((0x0F, 0x0E, 0x01)))
        self.assertEqual(check(root), [])
        helper.write_bytes(macho_image((0x64, 0x0E, 0x0F)))
        self.assertEqual(check(root), ["unstripped: bin/metacodes-fs-helper"])
        helper.write_bytes(macho_image((0x0F, 0x24)))
        self.assertEqual(check(root), ["unstripped: bin/metacodes-fs-helper"])

    def test_prefix_without_vendored_ripgrep_is_accepted_only_when_asked(self):
        root = self._make(("bin/metacodes", "bin/metacodes-fs-helper", "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.provenance.json"))
        self.assertIn("missing: bin/rg", check(root))
        self.assertIn("missing: share/licenses/ripgrep-LICENSE-MIT", check(root))
        self.assertEqual(check(root, ripgrep=False), [])

    def test_a_linux_unit_ships_busybox_and_a_macos_unit_does_not(self):
        root = self._make(DEFAULT_FILES)
        (root / "bin/metacodes").write_bytes(b"\x7fELF\x02\x01\x01")
        self.assertEqual(check(root), ["missing: bin/busybox", "missing: share/licenses/busybox-LICENSE"])
        self._make_in(root, ("bin/busybox", "share/licenses/busybox-LICENSE"))
        self.assertEqual(check(root), [])
        (root / "bin/metacodes").write_bytes(b"\xcf\xfa\xed\xfe")
        self.assertEqual(check(root), ["unexpected: bin/busybox", "unexpected: share/licenses/busybox-LICENSE"])

    def test_a_windows_unit_ships_busybox_exe(self):
        root = self._make(("bin/metacodes.exe", "bin/rg.exe", "share/licenses/ripgrep-LICENSE-MIT", "vendor/tinykg/tinykg.exe", "vendor/tinykg/tinykg.provenance.json"))
        self.assertEqual(check(root), ["missing: bin/busybox.exe", "missing: share/licenses/busybox-LICENSE"])

    def _make_in(self, root, names):
        for name in names:
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()

    def test_extra_and_missing_are_named(self):
        root = self._make(("bin/metacodes", "bin/metacodes-fs-helper", "bin/rg", "share/licenses/ripgrep-LICENSE-MIT", "vendor/tinykg/tinykg", "extra.txt"))
        findings = check(root)
        self.assertIn("missing: vendor/tinykg/tinykg.provenance.json", findings)
        self.assertIn("unexpected: extra.txt", findings)

    def test_windows_names_and_ships_no_sandbox_helper(self):
        root = self._make(("bin/metacodes.exe", "bin/rg.exe", "share/licenses/ripgrep-LICENSE-MIT", "bin/busybox.exe", "share/licenses/busybox-LICENSE", "vendor/tinykg/tinykg.exe", "vendor/tinykg/tinykg.provenance.json"))
        self.assertEqual(check(root), [])
        self._make_in(root, ("bin/metacodes-fs-helper.exe",))
        self.assertEqual(check(root), ["unexpected: bin/metacodes-fs-helper.exe"])
        (root / "bin/metacodes-fs-helper.exe").unlink()
        self._make_in(root, ("bin/metacodes-fs-helper",))
        self.assertEqual(check(root), ["unexpected: bin/metacodes-fs-helper"])

    def test_a_missing_ripgrep_is_named(self):
        root = self._make(DEFAULT_FILES)
        self.assertEqual(check(root), [])
        (root / "bin/rg").unlink()
        self.assertIn("missing: bin/rg", check(root))

    def test_doctor_report_accepts_the_adjacent_matching_tinykg(self):
        root = self._make(DEFAULT_FILES)
        report = {
            "checks": [
                {"name": "ripgrep", "resolved_path": "/usr/bin/rg", "sha256": "ab", "expected_sha256": None, "match": None, "source": "path"},
                {"name": "tinykg", "resolved_path": str(root / "vendor" / "tinykg" / "tinykg"), "sha256": "cd", "expected_sha256": "cd", "match": True, "source": "adjacent", "provenance": True},
                *KERNELS_ABSENT,
            ]
        }
        self.assertEqual(evaluate_doctor(report, root), [])

    def test_release_doctor_requires_adjacent_ripgrep(self):
        root = self._make(RELEASE_FILES)
        self.assertEqual(evaluate_doctor(release_report(root), root, release=True), [])
        report = release_report(root, ripgrep={"source": "path", "expected_sha256": None, "match": None})
        findings = evaluate_doctor(report, root, release=True)
        self.assertEqual(len(findings), 2)
        self.assertTrue(any("expected 'adjacent'" in finding for finding in findings))
        # Without --release the ripgrep shape passes: a development install
        # resolves rg from PATH first.
        self.assertEqual(evaluate_doctor(report, root), [])

    def test_doctor_report_names_every_deviation(self):
        root = self._make(DEFAULT_FILES)
        report = {
            "checks": [
                {"name": "tinykg", "resolved_path": "/elsewhere/tinykg", "sha256": "cd", "expected_sha256": "ef", "match": False, "source": "env"},
            ]
        }
        findings = evaluate_doctor(report, root)
        self.assertEqual(len(findings), 8)
        self.assertTrue(any("tinykg provenance is None" in finding for finding in findings))
        self.assertTrue(any("no ripgrep check" in finding for finding in findings))
        self.assertTrue(any("no formal_kernel check" in finding for finding in findings))
        self.assertTrue(any("no project_kernel check" in finding for finding in findings))
        self.assertTrue(any("no tinykgd check" in finding for finding in findings))
        self.assertTrue(any("not under" in finding for finding in findings))
        self.assertTrue(any("expected 'adjacent'" in finding for finding in findings))
        self.assertTrue(any("expected true" in finding for finding in findings))
        self.assertEqual(evaluate_doctor({"nope": 1}, root), ["doctor: report has no checks array"])

    def test_release_prefix_carries_licences_docs_daemon_and_manifest_without_bundled_lean(self):
        root = self._make(RELEASE_FILES)
        (root / "bin/metacodes").write_bytes(macho_image((0x0F, 0x01, 0x3C)))
        self.assertEqual(check(root, release=True), [])
        self.assertIn("unexpected: share/licenses/metacodes-LICENSE", check(root))
        (root / "manifest.json").write_text(json.dumps({"build": {"strip": True, "tui": "off"}}), encoding="utf-8")
        self.assertEqual(check(root, release=True), [])
        (root / "libexec/metacodes").mkdir(parents=True)
        (root / "libexec/metacodes/metacodes-lean-kernel").write_bytes(b"lean")
        self.assertIn("unexpected: libexec/metacodes/metacodes-lean-kernel", check(root, release=True))
        (root / "libexec/metacodes/metacodes-lean-kernel").unlink()
        (root / "libexec/metacodes").rmdir()
        (root / "libexec").rmdir()
        (root / "share/doc/CHANGELOG-0.2.0-dev.md").unlink()
        self.assertIn("missing: share/doc/CHANGELOG-<version>.md", check(root, release=True))
        (root / "vendor/tinykg/tinykgd").unlink()
        findings = check(root, release=True)
        self.assertIn("missing: vendor/tinykg/tinykgd", findings)

    def test_tui_layout_and_notices_are_checked_bidirectionally(self):
        root = self._make(RELEASE_FILES)
        (root / "bin/metacodes").write_bytes(macho_image((0x0F, 0x01, 0x3C)))
        manifest = root / "manifest.json"
        notices = root / "share/licenses/metacodes-tui-NOTICES.md"
        legacy = root / "bin/metacodes-tui"

        manifest.write_text(json.dumps({"build": {"strip": True, "tui": "embedded"}, "files": []}), encoding="utf-8")
        findings = check(root, release=True)
        self.assertIn("missing: share/licenses/metacodes-tui-NOTICES.md", findings)
        self.assertIn("missing: share/licenses/metacodes-tui-NOTICES.md in manifest.json", findings)

        notices.write_text("notices", encoding="utf-8")
        manifest.write_text(
            json.dumps({
                "build": {"strip": True, "tui": "embedded"},
                "files": [{"path": "share/licenses/metacodes-tui-NOTICES.md"}],
            }),
            encoding="utf-8",
        )
        self.assertEqual(check(root, release=True), [])

        legacy.write_bytes(b"tui")
        self.assertIn("unexpected: bin/metacodes-tui", check(root, release=True))
        legacy.unlink()

        legacy_exe = root / "bin/metacodes-tui.exe"
        legacy_exe.write_bytes(b"tui")
        self.assertIn("unexpected: bin/metacodes-tui.exe", check(root, release=True))
        legacy_exe.unlink()

        manifest.write_text(
            json.dumps({
                "build": {"strip": True, "tui": "embedded"},
                "files": [
                    {"path": "share/licenses/metacodes-tui-NOTICES.md"},
                    {"path": "bin/metacodes-tui.exe"},
                ],
            }),
            encoding="utf-8",
        )
        self.assertIn("unexpected: bin/metacodes-tui.exe in manifest.json", check(root, release=True))

        notices.write_text("", encoding="utf-8")
        manifest.write_text(
            json.dumps({
                "build": {"strip": True, "tui": "embedded"},
                "files": [{"path": "share/licenses/metacodes-tui-NOTICES.md"}],
            }),
            encoding="utf-8",
        )
        self.assertIn("empty: share/licenses/metacodes-tui-NOTICES.md", check(root, release=True))
        notices.write_text("notices", encoding="utf-8")

        manifest.write_text(
            json.dumps({
                "build": {"strip": True, "tui": "off"},
                "files": [{"path": "share/licenses/metacodes-tui-NOTICES.md"}],
            }),
            encoding="utf-8",
        )
        findings = check(root, release=True)
        self.assertIn("unexpected: share/licenses/metacodes-tui-NOTICES.md", findings)
        self.assertIn("unexpected: share/licenses/metacodes-tui-NOTICES.md in manifest.json", findings)

        notices.unlink()
        manifest.write_text(
            json.dumps({
                "build": {"strip": True, "tui": "off"},
                "files": [{"path": "bin/metacodes-tui.exe"}],
            }),
            encoding="utf-8",
        )
        self.assertIn("unexpected: bin/metacodes-tui.exe in manifest.json", check(root, release=True))
        manifest.write_text(json.dumps({"build": {"strip": True, "tui": "off"}, "files": []}), encoding="utf-8")
        legacy_exe.write_bytes(b"tui")
        self.assertIn("unexpected: bin/metacodes-tui.exe", check(root, release=True))
        legacy_exe.unlink()
        self.assertEqual(check(root, release=True), [])

        manifest.write_text(json.dumps({"build": {"strip": True, "tui": "separate"}}), encoding="utf-8")
        self.assertIn("invalid or missing build.tui in manifest.json: 'separate'", check(root, release=True))

        manifest.write_text(json.dumps({"build": {"strip": True}}), encoding="utf-8")
        self.assertIn("invalid or missing build.tui in manifest.json: None", check(root, release=True))

        manifest.unlink()
        self.assertIn("missing: share/licenses/metacodes-tui-NOTICES.md", check(root, release=False, tui="embedded"))
        notices.write_text("", encoding="utf-8")
        self.assertIn("empty: share/licenses/metacodes-tui-NOTICES.md", check(root, release=False, tui="embedded"))
        notices.write_text("notices", encoding="utf-8")
        self.assertIn("unexpected: share/licenses/metacodes-tui-NOTICES.md", check(root, release=False, tui="off"))
        self.assertIn("unexpected: share/licenses/metacodes-tui-NOTICES.md", check(root, release=False))
        legacy.write_bytes(b"tui")
        self.assertIn("unexpected: bin/metacodes-tui", check(root, release=False, tui="embedded"))
        self.assertIn("unexpected: bin/metacodes-tui", check(root, release=False, tui="off"))
        legacy.unlink()
        legacy_exe.write_bytes(b"tui")
        self.assertIn("unexpected: bin/metacodes-tui.exe", check(root, release=False, tui="embedded"))
        self.assertIn("unexpected: bin/metacodes-tui.exe", check(root, release=False, tui="off"))
        self.assertEqual(check(root, tui="bogus"), ["invalid tui mode: 'bogus', expected 'embedded' or 'off'"])
        legacy_exe.unlink()
        notices.unlink()
        self.assertEqual(check(root, release=True, tui="off"), [])
        self.assertIn("missing: share/licenses/metacodes-tui-NOTICES.md", check(root, release=True, tui="embedded"))

    def test_off_prefix_with_notices_and_no_manifest_is_rejected(self):
        root = self._make(DEFAULT_FILES + ("share/licenses/metacodes-tui-NOTICES.md",))
        self.assertEqual(check(root, tui="embedded"), ["empty: share/licenses/metacodes-tui-NOTICES.md"])
        (root / "share/licenses/metacodes-tui-NOTICES.md").write_text("notices", encoding="utf-8")
        self.assertEqual(check(root, tui="off"), ["unexpected: share/licenses/metacodes-tui-NOTICES.md"])
        self.assertEqual(check(root, tui="embedded"), [])
        (root / "share/licenses/metacodes-tui-NOTICES.md").unlink()
        self.assertEqual(check(root, tui="embedded"), ["missing: share/licenses/metacodes-tui-NOTICES.md"])
        self.assertEqual(check(root, tui="off"), [])

    def test_hidden_private_symbols_detects_leaks_across_elf_macho_and_pe(self):
        import struct
        from scripts.verify_install_prefix import check_hidden_symbols

        def make_elf(sym_name: bytes, bind: int = 1, vis: int = 0) -> bytes:
            strtab = b"\x00" + sym_name + b"\x00"
            sym = struct.pack("<IBBHQQ", 1, (bind << 4) | 2, vis, 1, 0x1000, 16)
            sh_null = b"\x00" * 64
            sh_str = struct.pack("<IIQQQQIIQQ", 0, 3, 0, 0, 64, len(strtab), 0, 0, 1, 0)
            sh_sym = struct.pack("<IIQQQQIIQQ", 0, 11, 0, 0, 64 + len(strtab), len(sym), 1, 0, 8, 24)
            shoff = 64 + len(strtab) + len(sym)
            ehdr = bytearray(64)
            ehdr[0:7] = b"\x7fELF\x02\x01\x01"
            struct.pack_into("<Q", ehdr, 0x28, shoff)
            struct.pack_into("<HHH", ehdr, 0x3A, 64, 3, 1)
            return bytes(ehdr) + strtab + sym + sh_null + sh_str + sh_sym

        def make_macho(sym_name: bytes, n_type: int, trie_cmd: int | None = None, trie_bytes: bytes = b"") -> bytes:
            strtab = b"\x00" + sym_name + b"\x00"
            nlist = struct.pack("<IBBHQ", 1, n_type, 1, 0, 0x1000)
            cmds = []
            symtab_size = 24
            extra_size = 48 if trie_cmd in (0x22, 0x80000022) else (16 if trie_cmd == 0x80000033 else 0)
            sizeofcmds = symtab_size + extra_size
            symoff = 32 + sizeofcmds
            stroff = symoff + len(nlist)
            trie_off = stroff + len(strtab)
            cmds.append(struct.pack("<IIIIII", 2, symtab_size, symoff, 1, stroff, len(strtab)))
            if trie_cmd in (0x22, 0x80000022):
                cmds.append(struct.pack("<IIIIIIIIIIII", trie_cmd, 48, 0, 0, 0, 0, 0, 0, 0, 0, trie_off, len(trie_bytes)))
            elif trie_cmd == 0x80000033:
                cmds.append(struct.pack("<IIII", trie_cmd, 16, trie_off, len(trie_bytes)))
            hdr = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, len(cmds), sizeofcmds, 0, 0)
            return hdr + b"".join(cmds) + nlist + strtab + trie_bytes

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            (root / "bin/metacodes").write_bytes(make_elf(b"metacodes_tui_main", vis=0))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: metacodes_tui_main"])
            (root / "bin/metacodes").write_bytes(make_elf(b"metask_agentcore_custom", vis=0))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: metask_agentcore_custom"])
            (root / "bin/metacodes").write_bytes(make_elf(b"rust_eh_personality", vis=0))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: rust_eh_personality"])
            (root / "bin/metacodes").write_bytes(make_elf(b"metacodes_tui_main", vis=2))
            self.assertEqual(check_hidden_symbols(root), [])
            (root / "bin/metacodes").write_bytes(make_macho(b"_metask_agentcore_get_api", 0x0F))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: metask_agentcore_get_api"])
            (root / "bin/metacodes").write_bytes(make_macho(b"_metask_agentcore_extra", 0x03))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: metask_agentcore_extra"])
            (root / "bin/metacodes").write_bytes(make_macho(b"_rust_eh_personality", 0x0B))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes: rust_eh_personality"])
            (root / "bin/metacodes").write_bytes(make_macho(b"_metask_agentcore_get_api", 0x1F))
            self.assertEqual(check_hidden_symbols(root), [])
            leaked_trie = macho_export_trie(("_metacodes_tui_main", "_rust_eh_personality", "_metask_agentcore_foo", "_main"))
            (root / "bin/metacodes").write_bytes(make_macho(b"_metacodes_tui_main", 0x0E, 0x80000022, leaked_trie))
            self.assertEqual(check_hidden_symbols(root), [
                "exported private symbol in bin/metacodes: metacodes_tui_main",
                "exported private symbol in bin/metacodes: metask_agentcore_foo",
                "exported private symbol in bin/metacodes: rust_eh_personality",
            ])
            (root / "bin/metacodes").write_bytes(make_macho(b"_metacodes_tui_main", 0x0E, 0x80000033, leaked_trie))
            self.assertEqual(check_hidden_symbols(root), [
                "exported private symbol in bin/metacodes: metacodes_tui_main",
                "exported private symbol in bin/metacodes: metask_agentcore_foo",
                "exported private symbol in bin/metacodes: rust_eh_personality",
            ])
            (root / "bin/metacodes").write_bytes(make_macho(b"_main", 0x0F, 0x80000033, macho_export_trie(("_main",))))
            self.assertEqual(check_hidden_symbols(root), [])
            cyclic_trie = b"\x00\x01a\x00\x00"
            (root / "bin/metacodes").write_bytes(make_macho(b"_main", 0x0F, 0x80000022, cyclic_trie))
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes"])
            (root / "bin/metacodes").write_bytes(make_macho(b"_main", 0x0F, 0x80000033, b"\x00\x01a"))
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes"])
            (root / "bin/metacodes").write_bytes(b"NOT_A_BINARY")
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes"])
            (root / "bin/metacodes").write_bytes(b"\x7fELF\x01\x01\x01" + b"\x00" * 57)
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes"])
            (root / "bin/metacodes").write_bytes(b"\x7fELF\x02\x02\x01" + b"\x00" * 57)
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes"])
            (root / "bin/metacodes").unlink()
            (root / "bin/metacodes.exe").write_bytes(pe_image((b"metask_agentcore_get_api",)))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes.exe: metask_agentcore_get_api"])
            (root / "bin/metacodes.exe").write_bytes(pe_image((b"_metask_agentcore_other",)))
            self.assertEqual(check_hidden_symbols(root), ["exported private symbol in bin/metacodes.exe: metask_agentcore_other"])
            (root / "bin/metacodes.exe").write_bytes(pe_image((b"other_sym",)))
            self.assertEqual(check_hidden_symbols(root), [])
            (root / "bin/metacodes.exe").write_bytes(b"MZshort")
            self.assertEqual(check_hidden_symbols(root), ["unreadable or malformed executable for symbol check: bin/metacodes.exe"])

    def test_windows_release_prefix_names_exe_assets_without_bundled_lean(self):
        renames = {
            "bin/metacodes": "bin/metacodes.exe", "bin/rg": "bin/rg.exe", "vendor/tinykg/tinykg": "vendor/tinykg/tinykg.exe",
            "vendor/tinykg/tinykgd": "vendor/tinykg/tinykgd.exe",
        }
        files = []
        for name in RELEASE_FILES:
            if name == "bin/metacodes-fs-helper":
                continue
            files.append(renames.get(name, name))
        root = self._make(files + ["bin/busybox.exe", "share/licenses/busybox-LICENSE"])
        (root / "bin/metacodes.exe").write_bytes(pe_image())
        self.assertEqual(check(root, release=True), [])

    def test_a_windows_release_executable_must_reserve_a_16_mib_main_thread_stack(self):
        from scripts.verify_install_prefix import check_windows_main_stack, pe_stack_reserve
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            self.assertEqual(check_windows_main_stack(root), [])
            (root / "bin/metacodes.exe").write_bytes(pe_image())
            self.assertEqual(pe_stack_reserve(pe_image()), 16 * 1024 * 1024)
            self.assertEqual(check_windows_main_stack(root), [])
            (root / "bin/metacodes.exe").write_bytes(pe_image(stack_reserve=32 * 1024 * 1024))
            self.assertEqual(check_windows_main_stack(root), [])
            (root / "bin/metacodes.exe").write_bytes(pe_image(stack_reserve=1024 * 1024))
            self.assertEqual(check_windows_main_stack(root), [
                "bin/metacodes.exe reserves 1048576 bytes for its main-thread stack, below 16777216"])
            (root / "bin/metacodes.exe").write_bytes(b"MZshort")
            self.assertEqual(check_windows_main_stack(root), ["unreadable PE header for the stack check: bin/metacodes.exe"])

    def _kernel_report(self, root, **kernel):
        base = [
            {"name": "ripgrep", "resolved_path": str(root / "bin/rg"), "match": True, "source": "adjacent"},
            {"name": "tinykg", "resolved_path": str(root / "vendor/tinykg/tinykg"), "match": True, "source": "adjacent", "provenance": True},
        ]
        entry = {"name": "project_kernel", "resolved_path": None, "sha256": None, "expected_sha256": None, "match": None, "source": None, "provenance": None}
        entry.update(kernel)
        return {"checks": base + [{"name": "formal_kernel", "resolved_path": None, "expected_sha256": None, "provenance": None}, entry, KERNELS_ABSENT[2]]}

    def test_on_demand_absent_kernel_is_valid_while_corrupt_or_mismatched_fails(self):
        root = self._make(DEFAULT_FILES)
        self.assertEqual(evaluate_doctor(self._kernel_report(root), root), [])
        self.assertEqual(evaluate_doctor(release_report(root), root, release=True), [])
        findings = evaluate_doctor(self._kernel_report(root, expected_sha256="ab" * 32), root)
        self.assertEqual(len(findings), 1)
        self.assertIn("project_kernel is pinned", findings[0])
        self.assertIn("not shipped", findings[0])
        findings = evaluate_doctor(release_report(root, project_kernel={"state": "corrupt"}, tinykgd={"resolved_path": None, "expected_sha256": None}), root, release=True)
        self.assertEqual(len(findings), 2)
        self.assertTrue(any("project_kernel state is 'corrupt'" in finding for finding in findings))
        self.assertTrue(any("ships tinykgd" in finding for finding in findings))
        findings = evaluate_doctor(release_report(root, tinykgd={"expected_sha256": None, "match": None}), root, release=True)
        self.assertTrue(any("does not pin the tinykgd it ships" in finding for finding in findings))
        findings = evaluate_doctor(release_report(root, formal_kernel={"expected_sha256": None}), root, release=True)
        self.assertTrue(any("expected_sha256 is missing or invalid" in finding for finding in findings))
        findings = evaluate_doctor(release_report(root, project_kernel={"expected_sha256": "not-hex"}), root, release=True)
        self.assertTrue(any("expected_sha256 is missing or invalid" in finding for finding in findings))

    def test_a_shipped_kernel_needs_a_matching_digest_and_an_accepted_sidecar(self):
        root = self._make(DEFAULT_FILES + ("libexec/metacodes/metacodes-lean-kernel",))
        shipped = dict(resolved_path=str(root / "libexec/metacodes/metacodes-lean-kernel"), sha256="ab" * 32, expected_sha256="ab" * 32, match=True, source="adjacent", provenance=True)
        self.assertEqual(evaluate_doctor(self._kernel_report(root, **shipped), root), [])
        # The 2026-09-21 failure shape: everything matches, the sidecar was
        # read with the wrong kernel's loader.
        findings = evaluate_doctor(self._kernel_report(root, **dict(shipped, provenance=False)), root)
        self.assertEqual(len(findings), 1)
        self.assertIn("project_kernel provenance is False", findings[0])
        self.assertIn("project_kernel loader", findings[0])
        # Every deviation is named, not just the first.
        findings = evaluate_doctor(self._kernel_report(root, **dict(shipped, resolved_path="/elsewhere/metacodes-lean-kernel", source="env", match=False, provenance=None)), root)
        self.assertEqual(len(findings), 4)
        self.assertTrue(any("expected 'adjacent'" in f for f in findings))
        self.assertTrue(any("not under" in f for f in findings))
        self.assertTrue(any("match is False" in f for f in findings))
        self.assertTrue(any("provenance is None" in f for f in findings))

    def test_kernel_evaluation_covers_both_kernels_and_requires_their_presence(self):
        root = self._make(("bin/metacodes",))
        # A report without the kernel checks is not this doctor's report.
        self.assertEqual(evaluate_kernels({}, root), ["doctor: no formal_kernel check", "doctor: no project_kernel check"])
        by_name = {
            "formal_kernel": {"resolved_path": None, "expected_sha256": "cd" * 32},
            "project_kernel": {"resolved_path": None, "expected_sha256": "ef" * 32},
        }
        findings = evaluate_kernels(by_name, root)
        self.assertEqual([f.split(" ")[1] for f in findings], ["formal_kernel", "project_kernel"])

    def test_a_pinned_daemon_must_ship_beside_the_cli(self):
        root = self._make(("bin/metacodes", "vendor/tinykg/tinykg", "vendor/tinykg/tinykgd"))
        self.assertEqual(evaluate_daemon({}, root), ["doctor: no tinykgd check"])
        self.assertEqual(evaluate_daemon({"tinykgd": KERNELS_ABSENT[2]}, root), [])
        pinned_absent = dict(KERNELS_ABSENT[2], expected_sha256="ab" * 32)
        findings = evaluate_daemon({"tinykgd": pinned_absent}, root)
        self.assertEqual(len(findings), 1)
        self.assertIn("tinykgd is pinned", findings[0])
        shipped = {"name": "tinykgd", "resolved_path": str(root / "vendor/tinykg/tinykgd"), "sha256": "ab" * 32, "expected_sha256": "ab" * 32, "match": True, "source": "adjacent", "provenance": True}
        self.assertEqual(evaluate_daemon({"tinykgd": shipped}, root), [])
        # A shipped daemon whose staging receipt is missing or does not describe it.
        for verdict in (None, False):
            findings = evaluate_daemon({"tinykgd": dict(shipped, provenance=verdict)}, root)
            self.assertEqual(len(findings), 1)
            self.assertIn("staging receipt must describe this binary", findings[0])
        findings = evaluate_daemon({"tinykgd": dict(shipped, resolved_path="/elsewhere/tinykgd", source="env", match=False)}, root)
        self.assertEqual(len(findings), 3)

    def test_mach_o_n_opt_marker_is_not_flagged_unstripped(self):
        self.assertFalse(macho_unstripped(macho_image((0x0F, 0x01, 0x3C))))
        root = self._make(DEFAULT_FILES)
        helper = root / "bin/metacodes-fs-helper"
        helper.write_bytes(macho_image((0x0F, 0x01, 0x3C)))
        self.assertEqual(check(root), [])

    def test_mach_o_n_opt_with_real_stab_is_still_flagged_unstripped(self):
        self.assertTrue(macho_unstripped(macho_image((0x3C, 0x24))))
        self.assertTrue(macho_unstripped(macho_image((0x3C, 0x64, 0x0F))))
        root = self._make(DEFAULT_FILES)
        helper = root / "bin/metacodes-fs-helper"
        helper.write_bytes(macho_image((0x3C, 0x64, 0x0F)))
        self.assertEqual(check(root), ["unstripped: bin/metacodes-fs-helper"])

    def test_mach_o_has_local_symbols_distinguishes_local_n_sect_from_stripped_and_n_opt(self):
        self.assertFalse(macho_has_local_symbols(macho_image((0x0F, 0x01, 0x3C))))
        self.assertFalse(macho_has_local_symbols(macho_image((0x0F, 0x01, 0x1E))))
        self.assertFalse(macho_has_local_symbols(macho_image((0x00, 0x03, 0x0B, 0x0D))))
        self.assertTrue(macho_has_local_symbols(macho_image((0x0F, 0x01, 0x0E))))
        self.assertTrue(macho_has_local_symbols(macho_image((0x0F, 0x0E, 0x3C))))
        self.assertTrue(macho_has_local_symbols(macho_image((0x02,))))
        self.assertTrue(macho_has_local_symbols(macho_image((0x0A,))))
        self.assertTrue(macho_has_local_symbols(macho_image((0x0C,))))

    def test_mach_o_truncated_symtab_command_returns_false(self):
        header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 12, 0, 0)
        truncated = header + struct.pack("<III", 2, 12, 0)
        self.assertFalse(macho_unstripped(truncated))
        self.assertFalse(macho_has_local_symbols(truncated))

    def test_mach_o_short_symtab_cmdsize_does_not_read_past_command_boundary(self):
        symtab_offset = 32 + 24
        symbols = struct.pack("<IBBHQ", 1, 0x24, 1, 0, 0) + struct.pack("<IBBHQ", 1, 0x0E, 1, 0, 0)
        strings = b"\0_s\0"
        header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
        short_command = struct.pack("<IIIIII", 2, 12, symtab_offset, 2, symtab_offset + len(symbols), len(strings))
        image = header + short_command + symbols + strings
        self.assertFalse(macho_unstripped(image))
        self.assertFalse(macho_has_local_symbols(image))

    def test_mach_o_malformed_load_command_size_returns_false(self):
        header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, 24, 0, 0)
        too_small = header + struct.pack("<II", 0x1, 4) + b"\0" * 16
        past_end = header + struct.pack("<II", 0x1, 64) + b"\0" * 16
        self.assertFalse(macho_unstripped(too_small))
        self.assertFalse(macho_has_local_symbols(too_small))
        self.assertFalse(macho_unstripped(past_end))
        self.assertFalse(macho_has_local_symbols(past_end))

    def test_build_strip_matches_elf_and_mach_o_manifest_expectations(self):
        root = self._make(RELEASE_FILES + ("bin/busybox", "share/licenses/busybox-LICENSE"))
        cli = root / "bin/metacodes"
        manifest_path = root / "manifest.json"

        cli.write_bytes(elf_image((".text", ".rodata")))
        manifest_path.write_text(json.dumps({"build": {"strip": True, "tui": "off"}}), encoding="utf-8")
        self.assertEqual(check(root, release=True), [])

        cli.write_bytes(elf_image((".text", ".symtab")))
        self.assertEqual(
            check(root, release=True),
            ["build.strip mismatch for bin/metacodes: manifest says true, binary is unstripped"],
        )

        manifest_path.write_text(json.dumps({"build": {"strip": False, "tui": "off"}}), encoding="utf-8")
        self.assertEqual(check(root, release=True), [])

        cli.write_bytes(elf_image((".text", ".rodata")))
        self.assertEqual(
            check(root, release=True),
            ["build.strip mismatch for bin/metacodes: manifest says false, binary is stripped"],
        )

        cli.write_bytes(elf_image((".text", ".debug_info")))
        self.assertEqual(check(root, release=True), [])

        (root / "bin/busybox").unlink()
        (root / "share/licenses/busybox-LICENSE").unlink()
        cli.write_bytes(macho_image((0x0F, 0x01, 0x3C)))
        manifest_path.write_text(json.dumps({"build": {"strip": True, "tui": "off"}}), encoding="utf-8")
        self.assertEqual(check(root, release=True), [])

        cli.write_bytes(macho_image((0x0F, 0x24, 0x3C)))
        self.assertEqual(
            check(root, release=True),
            ["build.strip mismatch for bin/metacodes: manifest says true, binary is unstripped"],
        )

        cli.write_bytes(macho_image((0x0F, 0x64, 0x3C)))
        manifest_path.write_text(json.dumps({"build": {"strip": False, "tui": "off"}}), encoding="utf-8")
        self.assertEqual(check(root, release=True), [])

    def test_build_strip_skips_pe_and_non_elf_mach_o_files(self):
        root = self._make(("bin/metacodes.exe", "bin/metacodes"))
        (root / "bin/metacodes").write_bytes(b"MZstub")
        self.assertEqual(check_build_strip(root, {"build": {"strip": True}}), [])
        self.assertEqual(check_build_strip(root, {"build": {"strip": False}}), [])
        self.assertEqual(check_build_strip(root, {}), [])
        self.assertEqual(check_build_strip(root, {"build": {"strip": "true"}}), [])
