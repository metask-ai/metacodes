from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
INSTALL_PS1 = ROOT / "scripts" / "install.ps1"

INVOCATION_PATTERN = re.compile(
    r'(?:"command"\s*:\s*"metacode(?:\.cmd)?"|command\s*=\s*"metacode(?:\.cmd)?"|^\s*[$>]?\s*metacode(?:\.cmd)?\s)',
    re.MULTILINE,
)


class InstallPs1JsonEncoding(unittest.TestCase):
    def test_every_raw_read_names_utf8(self) -> None:
        raw_reads = [
            (number, line)
            for number, line in enumerate(INSTALL_PS1.read_text(encoding="utf-8").splitlines(), start=1)
            if "Get-Content -Raw" in line
        ]
        self.assertTrue(raw_reads)
        missing = [number for number, line in raw_reads if "-Encoding UTF8" not in line]
        self.assertEqual([], missing, "Get-Content -Raw without -Encoding UTF8 (Windows PowerShell 5.1 reads ANSI)")

    def test_install_ps1_no_path_and_registry_preservation(self) -> None:
        self.assertFalse(INSTALL_PS1.read_bytes().startswith(b"\xef\xbb\xbf"), "install.ps1 must not start with a UTF-8 BOM")
        text = INSTALL_PS1.read_text(encoding="utf-8")
        self.assertIn("--no-path", text)
        self.assertIn("--ensure-path", text)
        self.assertIn("DoNotExpandEnvironmentNames", text)
        self.assertIn("GetValueKind('Path')", text)
        self.assertNotIn("[Environment]::SetEnvironmentVariable('Path'", text)
        before_nopath, sep, after_nopath = text.partition("if (-not $NoPath)")
        self.assertTrue(sep)
        self.assertNotIn("OpenSubKey('Environment'", before_nopath)
        self.assertIn("OpenSubKey('Environment'", after_nopath)

    def test_repo_does_not_invoke_metacodes_via_metacode_alias(self) -> None:
        offenders: list[str] = []
        roots = [
            ROOT / "README.md",
            ROOT / "doc",
            ROOT / "apps",
            ROOT / "packages",
            ROOT / "src",
            ROOT / "scripts",
            ROOT / "sdk",
        ]
        exts = {".md", ".zig", ".py", ".sh", ".ps1", ".json", ".toml", ".ts", ".js", ".rs"}
        for base in roots:
            files = [base] if base.is_file() else base.rglob("*")
            for path in files:
                if not path.is_file() or path.suffix not in exts:
                    continue
                if "third_party" in path.parts or "node_modules" in path.parts:
                    continue
                text = path.read_text(encoding="utf-8", errors="ignore")
                for match in INVOCATION_PATTERN.finditer(text):
                    line_no = text.count("\n", 0, match.start()) + 1
                    offenders.append(f"{path.relative_to(ROOT)}:{line_no}: {match.group(0).strip()}")
        self.assertEqual([], offenders, "found code/doc invoking metacodes through metacode/metacode.cmd")


if __name__ == "__main__":
    unittest.main()
