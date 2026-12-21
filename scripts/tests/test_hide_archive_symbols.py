from __future__ import annotations

import importlib.util
import struct
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parents[2] / "apps" / "cli" / "tui-rs" / "scripts" / "hide_archive_symbols.py"
SPEC = importlib.util.spec_from_file_location("hide_archive_symbols", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def _ar_member(name: bytes, payload: bytes, size_override: int | None = None, fmag: bytes = b"`\n") -> bytes:
    size = len(payload) if size_override is None else size_override
    header = (
        name.ljust(16, b" ")[:16]
        + b"0".ljust(12, b" ")
        + b"0".ljust(6, b" ")
        + b"0".ljust(6, b" ")
        + b"100644".ljust(8, b" ")
        + str(size).encode("ascii").ljust(10, b" ")[:10]
        + fmag
    )
    padded = payload + (b"\n" if len(payload) & 1 else b"")
    return header + padded


def _ar_archive(*members: bytes) -> bytes:
    return b"!<arch>\n" + b"".join(members)


def _macho_object(symbols: list[tuple[bytes, int]]) -> bytes:
    strtab = bytearray(b"\x00")
    entries = bytearray()
    for name, n_type in symbols:
        strx = len(strtab)
        strtab.extend(name + b"\x00")
        entries.extend(struct.pack("<IBBHQ", strx, n_type, 1 if (n_type & 0x0E) == 0x0E else 0, 0, 0))
    cmd_size = 24
    symoff = 32 + cmd_size
    stroff = symoff + len(entries)
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 1, 1, cmd_size, 0, 0)
    cmd = struct.pack("<IIIIII", 0x2, cmd_size, symoff, len(symbols), stroff, len(strtab))
    return header + cmd + bytes(entries) + bytes(strtab)


def _macho_symbol_types(obj: bytes) -> dict[str, int]:
    (cmd, cmdsize, symoff, nsyms, stroff, strsize) = struct.unpack_from("<IIIIII", obj, 32)
    assert cmd == 0x2 and cmdsize == 24
    strtab = obj[stroff:stroff + strsize]
    out: dict[str, int] = {}
    for index in range(nsyms):
        strx, n_type = struct.unpack_from("<IB", obj, symoff + index * 16)
        end = strtab.find(b"\x00", strx)
        name = strtab[strx:len(strtab) if end < 0 else end].decode("ascii")
        out[name] = n_type
    return out


def _elf_object(symbols: list[tuple[bytes, int, int, int]]) -> bytes:
    strtab = bytearray(b"\x00")
    symtab = bytearray(struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0))
    for name, st_info, st_other, st_shndx in symbols:
        strx = len(strtab)
        strtab.extend(name + b"\x00")
        symtab.extend(struct.pack("<IBBHQQ", strx, st_info, st_other, st_shndx, 0, 0))
    str_off = 64
    sym_off = str_off + len(strtab)
    sh_off = sym_off + len(symtab)
    ehdr = bytearray(64)
    ehdr[0:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 1, 62, 1, 0, 0, sh_off, 0, 64, 0, 0, 64, 3, 0)
    sh_null = b"\x00" * 64
    sh_str = struct.pack("<IIQQQQIIQQ", 0, 3, 0, 0, str_off, len(strtab), 0, 0, 1, 0)
    sh_sym = struct.pack("<IIQQQQIIQQ", 0, 2, 0, 0, sym_off, len(symtab), 1, 1, 8, 24)
    return bytes(ehdr) + bytes(strtab) + bytes(symtab) + sh_null + sh_str + sh_sym


def _elf_symbol_other(obj: bytes) -> dict[str, int]:
    (sh_off,) = struct.unpack_from("<Q", obj, 0x28)
    str_hdr = sh_off + 64
    sym_hdr = sh_off + 128
    str_off, str_size = struct.unpack_from("<QQ", obj, str_hdr + 0x18)
    sym_off, sym_size = struct.unpack_from("<QQ", obj, sym_hdr + 0x18)
    strtab = obj[str_off:str_off + str_size]
    out: dict[str, int] = {}
    pos = 0
    while pos + 24 <= sym_size:
        st_name, _st_info, st_other, _st_shndx = struct.unpack_from("<IBBH", obj, sym_off + pos)
        pos += 24
        if st_name == 0:
            continue
        end = strtab.find(b"\x00", st_name)
        name = strtab[st_name:len(strtab) if end < 0 else end].decode("ascii")
        out[name] = st_other
    return out


class HideArchiveSymbolsTest(unittest.TestCase):
    def _write_archive(self, content: bytes) -> Path:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = Path(tmp.name) / "libtest.a"
        path.write_bytes(content)
        return path

    def test_macho_hides_defined_globals_preserves_undef_and_is_idempotent(self) -> None:
        obj = _macho_object([
            (b"_metacodes_tui_main", 0x0F),
            (b"_defined_abs", 0x03),
            (b"_external_undef", 0x01),
            (b"_already_private", 0x1F),
        ])
        path = self._write_archive(_ar_archive(_ar_member(b"unit.o/", obj)))

        objects, hidden = MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual((objects, hidden), (1, 2))
        after = path.read_bytes()[8 + 60:8 + 60 + len(obj)]
        types = _macho_symbol_types(after)
        self.assertEqual(types["_metacodes_tui_main"], 0x1F)
        self.assertEqual(types["_defined_abs"], 0x13)
        self.assertEqual(types["_external_undef"], 0x01)
        self.assertEqual(types["_already_private"], 0x1F)

        objects2, hidden2 = MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual((objects2, hidden2), (1, 0))
        self.assertEqual(path.read_bytes()[8 + 60:8 + 60 + len(obj)], after)

    def test_elf_hides_default_and_protected_global_and_weak_preserves_undef_and_is_idempotent(self) -> None:
        obj = _elf_object([
            (b"metacodes_tui_main", (1 << 4) | 2, 0, 1),
            (b"protected_global", (1 << 4) | 2, 3, 1),
            (b"default_weak", (2 << 4) | 2, 0, 1),
            (b"protected_weak_flags", (2 << 4) | 2, 0x04 | 3, 1),
            (b"undef_global", (1 << 4) | 2, 0, 0),
            (b"already_hidden", (1 << 4) | 2, 2, 1),
        ])
        path = self._write_archive(_ar_archive(_ar_member(b"unit.o/", obj)))

        objects, hidden = MOD.hide_archive_symbols(path, ("metacodes_tui_main", "protected_global"))
        self.assertEqual((objects, hidden), (1, 4))
        after = path.read_bytes()[8 + 60:8 + 60 + len(obj)]
        vis = _elf_symbol_other(after)
        self.assertEqual(vis["metacodes_tui_main"], 2)
        self.assertEqual(vis["protected_global"], 2)
        self.assertEqual(vis["default_weak"], 2)
        self.assertEqual(vis["protected_weak_flags"], 0x04 | 2)
        self.assertEqual(vis["undef_global"], 0)
        self.assertEqual(vis["already_hidden"], 2)

        objects2, hidden2 = MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual((objects2, hidden2), (1, 0))
        self.assertEqual(path.read_bytes()[8 + 60:8 + 60 + len(obj)], after)

    def test_bsd_extended_member_name(self) -> None:
        name = b"very_long_bsd_object_member_name.o\x00\x00"
        obj = _macho_object([(b"_metacodes_tui_main", 0x0F)])
        path = self._write_archive(_ar_archive(_ar_member(f"#1/{len(name)}".encode("ascii"), name + obj)))

        objects, hidden = MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual((objects, hidden), (1, 1))
        after = path.read_bytes()[8 + 60 + len(name):8 + 60 + len(name) + len(obj)]
        self.assertEqual(_macho_symbol_types(after)["_metacodes_tui_main"], 0x1F)

    def test_gnu_extended_member_name_table(self) -> None:
        table = b"very_long_gnu_object_member_name.o/\n"
        obj = _elf_object([(b"metacodes_tui_main", (1 << 4) | 2, 0, 1)])
        gnu_table = _ar_member(b"//", table)
        member = _ar_member(b"/0", obj)
        path = self._write_archive(_ar_archive(gnu_table, member))

        objects, hidden = MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual((objects, hidden), (1, 1))
        start = 8 + len(gnu_table) + 60
        after = path.read_bytes()[start:start + len(obj)]
        self.assertEqual(_elf_symbol_other(after)["metacodes_tui_main"], 2)

    def test_missing_required_symbol_leaves_file_unchanged(self) -> None:
        obj = _elf_object([(b"other_symbol", (1 << 4) | 2, 0, 1)])
        original = _ar_archive(_ar_member(b"unit.o/", obj))
        path = self._write_archive(original)

        with self.assertRaisesRegex(ValueError, "missing required symbols: metacodes_tui_main"):
            MOD.hide_archive_symbols(path, ("metacodes_tui_main",))
        self.assertEqual(path.read_bytes(), original)

    def test_rejects_non_ar_magic(self) -> None:
        path = self._write_archive(b"not-an-archive")
        with self.assertRaisesRegex(ValueError, "not an ar archive"):
            MOD.hide_archive_symbols(path)

    def test_rejects_archive_without_objects(self) -> None:
        path = self._write_archive(_ar_archive(_ar_member(b"README.txt/", b"hello")))
        with self.assertRaisesRegex(ValueError, "no Mach-O or ELF object members found"):
            MOD.hide_archive_symbols(path)

    def test_rejects_bad_fmag(self) -> None:
        path = self._write_archive(_ar_archive(_ar_member(b"unit.o/", b"abcd", fmag=b"XX")))
        with self.assertRaisesRegex(ValueError, "invalid archive header magic"):
            MOD.hide_archive_symbols(path)

    def test_rejects_negative_member_size(self) -> None:
        for size in (-60, -10):
            with self.subTest(size=size):
                path = self._write_archive(_ar_archive(_ar_member(b"unit.o/", b"", size_override=size)))
                with self.assertRaisesRegex(ValueError, "negative archive member size"):
                    MOD.hide_archive_symbols(path)

    def test_rejects_oversized_member_size(self) -> None:
        path = self._write_archive(_ar_archive(_ar_member(b"unit.o/", b"abcd", size_override=999999)))
        with self.assertRaisesRegex(ValueError, "truncated archive member"):
            MOD.hide_archive_symbols(path)

    def test_rejects_negative_and_oversized_bsd_ext_len(self) -> None:
        for ext_len in (b"#1/-4", b"#1/999"):
            with self.subTest(ext_len=ext_len):
                path = self._write_archive(_ar_archive(_ar_member(ext_len, b"abcd")))
                with self.assertRaisesRegex(ValueError, "invalid BSD extended name length"):
                    MOD.hide_archive_symbols(path)


if __name__ == "__main__":
    unittest.main()
