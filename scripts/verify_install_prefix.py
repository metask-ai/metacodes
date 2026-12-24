"""Verify the intentionally minimal default installation prefix (#77, B1).

`zig build` installs exactly `bin/metacodes` and the TinyKG bundle; the debug
app and the test harness binaries come from `zig build dev` and
`zig build test:harness`. `ALLOWED_ENTRIES` is the seed of the stage-5
`release:check` whitelist; since #79 the default install also stages the
vendored ripgrep as `bin/rg[.exe]` with its MIT notice under `share/licenses/`
(`--no-ripgrep` for a target without a vendored rg, where the build warns and
skips). `--release` verifies a `release:stage -Drelease-layout=true` prefix:
the same files, and `doctor --strict` must find rg beside the executable with
a matching digest. `--doctor` additionally runs the installed
`bin/metacodes doctor --json` from a neutral directory with no environment
override and requires the TinyKG check to resolve to the adjacent vendored
binary with a matching digest (#78). The Lean kernel checks are evaluated when
the report carries them: a kernel the executable pins must be shipped under
`libexec/metacodes/` with a matching digest and a provenance sidecar that the
kernel's own loader accepts (`provenance: true`); a pinned-but-absent kernel and
a rejected sidecar are both named, as is a report without the kernel checks;
the TinyKG daemon check is held to the same pinned-must-ship rule. A release
prefix (`--release`, manifest v2) ships the daemon and both kernels, so there
every one of them must resolve adjacent and match; a development prefix ships
neither and pins neither. A release prefix's `bin/metacodes.exe` must reserve
at least `WINDOWS_MAIN_STACK_BYTES` for its main thread in its PE header.
Python 3.9, stdlib only.
"""
from __future__ import annotations

import json
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ALLOWED_ENTRIES = frozenset(("bin", "bin/metacodes", "bin/metacodes.exe", "bin/metacodes-fs-helper", "vendor", "vendor/tinykg", "vendor/tinykg/tinykg", "vendor/tinykg/tinykg.exe", "vendor/tinykg/tinykg.provenance.json"))
RIPGREP_ENTRIES = frozenset(("share", "share/licenses", "share/licenses/ripgrep-LICENSE-MIT", "bin/rg", "bin/rg.exe"))
TUI_ENTRIES = frozenset(("share", "share/licenses", "share/licenses/metacodes-tui-NOTICES.md"))
BUSYBOX_ENTRIES = frozenset(("share", "share/licenses", "share/licenses/busybox-LICENSE", "bin/busybox", "bin/busybox.exe"))
RELEASE_ENTRIES = frozenset((
    "share/licenses/metacodes-LICENSE",
    "share/licenses/tinykg-LICENSE",
    "share/licenses/THIRD_PARTY_NOTICES.md",
    "share/doc",
    "share/doc/README.md",
    "vendor/tinykg/tinykgd.provenance.json",
))
SUFFIXED = (
    ("vendor/tinykg/tinykgd", True),
)
KERNEL_SIDECARS: dict[str, tuple[str, ...]] = {}
ON_DEMAND_KERNEL_STATES = frozenset(("not_installed", "disabled_by_config", "downloading"))
RELEASE_CHANGELOG_PREFIX = "share/doc/CHANGELOG-"
CLI_EXECUTABLES = ("bin/metacodes",)
SANDBOX_HELPER = "bin/metacodes-fs-helper"
ELF_UNSTRIPPED_SECTIONS = (".symtab", ".debug_")
MACHO_SYMTAB = 0x2
MACHO_DYLD_INFO = 0x22
MACHO_DYLD_INFO_ONLY = 0x80000022
MACHO_DYLD_EXPORTS_TRIE = 0x80000033
MACHO_STAB = 0xE0
MACHO_OPT = 0x3C
MACHO_N_ABS = 0x02
MACHO_N_INDR = 0x0A
MACHO_N_PBUD = 0x0C
MACHO_N_SECT = 0x0E
MACHO_N_EXT = 0x01
MACHO_N_PEXT = 0x10
MACHO_N_TYPE = 0x0E
MACHO_DEFINED_TYPES = (MACHO_N_ABS, MACHO_N_INDR, MACHO_N_SECT)
HIDDEN_PRIVATE_SYMBOLS = frozenset(("metacodes_tui_main", "metask_agentcore_get_api", "rust_eh_personality"))
HIDDEN_PRIVATE_PREFIXES = ("metask_agentcore_",)
MAX_EXPORT_TRIE_NODES = 1_000_000
KERNEL_CHECKS = ("formal_kernel", "project_kernel")
# Everything doctor reads from the environment; stripped so the report describes
# the prefix and nothing the developer's shell points at.
DOCTOR_ENV_OVERRIDES = (
    "METACODES_KG_BIN",
    "METACODES_KGD_BIN",
    "RG_BIN",
    "METACODES_LEAN_KERNEL_PATH",
    "METACODES_LEAN_KERNEL_SHA256",
    "METACODES_LEAN_KERNEL_TIMEOUT_MS",
    "METACODES_FORMAL_KERNEL_PATH",
    "METACODES_FORMAL_KERNEL_SHA256",
    "METACODES_PROJECT_KERNEL_PATH",
    "METACODES_PROJECT_KERNEL_SHA256",
    "METACODES_FORMAL_KERNEL_TIMEOUT_MS",
    "METACODES_PROJECT_KERNEL_TIMEOUT_MS",
)


def ships_busybox(prefix: Path, actual: set[str]) -> bool:
    if "bin/metacodes.exe" in actual:
        return True
    try:
        with (prefix / "bin" / "metacodes").open("rb") as handle:
            return handle.read(4) == b"\x7fELF"
    except OSError:
        return False


def elf_unstripped(image: bytes) -> bool:
    if len(image) < 64 or image[4] != 2 or image[5] != 1:
        return False
    (section_offset,) = struct.unpack_from("<Q", image, 0x28)
    entry_size, count, names_index = struct.unpack_from("<HHH", image, 0x3A)
    if count == 0 or names_index >= count or section_offset + count * entry_size > len(image):
        return False
    names_header = section_offset + names_index * entry_size
    names_offset, names_size = struct.unpack_from("<QQ", image, names_header + 0x18)
    names = image[names_offset:names_offset + names_size]
    for index in range(count):
        (name_offset,) = struct.unpack_from("<I", image, section_offset + index * entry_size)
        name = names[name_offset:names.find(b"\0", name_offset)].decode("ascii", "replace")
        if name.startswith(ELF_UNSTRIPPED_SECTIONS):
            return True
    return False


def _macho_symbol_types(image: bytes) -> list[int] | None:
    if len(image) < 32:
        return None
    (command_count,) = struct.unpack_from("<I", image, 16)
    offset = 32
    for _ in range(command_count):
        if offset + 8 > len(image):
            return None
        command, size = struct.unpack_from("<II", image, offset)
        if size < 8 or offset + size > len(image):
            return None
        if command == MACHO_SYMTAB:
            if size < 24:
                return None
            symbol_offset, symbol_count = struct.unpack_from("<II", image, offset + 8)
            end = symbol_offset + symbol_count * 16
            if end > len(image):
                return None
            return [image[symbol_offset + index * 16 + 4] for index in range(symbol_count)]
        offset += size
    return None


def macho_unstripped(image: bytes) -> bool:
    symbol_types = _macho_symbol_types(image)
    if symbol_types is None:
        return False
    return any((kind & MACHO_STAB) and kind != MACHO_OPT for kind in symbol_types)


def macho_has_local_symbols(image: bytes) -> bool:
    symbol_types = _macho_symbol_types(image)
    if symbol_types is None:
        return False
    return any(
        kind in (MACHO_N_SECT, MACHO_N_ABS, MACHO_N_INDR, MACHO_N_PBUD)
        for kind in symbol_types
    )


def binary_unstripped(path: Path) -> bool | None:
    try:
        image = path.read_bytes()
    except OSError:
        return None
    if image[:4] == b"\x7fELF":
        return elf_unstripped(image)
    if image[:4] == b"\xcf\xfa\xed\xfe":
        return macho_unstripped(image)
    return None


def unstripped(path: Path) -> bool:
    return binary_unstripped(path) is True


def check_build_strip(prefix: Path, manifest: object) -> list[str]:
    if not isinstance(manifest, dict):
        return []
    build = manifest.get("build")
    if not isinstance(build, dict):
        return []
    expected_strip = build.get("strip")
    if not isinstance(expected_strip, bool):
        return []
    findings: list[str] = []
    for rel in CLI_EXECUTABLES:
        candidate = prefix / rel
        if not candidate.is_file():
            continue
        observed_unstripped = binary_unstripped(candidate)
        if observed_unstripped is None:
            continue
        if observed_unstripped == expected_strip:
            state = "unstripped" if observed_unstripped else "stripped"
            findings.append(f"build.strip mismatch for {rel}: manifest says {str(expected_strip).lower()}, binary is {state}")
    return findings


def _strip_leading_underscore(name: str) -> str:
    return name[1:] if name.startswith("_") else name


def _read_uleb128(data: bytes, offset: int) -> tuple[int, int] | None:
    result = 0
    shift = 0
    while True:
        if offset >= len(data) or shift >= 64:
            return None
        byte = data[offset]
        offset += 1
        result |= (byte & 0x7F) << shift
        if (byte & 0x80) == 0:
            return result, offset
        shift += 7


def _parse_macho_export_trie(trie: bytes) -> list[str] | None:
    if not trie:
        return []
    exports: list[str] = []
    visiting: set[int] = set()
    visits = 0
    stack: list[tuple[bool, int, str]] = [(False, 0, "")]
    while stack:
        leaving, node_offset, prefix = stack.pop()
        if leaving:
            visiting.discard(node_offset)
            continue
        if node_offset >= len(trie) or node_offset in visiting:
            return None
        visits += 1
        if visits > MAX_EXPORT_TRIE_NODES:
            return None
        visiting.add(node_offset)
        stack.append((True, node_offset, prefix))
        term = _read_uleb128(trie, node_offset)
        if term is None:
            return None
        terminal_size, cursor = term
        if cursor + terminal_size > len(trie):
            return None
        if terminal_size != 0 and prefix:
            exports.append(_strip_leading_underscore(prefix))
        cursor += terminal_size
        if cursor >= len(trie):
            return None
        child_count = trie[cursor]
        cursor += 1
        children: list[tuple[bool, int, str]] = []
        for _ in range(child_count):
            end = trie.find(b"\0", cursor)
            if end < 0:
                return None
            edge = trie[cursor:end].decode("ascii", "replace")
            child = _read_uleb128(trie, end + 1)
            if child is None:
                return None
            child_offset, cursor = child
            if child_offset >= len(trie) or child_offset in visiting:
                return None
            children.append((False, child_offset, prefix + edge))
        stack.extend(reversed(children))
    return exports


def _macho_exported_symbols(image: bytes) -> list[str] | None:
    if len(image) < 32:
        return None
    command_count, sizeofcmds = struct.unpack_from("<II", image, 16)
    cmds_end = 32 + sizeofcmds
    if cmds_end > len(image):
        return None
    offset = 32
    exported: set[str] = set()
    for _ in range(command_count):
        if offset + 8 > cmds_end:
            return None
        command, size = struct.unpack_from("<II", image, offset)
        if size < 8 or offset + size > cmds_end:
            return None
        if command == MACHO_SYMTAB:
            if size < 24:
                return None
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", image, offset + 8)
            if symoff + nsyms * 16 > len(image) or stroff + strsize > len(image):
                return None
            strtab = image[stroff:stroff + strsize]
            for index in range(nsyms):
                strx, n_type = struct.unpack_from("<IB", image, symoff + index * 16)
                if (n_type & MACHO_STAB) != 0:
                    continue
                if (n_type & MACHO_N_EXT) == 0 or (n_type & MACHO_N_PEXT) != 0:
                    continue
                if (n_type & MACHO_N_TYPE) not in MACHO_DEFINED_TYPES:
                    continue
                if strx >= len(strtab):
                    continue
                end = strtab.find(b"\0", strx)
                name = strtab[strx:len(strtab) if end < 0 else end].decode("ascii", "replace")
                exported.add(_strip_leading_underscore(name))
        elif command in (MACHO_DYLD_INFO, MACHO_DYLD_INFO_ONLY):
            if size < 48:
                return None
            export_off, export_size = struct.unpack_from("<II", image, offset + 40)
            if export_size != 0:
                if export_off + export_size > len(image):
                    return None
                trie_exports = _parse_macho_export_trie(image[export_off:export_off + export_size])
                if trie_exports is None:
                    return None
                exported.update(trie_exports)
        elif command == MACHO_DYLD_EXPORTS_TRIE:
            if size < 16:
                return None
            dataoff, datasize = struct.unpack_from("<II", image, offset + 8)
            if datasize != 0:
                if dataoff + datasize > len(image):
                    return None
                trie_exports = _parse_macho_export_trie(image[dataoff:dataoff + datasize])
                if trie_exports is None:
                    return None
                exported.update(trie_exports)
        offset += size
    return sorted(exported)


def _elf_exported_symbols(image: bytes) -> list[str] | None:
    if len(image) < 64 or image[4] != 2 or image[5] != 1:
        return None
    (shoff,) = struct.unpack_from("<Q", image, 0x28)
    shentsize, shnum = struct.unpack_from("<HH", image, 0x3A)
    if shoff == 0 or shentsize < 64 or shoff + shnum * shentsize > len(image):
        return None
    exported: list[str] = []
    for index in range(shnum):
        hdr = shoff + index * shentsize
        (sh_type,) = struct.unpack_from("<I", image, hdr + 4)
        if sh_type != 11:
            continue
        sh_offset, sh_size, sh_link = struct.unpack_from("<QQI", image, hdr + 0x18)
        (sh_entsize,) = struct.unpack_from("<Q", image, hdr + 0x38)
        if sh_link >= shnum or sh_entsize < 24 or sh_offset + sh_size > len(image):
            return None
        str_hdr = shoff + sh_link * shentsize
        str_offset, str_size = struct.unpack_from("<QQ", image, str_hdr + 0x18)
        if str_offset + str_size > len(image):
            return None
        strtab = image[str_offset:str_offset + str_size]
        pos = 0
        while pos + sh_entsize <= sh_size:
            st_name, st_info, st_other, st_shndx = struct.unpack_from("<IBBH", image, sh_offset + pos)
            pos += sh_entsize
            if st_shndx == 0 or st_name == 0 or st_name >= len(strtab):
                continue
            bind = st_info >> 4
            vis = st_other & 0x3
            if bind not in (1, 2) or vis != 0:
                continue
            end = strtab.find(b"\0", st_name)
            exported.append(strtab[st_name:len(strtab) if end < 0 else end].decode("ascii", "replace"))
    return exported


def _pe_rva_to_offset(rva: int, sections: list[tuple[int, int, int, int]]) -> int | None:
    for vaddr, vsize, raw_ptr, raw_size in sections:
        span = max(vsize, raw_size)
        if vaddr <= rva < vaddr + span:
            off = raw_ptr + (rva - vaddr)
            return off
    return None


def _pe_exported_symbols(image: bytes) -> list[str] | None:
    if len(image) < 64 or image[:2] != b"MZ":
        return None
    (pe_off,) = struct.unpack_from("<I", image, 0x3C)
    if pe_off + 24 > len(image) or image[pe_off:pe_off + 4] != b"PE\0\0":
        return None
    nsects = struct.unpack_from("<H", image, pe_off + 6)[0]
    opt_size = struct.unpack_from("<H", image, pe_off + 20)[0]
    opt_off = pe_off + 24
    if opt_off + 120 > len(image) or opt_size < 120:
        return None
    if struct.unpack_from("<H", image, opt_off)[0] != 0x20B:
        return None
    exp_rva, exp_size = struct.unpack_from("<II", image, opt_off + 112)
    if exp_rva == 0 or exp_size == 0:
        return []
    sec_off = opt_off + opt_size
    if sec_off + nsects * 40 > len(image):
        return None
    sections: list[tuple[int, int, int, int]] = []
    for index in range(nsects):
        base = sec_off + index * 40
        vsize, vaddr, raw_size, raw_ptr = struct.unpack_from("<IIII", image, base + 8)
        sections.append((vaddr, vsize, raw_ptr, raw_size))
    exp_off = _pe_rva_to_offset(exp_rva, sections)
    if exp_off is None or exp_off + 40 > len(image):
        return None
    num_names = struct.unpack_from("<I", image, exp_off + 24)[0]
    names_rva = struct.unpack_from("<I", image, exp_off + 32)[0]
    if num_names == 0:
        return []
    names_off = _pe_rva_to_offset(names_rva, sections)
    if names_off is None or names_off + num_names * 4 > len(image):
        return None
    exported: list[str] = []
    for index in range(num_names):
        (name_rva,) = struct.unpack_from("<I", image, names_off + index * 4)
        name_off = _pe_rva_to_offset(name_rva, sections)
        if name_off is None or name_off >= len(image):
            return None
        end = image.find(b"\0", name_off)
        name = image[name_off:len(image) if end < 0 else end].decode("ascii", "replace")
        exported.append(_strip_leading_underscore(name))
    return exported


def binary_exported_symbols(path: Path) -> list[str] | None:
    try:
        image = path.read_bytes()
    except OSError:
        return None
    if image[:4] == b"\x7fELF":
        return _elf_exported_symbols(image)
    if image[:4] == b"\xcf\xfa\xed\xfe":
        return _macho_exported_symbols(image)
    if image[:2] == b"MZ":
        return _pe_exported_symbols(image)
    return None


def check_hidden_symbols(prefix: Path) -> list[str]:
    findings: list[str] = []
    for rel in ("bin/metacodes", "bin/metacodes.exe"):
        candidate = prefix / rel
        if not candidate.is_file():
            continue
        exported = binary_exported_symbols(candidate)
        if exported is None:
            findings.append(f"unreadable or malformed executable for symbol check: {rel}")
            continue
        for symbol in sorted(set(exported)):
            if symbol in HIDDEN_PRIVATE_SYMBOLS or symbol.startswith(HIDDEN_PRIVATE_PREFIXES):
                findings.append(f"exported private symbol in {rel}: {symbol}")
    return findings


TUI_MODES = ("embedded", "off")
LEGACY_TUI_BINARIES = ("bin/metacodes-tui", "bin/metacodes-tui.exe")
WINDOWS_MAIN_STACK_BYTES = 16 * 1024 * 1024


def pe_stack_reserve(image: bytes) -> int | None:
    if len(image) < 0x40 or image[:2] != b"MZ":
        return None
    pe_off = struct.unpack_from("<I", image, 0x3C)[0]
    optional = pe_off + 24
    if image[pe_off:pe_off + 4] != b"PE\x00\x00" or len(image) < optional + 80:
        return None
    magic = struct.unpack_from("<H", image, optional)[0]
    if magic == 0x20B:
        return struct.unpack_from("<Q", image, optional + 72)[0]
    if magic == 0x10B:
        return struct.unpack_from("<I", image, optional + 72)[0]
    return None


def check_windows_main_stack(prefix: Path) -> list[str]:
    path = prefix / "bin/metacodes.exe"
    if not path.is_file():
        return []
    with open(path, "rb") as image:
        reserve = pe_stack_reserve(image.read(4096))
    if reserve is None:
        return ["unreadable PE header for the stack check: bin/metacodes.exe"]
    if reserve < WINDOWS_MAIN_STACK_BYTES:
        return [f"bin/metacodes.exe reserves {reserve} bytes for its main-thread stack, below {WINDOWS_MAIN_STACK_BYTES}"]
    return []


def check(prefix: Path, ripgrep: bool = True, release: bool = False, tui: str | None = None) -> list[str]:
    if tui is not None and tui not in TUI_MODES:
        return [f"invalid tui mode: {tui!r}, expected 'embedded' or 'off'"]
    actual = set()
    if prefix.exists():
        for path in prefix.rglob("*"):
            actual.add(path.relative_to(prefix).as_posix())
    manifest_doc: object = None
    manifest_error: str | None = None
    if release and "manifest.json" in actual:
        try:
            manifest_doc = json.loads((prefix / "manifest.json").read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            manifest_error = f"invalid manifest.json: {exc}"
    manifest_findings: list[str] = []
    if manifest_error is not None:
        manifest_findings.append(manifest_error)
    effective_tui = tui or "off"
    if release and manifest_doc is not None:
        build = manifest_doc.get("build") if isinstance(manifest_doc, dict) else None
        manifest_tui = build.get("tui") if isinstance(build, dict) else None
        if not isinstance(manifest_tui, str) or manifest_tui not in TUI_MODES:
            manifest_findings.append(f"invalid or missing build.tui in manifest.json: {manifest_tui!r}")
        elif tui is not None and manifest_tui != tui:
            manifest_findings.append(f"build.tui mismatch: manifest says {manifest_tui!r}, expected {tui!r}")
            effective_tui = tui
        else:
            effective_tui = manifest_tui
    expected = set(ALLOWED_ENTRIES)
    if ripgrep:
        expected.update(RIPGREP_ENTRIES)
    busybox = ships_busybox(prefix, actual)
    if busybox:
        expected.update(BUSYBOX_ENTRIES)
    if effective_tui == "embedded":
        expected.update(TUI_ENTRIES)
    if release:
        expected.update(RELEASE_ENTRIES)
        changelogs = sorted(p for p in actual if p.startswith(RELEASE_CHANGELOG_PREFIX) and p.endswith(".md"))
        expected.update(changelogs[:1] or {RELEASE_CHANGELOG_PREFIX + "<version>.md"})
        if "manifest.json" in actual:
            expected.add("manifest.json")
    if any(p.endswith(".exe") for p in actual if p.startswith("bin/")):
        expected.remove("bin/metacodes")
        expected.remove(SANDBOX_HELPER)
    else:
        expected.remove("bin/metacodes.exe")
    if ripgrep:
        if "bin/rg.exe" in actual:
            expected.remove("bin/rg")
        else:
            expected.remove("bin/rg.exe")
    if busybox:
        expected.remove("bin/busybox" if "bin/metacodes.exe" in actual else "bin/busybox.exe")
    windows = any(p.endswith(".exe") for p in actual if p.startswith("vendor/tinykg/"))
    if windows:
        expected.remove("vendor/tinykg/tinykg")
    else:
        expected.remove("vendor/tinykg/tinykg.exe")
    if release:
        suffix = ".exe" if windows else ""
        for path, _ in SUFFIXED:
            expected.add(path + suffix)
        for kernel, sidecars in KERNEL_SIDECARS.items():
            expected.update(kernel + suffix + sidecar for sidecar in sidecars)
    findings = list(manifest_findings)
    findings.extend("missing: " + entry for entry in sorted(expected - actual))
    findings.extend("unexpected: " + entry for entry in sorted(actual - expected))
    if SANDBOX_HELPER in actual and unstripped(prefix / SANDBOX_HELPER):
        findings.append("unstripped: " + SANDBOX_HELPER)
    notices_rel = "share/licenses/metacodes-tui-NOTICES.md"
    if effective_tui == "embedded" and notices_rel in actual:
        notices_path = prefix / notices_rel
        if notices_path.is_file() and notices_path.stat().st_size == 0:
            findings.append("empty: " + notices_rel)
    if release and manifest_doc is not None and isinstance(manifest_doc, dict):
        files = manifest_doc.get("files")
        if isinstance(files, list):
            listed_paths = {entry.get("path") for entry in files if isinstance(entry, dict)}
            if effective_tui == "off" and notices_rel in listed_paths:
                findings.append(f"unexpected: {notices_rel} in manifest.json")
            elif effective_tui == "embedded" and notices_rel not in listed_paths:
                findings.append(f"missing: {notices_rel} in manifest.json")
            for legacy in LEGACY_TUI_BINARIES:
                if legacy in listed_paths:
                    findings.append(f"unexpected: {legacy} in manifest.json")
        findings.extend(check_build_strip(prefix, manifest_doc))
    if release:
        findings.extend(check_hidden_symbols(prefix))
        findings.extend(check_windows_main_stack(prefix))
    return findings


def evaluate_doctor(report: object, prefix: Path, release: bool = False) -> list[str]:
    """Findings for a `metacodes doctor --json` document produced from `prefix`
    with no environment override: TinyKG must be the adjacent vendored binary
    and match the digest the build pinned; a ripgrep check must exist (its
    source is additionally constrained for release-layout verification)."""
    checks = report.get("checks") if isinstance(report, dict) else None
    if not isinstance(checks, list):
        return ["doctor: report has no checks array"]
    by_name = {check.get("name"): check for check in checks if isinstance(check, dict)}
    findings: list[str] = []
    if "ripgrep" not in by_name:
        findings.append("doctor: no ripgrep check")
    elif release:
        ripgrep = by_name["ripgrep"]
        resolved = ripgrep.get("resolved_path")
        if ripgrep.get("source") != "adjacent":
            findings.append(f"doctor: ripgrep source is {ripgrep.get('source')!r}, expected 'adjacent'")
        if not isinstance(resolved, str) or Path(resolved).resolve().parent != (prefix / "bin").resolve():
            findings.append(f"doctor: ripgrep resolved to {resolved!r}, not under {(prefix / 'bin').resolve()}")
        if ripgrep.get("match") is not True:
            findings.append(f"doctor: ripgrep match is {ripgrep.get('match')!r}, expected true")
    tinykg = by_name.get("tinykg")
    if tinykg is None:
        findings.append("doctor: no tinykg check")
        return findings
    resolved = tinykg.get("resolved_path")
    vendored_dir = (prefix / "vendor" / "tinykg").resolve()
    if not isinstance(resolved, str) or Path(resolved).resolve().parent != vendored_dir:
        findings.append(f"doctor: tinykg resolved to {resolved!r}, not under {vendored_dir}")
    if tinykg.get("source") != "adjacent":
        findings.append(f"doctor: tinykg source is {tinykg.get('source')!r}, expected 'adjacent'")
    if tinykg.get("match") is not True:
        findings.append(f"doctor: tinykg match is {tinykg.get('match')!r}, expected true")
    if tinykg.get("provenance") is not True:
        findings.append(f"doctor: tinykg provenance is {tinykg.get('provenance')!r}, expected true (its staging receipt must describe this binary)")
    findings.extend(evaluate_kernels(by_name, prefix, release))
    findings.extend(evaluate_daemon(by_name, prefix, release))
    return findings


def evaluate_daemon(by_name: dict, prefix: Path, release: bool = False) -> list[str]:
    """Findings for the TinyKG daemon check, which the report always carries.
    A development install ships no daemon and pins none (build.zig keeps
    `tinykgd` out of the default install, and `ALLOWED_ENTRIES` refuses it); a
    release prefix (manifest v2) ships it beside the CLI, adjacent, pinned and
    matching."""
    daemon = by_name.get("tinykgd")
    if daemon is None:
        return ["doctor: no tinykgd check"]
    findings: list[str] = []
    resolved = daemon.get("resolved_path")
    expected = daemon.get("expected_sha256")
    vendored_dir = (prefix / "vendor" / "tinykg").resolve()
    if resolved is None:
        if expected is not None:
            findings.append(f"doctor: tinykgd is pinned ({expected}) but not shipped under {vendored_dir}")
        elif release:
            findings.append(f"doctor: a release prefix ships tinykgd under {vendored_dir}, but doctor did not resolve it")
        return findings
    if release and expected is None:
        findings.append("doctor: the release executable does not pin the tinykgd it ships")
    if daemon.get("source") != "adjacent":
        findings.append(f"doctor: tinykgd source is {daemon.get('source')!r}, expected 'adjacent'")
    if not isinstance(resolved, str) or Path(resolved).resolve().parent != vendored_dir:
        findings.append(f"doctor: tinykgd resolved to {resolved!r}, not under {vendored_dir}")
    if daemon.get("match") is not True:
        findings.append(f"doctor: tinykgd match is {daemon.get('match')!r}, expected true")
    if daemon.get("provenance") is not True:
        findings.append(f"doctor: tinykgd provenance is {daemon.get('provenance')!r}, expected true (its staging receipt must describe this binary)")
    return findings


def evaluate_kernels(by_name: dict, prefix: Path, release: bool = False) -> list[str]:
    """Findings for the Lean kernel checks. The report always carries both (a
    report without them is not this doctor's). With no environment override a
    kernel resolves only beside the executable and only when the build pinned
    its digest, so a resolved kernel must sit under `libexec/metacodes/`,
    match, and carry a sidecar its own loader accepts; a pinned kernel that did
    not resolve was not shipped. A development install refuses `libexec/`
    (`check()`), so there only the unpinned-and-absent shape occurs; a release
    prefix (manifest v2) must resolve both."""
    findings: list[str] = []
    kernel_dir = (prefix / "libexec" / "metacodes").resolve()
    for name in KERNEL_CHECKS:
        kernel = by_name.get(name)
        if kernel is None:
            findings.append(f"doctor: no {name} check")
            continue
        resolved = kernel.get("resolved_path")
        expected = kernel.get("expected_sha256")
        state = kernel.get("state")
        if resolved is None:
            if state in ON_DEMAND_KERNEL_STATES:
                if release and (not isinstance(expected, str) or len(expected) != 64 or not all(ch in "0123456789abcdef" for ch in expected)):
                    findings.append(f"doctor: {name} is on-demand ({state!r}) but expected_sha256 is missing or invalid: {expected!r}")
                continue
            if state in ("corrupt", "digest_mismatch", "env_override"):
                findings.append(f"doctor: {name} state is {state!r}")
                continue
            if expected is not None:
                findings.append(f"doctor: {name} is pinned ({expected}) but not shipped under {kernel_dir}")
            elif release:
                findings.append(f"doctor: {name} did not report an on-demand state or resolved path")
            continue
        if kernel.get("source") != "adjacent":
            findings.append(f"doctor: {name} source is {kernel.get('source')!r}, expected 'adjacent'")
        if not isinstance(resolved, str) or Path(resolved).resolve().parent != kernel_dir:
            findings.append(f"doctor: {name} resolved to {resolved!r}, not under {kernel_dir}")
        if kernel.get("match") is not True:
            findings.append(f"doctor: {name} match is {kernel.get('match')!r}, expected true")
        if kernel.get("provenance") is not True:
            findings.append(f"doctor: {name} provenance is {kernel.get('provenance')!r}, expected true (the sidecar beside it must satisfy the {name} loader)")
    return findings


def run_doctor(prefix: Path, release: bool = False, executable: str = "metacodes") -> list[str]:
    """Run the installed executable's doctor and evaluate its report."""
    # doctor runs from a neutral directory, so a relative prefix must be
    # resolved before the chdir.
    exe = (prefix / "bin" / (f"{executable}.exe" if os.name == "nt" else executable)).resolve()
    env = {key: value for key, value in os.environ.items() if key not in DOCTOR_ENV_OVERRIDES}
    with tempfile.TemporaryDirectory() as neutral_cwd:
        completed = subprocess.run(
            [str(exe), "doctor", "--json", "--strict"] if release else [str(exe), "doctor", "--json"],
            cwd=neutral_cwd,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=120,
        )
    try:
        report = json.loads(completed.stdout)
    except json.JSONDecodeError:
        report = None
    if completed.returncode != 0:
        # `--strict` prints the report before exiting 1: evaluate it so the
        # finding names the failing check instead of an empty stderr.
        findings = [f"doctor: exited {completed.returncode}: {completed.stderr.strip()[:200]}"]
        if report is not None:
            findings.extend(evaluate_doctor(report, prefix, release))
        return findings
    if report is None:
        return [f"doctor: stdout is not JSON: {completed.stdout[:200]!r}"]
    return evaluate_doctor(report, prefix, release)


def main(argv: list[str]) -> int:
    positional: list[str] = []
    doctor = False
    release = False
    ripgrep = True
    tui: str | None = None
    index = 1
    while index < len(argv):
        argument = argv[index]
        if argument == "--doctor":
            doctor = True
        elif argument == "--release":
            release = True
        elif argument == "--no-ripgrep":
            ripgrep = False
        elif argument == "--tui":
            if index + 1 >= len(argv):
                print("usage: verify_install_prefix.py <prefix> [--doctor] [--release] [--no-ripgrep] [--tui embedded|off]", file=sys.stderr)
                return 2
            index += 1
            tui = argv[index]
        elif argument.startswith("--tui="):
            tui = argument[len("--tui="):]
        elif argument.startswith("-"):
            print("usage: verify_install_prefix.py <prefix> [--doctor] [--release] [--no-ripgrep] [--tui embedded|off]", file=sys.stderr)
            return 2
        else:
            positional.append(argument)
        index += 1
    if len(positional) != 1 or (release and not ripgrep) or (tui is not None and tui not in TUI_MODES):
        print("usage: verify_install_prefix.py <prefix> [--doctor] [--release] [--no-ripgrep] [--tui embedded|off]", file=sys.stderr)
        return 2
    prefix = Path(positional[0])
    findings = check(prefix, ripgrep, release, tui=tui)
    if doctor and not findings:
        findings.extend(run_doctor(prefix, release))
    for finding in findings:
        print(finding)
    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
