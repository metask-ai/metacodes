from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from scripts.check_changelog_fragments import main, misplaced, unreleased_additions
from scripts.check_doc_links import link_base

PROJECT_ROOT = Path(__file__).resolve().parents[2]

MAIN_BASE = """# Changelog

## Unreleased

## 0.13.0 — 2026-11-20

### Added

- **Released entry.**
  Continued.
"""

SDK_BASE = """# AgentCore changelog

## Unreleased

## 0.23.0 — 2026-12-17

### Added

- **Released SDK entry.**
  Continued SDK.
"""


def _git(cwd: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "t",
        "GIT_AUTHOR_EMAIL": "t@t",
        "GIT_COMMITTER_NAME": "t",
        "GIT_COMMITTER_EMAIL": "t@t",
    }
    return subprocess.run(
        ["git", *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


class ChangelogFragmentsTest(unittest.TestCase):
    def _init_repo(self, root: Path) -> None:
        _git(root, "init", "-q", "-b", "main")
        (root / "changelog.d").mkdir()
        (root / "sdk" / "changelog.d").mkdir(parents=True)
        (root / "changelog.d" / "README.md").write_bytes(b"# readme\n")
        (root / "sdk" / "changelog.d" / "README.md").write_bytes(b"# readme\n")
        (root / "CHANGELOG.md").write_bytes(MAIN_BASE.encode("utf-8"))
        (root / "sdk" / "CHANGELOG.md").write_bytes(SDK_BASE.encode("utf-8"))
        _git(root, "add", ".")
        _git(root, "commit", "-qm", "base")

    def test_valid_fragment_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "changelog.d" / "1630.fixed.md").write_bytes(
                b"- **Fix paste.**\n  Details.\n",
            )
            _git(root, "add", ".")
            _git(root, "commit", "-qm", "frag")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 0)

    def test_direct_edit_to_changelog_fails_for_non_release_pr(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "CHANGELOG.md").write_text(
                MAIN_BASE.replace("## Unreleased\n", "## Unreleased\n\n### Fixed\n\n- **Direct entry.**\n"),
                encoding="utf-8",
            )
            _git(root, "commit", "-qam", "direct unreleased")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

            _git(root, "reset", "-q", "--hard", "HEAD^1")
            (root / "CHANGELOG.md").write_text(
                MAIN_BASE.replace("- **Released entry.**", "- **Sneaked entry.**\n- **Released entry.**"),
                encoding="utf-8",
            )
            _git(root, "commit", "-qam", "direct released")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

            _git(root, "reset", "-q", "--hard", "HEAD^1")
            (root / "sdk" / "CHANGELOG.md").write_text(
                SDK_BASE.replace("## Unreleased\n", "## Unreleased\n\n### Added\n\n- **Direct SDK entry.**\n"),
                encoding="utf-8",
            )
            _git(root, "commit", "-qam", "direct sdk unreleased")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

            self.assertEqual(
                misplaced(
                    MAIN_BASE,
                    MAIN_BASE.replace("- **Released entry.**", "- **Sneaked entry.**\n- **Released entry.**"),
                ),
                [("## 0.13.0 — 2026-11-20", "- **Sneaked entry.**")],
            )
            self.assertEqual(
                unreleased_additions(
                    MAIN_BASE,
                    MAIN_BASE.replace("## Unreleased\n", "## Unreleased\n\n- **Direct.**\n"),
                ),
                ["- **Direct.**"],
            )

    def test_new_entry_in_sdk_released_section_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "sdk" / "CHANGELOG.md").write_bytes(
                SDK_BASE.replace(
                    "- **Released SDK entry.**",
                    "- **Sneaked SDK entry.**\n- **Released SDK entry.**",
                ).encode("utf-8"),
            )
            _git(root, "commit", "-qam", "direct sdk released")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)
            self.assertEqual(
                misplaced(
                    SDK_BASE,
                    SDK_BASE.replace(
                        "- **Released SDK entry.**",
                        "- **Sneaked SDK entry.**\n- **Released SDK entry.**",
                    ),
                ),
                [("## 0.23.0 — 2026-12-17", "- **Sneaked SDK entry.**")],
            )

    def test_rewording_a_released_entry_body_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "CHANGELOG.md").write_text(
                MAIN_BASE.replace("  Continued.", "  Continued, corrected."),
                encoding="utf-8",
            )
            (root / "sdk" / "CHANGELOG.md").write_text(
                SDK_BASE.replace("  Continued SDK.", "  Continued SDK, corrected."),
                encoding="utf-8",
            )
            _git(root, "commit", "-qam", "errata body")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 0)

    def test_rewording_a_released_entry_title_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "CHANGELOG.md").write_text(
                MAIN_BASE.replace("- **Released entry.**", "- **Released entry, reworded.**"),
                encoding="utf-8",
            )
            (root / "sdk" / "CHANGELOG.md").write_text(
                SDK_BASE.replace("- **Released SDK entry.**", "- **Released SDK entry, reworded.**"),
                encoding="utf-8",
            )
            _git(root, "commit", "-qam", "errata title")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 0)

    def test_release_cut_deletion_and_fold_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            frag = root / "changelog.d" / "1630.fixed.md"
            frag.write_bytes(b"- **Fix.**\n")
            _git(root, "add", ".")
            _git(root, "commit", "-qm", "add frag")
            frag.unlink()
            (root / "CHANGELOG.md").write_text(
                MAIN_BASE.replace("## Unreleased\n", "## Unreleased\n\n## 0.14.0 — 2026-12-20\n\n### Fixed\n\n- **Fix.**\n"),
                encoding="utf-8",
            )
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "cut")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 0)

    def test_invalid_fragment_names_and_bodies_fail(self) -> None:
        cases = (
            ("BadName.fixed.md", "- entry.\n"),
            ("1630.fixed.txt", "- entry.\n"),
            ("1630.Fixed.md", "- entry.\n"),
            ("sub/1630.fixed.md", "- entry.\n"),
            ("1630.fixed.md", "### Fixed\n\n- entry.\n"),
            ("1630.fixed.md", "not a list item.\n"),
            ("1630.fixed.md", "- entry.\r\n"),
        )
        for rel, body in cases:
            with self.subTest(rel=rel, body=body), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                self._init_repo(root)
                target = root / "changelog.d" / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(body.encode("utf-8"))
                _git(root, "add", ".")
                _git(root, "commit", "-qm", "bad frag")
                self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

    def test_empty_fragment_and_unknown_category_fail(self) -> None:
        for name, body in (("1630.fixed.md", "   \n\n"), ("1630.misc.md", "- entry.\n")):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                self._init_repo(root)
                (root / "changelog.d" / name).write_bytes(body.encode("utf-8"))
                _git(root, "add", ".")
                _git(root, "commit", "-qm", "bad")
                self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

    def test_symlink_fragment_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            outside = root / "outside.md"
            outside.write_bytes(b"- entry.\n")
            link = root / "changelog.d" / "1630.fixed.md"
            os.symlink(outside, link)
            _git(root, "add", ".")
            _git(root, "commit", "-qm", "symlink")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

    def test_sdk_fragment_allows_migration_only_in_sdk_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._init_repo(root)
            (root / "sdk" / "changelog.d" / "1630.migration.md").write_bytes(b"- rebuild.\n")
            _git(root, "add", ".")
            _git(root, "commit", "-qm", "sdk migration")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 0)

            (root / "changelog.d" / "1630.migration.md").write_bytes(b"- not allowed.\n")
            _git(root, "add", ".")
            _git(root, "commit", "-qm", "main migration")
            self.assertEqual(main(["--base", "HEAD^1", "--repo-root", str(root)]), 1)

    def test_no_union_merge_attribute(self) -> None:
        for rel in ("CHANGELOG.md", "sdk/CHANGELOG.md"):
            attribute = subprocess.run(
                ["git", "check-attr", "merge", "--", rel],
                cwd=PROJECT_ROOT,
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertNotIn("union", attribute)

    def test_fragment_doc_links_resolve_against_target_changelog(self) -> None:
        root = str(PROJECT_ROOT)
        self.assertEqual(link_base(root, os.path.join(root, "changelog.d", "1.fixed.md")), root)
        self.assertEqual(link_base(root, os.path.join(root, "sdk", "changelog.d", "1.added.md")), os.path.join(root, "sdk"))
        self.assertEqual(link_base(root, os.path.join(root, "changelog.d", "README.md")), os.path.join(root, "changelog.d"))
        self.assertEqual(link_base(root, os.path.join(root, "sdk", "changelog.d", "README.md")), os.path.join(root, "sdk", "changelog.d"))


if __name__ == "__main__":
    unittest.main()
