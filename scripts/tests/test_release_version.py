from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

from scripts import release_version as rv


def _init_repo(root: Path, version: str) -> str:
    subprocess.run(["git", "init", str(root)], check=True, capture_output=True)
    subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.invalid"], check=True, capture_output=True)
    subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True, capture_output=True)
    (root / "build.zig.zon").write_text(f'.{{\n    .version = "{version}",\n}}\n', encoding="utf-8")
    subprocess.run(["git", "-C", str(root), "add", "build.zig.zon"], check=True, capture_output=True)
    subprocess.run(["git", "-C", str(root), "commit", "-m", "init"], check=True, capture_output=True)
    return subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()


class ReleaseVersionTest(unittest.TestCase):
    def test_stable_version_has_no_commit_metadata(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _init_repo(root, "0.18.3")
            self.assertEqual(rv.resolve_version(root), "0.18.3")

    def test_prerelease_clean_appends_commit12(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            commit = _init_repo(root, "0.18.3-dev")
            self.assertEqual(rv.resolve_version(root), f"0.18.3-dev+{commit[:12]}")

    def test_prerelease_dirty_appends_commit12_dirty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            commit = _init_repo(root, "0.18.3-dev")
            (root / "extra.txt").write_text("dirty\n", encoding="utf-8")
            self.assertEqual(rv.resolve_version(root), f"0.18.3-dev+{commit[:12]}.dirty")

    def test_declared_build_metadata_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _init_repo(root, "0.18.3-dev+0123456789ab")
            with self.assertRaises(ValueError):
                rv.resolve_version(root)

    def test_missing_version_field_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "build.zig.zon").write_text(".{}\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                rv.resolve_version(root)


if __name__ == "__main__":
    unittest.main()
