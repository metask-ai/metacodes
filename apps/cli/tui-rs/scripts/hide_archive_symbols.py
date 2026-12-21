import struct
import sys
from pathlib import Path

AR_MAGIC = b"!<arch>\n"
AR_FMAG = b"`\n"
AR_SKIP_NAMES = frozenset((
    b"/",
    b"//",
    b"/SYM64/",
    b"__.SYMDEF",
    b"__.SYMDEF SORTED",
    b"__.SYMDEF_64",
    b"__.SYMDEF_64 SORTED",
))
MACHO_MH_MAGIC_64 = 0xFEEDFACF
MACHO_LC_SYMTAB = 0x2
MACHO_N_STAB = 0xE0
MACHO_N_EXT = 0x01
MACHO_N_PEXT = 0x10
MACHO_N_TYPE = 0x0E
MACHO_N_ABS = 0x02
MACHO_N_INDR = 0x0A
MACHO_N_SECT = 0x0E
MACHO_DEFINED_TYPES = (MACHO_N_ABS, MACHO_N_INDR, MACHO_N_SECT)
ELF_MAGIC = b"\x7fELF"
ELF_SHT_SYMTAB = 2
ELF_STB_GLOBAL = 1
ELF_STB_WEAK = 2
ELF_STV_DEFAULT = 0
ELF_STV_HIDDEN = 2
ELF_STV_PROTECTED = 3


def _read_c_string(buf: bytes, start: int) -> str:
    if start < 0 or start >= len(buf):
        return ""
    end = buf.find(b"\0", start)
    return buf[start:len(buf) if end < 0 else end].decode("ascii", "replace")


def _hide_macho_object(buf: bytearray, base: int, size: int, hidden_names: set[str]) -> int:
    if size < 32:
        raise ValueError("truncated Mach-O object header")
    (ncmds,) = struct.unpack_from("<I", buf, base + 16)
    offset = base + 32
    end = base + size
    count = 0
    for _ in range(ncmds):
        if offset + 8 > end:
            raise ValueError("truncated Mach-O load command")
        cmd, cmdsize = struct.unpack_from("<II", buf, offset)
        if cmdsize < 8 or offset + cmdsize > end:
            raise ValueError("malformed Mach-O load command size")
        if cmd == MACHO_LC_SYMTAB:
            if cmdsize < 24:
                raise ValueError("truncated Mach-O LC_SYMTAB command")
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", buf, offset + 8)
            sym_end = symoff + nsyms * 16
            str_end = stroff + strsize
            if sym_end > size or str_end > size:
                raise ValueError("Mach-O symbol table out of bounds")
            strtab = bytes(buf[base + stroff:base + str_end])
            for index in range(nsyms):
                entry = base + symoff + index * 16
                strx, n_type = struct.unpack_from("<IB", buf, entry)
                if (n_type & MACHO_N_STAB) != 0:
                    continue
                if (n_type & MACHO_N_EXT) == 0:
                    continue
                if (n_type & MACHO_N_TYPE) not in MACHO_DEFINED_TYPES:
                    continue
                if (n_type & MACHO_N_PEXT) == 0:
                    buf[entry + 4] = n_type | MACHO_N_PEXT
                    count += 1
                name = _read_c_string(strtab, strx)
                hidden_names.add(name[1:] if name.startswith("_") else name)
        offset += cmdsize
    return count


def _hide_elf_object(buf: bytearray, base: int, size: int, hidden_names: set[str]) -> int:
    if size < 64 or buf[base + 4] != 2 or buf[base + 5] != 1:
        raise ValueError("unsupported or truncated ELF object header")
    (shoff,) = struct.unpack_from("<Q", buf, base + 0x28)
    shentsize, shnum = struct.unpack_from("<HH", buf, base + 0x3A)
    if shnum == 0 or shoff == 0:
        return 0
    if shentsize < 64 or shoff + shnum * shentsize > size:
        raise ValueError("ELF section table out of bounds")
    count = 0
    for index in range(shnum):
        hdr = base + shoff + index * shentsize
        (sh_type,) = struct.unpack_from("<I", buf, hdr + 4)
        if sh_type != ELF_SHT_SYMTAB:
            continue
        sh_offset, sh_size, sh_link = struct.unpack_from("<QQI", buf, hdr + 0x18)
        (sh_entsize,) = struct.unpack_from("<Q", buf, hdr + 0x38)
        if sh_link >= shnum or sh_entsize < 24 or sh_offset + sh_size > size:
            raise ValueError("ELF symbol table out of bounds")
        str_hdr = base + shoff + sh_link * shentsize
        str_offset, str_size = struct.unpack_from("<QQ", buf, str_hdr + 0x18)
        if str_offset + str_size > size:
            raise ValueError("ELF string table out of bounds")
        strtab = bytes(buf[base + str_offset:base + str_offset + str_size])
        pos = 0
        while pos + sh_entsize <= sh_size:
            entry = base + sh_offset + pos
            pos += sh_entsize
            st_name, st_info, st_other, st_shndx = struct.unpack_from("<IBBH", buf, entry)
            if st_shndx == 0:
                continue
            bind = st_info >> 4
            if bind not in (ELF_STB_GLOBAL, ELF_STB_WEAK):
                continue
            if (st_other & 0x3) in (ELF_STV_DEFAULT, ELF_STV_PROTECTED):
                buf[entry + 5] = (st_other & ~0x3) | ELF_STV_HIDDEN
                count += 1
            hidden_names.add(_read_c_string(strtab, st_name))
    return count


def hide_archive_symbols(path: Path, required_symbols: tuple[str, ...] = ("metacodes_tui_main",)) -> tuple[int, int]:
    data = bytearray(path.read_bytes())
    if not data.startswith(AR_MAGIC):
        raise ValueError(f"{path}: not an ar archive")
    pos = len(AR_MAGIC)
    objects = 0
    hidden = 0
    hidden_names: set[str] = set()
    while pos < len(data):
        if pos + 60 > len(data):
            raise ValueError(f"{path}: truncated archive member header at {pos}")
        if data[pos + 58:pos + 60] != AR_FMAG:
            raise ValueError(f"{path}: invalid archive header magic at {pos}")
        raw_name = bytes(data[pos:pos + 16])
        size_field = bytes(data[pos + 48:pos + 58]).strip()
        if not size_field:
            raise ValueError(f"{path}: empty archive member size at {pos}")
        member_size = int(size_field)
        if member_size < 0:
            raise ValueError(f"{path}: negative archive member size {member_size} at {pos}")
        data_start = pos + 60
        if member_size > len(data) - data_start:
            raise ValueError(f"{path}: truncated archive member at {pos}")
        member_end = data_start + member_size
        if raw_name.startswith(b"#1/"):
            ext_len = int(raw_name[3:].strip())
            if ext_len < 0 or ext_len > member_size:
                raise ValueError(f"{path}: invalid BSD extended name length at {pos}")
            member_name = bytes(data[data_start:data_start + ext_len]).rstrip(b"\0")
            obj_start = data_start + ext_len
            obj_size = member_size - ext_len
        else:
            member_name = raw_name.rstrip(b" ")
            obj_start = data_start
            obj_size = member_size
        if member_name not in AR_SKIP_NAMES and obj_size >= 4:
            if data[obj_start:obj_start + 4] == ELF_MAGIC:
                objects += 1
                hidden += _hide_elf_object(data, obj_start, obj_size, hidden_names)
            elif struct.unpack_from("<I", data, obj_start)[0] == MACHO_MH_MAGIC_64:
                objects += 1
                hidden += _hide_macho_object(data, obj_start, obj_size, hidden_names)
        pos = member_end + (member_size & 1)
    if objects == 0:
        raise ValueError(f"{path}: no Mach-O or ELF object members found")
    missing = [name for name in required_symbols if name not in hidden_names]
    if missing:
        raise ValueError(f"{path}: missing required symbols: {', '.join(missing)}")
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_bytes(data)
    tmp.replace(path)
    return objects, hidden


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: hide_archive_symbols.py <archive> [required-symbol ...]", file=sys.stderr)
        return 2
    path = Path(argv[1])
    required = tuple(argv[2:]) if len(argv) > 2 else ("metacodes_tui_main",)
    objects, hidden = hide_archive_symbols(path, required)
    print(f"hidden {hidden} global symbol definitions across {objects} objects in {path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
