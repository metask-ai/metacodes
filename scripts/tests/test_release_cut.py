"""release_cut.py / check_version_state.py: the pure rules and the two git
probes, on fixtures and throwaway repositories (doc/RELEASE_AUTOMATION_DESIGN.md)."""
from __future__ import annotations

import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import agentcore_contract  # noqa: E402
import check_version_state  # noqa: E402
import release_cut as rc  # noqa: E402
import release_notes  # noqa: E402
from scripts.tests.test_agentcore_release import write_tree  # noqa: E402

CHANGELOG_FIXTURE = """# Changelog

Intro paragraph.

## Unreleased

## 0.1.0 — 2026-08-29

### Added

- first release.
"""


class LevelTableTest(unittest.TestCase):
    def test_types_map_to_levels(self):
        self.assertEqual(rc.classify_subject("feat(core): x"), ("feat", "minor"))
        self.assertEqual(rc.classify_subject("fix: x"), ("fix", "patch"))
        self.assertEqual(rc.classify_subject("perf(io): x"), ("perf", "patch"))
        self.assertEqual(rc.classify_subject("feat!: drop flag"), ("feat", "major"))
        self.assertEqual(rc.classify_subject("FIX: uppercase type"), ("fix", "patch"))
        for subject in ("ci: x", "test: x", "docs: x", "chore: x", "eval(x): y", "review: z", "core: w", "build: v"):
            self.assertEqual(rc.classify_subject(subject)[1], "none", subject)

    def test_unknown_shapes_contribute_nothing_and_are_reported(self):
        level, unknown = rc.derive_level(["merge main", "修复一个问题", "fix: real", "Merge pull request #1"])
        self.assertEqual(level, "patch")
        self.assertEqual(unknown, ["merge main", "修复一个问题", "Merge pull request #1"])

    def test_highest_level_wins_and_breaking_footer_counts(self):
        self.assertEqual(rc.derive_level(["fix: a", "feat: b", "ci: c"])[0], "minor")
        self.assertEqual(rc.derive_level(["fix: a\n\nBREAKING CHANGE: api"])[0], "major")
        self.assertEqual(rc.derive_level(["ci: a", "docs: b"])[0], "none")
        self.assertEqual(rc.derive_level([])[0], "none")


class VersionArithmeticTest(unittest.TestCase):
    def test_bump_pre_1_breaking_is_minor(self):
        self.assertEqual(rc.bump((0, 2, 0), "major"), (0, 3, 0))
        self.assertEqual(rc.bump((1, 2, 3), "major"), (2, 0, 0))
        self.assertEqual(rc.bump((0, 2, 3), "minor"), (0, 3, 0))
        self.assertEqual(rc.bump((0, 2, 3), "patch"), (0, 2, 4))

    def test_floor_wins_over_a_smaller_bump(self):
        self.assertEqual(rc.compute_version("0.1.0", "0.2.0-dev", "patch"), "0.2.0")
        self.assertEqual(rc.compute_version("0.1.0", "0.2.0-dev", "minor"), "0.2.0")
        self.assertEqual(rc.compute_version("0.2.0", "0.2.1-dev", "minor"), "0.3.0")
        self.assertEqual(rc.compute_version("0.2.0", "0.2.1-dev", "patch"), "0.2.1")

    def test_candidate_always_exceeds_the_last_tag(self):
        # bump(tag) is greater than the tag for every level, so the floor can
        # never drag the candidate down to an existing tag: a stale -dev floor
        # (0.2.0-dev after 0.2.0 was tagged) still yields 0.2.1, and a floor
        # below the tag never wins. The mid-flight state (bare version on main)
        # is caught by the -dev check, see test_mid_flight_and_no_change_refuse.
        self.assertEqual(rc.compute_version("0.2.0", "0.2.0-dev", "patch"), "0.2.1")
        self.assertEqual(rc.compute_version("0.2.0", "0.1.5-dev", "patch"), "0.2.1")
        for level in ("patch", "minor", "major"):
            self.assertGreater(rc.parse_version(rc.compute_version("0.2.0", "0.0.1-dev", level))[:3], (0, 2, 0))

    def test_mid_flight_and_no_change_refuse(self):
        with self.assertRaisesRegex(rc.CutError, "without -dev"):
            rc.compute_version("0.1.0", "0.2.0", "patch")
        with self.assertRaisesRegex(rc.CutError, "--force-level"):
            rc.compute_version("0.1.0", "0.2.0-dev", "none")

    def test_next_dev(self):
        self.assertEqual(rc.next_dev("0.2.0", "patch"), "0.2.1-dev")
        self.assertEqual(rc.next_dev("0.2.0", "minor"), "0.3.0-dev")
        with self.assertRaises(rc.CutError):
            rc.next_dev("0.2.0", "major")


class VersionFilesTest(unittest.TestCase):
    def test_exactly_one_declaration_is_rewritten(self):
        zon = '.{\n    .name = .metacodes,\n    .version = "0.2.0-dev",\n}\n'
        self.assertIn('.version = "0.2.0"', rc.set_version_text(zon, rc.ZON_VERSION_RE, "0.2.0", "zon"))
        zig = 'pub const semver = "0.2.0-dev";\n'
        self.assertEqual(rc.set_version_text(zig, rc.ZIG_VERSION_RE, "0.2.0", "zig"), 'pub const semver = "0.2.0";\n')
        with self.assertRaisesRegex(rc.CutError, "exactly one"):
            rc.set_version_text(zig + zig, rc.ZIG_VERSION_RE, "0.2.0", "zig")

    def test_real_tree_declarations_agree_and_parse(self):
        zon = rc.ZON_VERSION_RE.search((ROOT / rc.ZON).read_text(encoding="utf-8"))
        zig = rc.ZIG_VERSION_RE.search((ROOT / rc.VERSION_ZIG).read_text(encoding="utf-8"))
        self.assertIsNotNone(zon)
        self.assertIsNotNone(zig)
        self.assertEqual(zon.group(2), zig.group(2))
        rc.parse_version(zon.group(2))


class ChangelogTest(unittest.TestCase):
    def _write_fragments(self, root: Path, items: dict[str, str], frag_dir: str = rc.FRAGMENTS_DIR) -> None:
        directory = root / frag_dir
        directory.mkdir(parents=True, exist_ok=True)
        (directory / rc.FRAGMENTS_README).write_text("# readme\n", encoding="utf-8")
        for name, body in items.items():
            with open(directory / name, "w", encoding="utf-8", newline="\n") as handle:
                handle.write(body)

    def test_unreleased_becomes_the_release_and_an_empty_block_is_reinserted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._write_fragments(
                root,
                {
                    "b.fixed.md": "- one fix.\n",
                    "a.fixed.md": "- earlier fix.\n",
                    "c.changed.md": "- one change.\n",
                    "d.security.md": "- one security fix.\n",
                },
            )
            fragments, consumed = rc.collect_fragments(root, rc.FRAGMENTS_DIR, rc.SUBSECTIONS)
            new, section = rc.fold_fragments(CHANGELOG_FIXTURE, "0.2.0", "2026-09-22", fragments, rc.CHANGELOG, rc.SUBSECTIONS, rc.FRAGMENTS_DIR)
            rc.remove_fragments(root, consumed)
            self.assertTrue(section.startswith("## 0.2.0 — 2026-09-22\n"))
            self.assertLess(section.index("### Security"), section.index("### Changed"))
            self.assertLess(section.index("### Changed"), section.index("### Fixed"))
            self.assertLess(section.index("- earlier fix."), section.index("- one fix."))
            self.assertNotIn("first release", section)
            lines = new.splitlines()
            self.assertEqual(lines.count("## Unreleased"), 1)
            self.assertLess(lines.index("## Unreleased"), lines.index("## 0.2.0 — 2026-09-22"))
            self.assertLess(lines.index("## 0.2.0 — 2026-09-22"), lines.index("## 0.1.0 — 2026-08-29"))
            between = lines[lines.index("## Unreleased") + 1: lines.index("## 0.2.0 — 2026-09-22")]
            self.assertEqual([line for line in between if line.strip()], [])
            self.assertEqual(rc.release_section(new, "0.2.0"), section)
            self.assertEqual([p.name for p in (root / rc.FRAGMENTS_DIR).iterdir()], [rc.FRAGMENTS_README])

    def test_fragments_sort_deterministically_by_filename(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._write_fragments(
                root,
                {
                    "20-second.added.md": "- second.\n",
                    "10-first.added.md": "- first.\n",
                    "30-third.added.md": "- third.\n",
                },
            )
            fragments, consumed = rc.collect_fragments(root, rc.FRAGMENTS_DIR, rc.SUBSECTIONS)
            self.assertEqual(
                consumed,
                [
                    "changelog.d/10-first.added.md",
                    "changelog.d/20-second.added.md",
                    "changelog.d/30-third.added.md",
                ],
            )
            _, section = rc.fold_fragments(CHANGELOG_FIXTURE, "0.2.0", "2026-09-22", fragments)
            self.assertLess(section.index("- first."), section.index("- second."))
            self.assertLess(section.index("- second."), section.index("- third."))

    def test_second_cut_of_the_same_version_is_refused(self):
        fragments = {"Added": [["- one feature."]]}
        new, _ = rc.fold_fragments(CHANGELOG_FIXTURE, "0.2.0", "2026-09-22", fragments)
        with self.assertRaisesRegex(rc.CutError, "already exists"):
            rc.fold_fragments(new, "0.2.0", "2026-09-23", fragments)
        with self.assertRaisesRegex(rc.CutError, "no fragments"):
            rc.fold_fragments(new, "0.2.1", "2026-09-23", {})

    def test_nonempty_unreleased_refused_during_cut(self):
        dirty = CHANGELOG_FIXTURE.replace("## Unreleased\n", "## Unreleased\n\n### Fixed\n\n- leftover.\n")
        with self.assertRaisesRegex(rc.CutError, "must be empty"):
            rc.fold_fragments(dirty, "0.2.0", "2026-09-22", {"Fixed": [["- fragment."]]})

    def test_malformed_blocks_fail_closed(self):
        fragments = {"Added": [["- one feature."]]}
        with self.assertRaisesRegex(rc.CutError, "exactly one"):
            rc.fold_fragments(CHANGELOG_FIXTURE.replace("## 0.1.0 — 2026-08-29", "## Unreleased"), "0.2.0", "d", fragments)
        with self.assertRaisesRegex(rc.CutError, "exactly one"):
            rc.fold_fragments(CHANGELOG_FIXTURE.replace("## Unreleased", "## unreleased"), "0.2.0", "d", fragments)
        with self.assertRaisesRegex(rc.CutError, "already exists"):
            rc.fold_fragments(CHANGELOG_FIXTURE, "0.1.0", "d", fragments)
        for name, body, pattern in (
            ("1.misc.md", b"- x.\n", "invalid fragment name"),
            ("Bad.fixed.md", b"- x.\n", "invalid fragment name"),
            ("1.fixed.md\n", b"- x.\n", "invalid fragment name"),
            ("1.fixed.md", b"  \n", "empty"),
            ("1.fixed.md", b"### Fixed\n\n- x.\n", "heading"),
            ("1.fixed.md", b"plain line.\n", "start with '- '"),
            ("1.fixed.md", b"- x.\r\n", "LF"),
            ("1.fixed.md", b"\xff", "UTF-8"),
        ):
            with self.subTest(name=name, body=body), self.assertRaisesRegex(rc.CutError, pattern):
                rc.validate_fragment(name, body, rc.SUBSECTIONS)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / rc.FRAGMENTS_DIR / "nested").mkdir(parents=True)
            with self.assertRaisesRegex(rc.CutError, "regular fragment"):
                rc.collect_fragments(root, rc.FRAGMENTS_DIR, rc.SUBSECTIONS)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / rc.FRAGMENTS_DIR).mkdir()
            outside = root / "outside.md"
            outside.write_text("- x.\n", encoding="utf-8")
            os.symlink(outside, root / rc.FRAGMENTS_DIR / "1.fixed.md")
            with self.assertRaisesRegex(rc.CutError, "symlinks"):
                rc.collect_fragments(root, rc.FRAGMENTS_DIR, rc.SUBSECTIONS)

    def test_reopen_restores_an_unreleased_block_once(self):
        released, _ = rc.fold_fragments(CHANGELOG_FIXTURE, "0.2.0", "2026-09-22", {"Fixed": [["- one fix."]]})
        without = released.replace("## Unreleased\n\n", "", 1)
        self.assertNotIn("## Unreleased", without)
        restored = rc.ensure_unreleased(without)
        self.assertEqual(restored.splitlines().count("## Unreleased"), 1)
        self.assertEqual(rc.ensure_unreleased(restored), restored)

    def test_real_changelog_has_the_shape_the_cut_parses(self):
        self.assertEqual(rc.SUBSECTIONS[0], "Security")
        self.assertEqual(agentcore_contract.SDK_SUBSECTIONS[0], "Security")
        self.assertEqual(agentcore_contract.SDK_SUBSECTIONS[-1], "Migration")
        for changelog, frag_dir, subsections in (
            (rc.CHANGELOG, rc.FRAGMENTS_DIR, rc.SUBSECTIONS),
            (agentcore_contract.SDK_CHANGELOG, agentcore_contract.SDK_FRAGMENTS_DIR, agentcore_contract.SDK_SUBSECTIONS),
        ):
            lines = (ROOT / changelog).read_text(encoding="utf-8").splitlines()
            self.assertEqual(lines.count(rc.UNRELEASED), 1)
            releases = [line for line in lines if rc.RELEASE_HEADING_RE.match(line)]
            self.assertTrue(releases)
            self.assertLess(lines.index(rc.UNRELEASED), lines.index(releases[0]))
            start = lines.index(rc.UNRELEASED)
            end = next(i for i in range(start + 1, len(lines)) if lines[i].startswith("## "))
            self.assertEqual([line for line in lines[start + 1:end] if line.strip()], [])
            rc.collect_fragments(ROOT, frag_dir, subsections)
        lines = (ROOT / rc.CHANGELOG).read_text(encoding="utf-8").splitlines()
        self.assertEqual(rc.release_section("\n".join(lines) + "\n", "0.1.0").splitlines()[0], "## 0.1.0 — 2026-08-29")

    def test_pr_body_lists_drivers_and_unknowns(self):
        body = rc.pr_body("0.2.0", "minor", "## 0.2.0 — d\n\n- x\n", {"minor": ["feat: a"], "patch": ["fix: b"]}, ["merge main"])
        for needle in ("Level: **minor**", "- feat: a", "- fix: b", "- merge main", "--reopen"):
            self.assertIn(needle, body)


def _section(entries: int, text: str = "fix number {i}, described at some length") -> str:
    return "## 0.2.0 — 2026-09-30\n\n### Fixed\n\n" + "".join(f"- {text.format(i=i)}.\n" for i in range(entries))


class BodyLimitTest(unittest.TestCase):
    """GitHub refuses a PR body over 65,536 characters and a release body over
    125,000; the 0.2.0 cut failed at `gh pr create` with a 90,841-character
    section. Bodies are fitted before anything is pushed."""

    DRIVERS = {"minor": ["feat: a"], "patch": ["fix: b"]}

    def test_a_body_under_the_limit_is_unchanged(self):
        # byte for byte what the cut produced before the limit existed
        body = rc.pr_body("0.2.0", "minor", "## 0.2.0 — d\n\n- x\n", self.DRIVERS, ["merge main"], ["fix: squashed"])
        self.assertEqual(
            body,
            "## 0.2.0 — d\n\n- x\n\n\n## Bump derivation\n\nLevel: **minor**\n\nminor:\n- feat: a\n\npatch:\n- fix: b\n\n"
            "Commits whose subject does not follow `type(scope): text` (contributed nothing to the level; raise it by hand if one of them is a feature or a breaking change):\n- merge main\n\n"
            "Squash/rebase-merged PRs (only the squash subject was classified; their inner commit types are not visible):\n- fix: squashed\n\n"
            "Merging this PR is the decision to release; `release-tag.yml` tags the merge commit and starts `release.yml`. Then run `python3 scripts/release_cut.py --reopen`.\n",
        )

    def test_an_oversized_section_gives_way_to_a_pointer(self):
        section = _section(2000)
        self.assertGreater(rc.body_size(section), rc.PR_BODY_LIMIT)
        body = rc.pr_body("0.2.0", "minor", section, self.DRIVERS, ["merge main"])
        self.assertLessEqual(rc.body_size(body), rc.PR_BODY_LIMIT)
        self.assertTrue(body.startswith("## 0.2.0 — 2026-09-30\n\nThis section is 2004 lines"))
        self.assertNotIn("fix number 0,", body)
        for needle in ("`CHANGELOG.md` diff", "`scripts/release_notes.py 0.2.0`", "Level: **minor**", "- feat: a", "- fix: b", "- merge main", "--reopen`."):
            self.assertIn(needle, body)
        self.assertNotIn("- … and", body)  # the derivation fits once the section is gone

    def test_oversized_derivation_lists_keep_their_first_entries_and_count_the_rest(self):
        patch = [f"fix(area): change number {i} with a subject of ordinary length" for i in range(3000)]
        unknown = [f"merge main {i}" for i in range(500)]
        body = rc.pr_body("0.2.0", "patch", _section(2000), {"patch": patch}, unknown, ["fix: squashed"])
        self.assertLessEqual(rc.body_size(body), rc.PR_BODY_LIMIT)
        self.assertIn("Level: **patch**", body)
        self.assertTrue(body.endswith("Then run `python3 scripts/release_cut.py --reopen`.\n"))
        shown = [line for line in body.splitlines() if line.startswith("- fix(area): ")]
        self.assertEqual(shown[0], "- " + patch[0])  # the first entries, in order
        self.assertEqual(shown, ["- " + s for s in patch[: len(shown)]])
        counts = [int(n) for n in re.findall(r"^- … and (\d+) more$", body, re.M)]
        self.assertIn(3000 - len(shown), counts)
        self.assertIn("- fix: squashed", body)  # a short list is not cut
        # the cap is the most that fits: one more entry per list would not
        pointer = rc.section_pointer("0.2.0", _section(2000))
        longer = rc._pr_body("patch", pointer, {"patch": patch}, unknown, ["fix: squashed"], len(shown) + 1)
        self.assertGreater(rc.body_size(longer), rc.PR_BODY_LIMIT)

    def test_the_limit_counts_utf8_bytes(self):
        # 30,000 characters but 90,000 bytes: under GitHub's character count,
        # yet never trusted to be, so the section still gives way
        section = "## 0.2.0 — 2026-09-30\n\n- " + "修" * 30000 + "\n"
        self.assertLess(len(section), rc.PR_BODY_LIMIT)
        body = rc.pr_body("0.2.0", "minor", section, self.DRIVERS, [])
        self.assertNotIn("修", body)
        self.assertLessEqual(rc.body_size(body), rc.PR_BODY_LIMIT)

    def test_release_notes_stop_after_the_last_whole_entry_that_fits(self):
        section = _section(40, "entry {i}\n  continued on a second line")
        self.assertEqual(release_notes.fit_notes(section, "0.2.0", limit=10_000), section)
        notes = release_notes.fit_notes(section, "0.2.0", limit=1_000)
        self.assertLessEqual(rc.body_size(notes), 1_000)
        kept, _, tail = notes.partition("\n_The notes stop here: ")
        self.assertTrue(kept.startswith("## 0.2.0 — 2026-09-30\n"))
        self.assertTrue(kept.rstrip("\n").endswith("  continued on a second line."), kept[-80:])  # a whole entry
        dropped = int(tail.split(" ", 1)[0])
        self.assertEqual(len(kept.splitlines()) + dropped, len(section.rstrip("\n").splitlines()))
        self.assertIn("`share/doc/CHANGELOG-0.2.0.md`", tail)
        # the real limit leaves a section of today's size alone
        self.assertEqual(release_notes.fit_notes(_section(2000), "0.2.0"), _section(2000))


LOCAL: dict = {}  # the maintainer's checkout: no GitHub Actions environment


def _git(*argv: str, cwd: Path) -> str:
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@x", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@x")
    return subprocess.run(["git", *argv], cwd=str(cwd), capture_output=True, text=True, check=True, env=env).stdout.strip()


def _commit(cwd: Path, subject: str) -> None:
    (cwd / "f.txt").write_text(subject + "\n", encoding="utf-8")
    _git("add", "f.txt", cwd=cwd)
    _git("commit", "-q", "-m", subject, cwd=cwd)


class ThrowawayRepoTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        _git("init", "-q", "-b", "main", cwd=self.root)
        (self.root / "build.zig.zon").write_text('.{ .version = "0.2.0-dev" }\n', encoding="utf-8")
        (self.root / "sdk").mkdir()
        (self.root / "sdk" / "VERSION").write_text("0.13.0-dev\n", encoding="utf-8")
        _git("add", "build.zig.zon", "sdk/VERSION", cwd=self.root)
        _git("commit", "-q", "-m", "chore: init", cwd=self.root)
        _git("tag", "0.1.0", cwd=self.root)

    def tearDown(self):
        self.tmp.cleanup()

    def _set_version(self, version: str, subject: str) -> None:
        (self.root / "build.zig.zon").write_text('.{ .version = "%s" }\n' % version, encoding="utf-8")
        _git("add", "build.zig.zon", cwd=self.root)
        _git("commit", "-q", "-m", subject, cwd=self.root)

    def test_version_state_gate(self):
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")  # -dev: no-op
        self._set_version("0.2.0", "release: 0.2.0")
        self.assertIn("mid-flight", check_version_state.check(self.root, "main", LOCAL))
        self.assertEqual(check_version_state.check(self.root, "release/0.2.0", LOCAL), "")
        self.assertIn("mid-flight", check_version_state.check(self.root, "release/0.2.1", LOCAL))
        # the release PR's own merge commit on main is accepted before the tag exists
        _git("checkout", "-q", "-b", "release/0.2.0", cwd=self.root)
        _commit(self.root, "release: 0.2.0")
        _git("checkout", "-q", "main", cwd=self.root)
        _git("merge", "-q", "--no-ff", "-m", "Merge pull request #7 from metask-ai/release/0.2.0", "release/0.2.0", cwd=self.root)
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")
        _git("tag", "0.2.0", cwd=self.root)
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")
        _commit(self.root, "fix: landed in the window")  # bare version, HEAD no longer the tagged commit
        self.assertIn("mid-flight", check_version_state.check(self.root, "main", LOCAL))

    def test_ci_release_pr_exception_needs_title_and_label(self):
        _git("checkout", "-q", "-b", "release/0.2.0", cwd=self.root)
        self._set_version("0.2.0", "release: 0.2.0")
        ci = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request"}
        self.assertFalse(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "release/0.2.0", ci))
        self.assertFalse(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "release/0.2.0", dict(ci, RELEASE_PR_TITLE="release: 0.2.0")))
        self.assertFalse(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "release/0.2.0", dict(ci, RELEASE_PR_TITLE="release: 0.2.0", RELEASE_PR_LABELS="bug")))
        self.assertTrue(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "release/0.2.0", dict(ci, RELEASE_PR_TITLE="release: 0.2.0", RELEASE_PR_LABELS="bug,release")))
        self.assertTrue(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "release/0.2.0", {}))  # maintainer checkout
        # the merge-subject exception only on push runs
        _git("checkout", "-q", "main", cwd=self.root)
        _git("merge", "-q", "--no-ff", "-m", "Merge pull request #7 from metask-ai/release/0.2.0", "release/0.2.0", cwd=self.root)
        self.assertTrue(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "main", {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "push"}))
        self.assertFalse(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "feature/x", {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request"}))
        self.assertFalse(check_version_state.rehearsable(self.root, check_version_state.metacodes("0.2.0"), "main", {"GITHUB_ACTIONS": "true"}))  # no event name: not a push
        # end to end through check(): the CI environment must not leak into a fixture
        ci_ok = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request", "RELEASE_PR_TITLE": "release: 0.2.0", "RELEASE_PR_LABELS": "release"}
        _git("checkout", "-q", "release/0.2.0", cwd=self.root)
        self.assertEqual(check_version_state.check(self.root, "release/0.2.0", ci_ok), "")
        self.assertIn("mid-flight", check_version_state.check(self.root, "release/0.2.0", {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request"}))

    def test_rehearsal_tags_only_the_legitimate_states_locally(self):
        self.assertIn("no rehearsal needed", check_version_state.rehearse(self.root, "main", LOCAL))
        _git("checkout", "-q", "-b", "release/0.2.0", cwd=self.root)
        self._set_version("0.2.0", "release: 0.2.0")
        self.assertIn("tagged HEAD as 0.2.0 locally", check_version_state.rehearse(self.root, "release/0.2.0", LOCAL))
        self.assertEqual(_git("describe", "--tags", "--exact-match", "HEAD", cwd=self.root), "0.2.0")
        self.assertIn("already carries", check_version_state.rehearse(self.root, "release/0.2.0", LOCAL))
        _git("tag", "-d", "0.2.0", cwd=self.root)
        _commit(self.root, "fix: unrelated on a bare version")
        self.assertEqual(check_version_state.rehearse(self.root, "some/other-branch", LOCAL), "")

    def _set_sdk_version(self, version: str, subject: str) -> None:
        (self.root / "sdk" / "VERSION").write_text(f"{version}\n", encoding="utf-8")
        _git("add", "sdk/VERSION", cwd=self.root)
        _git("commit", "-q", "-m", subject, cwd=self.root)

    def test_agentcore_releases_under_its_own_tag_and_branch(self):
        _git("checkout", "-q", "-b", "release/agentcore-0.13.0", cwd=self.root)
        self._set_sdk_version("0.13.0", "release(agentcore): 0.13.0")
        self.assertEqual(check_version_state.check(self.root, "release/agentcore-0.13.0", LOCAL), "")
        for head_ref in ("main", "release/0.13.0", "release/0.2.0"):
            with self.subTest(head_ref):
                self.assertIn("agentcore is 0.13.0 (no -dev)", check_version_state.check(self.root, head_ref, LOCAL))
        ci = {"GITHUB_ACTIONS": "true", "GITHUB_EVENT_NAME": "pull_request", "RELEASE_PR_LABELS": "release"}
        product = check_version_state.agentcore("0.13.0")
        self.assertFalse(check_version_state.rehearsable(self.root, product, "release/agentcore-0.13.0", dict(ci, RELEASE_PR_TITLE="release: 0.13.0")))
        self.assertTrue(check_version_state.rehearsable(self.root, product, "release/agentcore-0.13.0", dict(ci, RELEASE_PR_TITLE="release(agentcore): 0.13.0")))
        self.assertIn("tagged HEAD as agentcore-v0.13.0 locally", check_version_state.rehearse(self.root, "release/agentcore-0.13.0", LOCAL))
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")
        _git("tag", "-d", "agentcore-v0.13.0", cwd=self.root)
        _git("checkout", "-q", "main", cwd=self.root)
        _git("merge", "-q", "--no-ff", "-m", "Merge pull request #8 from metask-ai/release/agentcore-0.13.0", "release/agentcore-0.13.0", cwd=self.root)
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")
        _commit(self.root, "fix: landed in the window")
        self.assertIn("python3 scripts/release_cut.py --agentcore --reopen", check_version_state.check(self.root, "main", LOCAL))

    def test_the_two_products_are_gated_apart(self):
        self._set_version("0.2.0", "release: 0.2.0")
        _git("tag", "0.2.0", cwd=self.root)
        self.assertEqual(check_version_state.check(self.root, "main", LOCAL), "")
        self._set_sdk_version("0.13.0", "release(agentcore): 0.13.0")
        found = check_version_state.check(self.root, "main", LOCAL)
        self.assertIn("metacodes is 0.2.0", found)
        self.assertIn("agentcore is 0.13.0", found)
        _git("tag", "agentcore-v0.13.0", cwd=self.root)
        self.assertIn("metacodes is 0.2.0", check_version_state.check(self.root, "main", LOCAL))
        self.assertNotIn("agentcore", check_version_state.check(self.root, "main", LOCAL))

    def test_commit_messages_and_merge_discipline(self):
        _git("checkout", "-q", "-b", "topic", cwd=self.root)
        _commit(self.root, "feat: topic work")
        _git("checkout", "-q", "main", cwd=self.root)
        _git("merge", "-q", "--no-ff", "-m", "Merge pull request #1", "topic", cwd=self.root)
        self.assertEqual(rc.last_tag(self.root), "0.1.0")
        messages = rc.commit_messages_since(self.root, "0.1.0")
        self.assertEqual([m.splitlines()[0] for m in messages], ["feat: topic work"])
        self.assertEqual(rc.first_parent_is_conventional(self.root, "0.1.0"), [])
        # a squash-style commit directly on the first-parent line is flagged
        _commit(self.root, "fix: squashed onto main")
        self.assertEqual(rc.first_parent_is_conventional(self.root, "0.1.0"), ["fix: squashed onto main"])


class Utf8OutputTest(unittest.TestCase):
    """git and gh write UTF-8 whatever the locale. On a Chinese Windows the cut
    decoded it as GBK (stdout came back None) and its own GBK pipe could not
    print µ or ✓; the dry run below runs on such a pipe on every platform."""

    SUBJECT = "fix: 1.9 µs, ✓ ↔ ✗ — 中文"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.origin = base / "origin.git"
        self.root = base / "clone"
        _git("init", "-q", "--bare", "-b", "main", str(self.origin), cwd=base)
        _git("init", "-q", "-b", "main", str(self.root), cwd=base)
        write_tree(self.root, main_version="0.2.0-dev")
        (self.root / rc.CHANGELOG).write_text(CHANGELOG_FIXTURE, encoding="utf-8")
        (self.root / rc.FRAGMENTS_DIR).mkdir(exist_ok=True)
        (self.root / rc.FRAGMENTS_DIR / "1.fixed.md").write_text("- one fix: 1.9 µs ↔ ✓.\n", encoding="utf-8")
        _git("add", "-A", cwd=self.root)
        _git("commit", "-q", "-m", "chore: init", cwd=self.root)
        _git("tag", "0.1.0", cwd=self.root)
        _commit(self.root, self.SUBJECT)
        _git("remote", "add", "origin", str(self.origin), cwd=self.root)
        _git("push", "-q", "--tags", "origin", "main", cwd=self.root)

    def tearDown(self):
        self.tmp.cleanup()

    def test_non_ascii_commit_messages_round_trip(self):
        messages = rc.commit_messages_since(self.root, "0.1.0")
        self.assertEqual([m.splitlines()[0] for m in messages], [self.SUBJECT])
        self.assertEqual(check_version_state.git("log", "-1", "--format=%s", "HEAD", root=self.root), self.SUBJECT)

    def test_output_that_is_not_utf8_is_refused_and_a_failure_keeps_its_message(self):
        with self.assertRaisesRegex(rc.CutError, "not UTF-8"):
            rc.run([sys.executable, "-c", "import sys; sys.stdout.buffer.write(b'\\xff')"], self.root)
        # A Python child writes UTF-8 too, so its message survives intact.
        with self.assertRaises(rc.CutError) as caught:
            rc.run([sys.executable, "-c", "import sys; print('refused ✓', file=sys.stderr); sys.exit(3)"], self.root)
        self.assertIn("failed (3): refused ✓", str(caught.exception))

    def test_a_dry_run_on_a_gbk_pipe_escapes_what_it_cannot_encode(self):
        script = str(ROOT / "scripts" / "release_cut.py")
        env = dict(os.environ, PYTHONIOENCODING="gbk")
        proc = subprocess.run([sys.executable, script, "--dry-run", "--repo-root", str(self.root)], capture_output=True, env=env, check=False)
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("gbk", errors="replace"))
        out = proc.stdout.decode("gbk")
        self.assertIn("cutting 0.2.0", out)
        self.assertIn("- one fix: 1.9 \\xb5s \\u2194 \\u2713.", out)
        self.assertIn("[dry-run] no files written", out)


class OpenPrFailureTest(unittest.TestCase):
    """open_pr against a local bare `origin`, with `gh` replaced: whatever
    fails, the checkout ends on main, and the error says whether the branch
    was already pushed."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.origin = base / "origin.git"
        self.root = base / "clone"
        _git("init", "-q", "--bare", "-b", "main", str(self.origin), cwd=base)
        _git("init", "-q", "-b", "main", str(self.root), cwd=base)
        _git("config", "user.name", "t", cwd=self.root)
        _git("config", "user.email", "t@x", cwd=self.root)
        for rel in (rc.ZON, rc.VERSION_ZIG, rc.CHANGELOG, rc.PROTOCOL, *agentcore_contract.GENERATED):
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text("0.2.0-dev\n", encoding="utf-8")
        _git("add", "-A", cwd=self.root)
        _git("commit", "-q", "-m", "chore: init", cwd=self.root)
        _git("remote", "add", "origin", str(self.origin), cwd=self.root)
        _git("push", "-q", "origin", "main", cwd=self.root)
        (self.root / rc.ZON).write_text("0.2.0\n", encoding="utf-8")  # what the cut generated

    def tearDown(self):
        self.tmp.cleanup()

    @contextlib.contextmanager
    def gh_refuses_the_body(self):
        real_run = rc.run

        def run(argv, cwd, check=True):
            if argv[0] == "gh":
                raise rc.CutError(f"{' '.join(argv[:3])} failed (1): GraphQL: Body is too long (maximum is 65536 characters)")
            return real_run(argv, cwd, check)

        with mock.patch.object(rc, "open_release_prs", return_value=[]), mock.patch.object(rc, "branch_was_merged", return_value=False), mock.patch.object(rc, "run", side_effect=run):
            yield

    def test_a_failure_after_the_push_says_so_and_ends_on_main(self):
        with self.gh_refuses_the_body(), self.assertRaises(rc.CutError) as caught:
            rc.open_pr(self.root, "release/0.2.0", "release: 0.2.0", "body\n", "release", dry_run=False)
        self.assertIn("Body is too long", str(caught.exception))
        self.assertIn("release/0.2.0 is already pushed", str(caught.exception))
        self.assertEqual(_git("rev-parse", "--abbrev-ref", "HEAD", cwd=self.root), "main")
        self.assertEqual(_git("status", "--porcelain", "--untracked-files=no", cwd=self.root), "")
        self.assertEqual(_git("rev-parse", "release/0.2.0", cwd=self.origin), _git("rev-parse", "release/0.2.0", cwd=self.root))

    def test_a_failure_before_the_push_ends_on_main_and_claims_no_push(self):
        _git("remote", "set-url", "origin", str(self.origin) + "-missing", cwd=self.root)
        with self.gh_refuses_the_body(), self.assertRaises(rc.CutError) as caught:
            rc.open_pr(self.root, "release/0.2.0", "release: 0.2.0", "body\n", "release", dry_run=False)
        self.assertIn("git push", str(caught.exception))
        self.assertNotIn("already pushed", str(caught.exception))
        self.assertEqual(_git("rev-parse", "--abbrev-ref", "HEAD", cwd=self.root), "main")

    def test_an_oversized_body_is_refused_before_any_command(self):
        with mock.patch.object(rc, "run", side_effect=AssertionError("no command may run")), self.assertRaisesRegex(rc.CutError, "nothing was pushed"):
            rc.open_pr(self.root, "release/0.2.0", "release: 0.2.0", "x" * (rc.PR_BODY_LIMIT + 1), "release", dry_run=False)
        self.assertEqual(_git("rev-parse", "--abbrev-ref", "HEAD", cwd=self.root), "main")


# A stand-in for `gh api` with GitHub's answers for one repository and gh's
# error behaviour: the error body on stdout, the status on stderr, exit 1.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
state = json.load(open(os.environ["FAKE_GH_STATE"], encoding="utf-8"))
argv = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(argv) + "\n")
assert argv[0] == "api", argv
path, rest, fields, jq = argv[1], argv[2:], {}, None
while rest:
    flag, value, rest = rest[0], rest[1], rest[2:]
    if flag == "-f":
        key, _, val = value.partition("=")
        fields[key] = val
    elif flag == "--jq":
        jq = value
    else:
        sys.exit("unexpected flag " + flag)
assert path.startswith("repos/o/r/"), path
path = path[len("repos/o/r/"):]
tag = state["tag"]  # None or {"name", "type": "tag"|"commit", "sha", "peeled"}

def not_found():
    print(json.dumps({"message": "Not Found", "status": "404"}))
    print("gh: Not Found (HTTP 404)", file=sys.stderr)
    sys.exit(1)

if path.startswith("git/matching-refs/tags/"):
    name = path[len("git/matching-refs/tags/"):]
    assert jq == '.[] | select(.ref == "refs/tags/%s") | "\\(.object.type) \\(.object.sha)"' % name, jq
    if tag and tag["name"] == name:
        print(tag["type"] + " " + tag["sha"])
elif path.startswith("git/ref/tags/"):
    if not tag or path != "git/ref/tags/" + tag["name"]:
        not_found()
    print(tag["sha"] if jq == ".object.sha" else tag["type"])
elif path.startswith("git/tags/"):
    if not tag or path != "git/tags/" + tag["sha"]:
        not_found()
    print(tag["peeled"])
elif path == "git/tags":
    with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as log:
        log.write(json.dumps({"created": fields}) + "\n")
    print("f" * 40)
elif path.startswith("contents/"):
    import base64
    name, _, ref = path[len("contents/"):].partition("?ref=")
    assert jq == ".content" and ref == os.environ["MERGE_SHA"], (jq, ref)
    print(base64.b64encode(state["files"][name].encode("utf-8")).decode("ascii"))
elif path != "git/refs":
    sys.exit("unexpected path " + path)
'''


@unittest.skipIf(os.name == "nt", "POSIX executable fixture")
class ReleaseTagStepTest(unittest.TestCase):
    """release-tag.yml's tag step, run by bash against the fake gh. The 0.2.0
    run read the 404 body of a single-ref lookup as an existing tag and
    failed before creating any."""

    MERGE = "a" * 40
    STEP = "Create the annotated tag at the merge commit (fail on a mismatched existing tag)"

    def run_step(self, tag, step=None, files=None, **env_extra):
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load((ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8"))
        script = next(s["run"] for s in workflow["jobs"]["tag"]["steps"] if s.get("name") == (step or self.STEP))
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            (bindir / "gh").write_text(FAKE_GH, encoding="utf-8")
            (bindir / "gh").chmod(0o755)
            (Path(tmp) / "state.json").write_text(json.dumps({"tag": tag, "files": files or {}}), encoding="utf-8")
            output = Path(tmp) / "output"
            output.write_text("", encoding="utf-8")
            env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_GH_STATE=str(Path(tmp) / "state.json"),
                       FAKE_GH_LOG=str(Path(tmp) / "calls.jsonl"), GITHUB_REPOSITORY="o/r", TAG="0.2.0", MESSAGE="metacodes 0.2.0",
                       MERGE_SHA=self.MERGE, GITHUB_OUTPUT=str(output))
            env.update(env_extra)
            proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
            log = Path(tmp) / "calls.jsonl"
            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()] if log.exists() else []
            self.outputs = dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines())
        self.created = [c["created"] for c in calls if isinstance(c, dict)]
        writes = [c[1] for c in calls if isinstance(c, list) and "-f" in c]
        return proc, writes

    def test_an_absent_tag_is_created_at_the_merge_commit(self):
        proc, writes = self.run_step(None)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(f"created tag 0.2.0 -> {self.MERGE}", proc.stdout)
        self.assertEqual(writes, ["repos/o/r/git/tags", "repos/o/r/git/refs"])

    def test_an_agentcore_tag_is_created_with_its_own_name_and_message(self):
        proc, writes = self.run_step(None, TAG="agentcore-v0.19.0", MESSAGE="metask-agentcore 0.19.0")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn(f"created tag agentcore-v0.19.0 -> {self.MERGE}", proc.stdout)
        self.assertEqual(self.created, [{"tag": "agentcore-v0.19.0", "message": "metask-agentcore 0.19.0", "object": self.MERGE, "type": "commit"}])

    def test_the_title_names_the_product_its_version_file_and_its_tag(self):
        step = "Version at the merge commit must match the title"
        files = {"build.zig.zon": '.{\n    .version = "0.16.0",\n}\n', "sdk/VERSION": "0.19.0\n"}
        for title, tag, message in (
            ("release: 0.16.0", "0.16.0", "metacodes 0.16.0"),
            ("release(agentcore): 0.19.0", "agentcore-v0.19.0", "metask-agentcore 0.19.0"),
        ):
            with self.subTest(title):
                proc, _ = self.run_step(None, step, files, PR_TITLE=title)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(self.outputs, {"tag": tag, "message": message, "version": title.split(": ", 1)[1]})
        for title, finding in (
            ("release(agentcore): 0.16.0", "sdk/VERSION at"),
            ("release: 0.19.0", "build.zig.zon at"),
            ("release(agentcore): v0.19.0", "not a bare X.Y.Z"),
        ):
            with self.subTest(title):
                proc, _ = self.run_step(None, step, files, PR_TITLE=title)
                self.assertNotEqual(proc.returncode, 0)
                self.assertIn(finding, proc.stderr)

    def test_a_tag_already_at_the_merge_commit_is_accepted(self):
        proc, writes = self.run_step({"name": "0.2.0", "type": "tag", "sha": "b" * 40, "peeled": self.MERGE})
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("already points at", proc.stdout)
        self.assertEqual(writes, [])

    def test_a_tag_elsewhere_is_refused(self):
        proc, writes = self.run_step({"name": "0.2.0", "type": "commit", "sha": "c" * 40, "peeled": None})
        self.assertEqual(proc.returncode, 1)
        self.assertIn("refusing", proc.stderr)
        self.assertEqual(writes, [])


class ReleaseTagTriggerTest(unittest.TestCase):
    """GitHub blocks pull_request_target on public repositories by default
    since 2026-12-02, and every release-tag.yml run became startup_failure.
    The tag job runs on push to main and finds the PR through the API."""

    def test_the_tag_job_runs_on_push_to_main_with_only_the_tokens_it_needs(self):
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load((ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8"))
        self.assertEqual(workflow[True], {"push": {"branches": ["main"]}})  # PyYAML reads `on:` as True
        job = workflow["jobs"]["tag"]
        self.assertEqual(job["permissions"], {"contents": "write", "actions": "write", "pull-requests": "write"})
        names = [step.get("name") or step.get("uses") for step in job["steps"]]
        checkouts = [i for i, step in enumerate(job["steps"]) if "actions/checkout" in step.get("uses", "")]
        ledger = names.index("AgentCore inputs at the merge commit must match the ledger")
        self.assertEqual(len(checkouts), 1)
        self.assertEqual(job["steps"][checkouts[0]]["if"], "startsWith(steps.version.outputs.tag, 'agentcore-v')")
        self.assertEqual(job["steps"][checkouts[0]]["with"], {"ref": "${{ github.sha }}", "persist-credentials": False})
        self.assertLess(names.index("Create the annotated tag at the merge commit (fail on a mismatched existing tag)"), checkouts[0])
        self.assertEqual(checkouts[0] + 1, ledger)
        self.assertEqual(names.index("Start release.yml for the tag"), ledger + 1)
        # Every merge starts the job: a rebase-merged release PR can end on a
        # review fix such as `docs: correct release notes`, so no commit
        # message may gate it.
        self.assertNotIn("if", job)
        self.assertNotIn("head_commit", json.dumps(job))


@unittest.skipIf(os.name == "nt", "POSIX executable fixture")
class ReleaseTagLookupStepTest(unittest.TestCase):
    """release-tag.yml's PR lookup, run by bash with `gh api --jq` answered by
    jq over a fixture list of the PRs associated with the pushed commit."""

    MERGE = "a" * 40
    STEP = "Find the release PR merged as this commit"
    GH = ('#!/bin/sh\necho "$*" >> "$FAKE_GH_LOG"\n'
          '[ "$1" = api ] && [ "$2" = "repos/o/r/commits/$MERGE_SHA/pulls" ] && [ "$3" = --jq ] || exit 2\n'
          'exec jq -r "$4" "$FAKE_GH_PULLS"\n')

    def pr(self, **changes):
        pr = {"number": 1168, "title": "release: 0.16.0", "merged_at": "2026-12-03T00:00:00Z", "merge_commit_sha": self.MERGE,
              "base": {"ref": "main"}, "head": {"repo": {"full_name": "o/r"}}, "labels": [{"name": "release"}]}
        pr.update(changes)
        return pr

    def run_step(self, pulls):
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        if not shutil.which("jq"):
            self.skipTest("jq is not installed")
        workflow = yaml.safe_load((ROOT / ".github/workflows/release-tag.yml").read_text(encoding="utf-8"))
        script = next(s["run"] for s in workflow["jobs"]["tag"]["steps"] if s.get("name") == self.STEP)
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            sleep = '#!/bin/sh\necho "sleep $*" >> "$FAKE_GH_LOG"\n'  # the retry waits, logged, not slept
            for name, text in (("gh", self.GH), ("sleep", sleep)):
                (bindir / name).write_text(text, encoding="utf-8")
                (bindir / name).chmod(0o755)
            (Path(tmp) / "pulls.json").write_text(json.dumps(pulls), encoding="utf-8")
            output = Path(tmp) / "output"
            output.touch()
            env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_GH_PULLS=str(Path(tmp) / "pulls.json"),
                       FAKE_GH_LOG=str(Path(tmp) / "calls.log"), GITHUB_REPOSITORY="o/r", MERGE_SHA=self.MERGE,
                       GITHUB_OUTPUT=str(output))
            proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
            calls = (Path(tmp) / "calls.log").read_text(encoding="utf-8").splitlines()
            return proc, output.read_text(encoding="utf-8"), calls

    def test_the_labelled_release_pr_merged_as_this_commit_is_found(self):
        proc, output, calls = self.run_step([self.pr(title="docs: unrelated", merge_commit_sha="b" * 40), self.pr()])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(output, "title=release: 0.16.0\nnumber=1168\n")
        self.assertEqual(len([c for c in calls if c.startswith("api ")]), 1)  # found first time, no retry

    def test_a_rebase_merged_release_pr_is_found_by_its_last_commit(self):
        # GitHub reports the last rebased commit as merge_commit_sha; its
        # message (here a review fix) plays no part.
        proc, output, _ = self.run_step([self.pr()])
        self.assertEqual((proc.returncode, output), (0, "title=release: 0.16.0\nnumber=1168\n"), proc.stderr)

    def test_a_pr_merged_as_this_commit_that_is_not_a_release_stops_at_once(self):
        for name, pr in (("other base", self.pr(base={"ref": "release-0.15"})),
                         ("fork", self.pr(head={"repo": {"full_name": "fork/r"}})),
                         ("fork deleted", self.pr(head={"repo": None})),
                         ("no release label", self.pr(labels=[{"name": "bug"}])),
                         ("other title", self.pr(title="chore: release: 0.16.0"))):
            with self.subTest(name):
                proc, output, calls = self.run_step([pr])
                self.assertEqual(proc.returncode, 0, proc.stderr)
                self.assertEqual(output, "")
                self.assertIn("nothing to tag", proc.stdout)
                self.assertEqual([c for c in calls if c.startswith("sleep")], [])

    def test_no_pr_merged_as_this_commit_is_asked_three_times(self):
        for name, pulls in (("unmerged", [self.pr(merged_at=None)]),
                            ("merged as another commit", [self.pr(merge_commit_sha="b" * 40)]),
                            ("a direct push", [])):
            with self.subTest(name):
                proc, output, calls = self.run_step(pulls)
                self.assertEqual((proc.returncode, output), (0, ""), proc.stderr)
                self.assertIn("nothing to tag", proc.stdout)
                self.assertEqual([c for c in calls if c.startswith("sleep")], ["sleep 10", "sleep 10"])


@unittest.skipIf(os.name == "nt", "POSIX executable fixture")
class VersionGateStepTest(unittest.TestCase):
    """ci.yml's version state gate, in both jobs, run by bash with `gh` and
    python replaced. `gh pr create --label` labels the PR after creating it,
    and the `opened` payload of release: 0.2.1 (#176) carried no label, so
    the gate refused its own release PR; the step reads the labels itself."""

    STEP = "Version state gate and release rehearsal"
    ECHO = ('#!/bin/sh\necho "labels=[${RELEASE_PR_LABELS-unset}] argv=$* '
            'head=[${GITHUB_HEAD_REF-unset}] title=[${RELEASE_PR_TITLE-unset}]"\n')
    # The merge queue path asks for the top PR's head branch and title.
    GH = ('#!/bin/sh\necho "$*" >> "$FAKE_GH_LOG"\ncase "$*" in\n'
          '  *pulls/176*.head.ref*) echo "release/0.2.1" ;;\n'
          '  *pulls/176*.title*) echo "release: 0.2.1" ;;\n'
          '  *) echo "bug,release" ;;\nesac\n')
    QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-176-" + "e" * 40

    def run_step(self, job: str, pr_number: str, merge_group_ref: str = "", title: str = "release: 0.2.1"):
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        step = next(s for s in workflow["jobs"][job]["steps"] if s.get("name") == self.STEP)
        self.assertNotIn("RELEASE_PR_LABELS", step["env"])  # never the event's snapshot
        with tempfile.TemporaryDirectory() as tmp:
            bindir = Path(tmp) / "bin"
            bindir.mkdir()
            sleep = '#!/bin/sh\necho "sleep $*" >> "$FAKE_GH_LOG"\n'  # the retry waits, logged, not slept
            for name, text in (("gh", self.GH), ("python3", self.ECHO), ("python", self.ECHO), ("sleep", sleep)):
                (bindir / name).write_text(text, encoding="utf-8")
                (bindir / name).chmod(0o755)
            log = Path(tmp) / "gh.log"
            env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_GH_LOG=str(log),
                       GITHUB_REPOSITORY="o/r", RELEASE_PR_NUMBER=pr_number, RELEASE_PR_TITLE=title,
                       MERGE_GROUP_HEAD_REF=merge_group_ref)
            env.pop("RELEASE_PR_LABELS", None)
            env.pop("GITHUB_HEAD_REF", None)
            # The runner's own invocation for a `run:` step.
            proc = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", step["run"]],
                                  env=env, capture_output=True, text=True)
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
        return proc, calls

    def test_a_pull_request_run_reads_the_labels_the_pr_has_now(self):
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "176")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("labels=[bug,release] argv=scripts/check_version_state.py --rehearse", proc.stdout, job)
            self.assertEqual(len(calls), 1, job)
            self.assertTrue(calls[0].startswith("api repos/o/r/issues/176/labels "), calls[0])

    def test_a_merge_queue_run_judges_the_pr_at_the_head_of_its_group(self):
        """A merge_group event carries no PR: the group's ref names the PR at
        its head (the newest entry), and the gate gets that PR's head branch, title and labels."""
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "", self.QUEUE_REF, title="")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("labels=[bug,release] argv=scripts/check_version_state.py --rehearse "
                          "head=[release/0.2.1] title=[release: 0.2.1]", proc.stdout, job)
            self.assertEqual(len(calls), 3, (job, calls))
            self.assertTrue(calls[0].startswith("api repos/o/r/pulls/176 "), calls[0])
            self.assertTrue(calls[1].startswith("api repos/o/r/pulls/176 "), calls[1])
            self.assertTrue(calls[2].startswith("api repos/o/r/issues/176/labels "), calls[2])

    def test_a_merge_queue_run_fails_closed_when_the_pr_cannot_be_read(self):
        self.GH = '#!/bin/sh\necho "$*" >> "$FAKE_GH_LOG"\necho "HTTP 404" >&2\nexit 1\n'
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "", self.QUEUE_REF, title="")
            self.assertNotEqual(proc.returncode, 0, job)
            self.assertNotIn("argv=scripts/check_version_state.py", proc.stdout, job)
            self.assertEqual(len(calls), 1, (job, calls))

    def test_a_request_without_an_answer_is_retried(self):
        """The self-hosted macOS runner once lost the labels request to a
        dial timeout (#726) and the whole gate went red."""
        self.GH = ('#!/bin/sh\necho "$*" >> "$FAKE_GH_LOG"\n'
                   'if [ "$(grep -c "^api " "$FAKE_GH_LOG")" -lt 3 ]; then\n'
                   '  echo "Get \\"https://api.github.com/\\": dial tcp: i/o timeout" >&2; exit 1\nfi\n'
                   'echo "bug,release"\n')
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "176")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("labels=[bug,release] argv=scripts/check_version_state.py --rehearse", proc.stdout, job)
            self.assertEqual([c.split(" ")[0] + " " + c.split(" ")[1] for c in calls],
                             ["api repos/o/r/issues/176/labels", "sleep 10", "api repos/o/r/issues/176/labels",
                              "sleep 30", "api repos/o/r/issues/176/labels"], job)

    def test_a_request_that_never_gets_an_answer_fails_after_three_tries(self):
        self.GH = '#!/bin/sh\necho "$*" >> "$FAKE_GH_LOG"\necho "dial tcp: i/o timeout" >&2\nexit 1\n'
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "176")
            self.assertNotEqual(proc.returncode, 0, job)
            self.assertNotIn("argv=scripts/check_version_state.py", proc.stdout, job)
            self.assertEqual(len([c for c in calls if c.startswith("api ")]), 3, (job, calls))

    def test_a_merge_group_ref_without_a_pr_is_refused(self):
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "", "refs/heads/gh-readonly-queue/main/unexpected")
            self.assertEqual(proc.returncode, 1, job)
            self.assertIn("not a merge queue ref", proc.stderr)
            self.assertEqual(calls, [], job)

    def test_a_push_run_asks_for_no_labels(self):
        for job in ("gates-linux", "windows-gates"):
            proc, calls = self.run_step(job, "")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("labels=[unset] argv=scripts/check_version_state.py --rehearse", proc.stdout, job)
            self.assertEqual(calls, [], job)

    def test_posix_release_leg_runs_rehearsal_on_full_path(self):
        """When release_fast_path falls back to the full path on a release PR,
        split POSIX release legs must still rehearse the local tag before
        `zig build release:verify` runs `release-manifest`."""
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        for job in ("gates-linux", "gates-macos"):
            step = next(s for s in workflow["jobs"][job]["steps"] if s.get("name") == self.STEP)
            cond = step.get("if", "")
            self.assertIn("matrix.checks", cond, job)
            self.assertIn("matrix.release", cond, job)
            self.assertIn("env.FAST_PATH != 'true'", cond, job)
            self.assertIn("env.RELEASE != 'false'", cond, job)


if __name__ == "__main__":
    unittest.main()
