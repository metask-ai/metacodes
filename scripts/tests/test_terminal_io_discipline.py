"""The permission prompt's terminal reads survive the signals the process installs.

The interrupt and continue handlers (``platform.signal.installInterrupt``,
``installContinue``) are installed without SA_RESTART, so a signal turns a
blocked read of the answer into EINTR. A read that takes that for no answer
denies the tool (#340).

In ``packages/guard/src/permission/prompt.zig``:

* a raw terminal read (``platform_term.readInput(``, ``pfs.read(``,
  ``std.c.read(``) is followed within a few lines by the retry check
  (``readInterrupted(``);
* a raw write (``pfs.write(``, ``std.c.write(``, ``posix.write(``) does not
  appear at all: terminal writes go through ``pfs.writeAll``, which retries;
* the terminal is read through ``platform_term.readInput`` only, never
  ``pfs.read(`` or ``std.c.read(``: readInput is where a Windows console's
  win32-input-mode key records become the VT bytes the reader parses (#386).
  A read of anything else says so on its line: ``// ... not the terminal``.

A call that cannot see EINTR (a regular file, a read after poll reported data)
says why on its own line: ``// no EINTR: <reason>``. Test blocks are not
scanned: their pipes are not the terminal.
"""
from __future__ import annotations

import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SCOPE_FILES = (Path("packages/guard/src/permission/prompt.zig"),)
RAW_READ = re.compile(r"\b(?:platform_term\.readInput|pfs\.read|std\.c\.read)\s*\(")
RAW_WRITE = re.compile(r"\b(?:pfs\.write|std\.c\.write|posix\.write)\s*\(")
RETRY = re.compile(r"\breadInterrupted\s*\(")
BYPASS_READ = re.compile(r"\b(?:pfs\.read|std\.c\.read)\s*\(")
NOT_TERMINAL = "not the terminal"
EXEMPT = "no EINTR:"
# The retry check must come right after the read, before another call can
# overwrite errno; three lines covers `const n = read(...); if (n < 0) {`.
RETRY_WINDOW = 3
TEST_BLOCK = re.compile(r'^test\s+"')


def governed_sources(root: Path) -> list[Path]:
    """Root-relative Zig files the rule covers, sorted."""
    for path in SCOPE_FILES:
        if not (root / path).is_file():
            raise FileNotFoundError(str(root / path))
    return sorted(SCOPE_FILES)


def code_lines(text: str) -> list[tuple[int, str, str]]:
    """(line number, code without its comment, comment) outside test blocks.

    zig fmt puts a top-level test block's `test "..." {` and its closing `}`
    at column 0, which is all the scanner needs to skip it."""
    lines = []
    in_test = False
    for number, line in enumerate(text.splitlines(), 1):
        if in_test:
            if line.startswith("}"):
                in_test = False
            continue
        if TEST_BLOCK.match(line):
            in_test = not line.rstrip().endswith("}")
            continue
        code, _, comment = line.partition("//")
        lines.append((number, code, comment))
    return lines


def violations(root: Path) -> list[str]:
    """`path:line: what` for every raw terminal read without the retry check,
    every read past platform_term.readInput and every raw write, in the
    governed files under root."""
    found = []
    for relative in governed_sources(root):
        lines = code_lines((root / relative).read_text(encoding="utf-8"))
        for index, (number, code, comment) in enumerate(lines):
            where = f"{relative.as_posix()}:{number}"
            if BYPASS_READ.search(code) and NOT_TERMINAL not in comment:
                found.append(f"{where}: read past platform_term.readInput (key records are decoded there)")
            if EXEMPT in comment:
                continue
            if RAW_WRITE.search(code):
                found.append(f"{where}: raw write (use pfs.writeAll)")
            if RAW_READ.search(code):
                window = [later for _, later, _ in lines[index : index + 1 + RETRY_WINDOW]]
                if not any(RETRY.search(later) for later in window):
                    found.append(f"{where}: raw read without the EINTR retry (check readInterrupted)")
    return found


PROMPT = "packages/guard/src/permission/prompt.zig"


def write(root: Path, relative: str, text: str) -> None:
    path = root / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def scan(text: str) -> list[str]:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        write(root, PROMPT, text)
        write(root, "src/other/elsewhere.zig", "_ = pfs.write(fd, x);\n")
        return violations(root)


class TerminalIoDisciplineTest(unittest.TestCase):
    def test_permission_prompt_terminal_io_retries_interrupted_calls(self):
        self.assertEqual(
            violations(ROOT),
            [],
            "a signal handler without SA_RESTART interrupts these calls with EINTR: check "
            "readInterrupted right after the read, write through pfs.writeAll, or say "
            "`// no EINTR: <reason>` on the line; read the terminal through "
            "platform_term.readInput, and say `// ... not the terminal` on any other pfs.read",
        )

    def test_the_rule_still_sees_the_prompt(self):
        self.assertEqual(governed_sources(ROOT), [Path(PROMPT)])

    def test_scanner_reports_unchecked_reads_and_raw_writes(self):
        self.assertEqual(
            scan(
                "fn run() void {\n"
                "    const n = platform_term.readInput(fd, &b);\n"
                "    if (n <= 0) break;\n"
                "    _ = pfs.write(fd, frame);\n"
                "    _ = std.c.write(fd, frame.ptr, frame.len);\n"
                "}\n"
            ),
            [
                f"{PROMPT}:2: raw read without the EINTR retry (check readInterrupted)",
                f"{PROMPT}:4: raw write (use pfs.writeAll)",
                f"{PROMPT}:5: raw write (use pfs.writeAll)",
            ],
        )

    def test_scanner_accepts_checked_reads_exempt_calls_and_test_blocks(self):
        self.assertEqual(
            scan(
                "fn run() void {\n"
                "    const n = platform_term.readInput(fd, &b);\n"
                "    if (n < 0) {\n"
                "        if (readInterrupted()) continue;\n"
                "    }\n"
                "    _ = pfs.writeAll(fd, frame);\n"
                "    _ = pfs.write(log_fd, line); // no EINTR: regular file\n"
                "    _ = pfs.read(cfg_fd, &raw); // no EINTR: regular file, not the terminal\n"
                "    // pfs.write(fd, frame) in a comment is not a call\n"
                "}\n"
                'test "pipes are not the terminal" {\n'
                "    _ = std.c.write(pipe[1], \"x\", 1);\n"
                "    _ = pfs.read(pipe[0], &b);\n"
                "}\n"
            ),
            [],
        )

    def test_scanner_reports_reads_past_read_input(self):
        self.assertEqual(
            scan(
                "fn run() void {\n"
                "    const n = pfs.read(in_fd, &buf);\n"
                "    if (n < 0 and readInterrupted()) continue;\n"
                "    _ = std.c.read(0, &b, 1); // no EINTR: poll reported data\n"
                "}\n"
            ),
            [
                f"{PROMPT}:2: read past platform_term.readInput (key records are decoded there)",
                f"{PROMPT}:4: read past platform_term.readInput (key records are decoded there)",
            ],
        )

    def test_a_retry_too_far_from_the_read_does_not_count(self):
        self.assertEqual(
            scan(
                "const n = platform_term.readInput(in_fd, &buf);\n"
                "log(n);\n"
                "redraw();\n"
                "flush();\n"
                "if (n < 0 and readInterrupted()) continue;\n"
            ),
            [f"{PROMPT}:1: raw read without the EINTR retry (check readInterrupted)"],
        )

    def test_missing_scope_is_an_error_not_an_empty_scan(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(FileNotFoundError):
                violations(Path(directory))


if __name__ == "__main__":
    unittest.main()
