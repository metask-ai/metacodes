#!/usr/bin/env python3
import argparse
import hashlib
import re
import sys
import unicodedata
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TABLE = ROOT / "packages/guard/src/permission/path_fold_table.zig"

LAST_CODE_POINT = 0x10FFFF
HANGUL_FIRST = 0xAC00
HANGUL_LAST = 0xD7A3
HANGUL_L = 0x1100
HANGUL_V = 0x1161
HANGUL_T = 0x11A7
HANGUL_V_COUNT = 21
HANGUL_T_COUNT = 28
FOLD_RUN_MAX = 1023
SOURCE = "Unicode Character Database %s (UnicodeData, CaseFolding, DerivedCoreProperties Default_Ignorable_Code_Point), read through Python unicodedata"
SOURCE_LICENSE = "Unicode License v3, https://www.unicode.org/license.txt"

UPDATE_STEPS = """updating the table:
  1. Run this script with a Python whose unicodedata reads the Unicode version
     you want (python3 -c 'import unicodedata; print(unicodedata.unidata_version)').
  2. If that version is not 16.0.0, update DEFAULT_IGNORABLE_CODE_POINTS_UNICODE_16
     from that version's DerivedCoreProperties.txt and rename it to match, and
     update the expected version in path_fold.zig's test.
  3. The script checks the table and the runtime algorithm against unicodedata
     before it writes, and records the table's SHA-256 in content_sha256; the
     Zig tests recompute that digest on every platform.
  4. Commit path_fold_table.zig together with any change to this script.
  --check regenerates and compares byte for byte only when this Python reads
  the table's Unicode version; otherwise it prints skipped and the reason."""

DEFAULT_IGNORABLE_CODE_POINTS_UNICODE_16 = (
    (0x00AD, 0x00AD),
    (0x034F, 0x034F),
    (0x061C, 0x061C),
    (0x115F, 0x1160),
    (0x17B4, 0x17B5),
    (0x180B, 0x180F),
    (0x200B, 0x200F),
    (0x202A, 0x202E),
    (0x2060, 0x206F),
    (0x3164, 0x3164),
    (0xFE00, 0xFE0F),
    (0xFEFF, 0xFEFF),
    (0xFFA0, 0xFFA0),
    (0xFFF0, 0xFFF8),
    (0x1BCA0, 0x1BCA3),
    (0x1D173, 0x1D17A),
    (0xE0000, 0xE0FFF),
)


def code_points():
    for cp in range(LAST_CODE_POINT + 1):
        if not 0xD800 <= cp <= 0xDFFF:
            yield cp


def ranges_where(predicate):
    out = []
    start = None
    for cp in range(LAST_CODE_POINT + 2):
        inside = cp <= LAST_CODE_POINT and not 0xD800 <= cp <= 0xDFFF and predicate(cp)
        if inside and start is None:
            start = cp
        elif not inside and start is not None:
            out.append((start, cp - 1))
            start = None
    return out


def canonical_decompositions():
    out = []
    for cp in code_points():
        if HANGUL_FIRST <= cp <= HANGUL_LAST:
            continue
        mapping = unicodedata.decomposition(chr(cp))
        if mapping and not mapping.startswith("<"):
            parts = [int(part, 16) for part in mapping.split()]
            out.append((cp, parts[0], parts[1] if len(parts) > 1 else 0))
    return out


def simple_upper(ch):
    upper = ch.upper()
    return upper if len(upper) == 1 else ch


def name_fold(ch):
    return simple_upper(ch).casefold()


def case_folds():
    singles = []
    multi = []
    for cp in code_points():
        folded = name_fold(chr(cp))
        if folded == chr(cp):
            continue
        if len(folded) == 1:
            singles.append((cp, ord(folded)))
        else:
            multi.append((cp, [ord(ch) for ch in folded]))
    return singles, multi


def fold_runs(singles):
    runs = []
    i = 0
    while i < len(singles):
        start, target = singles[i]
        delta = target - start
        stride = None
        j = i + 1
        while j < len(singles) and j - i < FOLD_RUN_MAX:
            cp, folded = singles[j]
            step = cp - singles[j - 1][0]
            if folded - cp != delta:
                break
            if stride is None:
                if step not in (1, 2):
                    break
                stride = step
            elif step != stride:
                break
            j += 1
        runs.append((start, j - i, stride or 1, delta))
        i = j
    return runs


def expand(ranges):
    out = set()
    for lo, hi in ranges:
        out.update(range(lo, hi + 1))
    return out


class Tables:
    def __init__(self):
        self.ignorable = DEFAULT_IGNORABLE_CODE_POINTS_UNICODE_16
        self.marks = ranges_where(lambda cp: unicodedata.combining(chr(cp)) != 0)
        self.decompositions = canonical_decompositions()
        singles, self.fold_multi = case_folds()
        self.fold_runs = fold_runs(singles)
        self.decomposition_of = {cp: (first, second) for cp, first, second in self.decompositions}
        self.multi_of = dict(self.fold_multi)
        self.ignorable_set = expand(self.ignorable)
        self.mark_set = expand(self.marks)
        self.fold_of = {}
        for start, count, stride, delta in self.fold_runs:
            for index in range(count):
                cp = start + index * stride
                self.fold_of[cp] = cp + delta

    def ignored(self, cp):
        return cp in self.ignorable_set

    def is_mark(self, cp):
        return cp in self.mark_set

    def decompose(self, cp, out):
        if HANGUL_FIRST <= cp <= HANGUL_LAST:
            index = cp - HANGUL_FIRST
            out.append(HANGUL_L + index // (HANGUL_V_COUNT * HANGUL_T_COUNT))
            out.append(HANGUL_V + (index % (HANGUL_V_COUNT * HANGUL_T_COUNT)) // HANGUL_T_COUNT)
            if index % HANGUL_T_COUNT:
                out.append(HANGUL_T + index % HANGUL_T_COUNT)
            return
        mapping = self.decomposition_of.get(cp)
        if mapping is None:
            out.append(cp)
            return
        self.decompose(mapping[0], out)
        if mapping[1]:
            self.decompose(mapping[1], out)

    def case_fold(self, cp):
        if cp in self.multi_of:
            return self.multi_of[cp]
        return [self.fold_of.get(cp, cp)]

    def key(self, text):
        decomposed = []
        for ch in text:
            cp = ord(ch)
            if cp < 0x80:
                decomposed.append(cp)
            else:
                parts = []
                self.decompose(cp, parts)
                decomposed.extend(p for p in parts if not self.ignored(p))
        decomposed = order_mark_runs(decomposed, self.is_mark)
        folded = []
        for cp in decomposed:
            if cp < 0x80:
                folded.append(cp)
                continue
            for case_part in self.case_fold(cp):
                again = []
                self.decompose(case_part, again)
                folded.extend(p for p in again if not self.ignored(p))
        return sort_mark_runs(folded, self.is_mark)


YPOGEGRAMMENI = 0x0345


def order_mark_runs(cps, is_mark):
    out = []
    run = []
    for cp in cps + [None]:
        if cp is not None and is_mark(cp):
            run.append(cp)
            continue
        out.extend(sorted(run, key=lambda m: (m == YPOGEGRAMMENI, m)))
        run = []
        if cp is not None:
            out.append(cp)
    return out


DOT_ABOVE = 0x0307
LETTER_I = (ord("i"), ord("I"))


def sort_mark_runs(cps, is_mark):
    out = []
    run = []
    for cp in cps:
        if is_mark(cp):
            run.append(cp)
            continue
        flush_mark_run(out, run)
        run = []
        out.append(cp)
    flush_mark_run(out, run)
    return out


def flush_mark_run(out, run):
    after_i = bool(out) and out[-1] in LETTER_I
    out.extend(cp for cp in sorted(run) if not (after_i and cp == DOT_ABOVE))


def reference_key(text, tables):
    folded = "".join(name_fold(ch) for ch in unicodedata.normalize("NFD", text))
    kept = [ord(ch) for ch in unicodedata.normalize("NFD", folded) if not tables.ignored(ord(ch))]
    return sort_mark_runs(kept, tables.is_mark)


def ascii_lowered(cps):
    return [cp + 32 if ord("A") <= cp <= ord("Z") else cp for cp in cps]


def self_check(tables, combined):
    mismatches = []
    for cp in code_points():
        if cp < 0x80:
            continue
        text = chr(cp)
        if ascii_lowered(tables.key(text)) != reference_key(text, tables):
            mismatches.append(text)
    if not combined:
        return mismatches
    representatives = {}
    for lo, hi in tables.marks:
        for cp in range(lo, hi + 1):
            representatives.setdefault(unicodedata.combining(chr(cp)), cp)
    marks = sorted(representatives.values())
    bases = sorted(
        set(cp for cp, _, _ in tables.decompositions)
        | set(tables.fold_of)
        | set(tables.multi_of)
        | tables.mark_set
        | set(range(ord("A"), ord("Z") + 1))
        | set(range(ord("a"), ord("z") + 1))
    )
    for base in bases:
        for mark in marks:
            for text in (
                chr(base) + chr(mark),
                chr(base) + chr(mark) + chr(YPOGEGRAMMENI),
                chr(base) + chr(YPOGEGRAMMENI) + chr(mark),
            ):
                if ascii_lowered(tables.key(text)) != reference_key(text, tables):
                    mismatches.append(text)
    return mismatches


def zig_table(tables):
    lines = [
        'pub const unicode_version = "%s";' % unicodedata.unidata_version,
        'pub const source = "%s";' % SOURCE % unicodedata.unidata_version,
        'pub const source_license = "%s";' % SOURCE_LICENSE,
        'pub const generator = "scripts/gen_path_fold_table.py";',
        "",
        "pub const ignorable = [_][2]u21{",
    ]
    lines.extend("    .{ 0x%04X, 0x%04X }," % r for r in tables.ignorable)
    lines.extend(["};", "", "pub const marks = [_][2]u21{"])
    lines.extend("    .{ 0x%04X, 0x%04X }," % r for r in tables.marks)
    lines.extend(["};", "", "pub const decompositions = [_][3]u21{"])
    lines.extend("    .{ 0x%04X, 0x%04X, 0x%04X }," % d for d in tables.decompositions)
    lines.extend(["};", "", "pub const fold_runs = [_]FoldRun{"])
    lines.extend(
        "    .{ .start = 0x%04X, .count = %d, .stride = %d, .delta = %d }," % r for r in tables.fold_runs
    )
    lines.extend(["};", "", "pub const fold_multi = [_]FoldMulti{"])
    for cp, parts in tables.fold_multi:
        padded = parts + [0] * (3 - len(parts))
        lines.append("    .{ .cp = 0x%04X, .to = .{ 0x%04X, 0x%04X, 0x%04X } }," % (cp, *padded))
    lines.extend(
        [
            "};",
            "",
            "pub const FoldRun = struct { start: u21, count: u10, stride: u2, delta: i32 };",
            "",
            "pub const FoldMulti = struct { cp: u21, to: [3]u21 };",
        ]
    )
    return with_digest("\n".join(lines) + "\n")


DIGEST_PREFIX = 'pub const content_sha256 = "'


def with_digest(body):
    digest = hashlib.sha256(body.encode("utf-8")).hexdigest()
    first, rest = body.split("\n", 1)
    return "%s\n%s%s\";\n%s" % (first, DIGEST_PREFIX, digest, rest)


def recorded_unicode_version(text):
    first = text.split("\n", 1)[0]
    match = re.fullmatch(r'pub const unicode_version = "([0-9]+\.[0-9]+\.[0-9]+)";', first)
    return match.group(1) if match else None


def main():
    parser = argparse.ArgumentParser(
        description="Write the path name fold tables (case folding and canonical decomposition) from this Python's unicodedata.",
        epilog=UPDATE_STEPS,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("--check", action="store_true", help="fail when the written table differs from what this Python generates")
    args = parser.parse_args()
    if args.check and TABLE.exists():
        recorded = recorded_unicode_version(TABLE.read_text(encoding="utf-8"))
        if recorded is not None and recorded != unicodedata.unidata_version:
            print(
                "skipped: byte-for-byte regeneration of %s needs a Python that reads Unicode %s, and this one reads Unicode %s; the Zig tests still check the table's recorded SHA-256"
                % (TABLE.relative_to(ROOT), recorded, unicodedata.unidata_version)
            )
            return 0
    tables = Tables()
    mismatches = self_check(tables, combined=not args.check)
    if mismatches:
        first = " ".join("U+%04X" % ord(ch) for ch in mismatches[0])
        print("fold tables disagree with unicodedata on %d strings, first %s" % (len(mismatches), first), file=sys.stderr)
        return 1
    text = zig_table(tables)
    if args.check:
        if not TABLE.exists() or TABLE.read_text(encoding="utf-8") != text:
            print("stale for Unicode %s: %s" % (unicodedata.unidata_version, TABLE.relative_to(ROOT)), file=sys.stderr)
            return 1
        return 0
    TABLE.write_text(text, encoding="utf-8")
    print("wrote %s (Unicode %s)" % (TABLE.relative_to(ROOT), unicodedata.unidata_version))
    return 0


if __name__ == "__main__":
    sys.exit(main())
