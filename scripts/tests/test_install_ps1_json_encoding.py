from __future__ import annotations

import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
INSTALL_PS1 = ROOT / "scripts" / "install.ps1"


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


if __name__ == "__main__":
    unittest.main()
