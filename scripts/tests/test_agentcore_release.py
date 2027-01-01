"""AgentCore's release rules (doc/RELEASE_AUTOMATION_DESIGN.md §2a): each refusal
here fails if its check is removed. Fixtures are throwaway repositories and
archives; no release is cut and nothing is pushed.
"""
from __future__ import annotations

import dataclasses
import hashlib
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Dict, Optional
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import agentcore_contract as contract  # noqa: E402
import agentcore_release as release  # noqa: E402
import check_version_state  # noqa: E402
import npm_publish  # noqa: E402
import release_archive  # noqa: E402
import release_common as common  # noqa: E402
import release_cut as rc  # noqa: E402
import release_notes  # noqa: E402
import release_sums  # noqa: E402

build_wheel = release.load_build_wheel()
DIGEST = "a" * 64
CHANGES = """# AgentCore changelog

## Unreleased
"""
SDK_FRAGMENT = f"{contract.SDK_FRAGMENTS_DIR}/1.added.md"
SDK_FRAGMENT_BODY = "- a Host-visible feature.\n"
TARGET = "riscv64-linux-gnu"  # no host can load it, so nothing tries to
TAG = "manylinux_2_28_riscv64"


def git(cwd: Path, *argv: str) -> str:
    return subprocess.run(["git", *argv], cwd=str(cwd), capture_output=True, text=True, check=True).stdout.strip()


def write_tree(root: Path, version: str = "0.13.0-dev", revision: int = 26, main_version: str = "0.10.0-dev") -> None:
    files = {
        contract.SDK_VERSION: f"{version}\n",
        contract.PY_PROJECT: f'[project]\nname = "metacodes"\nversion = "{contract.python_version(version)}"\n',
        contract.PY_INIT: f'__version__ = "{contract.python_version(version)}"\n',
        contract.NODE_PACKAGE: json.dumps({"name": "metacodes", "version": contract.node_version(version)}, indent=2) + "\n",
        contract.SDK_CHANGELOG: CHANGES,
        f"{contract.SDK_FRAGMENTS_DIR}/README.md": "# readme\n",
        SDK_FRAGMENT: SDK_FRAGMENT_BODY,
        contract.LEDGER: contract.dump_ledger(contract.Ledger()),
        contract.ABI_AUTHORITY: f"pub const ABI_VERSION_V1: u32 = 1;\npub const ABI_REVISION: u32 = {revision};\n",
        "sdk/metask/agentcore.h": f"#define METASK_AGENTCORE_ABI_REVISION {revision}u\n",
        "sdk/rust/src/raw.rs": f"pub const METASK_AGENTCORE_ABI_REVISION: u32 = {revision};\n",
        "sdk/python/src/metacodes/_native.py": f"ABI_REVISION = {revision}\n",
        "sdk/python/README.md": "# metacodes\n",
        "sdk/node/index.js": f"const ABI_REVISION = {revision};\n",
        "LICENSE": "MIT\n",
        "src/lib.zig": "pub const x = 1;\n",
        "packages/base/build.zig": "pub fn build() void {}\n",
        "packages/base/build.zig.zon": (
            ".{\n"
            "    .name = .metacodes_base,\n"
            '    .version = "0.1.0",\n'
            "    .paths = .{\n"
            '        "build.zig",\n'
            '        "build.zig.zon",\n'
            '        "src",\n'
            "    },\n"
            "    .dependencies = .{\n"
            '        .hl = .{ .path = "../../lib/highlight-zig" },\n'
            "    },\n"
            "}\n"
        ),
        "packages/base/src/root.zig": "pub const base_ok = true;\n",
        "packages/base/src/code/runtime.zig": "pub const quickjs_only = true;\n",
        "lib/highlight-zig/build.zig": "pub fn build() void {}\n",
        "lib/highlight-zig/build.zig.zon": (
            ".{\n"
            "    .name = .hl,\n"
            '    .version = "0.1.0",\n'
            "    .paths = .{\n"
            '        "build.zig",\n'
            '        "build.zig.zon",\n'
            '        "src",\n'
            "    },\n"
            "}\n"
        ),
        "lib/highlight-zig/src/hl.zig": "pub const hl_ok = true;\n",
        "lib/highlight-zig/.gitignore": ".zig-cache/\n",
        common.VERSION_ZIG: f'pub const semver = "{main_version}";\n',
        common.ZON: f'.{{\n    .version = "{main_version}",\n}}\n',
        "doc/note.md": "not an input\n",
    }
    for rel, text in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode("utf-8"))


def set_revision(root: Path, revision: int, only: str = "") -> None:
    """The ABI bump a change like #408 makes: every mirror, or just one."""
    for rel, pattern in contract.ABI_MIRRORS.items():
        if only and rel != only:
            continue
        path = root / rel
        text = path.read_text(encoding="utf-8")
        match = pattern.search(text)
        start, end = match.span(1)
        path.write_text(text[:start] + str(revision) + text[end:], encoding="utf-8")


class Tree(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name) / "repo"
        self.root.mkdir()
        write_tree(self.root)
        git(self.root, "init", "-q", "-b", "main")
        git(self.root, "config", "user.email", "test@metacodes.local")
        git(self.root, "config", "user.name", "metacodes-test")
        self.commit("chore: init")
        self.addCleanup(self._tmp.cleanup)

    def commit(self, message: str) -> str:
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", message)
        return git(self.root, "rev-parse", "HEAD")

    def release_built(self, version: str = "0.13.0") -> None:
        """An AgentCore cut, its commit and tag, then the reopen: the state of
        `main` after a real AgentCore release."""
        release.apply_cut(self.root, version, "2026-11-01")
        self.commit(f"release(agentcore): {version}")
        git(self.root, "tag", contract.release_tag(version))
        release.apply_reopen(self.root, release.reopen_target(self.root))
        self.commit(f"chore: reopen agentcore after {version}")

    def change_input(self, text: str = "pub const x = 2;\n") -> None:
        (self.root / "src" / "lib.zig").write_text(text, encoding="utf-8")
        frag = self.root / contract.SDK_FRAGMENTS_DIR / "2.fixed.md"
        frag.parent.mkdir(parents=True, exist_ok=True)
        frag.write_bytes(b"- a fix.\n")


class VersionMappingTest(unittest.TestCase):
    def test_a_release_is_itself_in_every_ecosystem(self) -> None:
        self.assertEqual(contract.python_version("0.13.0"), "0.13.0")
        self.assertEqual(contract.node_version("0.13.0"), "0.13.0")
        self.assertEqual(contract.python_version("0.13.0-dev"), "0.13.0.dev0")
        self.assertEqual(contract.node_version("0.13.0-dev"), "0.13.0-dev.0")

    def test_other_shapes_are_not_agentcore_versions(self) -> None:
        for bad in ("0.13", "0.13.0-rc.1", "0.13.0+abc", "v0.13.0", "00.1.0"):
            with self.subTest(bad), self.assertRaises(common.CutError):
                contract.parse(bad)
        for bad in ("0.13.0-rc.1", "0.13.0-dev", "0.13.0+0123456789ab", "0.13.0-dev+short"):
            with self.subTest(bad), self.assertRaises(common.CutError):
                contract.base_of_built(bad)
        self.assertEqual(contract.base_of_built("0.13.0"), ("0.13.0", False))
        self.assertEqual(contract.base_of_built("0.13.0-dev+0123456789ab.dirty"), ("0.13.0", True))


class LedgerTest(unittest.TestCase):
    def entry(self, version="0.13.0", revision=26, digest=DIGEST, tag=None) -> contract.Release:
        return contract.Release(version, 1, revision, digest, contract.release_tag(version) if tag is None else tag)

    def test_a_round_trip(self) -> None:
        ledger = contract.Ledger((self.entry(tag="0.10.0"), self.entry("0.14.0", 27, "b" * 64)))
        self.assertEqual(contract.parse_ledger(contract.dump_ledger(ledger)), ledger)
        self.assertEqual(ledger.by_version("0.13.0").tag, "0.10.0")
        self.assertEqual(ledger.by_version("0.14.0").tag, "agentcore-v0.14.0")

    def test_a_ledger_written_with_the_main_project_reads_its_tags(self) -> None:
        text = json.dumps({
            "schema": contract.LEDGER_SCHEMA_V1,
            "releases": [{"version": "0.13.0", "abi_version": 1, "abi_revision": 26, "input_digest": DIGEST, "main_releases": ["0.10.0"]}],
        })
        self.assertEqual(contract.parse_ledger(text), contract.Ledger((self.entry(tag="0.10.0"),)))
        two = text.replace('["0.10.0"]', '["0.10.0", "0.10.1"]')
        with self.assertRaisesRegex(common.CutError, "exactly one main-project release"):
            contract.parse_ledger(two)

    def test_the_real_ledger_is_valid(self) -> None:
        contract.load_ledger(ROOT)

    def test_refusals(self) -> None:
        cases = (
            ((self.entry("0.13.0-dev", tag="agentcore-v0.13.0-dev"),), "not a final"),
            ((self.entry("0.13.0+abc", tag="agentcore-v0.13.0+abc"),), "not a final"),
            ((self.entry(digest="short"),), "input digest"),
            ((self.entry(revision=0),), "ABI version and revision"),
            ((self.entry(tag=""),), "is tagged ''"),
            ((self.entry(tag="0.10.0-dev"),), "is tagged"),
            ((self.entry(tag="agentcore-v0.13.1"),), "is tagged"),
            ((self.entry(), self.entry("0.13.1", digest="b" * 64, tag="0.11.0")), "is tagged"),
            ((self.entry(), self.entry("0.13.0", digest="b" * 64)), "does not follow"),
            ((self.entry(), self.entry("0.13.1", digest=DIGEST)), "unchanged AgentCore keeps its version"),
            ((self.entry(tag="0.10.0"), self.entry("0.13.1", digest="b" * 64, tag="0.10.0")), "out of order"),
            ((self.entry(revision=27), self.entry("0.14.0", 26, "b" * 64)), "lowers the ABI revision"),
            ((self.entry(), self.entry("0.13.1", 27, "b" * 64)), "needs at least a minor"),
        )
        for releases, message in cases:
            with self.subTest(message), self.assertRaisesRegex(common.CutError, message):
                contract.validated(contract.Ledger(releases))

    def test_a_malformed_file_is_refused(self) -> None:
        for text in ("not json", "[]", '{"schema": "other", "releases": []}', json.dumps({"schema": contract.LEDGER_SCHEMA, "releases": [{"version": "0.13.0"}]})):
            with self.subTest(text), self.assertRaises(common.CutError):
                contract.parse_ledger(text)

    def test_released_entries_only_grow(self) -> None:
        older = contract.Ledger((self.entry(tag="0.10.0"),))
        self.assertIsNone(contract.is_prefix_of(older, older))
        self.assertIsNone(contract.is_prefix_of(older, older.appended(self.entry("0.14.0", 26, "b" * 64))))
        self.assertIn("dropped", contract.is_prefix_of(older, contract.Ledger()))
        self.assertIn("changed", contract.is_prefix_of(older, contract.Ledger((self.entry(revision=27, tag="0.10.0"),))))
        self.assertIn("changed", contract.is_prefix_of(older, contract.Ledger((self.entry(),))))


class InputDigestTest(Tree):
    def test_version_churn_and_documents_are_not_inputs(self) -> None:
        before = release.input_digest(self.root)
        contract.set_sdk_version(self.root, "0.13.0")
        rc.apply_version(self.root, "0.10.0")
        (self.root / contract.SDK_CHANGELOG).write_text("# changed\n", encoding="utf-8")
        (self.root / contract.SDK_FRAGMENTS_DIR / "extra.added.md").write_bytes(b"- extra.\n")
        git(self.root, "add", f"{contract.SDK_FRAGMENTS_DIR}/extra.added.md")
        (self.root / contract.LEDGER).write_text(contract.dump_ledger(contract.Ledger()) + "\n", encoding="utf-8")
        (self.root / "doc" / "note.md").write_text("changed\n", encoding="utf-8")
        self.assertEqual(release.input_digest(self.root), before)
        (self.root / contract.SDK_FRAGMENTS_DIR / "extra.added.md").write_bytes(b"- modified.\n")
        self.assertEqual(release.input_digest(self.root), before)
        (self.root / contract.SDK_FRAGMENTS_DIR / "extra.added.md").unlink()
        git(self.root, "rm", "-q", f"{contract.SDK_FRAGMENTS_DIR}/extra.added.md")
        self.assertEqual(release.input_digest(self.root), before)

    def test_inputs_are(self) -> None:
        before = release.input_digest(self.root)
        for rel in ("src/lib.zig", contract.ABI_AUTHORITY, contract.PY_INIT, "LICENSE"):
            original = (self.root / rel).read_bytes()
            (self.root / rel).write_bytes(original + b"// changed\n")
            self.assertNotEqual(release.input_digest(self.root), before, rel)
            (self.root / rel).write_bytes(original)
        project = (self.root / contract.PY_PROJECT).read_bytes()
        (self.root / contract.PY_PROJECT).write_bytes(project.replace(b"metacodes", b"other"))
        self.assertNotEqual(release.input_digest(self.root), before, "the package apart from its version line")

    def test_quickjs_engine_changes_the_agentcore_input_digest(self) -> None:
        engine = self.root / "vendor" / "quickjs" / "quickjs.c"
        engine.parent.mkdir(parents=True)
        engine.write_text("/* engine */\n", encoding="utf-8")
        git(self.root, "add", "vendor/quickjs/quickjs.c")
        before = release.input_digest(self.root)
        engine.write_text("/* changed engine */\n", encoding="utf-8")
        self.assertNotEqual(release.input_digest(self.root), before)

    def test_quickjs_stage_script_changes_the_agentcore_input_digest(self) -> None:
        stage = self.root / "scripts" / "stage_quickjs_sources.py"
        stage.parent.mkdir(parents=True, exist_ok=True)
        stage.write_text("# stage\n", encoding="utf-8")
        git(self.root, "add", "scripts/stage_quickjs_sources.py")
        before = release.input_digest(self.root)
        stage.write_text("# changed stage\n", encoding="utf-8")
        self.assertNotEqual(release.input_digest(self.root), before)

    def test_only_tracked_files_count_and_line_endings_do_not(self) -> None:
        before = release.input_digest(self.root)
        (self.root / "sdk" / "node" / "prebuilds").mkdir()
        (self.root / "sdk" / "node" / "prebuilds" / "x.node").write_bytes(b"built")
        self.assertEqual(release.input_digest(self.root), before)
        path = self.root / "src" / "lib.zig"
        path.write_bytes(path.read_bytes().replace(b"\n", b"\r\n"))
        self.assertEqual(release.input_digest(self.root), before)

    def test_no_repository_is_a_refusal(self) -> None:
        with tempfile.TemporaryDirectory() as empty, self.assertRaisesRegex(common.CutError, "tracked files"):
            release.input_digest(Path(empty))

    def test_the_real_tree_has_a_digest(self) -> None:
        paths = release.input_paths(ROOT)
        for expected in ("packages/agentcore/abi_v1.zig", "sdk/metask/agentcore.h", "sdk/zig/types.zig", "scripts/agentcore_manifest.zig", "build.zig", "build/agentcore.zig"):
            self.assertIn(expected, paths)
        for version_record in (contract.SDK_VERSION, contract.LEDGER, contract.SDK_CHANGELOG, common.VERSION_ZIG):
            self.assertNotIn(version_record, paths)
        for path in paths:
            self.assertFalse(path.startswith(f"{contract.SDK_FRAGMENTS_DIR}/"), path)

    def test_runner_runtime_bytes_and_staging_change_the_release_input_digest(self) -> None:
        for rel in ("vendor/tinykg/manifest.json", "vendor/tinykg/bin/tinykg", "vendor/tinykg/LICENSE",
                    "vendor/busybox/manifest.json", "vendor/busybox/bin/busybox", "vendor/busybox/LICENSE",
                    "scripts/stage_tinykg_binary.py", "scripts/stage_busybox_binary.py"):
            with self.subTest(path=rel):
                path = self.root / rel
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"initial\0payload")
                git(self.root, "add", rel)
                before = release.input_digest(self.root)
                path.write_bytes(b"changed\0payload")
                self.assertNotEqual(release.input_digest(self.root), before)


class PlanTest(Tree):
    def test_the_first_release_is_the_floor(self) -> None:
        plan = release.plan_cut(self.root)
        self.assertEqual((plan.version, plan.abi_revision), ("0.13.0", 26))

    def test_unchanged_has_nothing_to_release(self) -> None:
        self.release_built()
        for args in ((), ("minor", True)):
            with self.subTest(args), self.assertRaisesRegex(common.CutError, "nothing to release"):
                release.plan_cut(self.root, *args)

    def test_a_fix_is_a_patch_and_a_feature_or_break_a_minor(self) -> None:
        self.release_built()
        self.change_input()
        for messages, expected in (
            (["fix: x"], "0.13.1"),
            (["chore: no type explains it"], "0.13.1"),
            ([], "0.13.1"),
            (["feat: x"], "0.14.0"),
            (["fix!: x"], "0.14.0"),
            (["fix: x\n\nBREAKING CHANGE: y"], "0.14.0"),
        ):
            with self.subTest(messages):
                self.assertEqual(release.plan_cut(self.root, messages=lambda _: messages).version, expected)

    def test_the_commits_are_asked_for_since_the_release_that_built_it(self) -> None:
        self.release_built()
        self.change_input()
        asked = []
        release.plan_cut(self.root, messages=lambda tag: asked.append(tag) or [])
        self.assertEqual(asked, ["agentcore-v0.13.0"])

    def test_a_raised_floor_holds(self) -> None:
        self.release_built()
        self.change_input()
        contract.set_sdk_version(self.root, "0.20.0-dev")
        self.assertEqual(release.plan_cut(self.root).version, "0.20.0")

    def test_a_level_below_the_derived_one_needs_force(self) -> None:
        self.release_built()
        self.change_input()
        with self.assertRaisesRegex(common.CutError, "below the derived"):
            release.plan_cut(self.root, "patch", messages=lambda _: ["feat: x"])
        self.assertEqual(release.plan_cut(self.root, "patch", True, messages=lambda _: ["feat: x"]).version, "0.13.1")
        self.assertEqual(release.plan_cut(self.root, "minor").version, "0.14.0")

    def test_a_mid_flight_tree_is_refused(self) -> None:
        contract.set_sdk_version(self.root, "0.13.0")
        with self.assertRaisesRegex(common.CutError, "without -dev"):
            release.plan_cut(self.root)


class AbiBumpTest(Tree):
    """How a later ABI bump is handled: a change on `main` bumps the revision and
    nothing here needs editing. The state gate takes it, the cut raises the
    version and records the new mapping, and a partial bump is refused."""

    def bump(self) -> None:
        self.release_built()
        set_revision(self.root, 27)

    def test_the_state_gate_accepts_a_whole_bump_on_main(self) -> None:
        self.bump()
        self.assertEqual(release.state_findings(self.root, ["agentcore-v0.13.0"]), [])

    def test_a_partial_bump_is_a_finding_for_every_mirror(self) -> None:
        self.release_built()
        for rel in contract.ABI_MIRRORS:
            if rel == contract.ABI_AUTHORITY:
                continue
            with self.subTest(rel):
                set_revision(self.root, 27, only=rel)
                self.assertIn("ABI revision mismatch", " ".join(release.state_findings(self.root, ["agentcore-v0.13.0"])))
                set_revision(self.root, 26, only=rel)

    def test_a_reworded_declaration_cannot_drop_out(self) -> None:
        (self.root / "sdk" / "node" / "index.js").write_text("export const ABI_REVISION = 26;\n", encoding="utf-8")
        with self.assertRaisesRegex(common.CutError, "no longer declares"):
            contract.abi_revision(self.root)

    def test_the_cut_raises_the_version_even_for_a_fix(self) -> None:
        self.bump()
        plan = release.plan_cut(self.root, messages=lambda _: ["fix: x"])
        self.assertEqual((plan.version, plan.abi_revision), ("0.14.0", 27))
        with self.assertRaisesRegex(common.CutError, "below the derived"):
            release.plan_cut(self.root, "patch", messages=lambda _: ["fix: x"])

    def test_the_cut_records_the_new_mapping_and_needs_migration(self) -> None:
        self.bump()
        (self.root / contract.SDK_FRAGMENTS_DIR / "9.added.md").write_bytes(b"- added note.\n")
        (self.root / contract.SDK_FRAGMENTS_DIR / "9.security.md").write_bytes(b"- security note.\n")
        with self.assertRaisesRegex(common.CutError, r"\*\.migration\.md"):
            release.apply_cut(self.root, "0.14.0", "2026-11-02")
        (self.root / contract.SDK_FRAGMENTS_DIR / "9.migration.md").write_bytes(b"- rebuild against 27.\n")
        with self.assertRaisesRegex(common.CutError, "needs at least a minor"):
            release.apply_cut(self.root, "0.13.1", "2026-11-02")
        release.apply_cut(self.root, "0.14.0", "2026-11-02")
        section = common.release_section(common.read(self.root, contract.SDK_CHANGELOG), "0.14.0", contract.SDK_CHANGELOG)
        self.assertLess(section.index("### Security"), section.index("### Added"))
        self.assertLess(section.index("### Added"), section.index("### Migration"))
        latest = contract.load_ledger(self.root).latest
        self.assertEqual((latest.version, latest.abi_revision), ("0.14.0", 27))
        self.assertEqual(contract.load_ledger(self.root).by_version("0.13.0").abi_revision, 26)

    def test_a_ledger_that_misses_the_bump_is_refused_at_release(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        set_revision(self.root, 27)
        findings = " ".join(release.state_findings(self.root, []))
        self.assertIn("maps AgentCore 0.13.0 to ABI revision 26", findings)


class ApplyCutTest(Tree):
    def test_finalizing_reaches_every_package(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertEqual(contract.sdk_version(self.root), "0.13.0")
        self.assertEqual(contract.package_version_findings(self.root), [])
        self.assertIn('version = "0.13.0"', common.read(self.root, contract.PY_PROJECT))
        self.assertIn('__version__ = "0.13.0"', common.read(self.root, contract.PY_INIT))
        self.assertEqual(json.loads(common.read(self.root, contract.NODE_PACKAGE))["version"], "0.13.0")
        self.assertIn("## 0.13.0 — 2026-11-01", common.read(self.root, contract.SDK_CHANGELOG))
        entry = contract.load_ledger(self.root).latest
        self.assertEqual((entry.version, entry.abi_version, entry.abi_revision, entry.tag), ("0.13.0", 1, 26, "agentcore-v0.13.0"))
        self.assertEqual(entry.input_digest, release.input_digest(self.root))

    def test_a_development_or_hashed_version_is_refused(self) -> None:
        for bad in ("0.13.0-dev", "0.13.0+0123456789ab", "0.13.0-dev+0123456789ab"):
            with self.subTest(bad), self.assertRaisesRegex(common.CutError, "final"):
                release.apply_cut(self.root, bad, "2026-11-01")

    def test_a_version_below_the_floor_is_refused(self) -> None:
        with self.assertRaisesRegex(common.CutError, "below"):
            release.apply_cut(self.root, "0.12.0", "2026-11-01")

    def test_an_empty_changelog_is_refused(self) -> None:
        (self.root / SDK_FRAGMENT).unlink()
        with self.assertRaisesRegex(common.CutError, "a release needs release notes"):
            release.apply_cut(self.root, "0.13.0", "2026-11-01")

    def test_sdk_cut_rejects_nonempty_unreleased_and_unknown_suffix(self) -> None:
        (self.root / contract.SDK_CHANGELOG).write_text(CHANGES + "\n### Added\n\n- leftover.\n", encoding="utf-8")
        with self.assertRaisesRegex(common.CutError, "must be empty"):
            release.apply_cut(self.root, "0.13.0", "2026-11-01")
        (self.root / contract.SDK_CHANGELOG).write_text(CHANGES, encoding="utf-8")
        (self.root / contract.SDK_FRAGMENTS_DIR / "1.bogus.md").write_bytes(b"- bad.\n")
        with self.assertRaisesRegex(common.CutError, "invalid fragment name"):
            release.apply_cut(self.root, "0.13.0", "2026-11-01")

    def test_unchanged_inputs_have_nothing_to_release(self) -> None:
        self.release_built()
        for version in ("0.13.0", "0.13.1"):
            with self.subTest(version), self.assertRaisesRegex(common.CutError, "nothing to release"):
                release.apply_cut(self.root, version, "2026-11-02")

    def test_changed_inputs_may_not_keep_the_version(self) -> None:
        self.release_built()
        self.change_input()
        with self.assertRaisesRegex(common.CutError, "already released"):
            release.apply_cut(self.root, "0.13.0", "2026-11-02")

    def test_a_mid_flight_tree_is_refused(self) -> None:
        contract.set_sdk_version(self.root, "0.13.0")
        with self.assertRaisesRegex(common.CutError, "without -dev"):
            release.apply_cut(self.root, "0.13.0", "2026-11-01")

    def test_the_reopen_is_the_next_dev_of_the_release(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertEqual(release.reopen_target(self.root), "0.13.1-dev")
        self.assertEqual(release.reopen_target(self.root, "minor"), "0.14.0-dev")
        with self.assertRaisesRegex(common.CutError, "reopens at"):
            release.apply_reopen(self.root, "0.15.0-dev")
        release.apply_reopen(self.root, "0.13.1-dev")
        self.assertEqual(contract.sdk_version(self.root), "0.13.1-dev")
        self.assertEqual(contract.package_version_findings(self.root), [])
        with self.assertRaisesRegex(common.CutError, "nothing to reopen"):
            release.apply_reopen(self.root, "0.13.1-dev")


class StateGateTest(Tree):
    def test_the_real_tree_passes(self) -> None:
        self.assertEqual(check_version_state.check_agentcore(ROOT), [])

    def test_a_clean_development_tree_passes(self) -> None:
        self.assertEqual(release.state_findings(self.root, []), [])

    def test_package_metadata_must_follow_sdk_version(self) -> None:
        for rel, old, new in (
            (contract.PY_PROJECT, "0.13.0.dev0", "0.12.0"),
            (contract.PY_INIT, "0.13.0.dev0", "0.13.0"),
            (contract.NODE_PACKAGE, "0.13.0-dev.0", "0.13.0-dev"),
        ):
            with self.subTest(rel):
                text = common.read(self.root, rel)
                common.write(self.root, rel, text.replace(old, new))
                self.assertIn(rel, " ".join(release.state_findings(self.root, [])))
                common.write(self.root, rel, text)

    def test_agentcore_releases_apart_from_the_main_project(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertEqual(release.state_findings(self.root, []), [])
        common.write(self.root, common.ZON, common.read(self.root, common.ZON).replace("0.10.0-dev", "0.10.0"))
        self.assertEqual(release.state_findings(self.root, []), [])

    def test_the_floor_is_above_the_release(self) -> None:
        self.release_built()
        contract.set_sdk_version(self.root, "0.13.0-dev")
        self.assertIn("not above", " ".join(release.state_findings(self.root, ["agentcore-v0.13.0"])))

    def test_a_release_commit_must_be_in_the_ledger(self) -> None:
        contract.set_sdk_version(self.root, "0.13.0")
        self.assertIn("has no AgentCore 0.13.0", " ".join(release.state_findings(self.root, [])))

    def test_a_release_commit_must_match_its_entry(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertEqual(release.state_findings(self.root, []), [])
        (self.root / "src" / "lib.zig").write_text("// changed after the cut\n", encoding="utf-8")
        self.assertIn("inputs differ", " ".join(release.state_findings(self.root, [])))

    def test_a_rewritten_ledger_is_caught_against_the_last_tags(self) -> None:
        self.release_built()
        git(self.root, "tag", "0.10.0")
        ledger = contract.load_ledger(self.root)
        forged = contract.Ledger((contract.Release("0.13.0", 1, 26, "b" * 64, "agentcore-v0.13.0"),))
        self.assertNotEqual(ledger, forged)
        common.write(self.root, contract.LEDGER, contract.dump_ledger(forged))
        for tags in (["agentcore-v0.13.0"], ["0.10.0"]):
            with self.subTest(tags):
                self.assertIn("immutable", " ".join(release.state_findings(self.root, tags)))

    def test_a_tag_older_than_the_ledger_is_not_a_finding(self) -> None:
        git(self.root, "tag", "0.9.0", "HEAD")
        (self.root / contract.LEDGER).unlink()
        self.commit("chore: at a tag without a ledger")
        git(self.root, "tag", "0.9.1")
        write_tree(self.root)
        self.commit("chore: ledger")
        self.assertEqual(release.state_findings(self.root, ["0.9.1"]), [])


class BundleContentsTest(unittest.TestCase):
    def bundle(self, **fixture) -> tuple:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = release_archive._sdk_fixture(Path(tmp.name), "linux", TARGET, **fixture)
        return path, json.loads((path / "manifest.json").read_text(encoding="utf-8"))

    def check(self, **fixture) -> None:
        path, manifest = self.bundle(**fixture)
        contract.check_bundle_contents(manifest, lambda rel: (path / rel).read_bytes())

    def test_a_consistent_bundle_passes(self) -> None:
        self.check()
        self.check(version="0.13.0")

    def test_each_member_that_disagrees_is_refused(self) -> None:
        cases = (
            ("include/metask/agentcore.h", "#define METASK_AGENTCORE_ABI_REVISION 25u\n", "ABI revision mismatch"),
            ("bindings/zig/src/types.zig", "pub const ABI_REVISION: u32 = 25;\n", "ABI revision mismatch"),
            ("bindings/rust/src/raw.rs", "pub const METASK_AGENTCORE_ABI_REVISION: u32 = 25;\n", "ABI revision mismatch"),
            ("bindings/zig/build.zig.zon", '.{\n    .version = "9.9.9",\n}\n', "version mismatch"),
            ("bindings/rust/Cargo.toml", '[package]\nversion = "9.9.9"\n', "version mismatch"),
            ("bindings/rust/Cargo.lock", 'version = "9.9.9"\n', "version mismatch"),
            ("README.md", "# metask-agentcore 9.9.9\n\nRevision 26 x.\n", "does not name version"),
            # The stale delivery document the issue names.
            ("README.md", "# metask-agentcore 0.1.0-dev+0123456789ab\n\nRevision 18 exposes one 64-byte root.\n", "describes ABI revision"),
            ("README.md", "# metask-agentcore 0.1.0-dev+0123456789ab\n\nNo revision stated.\n", "describes ABI revision"),
        )
        for rel, text, message in cases:
            with self.subTest(rel=rel, message=message), self.assertRaisesRegex(common.CutError, message):
                self.check(overrides={rel: text})

    def test_crlf_members_from_a_windows_checkout_pass(self) -> None:
        self.check(overrides={"include/metask/agentcore.h": "// header\r\n#define METASK_AGENTCORE_ABI_REVISION 26u\r\n"})

    def test_a_bad_version_shape_is_refused(self) -> None:
        with self.assertRaisesRegex(common.CutError, "neither a final"):
            self.check(version="0.13.0-rc.1")

    def test_a_development_version_must_name_its_commit(self) -> None:
        with self.assertRaisesRegex(common.CutError, "does not name its source commit"):
            self.check(commit="f" * 40)

    def test_an_unpinned_library_is_refused(self) -> None:
        path, manifest = self.bundle()
        manifest["files"] = [f for f in manifest["files"] if not f["path"].startswith("lib/")]
        with self.assertRaisesRegex(common.CutError, "not pinned"):
            contract.check_bundle_contents(manifest, lambda rel: (path / rel).read_bytes())

    def test_the_archive_refuses_an_inconsistent_bundle(self) -> None:
        path, _ = self.bundle(overrides={"bindings/zig/src/types.zig": "pub const ABI_REVISION: u32 = 25;\n"})
        with tempfile.TemporaryDirectory() as out, self.assertRaisesRegex(ValueError, "ABI revision mismatch"):
            release_archive.write_archive(path, Path(out), "agentcore", None)


class PackageInputsTest(Tree):
    """The issue's case: the wheel's version comes from the checkout and its
    library from a supplied bundle."""

    def setUp(self) -> None:
        super().setUp()
        self.out = Path(self._tmp.name) / "out"
        self.head = git(self.root, "rev-parse", "HEAD")
        self.bundles = Path(self._tmp.name) / "bundles"

    def dev_bundle(self, base: str = "0.13.0", commit: str = "", revision: int = 26, **fixture) -> Path:
        commit = commit or self.head
        self.bundles.mkdir(exist_ok=True)
        where = Path(tempfile.mkdtemp(dir=self.bundles))
        return release_archive._sdk_fixture(where, "linux", TARGET, version=f"{base}-dev+{commit[:12]}", commit=commit, revision=revision, architecture="riscv64", **fixture)

    def stable_bundle(self, version: str = "0.13.0", revision: int = 26) -> Path:
        self.bundles.mkdir(exist_ok=True)
        where = Path(tempfile.mkdtemp(dir=self.bundles))
        return release_archive._sdk_fixture(where, "linux", TARGET, version=version, commit=self.head, revision=revision, architecture="riscv64")

    def build(self, bundle: Path, formal: bool = False) -> Path:
        return build_wheel.build(bundle, self.out, "", formal=formal, root=self.root)

    def test_a_matching_bundle_builds_and_the_wheel_carries_its_version(self) -> None:
        wheel = self.build(self.dev_bundle())
        self.assertEqual(wheel.name, f"metacodes-0.13.0.dev0-py3-none-{TAG}.whl")
        members = release.read_archive(wheel)
        self.assertIn("\nVersion: 0.13.0.dev0\n", members["metacodes-0.13.0.dev0.dist-info/METADATA"].decode("utf-8"))

    def test_the_wheel_installs_the_sandbox_helper_executable(self) -> None:
        bundle = self.dev_bundle(overrides={"bin/rg": "ripgrep", "bin/metacodes-fs-helper": "helper", "bin/ripgrep-LICENSE-MIT": "MIT\n"})
        with zipfile.ZipFile(self.build(bundle)) as wheel:
            modes = {info.filename: info.external_attr >> 16 & 0o777 for info in wheel.infolist() if "/_lib/" in info.filename}
        self.assertEqual(modes, {
            "metacodes/_lib/libmetask_agentcore.so": 0o755,
            "metacodes/_lib/metacodes-fs-helper": 0o755,
            "metacodes/_lib/rg": 0o755,
            "metacodes/_lib/ripgrep-LICENSE-MIT": 0o644,
        })

    def test_a_bundle_of_another_version_is_refused(self) -> None:
        with self.assertRaisesRegex(SystemExit, "the bundle is AgentCore 0.12.0"):
            self.build(self.dev_bundle("0.12.0"))

    def test_a_release_bundle_in_a_development_checkout_is_refused(self) -> None:
        with self.assertRaisesRegex(SystemExit, "this checkout is 0.13.0-dev"):
            self.build(self.stable_bundle())

    def test_a_bundle_of_another_abi_is_refused(self) -> None:
        with self.assertRaisesRegex(SystemExit, "implements ABI revision 25"):
            self.build(self.dev_bundle(revision=25))

    def test_a_bundle_of_another_commit_is_refused(self) -> None:
        with self.assertRaisesRegex(SystemExit, "was built from"):
            self.build(self.dev_bundle(commit="f" * 40))

    def test_the_wheel_carries_the_listed_bin_files_and_no_other(self) -> None:
        bundle = self.dev_bundle(overrides={"bin/rg": "ripgrep", "bin/metacodes-fs-helper": "helper"})
        (bundle / "bin" / "metacodes-runner").write_bytes(b"put beside the bundle's own files")
        with zipfile.ZipFile(self.build(bundle)) as wheel:
            carried = {info.filename: (wheel.read(info), info.external_attr >> 16) for info in wheel.infolist() if info.filename.startswith("metacodes/_lib/")}
        library = (bundle / "lib" / "libmetask_agentcore.so").read_bytes()
        self.assertEqual(carried, {
            "metacodes/_lib/libmetask_agentcore.so": (library, 0o100755),
            "metacodes/_lib/metacodes-fs-helper": (b"helper", 0o100755),
            "metacodes/_lib/rg": (b"ripgrep", 0o100755),
        })

    def test_a_tampered_library_is_refused(self) -> None:
        bundle = self.dev_bundle()
        (bundle / "lib" / "libmetask_agentcore.so").write_bytes(b"another library")
        with self.assertRaisesRegex(SystemExit, "SHA-256 mismatch"):
            self.build(bundle)

    def test_a_replaced_bin_file_is_refused(self) -> None:
        bundle = self.dev_bundle(overrides={"bin/metacodes-runner": "bundled runner"})
        (bundle / "bin" / "metacodes-runner").write_bytes(b"another runner")
        with self.assertRaisesRegex(SystemExit, "SHA-256 mismatch: bin/metacodes-runner"):
            self.build(bundle)
        self.assertFalse(self.out.exists())

    def test_a_formal_package_refuses_a_development_bundle(self) -> None:
        with self.assertRaisesRegex(SystemExit, "cannot go into a formal release"):
            self.build(self.dev_bundle(), formal=True)

    def test_a_release_bundle_needs_its_ledger_entry_and_its_inputs(self) -> None:
        contract.set_sdk_version(self.root, "0.13.0")
        with self.assertRaisesRegex(SystemExit, "has no AgentCore 0.13.0"):
            self.build(self.stable_bundle(), formal=True)
        contract.set_sdk_version(self.root, "0.13.0-dev")
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertEqual(self.build(self.stable_bundle(), formal=True).name, f"metacodes-0.13.0-py3-none-{TAG}.whl")
        (self.root / "src" / "lib.zig").write_text("// another source\n", encoding="utf-8")
        with self.assertRaisesRegex(SystemExit, "not the source"):
            self.build(self.stable_bundle(), formal=True)

    def test_the_library_itself_must_report_the_revision(self) -> None:
        bundle = self.dev_bundle()
        with self.assertRaisesRegex(common.CutError, "reports ABI v1 revision 25"):
            release.verify_package_inputs(bundle, self.root, probe=lambda _: (1, 25))
        release.verify_package_inputs(bundle, self.root, probe=lambda _: (1, 26))

    def test_a_host_that_can_run_the_target_must_load_it(self) -> None:
        bundle = self.dev_bundle()
        with mock.patch.object(release, "host_runs", return_value=True), self.assertRaises(OSError):
            release.verify_package_inputs(bundle, self.root)  # the fixture is not a library

    def test_host_runs_compares_the_machine(self) -> None:
        self.assertFalse(release.host_runs({"architecture": "riscv64", "os": "linux"}))
        with mock.patch("platform.machine", return_value="arm64"), mock.patch("platform.system", return_value="Darwin"):
            self.assertTrue(release.host_runs({"architecture": "aarch64", "os": "macos"}))
            self.assertFalse(release.host_runs({"architecture": "x86_64", "os": "macos"}))


@unittest.skipIf(shutil.which("node") is None, "node is not installed")
class NodeBundleTest(unittest.TestCase):
    """sdk/node/scripts/verify_bundle.js, as build.js calls it."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.package = Path(self._tmp.name) / "package"
        self.package.mkdir()
        self.declare("0.13.0-dev.0", 26)

    def declare(self, version: str, revision: int) -> None:
        (self.package / "package.json").write_text(json.dumps({"version": version}), encoding="utf-8")
        (self.package / "index.js").write_text(f"const ABI_REVISION = {revision};\n", encoding="utf-8")

    def verify(self, bundle: Path, release_flag: bool = False) -> subprocess.CompletedProcess:
        script = (
            "const { verifyBundle } = require(process.argv[1]);"
            "verifyBundle(process.argv[2], { release: process.argv[3] === 'release', packageRoot: process.argv[4] });"
        )
        return subprocess.run(
            ["node", "-e", script, str(ROOT / "sdk" / "node" / "scripts" / "verify_bundle.js"), str(bundle), "release" if release_flag else "dev", str(self.package)],
            capture_output=True,
            text=True,
        )

    def bundle(self, **fixture) -> Path:
        return release_archive._sdk_fixture(Path(tempfile.mkdtemp(dir=self._tmp.name)), "linux", TARGET, **fixture)

    def test_the_addon_is_not_built_for_another_operating_system(self) -> None:
        version = release.contract.sdk_version(ROOT)
        version = version.replace("-dev", "-dev+0123456789ab") if version.endswith("-dev") else version
        other, target = ("linux", "x86_64-linux-gnu") if os.name == "nt" else ("windows", "x86_64-windows-msvc")
        bundle = release_archive._sdk_fixture(Path(tempfile.mkdtemp(dir=self._tmp.name)), other, target, version=version)
        manifest_path = bundle / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        manifest["contract"]["binary_abi_revision"] = release.contract.abi_revision(ROOT)
        manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
        built = Path(self._tmp.name) / "built"
        proc = subprocess.run(
            ["node", str(ROOT / "sdk" / "node" / "scripts" / "build.js"), "--bundle", str(bundle), "--out", str(built)],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn(f"the bundle is for {target}", proc.stderr)
        self.assertFalse(built.exists())

    def host_build(self) -> tuple:
        target_os = {"darwin": "macos", "win32": "windows"}.get(sys.platform, "linux")
        architecture = {"arm64": "aarch64", "aarch64": "aarch64"}.get(platform.machine().lower(), "x86_64")
        version = contract.sdk_version(ROOT)
        version = version.replace("-dev", "-dev+0123456789ab")
        suffix = ".exe" if target_os == "windows" else ""
        work = Path(tempfile.mkdtemp(dir=self._tmp.name))
        bundle = release_archive._sdk_fixture(
            work, target_os, f"{architecture}-{target_os}", version=version, revision=contract.abi_revision(ROOT), architecture=architecture,
            overrides={f"bin/rg{suffix}": "ripgrep", "bin/ripgrep-LICENSE-MIT": "MIT"},
        )
        (work / "node_api.h").write_text("", encoding="utf-8")
        (work / "cc").write_text("require('node:fs').writeFileSync(process.argv[process.argv.indexOf('-o') + 1], 'addon');\n", encoding="utf-8")
        out = work / "out"

        def run() -> subprocess.CompletedProcess:
            return subprocess.run(
                ["node", str(ROOT / "sdk" / "node" / "scripts" / "build.js"), "--bundle", str(bundle), "--out", str(out)],
                cwd=str(work),
                env={**os.environ, "ZIG": shutil.which("node"), "NODE_INCLUDE_DIR": str(work)},
                capture_output=True,
                text=True,
            )

        return bundle, suffix, out, run

    def test_the_node_package_refuses_a_replaced_bin_file(self) -> None:
        bundle, suffix, out, run = self.host_build()
        (bundle / "bin" / f"rg{suffix}").write_bytes(b"another ripgrep")
        proc = run()
        self.assertEqual(proc.returncode, 1)
        self.assertIn(f"bin/rg{suffix} is not the file its manifest pins", proc.stderr)
        self.assertFalse(out.exists())

    def test_the_node_package_carries_the_listed_bin_files_and_no_other(self) -> None:
        bundle, suffix, out, run = self.host_build()
        (bundle / "bin" / f"metacodes-runner{suffix}").write_bytes(b"put beside the bundle's own files")
        proc = run()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        library = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))["shared_library"]["path"].rpartition("/")[2]
        self.assertEqual(
            sorted(path.name for path in out.iterdir()),
            sorted(["metacodes.node", "metacodes-LICENSE", library, f"rg{suffix}", "ripgrep-LICENSE-MIT"]),
        )
        self.assertEqual((out / f"rg{suffix}").read_bytes(), b"ripgrep")
        if os.name != "nt":
            self.assertEqual((out / "rg").stat().st_mode & 0o777, 0o755)

    def test_a_matching_bundle_passes(self) -> None:
        self.assertEqual(self.verify(self.bundle(version="0.13.0-dev+0123456789ab")).returncode, 0)
        self.declare("0.13.0", 26)
        proc = self.verify(self.bundle(version="0.13.0"), release_flag=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)

    def test_refusals(self) -> None:
        proc = self.verify(self.bundle(version="0.12.0-dev+0123456789ab"))
        self.assertIn("package.json says 0.13.0-dev.0", proc.stderr)
        proc = self.verify(self.bundle(version="0.13.0-dev+0123456789ab", revision=25))
        self.assertIn("implements ABI revision 25", proc.stderr)
        proc = self.verify(self.bundle(version="0.13.0-dev+0123456789ab"), release_flag=True)
        self.assertIn("cannot go into a formal release", proc.stderr)
        tampered = self.bundle(version="0.13.0-dev+0123456789ab")
        (tampered / "lib" / "libmetask_agentcore.so").write_bytes(b"another")
        self.assertIn("not the file its manifest pins", self.verify(tampered).stderr)


def wheel_fixture(
    dist: Path,
    version: str,
    library: bytes,
    tag: str = TAG,
    revision: int = 26,
    metadata_version: str = "",
    init_version: str = "",
    wheel_tag: str = "",
    programs: Optional[Dict[str, int]] = None,
) -> Path:
    py = contract.python_version(version)
    path = dist / f"metacodes-{py}-py3-none-{tag}.whl"
    import zipfile

    if programs is None:
        programs = {"rg.exe": 0o644} if tag.startswith("win_") else {"rg": 0o755, "metacodes-fs-helper": 0o755}
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("metacodes/__init__.py", f'__version__ = "{init_version or py}"\n')
        archive.writestr("metacodes/_native.py", f"ABI_REVISION = {revision}\n")
        archive.writestr("metacodes/_lib/libmetask_agentcore.so", library)
        for name, mode in programs.items():
            info = zipfile.ZipInfo(f"metacodes/_lib/{name}")
            info.external_attr = (0o100000 | mode) << 16
            archive.writestr(info, b"program")
        archive.writestr(f"metacodes-{py}.dist-info/METADATA", f"Name: metacodes\nVersion: {metadata_version or py}\n\nreadme\n")
        archive.writestr(f"metacodes-{py}.dist-info/WHEEL", f"Wheel-Version: 1.0\nTag: py3-none-{wheel_tag or tag}\n")
    return path


def node_fixture(dist: Path, version: str, library: bytes, target: str = TARGET, revision: int = 26, declared: str = "") -> Path:
    path = dist / release.node_package_name(version, target)
    with tarfile.open(path, "w:gz") as archive:
        for name, data in (
            ("package/package.json", json.dumps({"version": declared or contract.node_version(version)}).encode()),
            ("package/index.js", f"const ABI_REVISION = {revision};\n".encode()),
            ("package/prebuilds/linux-riscv64/libmetask_agentcore.so", library),
        ):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
    return path


def clear_executable_bits(archive: Path) -> None:
    held = release.read_archive(archive)
    with tarfile.open(archive, "w:gz") as out:
        for key, data in held.items():
            info = tarfile.TarInfo(key)
            info.size = len(data)
            info.mode = 0o644
            out.addfile(info, io.BytesIO(data))


class DoorTest(Tree):
    """verify_dist over a real release directory, then one defect at a time."""

    def setUp(self) -> None:
        super().setUp()
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.head = self.commit("release(agentcore): 0.13.0")
        git(self.root, "tag", "agentcore-v0.13.0")
        self.dist = Path(self._tmp.name) / "dist"
        self.dist.mkdir()
        self.library = self.make_sdk()
        wheel_fixture(self.dist, "0.13.0", self.library)
        node_fixture(self.dist, "0.13.0", self.library)
        release.package_base(self.root, self.dist, version="0.13.0")

    def make_sdk(self, version: str = "0.13.0", target: str = TARGET, **fixture) -> bytes:
        options = {"commit": self.head, "architecture": "riscv64"}
        options.update(fixture)
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        bundle = release_archive._sdk_fixture(where, "linux", target, version=version, **options)
        facts = release_archive.GitFacts(head_tag="agentcore-v0.13.0", head_commit=options["commit"], agentcore_tag="agentcore-v0.13.0")
        release_archive.write_archive(bundle, self.dist, "agentcore", facts)
        release_archive.write_runner_archive(release_archive._runner_fixture(where, bundle), bundle, self.dist, facts)
        return (bundle / "lib" / "libmetask_agentcore.so").read_bytes()

    def replace_sdk(self, **fixture) -> None:
        for pattern in ("metask-agentcore-*", "agentcore-runner-*"):
            for path in self.dist.glob(pattern):
                path.unlink()
        self.make_sdk(**fixture)

    def rewrite_runner(self, change=lambda manifest: None, members=lambda members: None) -> None:
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        coordinate = archive.name[: -len(".tar.gz")]
        held = release.read_archive(archive)
        executable = release.executable_members(archive)
        manifest = json.loads(held[f"{coordinate}/runner-manifest.json"])
        change(manifest)
        held[f"{coordinate}/runner-manifest.json"] = json.dumps(manifest).encode()
        members(held)
        with tarfile.open(archive, "w:gz") as out:
            for key, data in held.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                info.mode = 0o755 if key in executable else 0o644
                out.addfile(info, io.BytesIO(data))

    def findings(self, published=(), root=None) -> str:
        return "\n".join(
            release.verify_dist(
                root or self.root,
                self.dist,
                "0.13.0",
                lambda tag: self.head if tag == "agentcore-v0.13.0" else None,
                published,
                platform_tag=lambda target: TAG,
            )
        )

    def test_a_consistent_release_passes(self) -> None:
        self.assertEqual(self.findings(), "")

    def test_a_development_agentcore_archive_is_refused(self) -> None:
        for path in self.dist.glob("metask-agentcore-*"):
            path.unlink()
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        version = f"0.13.0-dev+{self.head[:12]}"
        bundle = release_archive._sdk_fixture(where, "linux", TARGET, version=version, commit=self.head, architecture="riscv64")
        release_archive.write_archive(bundle, self.dist, "agentcore", None)
        found = self.findings()
        self.assertIn("carries a development version or a commit hash", found)
        self.assertIn("the ledger says AgentCore 0.13.0", found)

    def test_a_wheel_whose_programs_are_not_executable_is_refused(self) -> None:
        for name in ("rg", "metacodes-fs-helper"):
            for mode in (0o644, 0o755):
                programs = {"rg": 0o755, "metacodes-fs-helper": 0o755}
                programs[name] = mode
                wheel = wheel_fixture(self.dist, "0.13.0", self.library, programs=programs)
                finding = "" if mode == 0o755 else f"{wheel.name}: metacodes/_lib/{name} is not executable"
                with self.subTest(name=name, mode=oct(mode)):
                    self.assertEqual(self.findings(), finding)

    def test_a_wheel_missing_a_required_program_is_refused(self) -> None:
        for name in ("rg", "metacodes-fs-helper"):
            programs = {"rg": 0o755, "metacodes-fs-helper": 0o755}
            del programs[name]
            wheel = wheel_fixture(self.dist, "0.13.0", self.library, programs=programs)
            with self.subTest(platform="posix", missing=name):
                self.assertEqual(self.findings(), f"{wheel.name}: missing metacodes/_lib/{name}")
        entry = contract.load_ledger(self.root).by_version("0.13.0")
        assert entry is not None
        digest = release.sha256_bytes(self.library)
        win_ok = wheel_fixture(self.dist, "0.13.0", self.library, tag="win_amd64", programs={"rg.exe": 0o644})
        with self.subTest(platform="windows", present="rg.exe"):
            self.assertEqual(release._check_wheel(win_ok, entry, {"win_amd64": digest}), [])
        win_missing = wheel_fixture(self.dist, "0.13.0", self.library, tag="win_amd64", programs={})
        with self.subTest(platform="windows", missing="rg.exe"):
            self.assertEqual(release._check_wheel(win_missing, entry, {"win_amd64": digest}), [f"{win_missing.name}: missing metacodes/_lib/rg.exe"])

    def test_a_development_wheel_is_refused(self) -> None:
        wheel_fixture(self.dist, "0.13.0-dev", self.library)
        self.assertIn(".dev0", self.findings())

    def test_a_development_version_is_refused(self) -> None:
        found = release.verify_dist(self.root, self.dist, "0.13.0-dev", lambda tag: self.head)
        self.assertIn("not a final", " ".join(found))

    def test_a_version_the_ledger_does_not_name_is_refused(self) -> None:
        found = release.verify_dist(self.root, self.dist, "0.13.1", lambda tag: self.head)
        self.assertIn("has no AgentCore 0.13.1", " ".join(found))

    def test_an_archive_of_another_abi_is_refused(self) -> None:
        self.replace_sdk(revision=25)
        self.assertIn("implements ABI v1 revision 25", self.findings())

    def test_an_archive_of_another_version_is_refused(self) -> None:
        self.replace_sdk(version="0.13.1")
        self.assertIn("the ledger says AgentCore 0.13.0", self.findings())

    def test_an_archive_from_another_commit_is_refused(self) -> None:
        self.replace_sdk(commit="f" * 40)
        self.assertIn("is built by agentcore-v0.13.0", self.findings())

    def test_an_inconsistent_archive_is_refused(self) -> None:
        # The archive step refuses this too, so it reaches the door by hand.
        for path in self.dist.glob("metask-agentcore-*"):
            path.unlink()
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        bundle = release_archive._sdk_fixture(where, "linux", TARGET, version="0.13.0", commit=self.head, architecture="riscv64", overrides={"README.md": "# metask-agentcore 0.13.0\n\nRevision 18 is old.\n"})
        manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
        members = [(bundle / item["path"], item["path"]) for item in manifest["files"]] + [(bundle / "manifest.json", "manifest.json")]
        release_archive.write_immutable(self.dist, f"metask-agentcore-0.13.0-{TARGET}", members, as_zip=False)
        self.assertIn("describes ABI revision [18]", self.findings())

    def test_a_tampered_archive_member_is_refused(self) -> None:
        archive = next(self.dist.glob("metask-agentcore-*.tar.gz"))
        members = release.read_archive(archive)
        name = f"metask-agentcore-0.13.0-{TARGET}/lib/libmetask_agentcore.so"
        members[name] = b"another library"
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn("is not the file its manifest pins", self.findings())

    def test_a_dirty_archive_is_refused(self) -> None:
        archive = next(self.dist.glob("metask-agentcore-*.tar.gz"))
        members = release.read_archive(archive)
        name = f"metask-agentcore-0.13.0-{TARGET}/manifest.json"
        manifest = json.loads(members[name])
        manifest["source"]["dirty"] = True
        members[name] = json.dumps(manifest).encode()
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn("dirty tree", self.findings())

    def test_an_archive_without_lean_kernels_is_refused(self) -> None:
        self.replace_sdk(include_lean_kernels=False)
        found = self.findings()
        self.assertIn("missing Lean governance kernel asset libexec/metacodes/metacodes-lean-kernel", found)
        self.assertIn("missing Lean governance kernel asset licenses/lean4-LICENSE", found)

    def test_a_missing_runner_archive_is_refused(self) -> None:
        for path in self.dist.glob("agentcore-runner-*"):
            path.unlink()
        self.assertEqual(self.findings(), f"this release has no runner archive for {TARGET}")

    def test_a_second_runner_archive_for_one_target_is_refused(self) -> None:
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        (self.dist / "again").mkdir()
        shutil.copyfile(archive, self.dist / "again" / archive.name)
        self.assertEqual(self.findings(), f"this release has 2 runner archives for {TARGET}")

    def test_a_runner_archive_for_no_agentcore_archive_is_refused(self) -> None:
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        archive.rename(self.dist / "agentcore-runner-0.13.0-aarch64-macos.tar.gz")
        found = self.findings()
        self.assertIn("no AgentCore archive in this release for target aarch64-macos", found)
        self.assertIn(f"no runner archive for {TARGET}", found)

    def test_a_runner_archive_with_another_name_is_refused(self) -> None:
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        archive.rename(self.dist / f"agentcore-runner-0.12.0-{TARGET}.tar.gz")
        self.assertIn("is not a runner archive of AgentCore 0.13.0", self.findings())
        next(self.dist.glob("agentcore-runner-*.tar.gz")).rename(self.dist / f"agentcore-runner-0.13.0-{TARGET}.zip")
        self.assertIn(f"a runner archive for {TARGET} is a .tar.gz", self.findings())

    def test_a_runner_manifest_that_disagrees_is_refused(self) -> None:
        cases = (
            (lambda m: m.update(schema="other/v1"), "schema is 'other/v1'"),
            (lambda m: m.update(version="0.13.1"), "version is '0.13.1'"),
            (lambda m: m["agentcore"].update(version="0.13.1"), "AgentCore version is '0.13.1'"),
            (lambda m: m.update(target="x86_64-linux-gnu"), "target is 'x86_64-linux-gnu'"),
            (lambda m: m["source"].update(commit="f" * 40), f"source commit is '{'f' * 40}'"),
            (lambda m: m["source"].update(dirty=True), "source dirty state is True"),
            (lambda m: m["agentcore"].update(abi_revision=25), "ABI revision is 25"),
            (lambda m: m["agentcore"].update(manifest_sha256="0" * 64), f"AgentCore manifest SHA-256 is '{'0' * 64}'"),
            (lambda m: m["build"].update(optimize="ReleaseSmall"), "holds a ReleaseSmall runner, not a ReleaseSafe one"),
            (lambda m: m["files"].pop(), "runner-manifest.json lists"),
            (lambda m: m["files"][0].update(sha256="0" * 64), "is not the file runner-manifest.json pins"),
            (lambda m: m.pop("agentcore"), "invalid runner-manifest.json"),
        )
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        original = archive.read_bytes()
        for change, message in cases:
            with self.subTest(message):
                archive.write_bytes(original)
                self.rewrite_runner(change)
                self.assertIn(message, self.findings())
        archive.write_bytes(original)
        self.assertEqual(self.findings(), "")

    def test_a_runner_of_another_build_of_the_same_commit_is_refused(self) -> None:
        kept = {path.name: path.read_bytes() for path in self.dist.glob("agentcore-runner-*")}
        self.replace_sdk(overrides={"bin/rg": "another build"})
        for name, data in kept.items():
            (self.dist / name).write_bytes(data)
        self.assertIn("AgentCore manifest SHA-256 is", self.findings())

    def test_a_runner_archive_with_other_members_is_refused(self) -> None:
        coordinate = f"agentcore-runner-0.13.0-{TARGET}"
        cases = (
            (lambda held: held.update({f"{coordinate}/manifest.json": b"{}"}), "unexpected member manifest.json"),
            (lambda held: held.update({"elsewhere/x": b"x"}), "'elsewhere/x' is outside"),
            (lambda held: held.update({f"{coordinate}/../x": b"x"}), "non-canonical member path"),
            (lambda held: held.pop(f"{coordinate}/bin/metacodes-runner"), "missing member bin/metacodes-runner"),
            (lambda held: held.pop(f"{coordinate}/runner-manifest.json"), "has no runner-manifest.json"),
        )
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        original = archive.read_bytes()
        for change, message in cases:
            with self.subTest(message):
                archive.write_bytes(original)
                self.rewrite_runner(members=change)
                self.assertIn(message, self.findings())

    def test_a_runner_archive_whose_runner_is_not_executable_is_refused(self) -> None:
        archive, = self.dist.glob("agentcore-runner-*.tar.gz")
        self.rewrite_runner()
        self.assertEqual(self.findings(), "")
        clear_executable_bits(archive)
        self.assertEqual(self.findings(), f"{archive.name}: bin/metacodes-runner is not executable")

    def test_a_runner_archive_is_held_to_the_tag_and_the_ledger_on_its_own(self) -> None:
        entry = contract.load_ledger(self.root).by_version("0.13.0")
        for commit, dirty, revision, message in (
            (self.head, False, 26, None),
            ("f" * 40, False, 26, f"was built from {'f' * 40}, but AgentCore 0.13.0 is built by agentcore-v0.13.0 at {self.head}"),
            (self.head, True, 26, "was built from a dirty tree"),
            (self.head, False, 25, "speaks ABI revision 25, but the ledger maps AgentCore 0.13.0 to revision 26"),
        ):
            with self.subTest(message):
                where = Path(tempfile.mkdtemp(dir=self._tmp.name))
                bundle = release_archive._sdk_fixture(where, "linux", TARGET, version="0.13.0", commit=commit, revision=revision)
                manifest_path = bundle / "manifest.json"
                manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
                manifest["source"]["dirty"] = dirty
                manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
                runner = release_archive._runner_fixture(where, bundle)
                members = [(runner / name, name) for name in ("runner-manifest.json", *release_archive.runner_files("linux"))]
                archive, _ = release_archive.write_immutable(where / "dist", f"agentcore-runner-0.13.0-{TARGET}", members, as_zip=False)
                target, findings = release._check_runner_archive(archive, entry, self.head, {TARGET: manifest_path.read_bytes()})
                self.assertEqual((target, findings), (TARGET, [] if message is None else [f"{archive.name} {message}"]))

    def test_a_missing_base_archive_is_refused(self) -> None:
        for path in self.dist.glob("metacodes_base-*"):
            path.unlink()
        self.assertIn("must carry exactly one metacodes_base-<version>.tar.gz archive, found 0", self.findings())

    def test_a_wrong_version_base_archive_is_refused(self) -> None:
        for path in self.dist.glob("metacodes_base-*"):
            path.unlink()
        release.package_base(self.root, self.dist, version="0.13.1")
        self.assertIn("expected metacodes_base-0.13.0.tar.gz for AgentCore 0.13.0", self.findings())

    def test_a_tampered_base_archive_member_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)
        members["metacodes_base-0.13.0/src/root.zig"] = b"pub const base_ok = false;\n"
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn("member src/root.zig does not match the tagged tree", self.findings())

    def test_a_base_archive_with_leaked_code_runtime_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)
        members["metacodes_base-0.13.0/src/code/runtime.zig"] = b"pub const leaked = true;\n"
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn("unexpected member src/code/runtime.zig", self.findings())

    def test_a_base_archive_with_escaping_path_dependency_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)
        members["metacodes_base-0.13.0/build.zig.zon"] = (self.root / "packages/base/build.zig.zon").read_bytes()
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        found = self.findings()
        self.assertIn("non-self-contained .path dependencies", found)
        self.assertIn("../../lib/highlight-zig", found)

    def test_a_base_archive_without_root_license_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)
        del members["metacodes_base-0.13.0/LICENSE"]
        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn("missing member LICENSE", self.findings())

    def test_a_base_archive_with_duplicate_tar_members_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)
        target = "metacodes_base-0.13.0/src/root.zig"
        with tarfile.open(archive, "w:gz") as out:
            bad = tarfile.TarInfo(target)
            bad_bytes = b"pub const base_ok = false;\n"
            bad.size = len(bad_bytes)
            out.addfile(bad, io.BytesIO(bad_bytes))
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn(f"duplicate member {target!r}", self.findings())

        with tarfile.open(archive, "w:gz") as out:
            dot_prefixed = tarfile.TarInfo(f"./{target}")
            dot_bytes = b"pub const base_ok = false;\n"
            dot_prefixed.size = len(dot_bytes)
            out.addfile(dot_prefixed, io.BytesIO(dot_bytes))
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn(f"duplicate member {target!r}", self.findings())

    def test_a_base_archive_with_unexpected_tar_member_type_is_refused(self) -> None:
        archive = next(self.dist.glob("metacodes_base-*.tar.gz"))
        members = release.read_archive(archive)

        def repack_with(extra: tarfile.TarInfo) -> None:
            with tarfile.open(archive, "w:gz") as out:
                for key, data in members.items():
                    info = tarfile.TarInfo(key)
                    info.size = len(data)
                    out.addfile(info, io.BytesIO(data))
                out.addfile(extra)

        sym = tarfile.TarInfo("metacodes_base-0.13.0/src/escape.zig")
        sym.type = tarfile.SYMTYPE
        sym.linkname = "../../etc/passwd"
        repack_with(sym)
        self.assertIn("unexpected tar member 'metacodes_base-0.13.0/src/escape.zig'", self.findings())

        lnk = tarfile.TarInfo("metacodes_base-0.13.0/src/hard.zig")
        lnk.type = tarfile.LNKTYPE
        lnk.linkname = "metacodes_base-0.13.0/src/root.zig"
        repack_with(lnk)
        self.assertIn("unexpected tar member 'metacodes_base-0.13.0/src/hard.zig'", self.findings())

        directory = tarfile.TarInfo("metacodes_base-0.13.0/src")
        directory.type = tarfile.DIRTYPE
        repack_with(directory)
        self.assertIn("unexpected tar member 'metacodes_base-0.13.0/src'", self.findings())

    def test_an_agentcore_archive_with_duplicate_member_or_symlink_is_refused(self) -> None:
        archive = next(self.dist.glob("metask-agentcore-*.tar.gz"))
        members = release.read_archive(archive)
        manifest_key = f"metask-agentcore-0.13.0-{TARGET}/manifest.json"
        with tarfile.open(archive, "w:gz") as out:
            bad = tarfile.TarInfo(manifest_key)
            bad.size = 2
            out.addfile(bad, io.BytesIO(b"{}"))
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn(f"duplicate member {manifest_key!r}", self.findings())

        with tarfile.open(archive, "w:gz") as out:
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
            sym = tarfile.TarInfo(f"metask-agentcore-0.13.0-{TARGET}/link")
            sym.type = tarfile.SYMTYPE
            sym.linkname = "manifest.json"
            out.addfile(sym)
        self.assertIn("unexpected tar member", self.findings())

    def test_an_archive_with_mismatched_kernel_provenance_is_refused(self) -> None:
        self.replace_sdk(overrides={
            "libexec/metacodes/metacodes-lean-kernel.provenance.json": json.dumps({"binary_sha256": "0" * 64}) + "\n",
        })
        found = self.findings()
        self.assertIn("metacodes-lean-kernel.provenance.json records binary_sha256=", found)

    def test_no_agentcore_archive_is_refused(self) -> None:
        for path in self.dist.glob("metask-agentcore-*"):
            path.unlink()
        found = self.findings()
        self.assertIn("has no AgentCore archive", found)
        self.assertIn("no AgentCore archive in this release for target riscv64-linux-gnu", found)

    def test_a_wheel_around_another_library_is_refused(self) -> None:
        wheel_fixture(self.dist, "0.13.0", b"another library")
        self.assertIn("not the one in the AgentCore archive", self.findings())

    def test_a_wheel_of_another_abi_is_refused(self) -> None:
        wheel_fixture(self.dist, "0.13.0", self.library, revision=25)
        self.assertIn("the binding speaks ABI revision", self.findings())

    def test_inconsistent_wheel_metadata_is_refused(self) -> None:
        wheel_fixture(self.dist, "0.13.0", self.library, metadata_version="0.12.0")
        self.assertIn("METADATA does not say", self.findings())
        wheel_fixture(self.dist, "0.13.0", self.library, init_version="0.12.0")
        self.assertIn("__version__ is not", self.findings())
        wheel_fixture(self.dist, "0.13.0", self.library, wheel_tag="other")
        self.assertIn("WHEEL does not carry", self.findings())

    def test_a_wheel_for_no_archive_is_refused(self) -> None:
        wheel_fixture(self.dist, "0.13.0", self.library, tag="win_amd64", wheel_tag="win_amd64")
        self.assertIn("no AgentCore archive in this release for platform tag win_amd64", self.findings())

    def test_a_missing_wheel_is_refused(self) -> None:
        next(self.dist.glob("*.whl")).unlink()
        self.assertIn(f"no Python wheel for {TAG}", self.findings())

    def test_a_node_package_that_disagrees_is_refused(self) -> None:
        node_fixture(self.dist, "0.13.0", self.library, declared="0.12.0")
        self.assertIn("package.json says 0.12.0", self.findings())
        node_fixture(self.dist, "0.13.0", self.library, revision=25)
        self.assertIn("the binding speaks ABI revision", self.findings())
        node_fixture(self.dist, "0.13.0", b"another library")
        self.assertIn("not the one in the AgentCore archive", self.findings())

    def test_a_missing_node_package_is_refused(self) -> None:
        next(self.dist.glob("metacodes-node-*")).unlink()
        self.assertIn(f"no Node package for {TARGET}", self.findings())

    def test_a_main_project_unit_is_refused(self) -> None:
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        unit = release_archive._cli_fixture(where, "linux", TARGET, "0.10.0", "stable")
        release_archive.write_archive(unit, self.dist, "cli", release_archive.GitFacts(head_tag="0.10.0"))
        self.assertIn("is not an AgentCore deliverable", self.findings())

    def test_a_tree_that_left_the_entry_is_refused(self) -> None:
        (self.root / "src" / "lib.zig").write_text("// changed\n", encoding="utf-8")
        self.assertIn("inputs differ", self.findings())
        (self.root / "src" / "lib.zig").write_text("pub const x = 1;\n", encoding="utf-8")
        contract.set_sdk_version(self.root, "0.13.1")
        self.assertIn(contract.SDK_VERSION, self.findings())

    def published(self, entries: dict) -> Path:
        path = Path(self._tmp.name) / "metacodes-0.9.0-SHA256SUMS"
        path.write_text("".join(f"{digest}  {name}\n" for name, digest in entries.items()), encoding="ascii")
        return path

    def test_a_conflict_with_a_published_artifact_is_refused(self) -> None:
        archive = next(self.dist.glob("metask-agentcore-*.tar.gz"))
        same = self.published({archive.name: release_archive.sha256_file(archive)})
        self.assertEqual(self.findings([same]), "")
        other = self.published({archive.name: "0" * 64})
        self.assertIn("never replaced", self.findings([other]))
        wheel = next(self.dist.glob("*.whl"))
        self.assertIn(wheel.name, self.findings([self.published({wheel.name: "0" * 64})]))

    def test_published_history_that_already_conflicts_stops_the_release(self) -> None:
        one = self.published({"x.tar.gz": "0" * 64})
        two = Path(self._tmp.name) / "metacodes-0.9.1-SHA256SUMS"
        two.write_text(f"{'1' * 64}  x.tar.gz\n", encoding="ascii")
        with self.assertRaisesRegex(common.CutError, "already differs"):
            self.findings([one, two])

    def test_malformed_sums_are_refused(self) -> None:
        for text in ("garbage\n", f"{'0' * 63}  x\n", f"{'0' * 64}  x\n{'1' * 64}  x\n"):
            with self.subTest(text), self.assertRaisesRegex(common.CutError, "malformed"):
                release.parse_sums(text)


class MainDoorTest(Tree):
    def setUp(self) -> None:
        super().setUp()
        rc.apply_version(self.root, "0.10.0")
        self.commit("release: 0.10.0")
        git(self.root, "tag", "0.10.0")
        self.dist = Path(self._tmp.name) / "dist"
        self.dist.mkdir()
        self.make_unit()

    def make_unit(self, revision: int = 26, include_lean: bool = True) -> None:
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        bundle = release_archive._cli_fixture(where, "linux", TARGET, "0.10.0", "stable")
        manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
        manifest["contract"] = {"binary_abi_revision": revision}
        (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        release_archive.write_archive(bundle, self.dist, "cli", release_archive.GitFacts(head_tag="0.10.0"))
        if include_lean:
            self.make_lean_archive()

    def make_lean_archive(self, version: str = "0.10.0", target: str = TARGET, target_os: str = "linux") -> None:
        lean_prefix = Path(tempfile.mkdtemp(dir=self._tmp.name))
        suffix = ".exe" if target_os == "windows" else ""
        bin_path = lean_prefix / "libexec" / "metacodes" / f"metacodes-lean-kernel{suffix}"
        bin_path.parent.mkdir(parents=True, exist_ok=True)
        binary = b"lean-kernel-fixture"
        bin_path.write_bytes(binary)
        bin_sha = hashlib.sha256(binary).hexdigest()
        prov_bytes = json.dumps({"binary_sha256": bin_sha, "binary_bytes": len(binary)}).encode("utf-8")
        prov_path = bin_path.with_name(bin_path.name + ".provenance.json")
        prov_path.write_bytes(prov_bytes)
        receipt_bytes = json.dumps({
            "binary_sha256": bin_sha,
            "artifact_manifest_sha256": hashlib.sha256(prov_bytes).hexdigest(),
        }).encode("utf-8")
        bin_path.with_name(bin_path.name + ".build-receipt.json").write_bytes(receipt_bytes)
        release_archive.write_lean_kernel_archive(lean_prefix, self.dist, version, target, target_os, Path(__file__).resolve().parents[2])

    def findings(self, version: str = "0.10.0", published=()) -> str:
        return "\n".join(release.verify_main_dist(self.root, self.dist, version, published))

    def test_a_release_of_units_passes(self) -> None:
        self.assertEqual(self.findings(), "")

    def test_missing_lean_archive_is_refused(self) -> None:
        for path in self.dist.glob("metacodes-lean-kernel-0.10.0-*"):
            path.unlink()
        self.assertIn("missing Lean kernel archive", self.findings())

    def test_lean_archive_tar_xz_mismatch_and_bad_sidecar_are_refused(self) -> None:
        xz = self.dist / f"metacodes-lean-kernel-0.10.0-{TARGET}.tar.xz"
        gz = self.dist / f"metacodes-lean-kernel-0.10.0-{TARGET}.tar.gz"
        with tarfile.open(gz, "r:gz") as source, tarfile.open(xz, "w:xz") as rewritten:
            for member in source.getmembers():
                data = source.extractfile(member).read() if member.isfile() else None
                if data is not None and member.name.endswith("metacodes-lean-kernel"):
                    data += b"tampered"
                    member.size = len(data)
                rewritten.addfile(member, io.BytesIO(data) if data is not None else None)
        found = self.findings()
        self.assertIn(f"{xz.name} does not hold the files of {gz.name}", found)
        self.assertIn("lean archive provenance mismatch", found)

    def test_extra_lean_archive_without_matching_unit_is_refused(self) -> None:
        self.make_lean_archive("0.10.0", "aarch64-linux-gnu", "linux")
        self.assertIn("unexpected Lean kernel archive with no matching CLI unit: metacodes-lean-kernel-0.10.0-aarch64-linux-gnu.tar.gz", self.findings())

    def test_lean_archive_does_not_require_manifest_json(self) -> None:
        xz = self.dist / f"metacodes-lean-kernel-0.10.0-{TARGET}.tar.xz"
        members = release.read_archive(xz)
        self.assertFalse(any(name.endswith("/manifest.json") for name in members))
        self.assertEqual(self.findings(), "")

    def test_a_development_version_is_refused(self) -> None:
        self.assertIn("not a final", self.findings("0.10.0-dev"))

    def test_a_unit_of_another_abi_is_refused(self) -> None:
        for path in self.dist.glob("metacodes-0.10.0-*"):
            path.unlink()
        self.make_unit(revision=25, include_lean=False)
        self.assertIn("states ABI revision 25", self.findings())

    def test_a_tar_xz_holds_the_files_of_the_tar_gz_beside_it(self) -> None:
        xz = self.dist / f"metacodes-0.10.0-{TARGET}.tar.xz"
        gz = self.dist / f"metacodes-0.10.0-{TARGET}.tar.gz"
        self.assertTrue(xz.is_file() and gz.is_file())
        with tarfile.open(gz, "r:gz") as source, tarfile.open(xz, "w:xz") as rewritten:
            for member in source.getmembers():
                data = source.extractfile(member).read() if member.isfile() else None
                if data is not None and member.name.endswith("/bin/metacodes"):
                    data += b"changed"
                    member.size = len(data)
                rewritten.addfile(member, io.BytesIO(data) if data is not None else None)
        self.assertIn(f"{xz.name} does not hold the files of {gz.name}", self.findings())
        gz.unlink()
        self.assertIn(f"{xz.name} has no {gz.name} beside it", self.findings())

    def test_a_tar_xz_of_another_abi_is_refused(self) -> None:
        xz = self.dist / f"metacodes-0.10.0-{TARGET}.tar.xz"
        coordinate = f"metacodes-0.10.0-{TARGET}"
        manifest = json.dumps({"contract": {"binary_abi_revision": 25}}).encode("utf-8")
        with tarfile.open(xz, "w:xz") as rewritten:
            info = tarfile.TarInfo(f"{coordinate}/manifest.json")
            info.size = len(manifest)
            rewritten.addfile(info, io.BytesIO(manifest))
        self.assertIn(f"{xz.name} states ABI revision 25", self.findings())

    def test_no_unit_is_refused(self) -> None:
        for path in self.dist.glob("metacodes-0.10.0-*"):
            path.unlink()
        self.assertIn("has no metacodes 0.10.0 unit", self.findings())

    def test_agentcore_deliverables_are_refused(self) -> None:
        where = Path(tempfile.mkdtemp(dir=self._tmp.name))
        version = f"0.13.0-dev+{git(self.root, 'rev-parse', 'HEAD')[:12]}"
        bundle = release_archive._sdk_fixture(where, "linux", TARGET, version=version, commit=git(self.root, "rev-parse", "HEAD"), architecture="riscv64")
        release_archive.write_archive(bundle, self.dist, "agentcore", release_archive.GitFacts(head_tag="0.10.0"))
        wheel_fixture(self.dist, "0.13.0", b"library")
        node_fixture(self.dist, "0.13.0", b"library")
        release.package_base(self.root, self.dist, version="0.13.0")
        found = self.findings()
        self.assertEqual(found.count("AgentCore is released under its own tag"), 4)

    def test_another_versions_file_is_refused(self) -> None:
        (self.dist / "metacodes-0.9.0-x.tar.gz").write_bytes(b"x")
        self.assertIn("is not a metacodes 0.10.0 deliverable", self.findings())

    def test_a_conflict_with_a_published_artifact_is_refused(self) -> None:
        unit = next(self.dist.glob("metacodes-0.10.0-*.tar.gz"))
        published = Path(self._tmp.name) / "metacodes-0.9.0-SHA256SUMS"
        published.write_text(f"{'0' * 64}  {unit.name}\n", encoding="ascii")
        self.assertIn("never replaced", self.findings(published=[published]))

    def test_a_unit_with_duplicate_tar_members_is_refused(self) -> None:
        unit = next(self.dist.glob("metacodes-0.10.0-*.tar.gz"))
        members = release.read_archive(unit)
        manifest_key = f"metacodes-0.10.0-{TARGET}/manifest.json"
        with tarfile.open(unit, "w:gz") as out:
            bad = tarfile.TarInfo(manifest_key)
            bad.size = 2
            out.addfile(bad, io.BytesIO(b"{}"))
            for key, data in members.items():
                info = tarfile.TarInfo(key)
                info.size = len(data)
                out.addfile(info, io.BytesIO(data))
        self.assertIn(f"duplicate member {manifest_key!r}", self.findings())


class PublishedSumsTest(unittest.TestCase):
    def test_drafts_this_release_and_early_releases_are_skipped(self) -> None:
        listing = [
            {"tagName": "0.10.0", "isDraft": True},
            {"tagName": "0.9.0", "isDraft": False},
            {"tagName": "0.8.0", "isDraft": True},
            {"tagName": "0.1.0", "isDraft": False},
        ]
        assets = {"0.9.0": ["metacodes-0.9.0-SHA256SUMS", "x"], "0.1.0": ["other"]}

        def query(argv):
            return listing if argv[1] == "list" else {"assets": [{"name": name} for name in assets[argv[2]]]}

        downloaded = []
        with tempfile.TemporaryDirectory() as out:
            fetched = release.fetch_published_sums(Path(out), "0.10.0", query, lambda tag, name, _: downloaded.append((tag, name)))
        self.assertEqual(downloaded, [("0.9.0", "metacodes-0.9.0-SHA256SUMS")])
        self.assertEqual([path.name for path in fetched], ["metacodes-0.9.0-SHA256SUMS"])


class ChannelTest(Tree):
    def test_collecting_the_facts_reads_the_ledger_and_the_tag(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        head = self.commit("release(agentcore): 0.13.0")
        git(self.root, "tag", "agentcore-v0.13.0")
        facts = release_archive.collect_git_facts(self.root, "0.13.0")
        self.assertEqual((facts.head_tag, facts.head_commit, facts.agentcore_tag), ("agentcore-v0.13.0", head, "agentcore-v0.13.0"))
        self.assertIsNone(release_archive.collect_git_facts(self.root, "0.99.0").agentcore_tag)


class NotesTest(Tree):
    def setUp(self) -> None:
        super().setUp()
        (self.root / common.CHANGELOG).write_text("# Changelog\n\n## Unreleased\n\n## 0.10.0 — 2026-11-01\n\n### Fixed\n\n- main fix.\n\n## 0.10.1 — 2026-11-02\n\n### Fixed\n\n- main fix 2.\n", encoding="utf-8")

    def test_agentcore_notes_name_version_abi_changes_and_migration(self) -> None:
        common.write(self.root, f"{contract.SDK_FRAGMENTS_DIR}/2.migration.md", "- do this.\n")
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        notes = release_notes.release_notes(self.root, "agentcore-v0.13.0")
        self.assertTrue(notes.startswith("## AgentCore 0.13.0\n"))
        self.assertIn("the C ABI library, binary ABI v1 revision 26", notes)
        self.assertIn("`metacodes_base-0.13.0.tar.gz`", notes)
        self.assertIn("`metacodes` 0.13.0 on Python and `@metask-labs/agentcore` 0.13.0 on npm.", notes)
        self.assertIn("#### Added", notes)
        self.assertIn("- a Host-visible feature.", notes)
        self.assertIn("#### Migration", notes)
        self.assertIn("- do this.", notes)
        self.assertNotIn("main fix", notes)

    def test_no_migration_says_so(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.assertIn("- No migration steps.", release_notes.release_notes(self.root, "agentcore-v0.13.0"))

    def test_main_notes_are_the_main_section_alone(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        notes = release_notes.release_notes(self.root, "0.10.0")
        self.assertTrue(notes.startswith("## 0.10.0 — 2026-11-01\n"))
        self.assertIn("- main fix.", notes)
        self.assertNotIn("AgentCore", notes)

    def test_an_agentcore_version_the_ledger_lacks_has_no_notes(self) -> None:
        with self.assertRaisesRegex(common.CutError, "has no AgentCore 0.13.0"):
            release_notes.release_notes(self.root, "agentcore-v0.13.0")

    def test_long_agentcore_notes_fit_a_release(self) -> None:
        long = "".join(f"- entry {i} {'x' * 200}\n" for i in range(2000))
        common.write(self.root, SDK_FRAGMENT, long)
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        notes = release_notes.release_notes(self.root, "agentcore-v0.13.0")
        self.assertLessEqual(len(notes.encode("utf-8")), release_notes.RELEASE_BODY_LIMIT)
        self.assertIn("do not fit here", notes)


class CutCommandTest(Tree):
    """release_cut.cmd_cut on a repository, with the network stopped at the edge."""

    def setUp(self) -> None:
        super().setUp()
        common.write(self.root, common.CHANGELOG, "# Changelog\n\n## Unreleased\n")
        (self.root / rc.FRAGMENTS_DIR).mkdir(exist_ok=True)
        common.write(self.root, f"{rc.FRAGMENTS_DIR}/1.added.md", "- main feature.\n")
        (self.root / rc.PROTOCOL).parent.mkdir(parents=True)
        common.write(self.root, rc.PROTOCOL, "{}\n")
        self.commit("feat: a feature")
        git(self.root, "tag", "0.9.0", "HEAD~1")
        self.opened = {}
        for name, value in (
            ("require_clean_main", None),
            ("repin_fingerprint", None),
        ):
            patcher = mock.patch.object(rc, name, return_value=value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(rc, "open_pr", side_effect=lambda root, branch, title, body, label, dry_run, removed_fragments=(): self.opened.update(branch=branch, title=title, body=body, label=label, removed_fragments=list(removed_fragments)))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_the_main_cut_leaves_agentcore_alone(self) -> None:
        self.assertEqual(rc.cmd_cut(self.root, "auto", False, False), 0)
        self.assertEqual(rc.current_versions(self.root)[0], "0.10.0")
        self.assertEqual(contract.sdk_version(self.root), "0.13.0-dev")
        self.assertEqual(contract.load_ledger(self.root), contract.Ledger())
        self.assertEqual((self.opened["branch"], self.opened["title"]), ("release/0.10.0", "release: 0.10.0"))
        self.assertNotIn("AgentCore", self.opened["body"])
        self.assertEqual(release.state_findings(self.root, []), [])

    def test_the_agentcore_cut_finalizes_it_alone(self) -> None:
        self.assertEqual(rc.cmd_cut_agentcore(self.root, "auto", False, False), 0)
        self.assertEqual(contract.sdk_version(self.root), "0.13.0")
        self.assertEqual(rc.current_versions(self.root)[0], "0.10.0-dev")
        self.assertEqual(contract.load_ledger(self.root).latest.tag, "agentcore-v0.13.0")
        self.assertEqual(
            (self.opened["branch"], self.opened["title"], self.opened["label"]),
            ("release/agentcore-0.13.0", "release(agentcore): 0.13.0", "release"),
        )
        self.assertIn("AgentCore **0.13.0**", self.opened["body"])
        self.assertIn("`agentcore-v0.13.0`", self.opened["body"])
        self.assertIn("- a Host-visible feature.", self.opened["body"])
        self.assertEqual(release.state_findings(self.root, []), [])

    def test_a_dry_run_writes_nothing(self) -> None:
        self.assertEqual(rc.cmd_cut(self.root, "auto", False, True), 0)
        self.assertEqual(rc.cmd_cut_agentcore(self.root, "auto", False, True), 0)
        self.assertEqual(rc.current_versions(self.root)[0], "0.10.0-dev")
        self.assertEqual(contract.sdk_version(self.root), "0.13.0-dev")
        self.assertEqual(self.opened, {})

    def test_an_unchanged_agentcore_has_nothing_to_cut(self) -> None:
        rc.cmd_cut_agentcore(self.root, "auto", False, False)
        self.commit("release(agentcore): 0.13.0")
        git(self.root, "tag", "agentcore-v0.13.0")
        release.apply_reopen(self.root, "0.13.1-dev")
        common.write(self.root, "doc/note.md", "a main-project change\n")
        self.commit("fix: main only")
        with self.assertRaisesRegex(common.CutError, "nothing to release"):
            rc.cmd_cut_agentcore(self.root, "auto", False, False)
        self.assertEqual(rc.cmd_cut(self.root, "auto", False, False), 0)
        self.assertEqual(contract.sdk_version(self.root), "0.13.1-dev")


class OpenPrFilesTest(unittest.TestCase):
    def test_the_generated_files_are_committed(self) -> None:
        commands = []

        def run(argv, cwd, check=True):
            commands.append(list(argv))
            return ""

        with mock.patch.object(rc, "open_release_prs", return_value=[]), mock.patch.object(rc, "branch_was_merged", return_value=False), mock.patch.object(rc, "run", side_effect=run):
            rc.open_pr(ROOT, "release/9.9.9", "release: 9.9.9", "body", "release", dry_run=False)
        added = next(argv for argv in commands if argv[:2] == ["git", "add"])
        for rel in contract.GENERATED:
            self.assertIn(rel, added)


class SumsTest(unittest.TestCase):
    def test_language_packages_need_sidecars_and_enter_the_sums(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            for name in ("metacodes-0.13.0-py3-none-x.whl", "metacodes-node-0.13.0-t.tgz", "metacodes_base-0.13.0.tar.gz"):
                (dist / name).write_bytes(b"x")
            with self.assertRaisesRegex(ValueError, "without a .sha256"):
                release_sums.write_sums(dist, "0.10.0", Path(tmp) / "out")
            for path in list(dist.iterdir()):
                release.write_sidecar(path)
            target = release_sums.write_sums(dist, "0.10.0", Path(tmp) / "out")
            self.assertEqual(
                sorted(release.parse_sums(target.read_text(encoding="ascii"))),
                ["metacodes-0.13.0-py3-none-x.whl", "metacodes-node-0.13.0-t.tgz", "metacodes_base-0.13.0.tar.gz"],
            )


RUNNER_STAND_IN = """#!{python}
import json, pathlib, sys
me = pathlib.Path(__file__).resolve()
prefix = me.parent.parent
with open({log!r}, "a", encoding="utf-8") as log:
    log.write({label!r} + " " + sys.argv[1] + chr(10))
if sys.argv[1:] == ["--version", "--json"]:
    print(json.dumps({identity!r}))
    sys.exit(0)
def check(name, path):
    found = prefix / path
    return dict(name=name, resolved_path=str(found) if found.is_file() else None, expected_sha256="a" * 64,
                source="adjacent", match={match!r} if name == "tinykg" else True, provenance=True)
print(json.dumps(dict(checks=[
    check("ripgrep", "bin/rg"),
    check("tinykg", "vendor/tinykg/tinykg"),
    check("tinykgd", "vendor/tinykg/tinykgd"),
    check("formal_kernel", "libexec/metacodes/metacodes-lean-kernel"),
    check("project_kernel", "libexec/metacodes/metacodes-lean-kernel"),
])))
"""


@unittest.skipIf(os.name == "nt", "the stand-in runners are scripts")
class RunnerCheckTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        self.log = self.root / "ran.log"
        self.bundle = release_archive._sdk_fixture(self.root, "linux", TARGET, version="0.13.0", overrides={
            "bin/metacodes-runner": self.stand_in("bundled", optimize="ReleaseSmall"),
            "bin/rg": "ripgrep", "vendor/tinykg/tinykg": "client", "vendor/tinykg/tinykgd": "daemon",
        })
        (self.bundle / "bin" / "metacodes-runner").chmod(0o755)

    def stand_in(self, label: str, match: bool = True, optimize: str = "ReleaseSafe", **identity) -> str:
        document = {"commit": release_archive.COMMIT, "dirty": False, "optimize": optimize, "contract": {"binary_abi_revision": 26}}
        document.update(identity)
        return RUNNER_STAND_IN.format(python=sys.executable, log=str(self.log), label=label, identity=document, match=match)

    def runner(self, bundle=None, **stand_in) -> Path:
        where = Path(tempfile.mkdtemp(dir=self.root))
        return release_archive._runner_fixture(where, bundle or self.bundle, executable=self.stand_in("separate", **stand_in).encode())

    def check(self, runner: Path, bundle=None) -> list:
        return release.check_runner(bundle or self.bundle, runner, Path(tempfile.mkdtemp(dir=self.root)))

    def ran(self) -> list:
        lines = self.log.read_text(encoding="utf-8").splitlines() if self.log.exists() else []
        self.log.unlink(missing_ok=True)
        return lines

    def test_the_separate_runner_is_the_one_checked(self) -> None:
        before = {path: path.read_bytes() for path in self.bundle.rglob("*") if path.is_file()}
        self.assertEqual(release.verify_install_prefix.run_doctor(self.bundle, release=True, executable="metacodes-runner"), [])
        self.assertEqual(self.ran(), ["bundled doctor"])
        runner = self.runner()
        self.assertEqual(self.check(runner), [])
        self.assertEqual(self.ran(), ["separate --version", "separate doctor"])
        archive, _ = release_archive.write_runner_archive(
            runner, self.bundle, self.root / "dist",
            release_archive.GitFacts(head_tag="agentcore-v0.13.0", head_commit=release_archive.COMMIT, agentcore_tag="agentcore-v0.13.0"),
        )
        self.assertEqual(self.check(archive), [])
        self.assertEqual(self.ran(), ["separate --version", "separate doctor"])
        self.assertEqual({path: path.read_bytes() for path in self.bundle.rglob("*") if path.is_file()}, before)

    def test_a_runner_archive_whose_runner_is_not_executable_never_runs(self) -> None:
        archive, _ = release_archive.write_runner_archive(
            self.runner(), self.bundle, self.root / "dist",
            release_archive.GitFacts(head_tag="agentcore-v0.13.0", head_commit=release_archive.COMMIT, agentcore_tag="agentcore-v0.13.0"),
        )
        clear_executable_bits(archive)
        self.assertEqual(self.check(archive), [f"{archive.name}: bin/metacodes-runner is not executable"])
        self.assertEqual(self.ran(), [])

    def test_a_windows_runner_archive_needs_no_executable_bit(self) -> None:
        where = Path(tempfile.mkdtemp(dir=self.root))
        bundle = release_archive._sdk_fixture(where, "windows", "x86_64-windows-msvc")
        archive, _ = release_archive.write_runner_archive(release_archive._runner_fixture(where, bundle), bundle, where / "dist", None)
        self.assertEqual(release.executable_members(archive), set())
        self.assertEqual(release.runner_mode_findings(archive, "windows"), [])

    def test_a_runner_doctor_refuses_is_reported_although_the_bundled_one_passes(self) -> None:
        self.assertEqual(self.check(self.runner(match=False)), ["doctor: tinykg match is False, expected true"])

    def test_the_bundled_runner_is_gone_before_the_separate_one_is_installed(self) -> None:
        installed = self.root / "installed"
        with self.assertRaises(FileNotFoundError):
            release.install_runner(self.bundle, {"licenses/metacodes-LICENSE": b"license"}, installed)
        self.assertFalse((installed / "bin" / "metacodes-runner").exists())
        self.assertTrue((self.bundle / "bin" / "metacodes-runner").is_file())

    def test_a_bundle_without_a_runner_is_checked_the_same_way(self) -> None:
        where = Path(tempfile.mkdtemp(dir=self.root))
        bundle = release_archive._sdk_fixture(where, "linux", TARGET, version="0.13.0", overrides={
            "bin/rg": "ripgrep", "vendor/tinykg/tinykg": "client", "vendor/tinykg/tinykgd": "daemon",
        })
        self.assertEqual(self.check(self.runner(bundle), bundle), [])
        self.assertEqual(self.ran(), ["separate --version", "separate doctor"])

    def test_a_runner_that_reports_another_build_is_refused(self) -> None:
        for changed, message in (
            ({"optimize": "ReleaseSmall"}, "optimize mode 'ReleaseSmall', its manifest says 'ReleaseSafe'"),
            ({"commit": "f" * 40}, f"source commit '{'f' * 40}'"),
            ({"dirty": True}, "source dirty state True"),
            ({"contract": {"binary_abi_revision": 25}}, "ABI revision 25, its manifest says 26"),
        ):
            with self.subTest(message):
                finding, = self.check(self.runner(**changed))
                self.assertIn(message, finding)
        with self.assertRaisesRegex(common.CutError, "printed no build identity"):
            self.check(self.runner(contract={}))

    def test_a_runner_for_another_bundle_never_runs(self) -> None:
        runner = self.runner()
        (runner / "bin" / "metacodes-runner").write_bytes(b"replaced")
        self.assertIn("is not the file runner-manifest.json pins", "\n".join(self.check(runner)))
        where = Path(tempfile.mkdtemp(dir=self.root))
        other = release_archive._sdk_fixture(where, "linux", TARGET, version="0.13.0")
        self.assertIn("AgentCore manifest SHA-256 is", "\n".join(self.check(self.runner(), other)))
        self.assertEqual(self.ran(), [])

    def test_the_command_exits_nonzero_on_a_finding(self) -> None:
        argv = [sys.executable, str(ROOT / "scripts" / "agentcore_release.py"), "check-runner", "--bundle", str(self.bundle), "--runner"]
        passed = subprocess.run([*argv, str(self.runner())], capture_output=True, text=True)
        self.assertEqual((passed.returncode, passed.stderr), (0, ""))
        refused = subprocess.run([*argv, str(self.runner(match=False))], capture_output=True, text=True)
        self.assertEqual(refused.returncode, 1)
        self.assertIn("doctor: tinykg match is False", refused.stderr)


WINDOWS_PYTHON_STAND_IN = """#!{python}
import pathlib, sys, zipfile
if sys.argv[1:4] == ["-m", "zipfile", "-e"]:
    zipfile.ZipFile(sys.argv[4]).extractall(sys.argv[5])
    for path in pathlib.Path(sys.argv[5]).rglob("*.exe"):
        path.chmod(0o755)
elif sys.argv[1] == "scripts/agentcore_release.py":
    with open({log!r}, "a", encoding="utf-8") as log:
        print(sys.argv[2], sys.argv[4], sys.argv[6], sep=chr(10), file=log)
    sys.exit(1)
"""


class RunnerCheckWiringTest(unittest.TestCase):
    def test_the_gate_and_the_consumer_step_run_both_runner_checks(self) -> None:
        build = (ROOT / "build" / "agentcore.zig").read_text(encoding="utf-8")
        for step in ("agentcore_consumer_step", "agentcore_gate_step"):
            for command in ("runner_doctor_cmd", "separate_runner_check_cmd"):
                with self.subTest(step=step, command=command):
                    self.assertEqual(build.count(f"        if ({command}) |cmd| {step}.dependOn(&cmd.step);\n"), 1)
        self.assertEqual(build.count("        agentcore_gate_step.dependOn(separate_runner_step);\n"), 1)
        self.assertIn('"check-runner",\n            "--bundle",\n            agentcore_install_root,\n            "--runner",\n            separate_runner_root,\n', build)

    @unittest.skipIf(os.name == "nt", "the stand-in tools are scripts")
    def test_the_windows_arm64_script_checks_both_runners_and_stops_at_the_first_failure(self) -> None:
        for bundled_exit, expected in ((0, ["bundled doctor --strict", "check-runner"]), (3, ["bundled doctor --strict"])):
            with self.subTest(bundled_exit=bundled_exit), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp).resolve()
                tools, dist, log = root / "tools", root / "dist", root / "ran.log"
                tools.mkdir()
                dist.mkdir()
                (tools / "cygpath").write_text('#!/bin/sh\necho "$2"\n', encoding="utf-8")
                (tools / "python").write_text(WINDOWS_PYTHON_STAND_IN.format(python=sys.executable, log=str(log)), encoding="utf-8")
                for tool in tools.iterdir():
                    tool.chmod(0o755)
                bundle = "metask-agentcore-0.13.0-aarch64-windows-msvc"
                with zipfile.ZipFile(dist / f"{bundle}.zip", "w") as archive:
                    archive.writestr(f"{bundle}/bin/metacodes-runner.exe", f'#!/bin/sh\necho "bundled $*" >> "{log}"\nexit {bundled_exit}\n')
                addon = dist / "agentcore-runner-0.13.0-aarch64-windows-msvc.zip"
                addon.write_bytes(b"runner archive")
                completed = subprocess.run(
                    ["bash", str(ROOT / "scripts" / "ci_windows_sdk_archives.sh"), str(dist)],
                    env={"PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "RUNNER_TEMP": str(root / "temp")},
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(completed.returncode, 0)
                ran = log.read_text(encoding="utf-8").splitlines()
                self.assertEqual(ran[:2], expected, completed.stderr)
                if bundled_exit == 0:
                    self.assertEqual([Path(path) for path in ran[2:]], [root / "temp" / "sdk-archives" / "sdk" / bundle, addon])


class RehearseTest(Tree):
    def run_rehearse(self, zig_calls: list[list[str]] | None = None) -> str:
        work = Path(self._tmp.name) / "work"
        work.mkdir(exist_ok=True)
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if argv and argv[0] == "zig":
                if zig_calls is not None:
                    zig_calls.append(list(argv))
                return subprocess.CompletedProcess(argv, 0)
            return real_run(argv, *args, **kwargs)

        fake_pins = [f"-Dlean-kernel-sha256={'a' * 64}"]
        with (
            mock.patch.object(release.subprocess, "run", side_effect=fake_run),
            mock.patch.object(release.kernel_pins, "pins", return_value=fake_pins),
            mock.patch.object(release, "package_languages", return_value=[]),
            mock.patch.object(release, "verify_dist", return_value=[]),
            mock.patch.object(release, "assets_in", return_value=[Path("a"), Path("b")]),
        ):
            return release.rehearse(self.root, TARGET, work)

    def test_rehearse_stages_lean_kernels_and_pins_agentcore_archive(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("fix: internal change")
        calls: list[list[str]] = []
        outcome = self.run_rehearse(zig_calls=calls)
        self.assertIn("rehearsed a formal AgentCore 0.13.1", outcome)
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0][:4], ["zig", "build", "kernels:stage", "-Dlean-kernels=on"])
        self.assertEqual(calls[1][:3], ["zig", "build", "agentcore:archive"])
        self.assertEqual(calls[1][3], "agentcore:runner-archive")
        self.assertIn(f"-Dlean-kernel-sha256={'a' * 64}", calls[1])

    def test_rehearsal_zig_env_resolves_relative_cache_dirs_outside_warm_cache(self) -> None:
        expected = str((self.root / ".zig-cache").resolve())
        with mock.patch.dict(os.environ, {
            "ZIG_LOCAL_CACHE_DIR": ".zig-cache",
            "ZIG_GLOBAL_CACHE_DIR": ".zig-cache",
            "WARM_CACHE": "false",
        }, clear=False):
            env = release._rehearsal_zig_env(self.root)
            self.assertEqual(env["ZIG_LOCAL_CACHE_DIR"], expected)
            self.assertEqual(env["ZIG_GLOBAL_CACHE_DIR"], expected)
        with mock.patch.dict(os.environ, {
            "ZIG_LOCAL_CACHE_DIR": ".zig-cache",
            "ZIG_GLOBAL_CACHE_DIR": ".zig-cache",
            "WARM_CACHE": "true",
        }, clear=False):
            env = release._rehearsal_zig_env(self.root)
            self.assertEqual(env["ZIG_LOCAL_CACHE_DIR"], ".zig-cache")
            self.assertEqual(env["ZIG_GLOBAL_CACHE_DIR"], ".zig-cache")
        abs_cache = str((Path(self._tmp.name) / "abs-cache").resolve())
        with mock.patch.dict(os.environ, {
            "ZIG_LOCAL_CACHE_DIR": abs_cache,
            "ZIG_GLOBAL_CACHE_DIR": abs_cache,
            "WARM_CACHE": "false",
        }, clear=False):
            env = release._rehearsal_zig_env(self.root)
            self.assertEqual(env["ZIG_LOCAL_CACHE_DIR"], abs_cache)
            self.assertEqual(env["ZIG_GLOBAL_CACHE_DIR"], abs_cache)
        clean_env = {k: v for k, v in os.environ.items() if k not in ("ZIG_LOCAL_CACHE_DIR", "ZIG_GLOBAL_CACHE_DIR", "WARM_CACHE")}
        with mock.patch.dict(os.environ, clean_env, clear=True):
            env_missing = release._rehearsal_zig_env(self.root)
            self.assertNotIn("ZIG_LOCAL_CACHE_DIR", env_missing)
            (self.root / ".zig-cache").mkdir(exist_ok=True)
            env_present = release._rehearsal_zig_env(self.root)
            self.assertEqual(env_present["ZIG_LOCAL_CACHE_DIR"], expected)

    def test_sdk_bindings_script_modes_partition_linux_steps(self) -> None:
        if os.name == "nt":
            self.skipTest("the local stub uses a POSIX shell")
        script = ROOT / "scripts" / "ci_sdk_bindings.sh"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log = root / "calls.log"
            fake_zig = bin_dir / "zig"
            fake_zig.write_text(
                f"#!/bin/sh\nprintf 'zig %s\\n' \"$*\" >> '{log}'\n"
                "if [ \"$2\" = agentcore:bundle ]; then exit 9; fi\nexit 0\n",
                encoding="utf-8",
            )
            fake_zig.chmod(0o755)
            fake_rg = bin_dir / "rg"
            fake_rg.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_rg.chmod(0o755)
            fake_py = bin_dir / "python3"
            fake_py.write_text(f"#!/bin/sh\nprintf 'python3 %s\\n' \"$*\" >> '{log}'\nexit 0\n", encoding="utf-8")
            fake_py.chmod(0o755)
            env = {**os.environ, "PATH": os.pathsep.join([str(bin_dir), "/usr/bin", "/bin"]), "RUNNER_TEMP": tmp}

            ran_unit = subprocess.run(["bash", str(script), "x86_64-linux-gnu", "abi-unit"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_unit.returncode, 0, ran_unit.stderr)
            unit_lines = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(unit_lines), 1)
            self.assertIn("zig build test:agentcore -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseSafe", unit_lines[0])

            log.unlink()
            ran_pkg = subprocess.run(["bash", str(script), "x86_64-linux-gnu", "packages"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_pkg.returncode, 9, ran_pkg.stderr)
            pkg_lines = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(pkg_lines), 2)
            self.assertIn("zig build agentcore:abi-contract -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseSafe", pkg_lines[0])
            self.assertIn("zig build agentcore:bundle -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseSafe", pkg_lines[1])

            log.unlink()
            ran_reh = subprocess.run(["bash", str(script), "x86_64-linux-gnu", "rehearsal"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_reh.returncode, 0, ran_reh.stderr)
            reh_lines = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(reh_lines), 1)
            self.assertIn("python3 scripts/agentcore_release.py rehearse --target x86_64-linux-gnu --work ", reh_lines[0])

            ran_win = subprocess.run(["bash", str(script), "x86_64-windows-msvc", "abi-unit"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_win.returncode, 2)

            ran_bad = subprocess.run(["bash", str(script), "x86_64-linux-gnu", "bogus"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_bad.returncode, 2)

            log.unlink()
            ran_agentcore_test = subprocess.run(["bash", str(script), "aarch64-macos", "agentcore-test"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_agentcore_test.returncode, 0, ran_agentcore_test.stderr)
            agentcore_test_lines = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(agentcore_test_lines), 1)
            self.assertIn("zig build agentcore:test -Dtarget=aarch64-macos -Doptimize=ReleaseSafe", agentcore_test_lines[0])

            log.unlink()
            ran_pkg_reh = subprocess.run(["bash", str(script), "aarch64-macos", "packages-rehearsal"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_pkg_reh.returncode, 9, ran_pkg_reh.stderr)
            pkg_reh_lines = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(pkg_reh_lines), 1)
            self.assertIn("zig build agentcore:bundle -Dtarget=aarch64-macos -Doptimize=ReleaseSafe", pkg_reh_lines[0])

            fake_repo = root / "repo"
            fake_scripts = fake_repo / "scripts"
            fake_scripts.mkdir(parents=True)
            fake_script = fake_scripts / "ci_sdk_bindings.sh"
            shutil.copyfile(script, fake_script)
            fake_script.chmod(0o755)
            log_path = root / "pkg_reh.log"
            fake_wheel = fake_scripts / "ci_python_wheel.sh"
            fake_wheel.write_text(f"#!/bin/sh\nprintf 'wheel %s\\n' \"$*\" >> '{log_path}'\nexit 0\n", encoding="utf-8")
            fake_wheel.chmod(0o755)
            fake_py.write_text(
                f"#!/bin/sh\nprintf 'python3 %s\\n' \"$*\" >> '{log_path}'\n"
                "case \"$*\" in *manifest.json*) echo lib/libmetask_agentcore.dylib ;; esac\n"
                "exit 0\n",
                encoding="utf-8",
            )
            fake_py.chmod(0o755)
            fake_zig.write_text(
                f"#!/bin/sh\nprintf 'zig %s\\n' \"$*\" >> '{log_path}'\n"
                "if [ \"$2\" = agentcore:bundle ]; then\n"
                "  prev=''\n"
                "  for a in \"$@\"; do\n"
                "    if [ \"$prev\" = --prefix ]; then mkdir -p \"$a/agentcore/aarch64-macos/lib\"; fi\n"
                "    prev=$a\n"
                "  done\n"
                "fi\n"
                "exit 0\n",
                encoding="utf-8",
            )
            fake_zig.chmod(0o755)
            fake_node = bin_dir / "node"
            fake_node.write_text(f"#!/bin/sh\nprintf 'node %s\\n' \"$*\" >> '{log_path}'\nexit 0\n", encoding="utf-8")
            fake_node.chmod(0o755)
            env_reh = {**env, "GITHUB_ACTIONS": "false"}
            ran_full_pkg_reh = subprocess.run(["bash", str(fake_script), "aarch64-macos", "packages-rehearsal"], env=env_reh, capture_output=True, text=True, check=False)
            self.assertEqual(ran_full_pkg_reh.returncode, 0, ran_full_pkg_reh.stderr)
            full_lines = log_path.read_text(encoding="utf-8").splitlines()
            self.assertFalse(any("agentcore:test" in line or "agentcore:abi-contract" in line for line in full_lines), full_lines)
            self.assertTrue(any("zig build agentcore:bundle -Dtarget=aarch64-macos -Doptimize=ReleaseSafe" in line for line in full_lines), full_lines)
            self.assertTrue(any("python3 -m unittest discover -s sdk/python/tests -v" in line for line in full_lines), full_lines)
            self.assertTrue(any("python3 sdk/python/build_wheel.py --bundle " in line for line in full_lines), full_lines)
            self.assertTrue(any(line.startswith("wheel ") for line in full_lines), full_lines)
            self.assertTrue(any("node --test sdk/node/test/metacodes.test.js" in line for line in full_lines), full_lines)
            self.assertTrue(any("python3 scripts/agentcore_release.py rehearse --target aarch64-macos --work " in line for line in full_lines), full_lines)

            ran_win_test = subprocess.run(["bash", str(script), "x86_64-windows-msvc", "agentcore-test"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_win_test.returncode, 2)
            ran_win_pkg_reh = subprocess.run(["bash", str(script), "x86_64-windows-msvc", "packages-rehearsal"], env=env, capture_output=True, text=True, check=False)
            self.assertEqual(ran_win_pkg_reh.returncode, 2)

    def test_rehearse_runs_strict_doctor_on_unpacked_bundle(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("fix: internal change")
        work = Path(self._tmp.name) / "work-doctor"
        work.mkdir(exist_ok=True)
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if argv and argv[0] == "zig":
                return subprocess.CompletedProcess(argv, 0)
            return real_run(argv, *args, **kwargs)

        fake_pins = [f"-Dlean-kernel-sha256={'a' * 64}"]
        archive_stub = work / "dist" / f"metask-agentcore-0.13.1-{TARGET}.tar.gz"
        unpacked_stub = work / "unpacked" / f"metask-agentcore-0.13.1-{TARGET}"
        with (
            mock.patch.object(release.subprocess, "run", side_effect=fake_run),
            mock.patch.object(release.kernel_pins, "pins", return_value=fake_pins),
            mock.patch.object(release, "package_languages", return_value=[]),
            mock.patch.object(release, "verify_dist", return_value=[]),
            mock.patch.object(release, "assets_in", return_value=[archive_stub]),
            mock.patch.object(release, "lock_of", wraps=lambda archive, repo: mock.sentinel.lock) as lock_mock,
            mock.patch.object(release, "unpack_locked", return_value=unpacked_stub),
            mock.patch.object(release.verify_install_prefix, "run_doctor", return_value=["doctor: formal_kernel match is False"]) as doctor_mock,
        ):
            with self.assertRaisesRegex(common.CutError, "failed doctor"):
                release.rehearse(self.root, TARGET, work)
            lock_mock.assert_called_once_with(archive_stub, release.REPOSITORY)
            doctor_mock.assert_called_once_with(unpacked_stub, release=True, executable="metacodes-runner")

    def test_rehearse_checks_the_runner_archive_after_the_bundled_runner(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("fix: internal change")
        work = Path(self._tmp.name) / "work-runner"
        work.mkdir(exist_ok=True)
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if argv and argv[0] == "zig":
                return subprocess.CompletedProcess(argv, 0)
            return real_run(argv, *args, **kwargs)

        archive_stub = work / "dist" / f"metask-agentcore-0.13.1-{TARGET}.tar.gz"
        runner_stub = work / "dist" / f"agentcore-runner-0.13.1-{TARGET}.tar.gz"
        unpacked_stub = work / "unpacked" / f"metask-agentcore-0.13.1-{TARGET}"
        assets = [archive_stub]
        with (
            mock.patch.object(release.subprocess, "run", side_effect=fake_run),
            mock.patch.object(release.kernel_pins, "pins", return_value=[]),
            mock.patch.object(release, "package_languages", return_value=[]),
            mock.patch.object(release, "verify_dist", return_value=[]),
            mock.patch.object(release, "assets_in", side_effect=lambda dist: list(assets)),
            mock.patch.object(release, "lock_of", return_value=mock.sentinel.lock),
            mock.patch.object(release, "unpack_locked", return_value=unpacked_stub),
            mock.patch.object(release.verify_install_prefix, "run_doctor", return_value=[]) as doctor_mock,
            mock.patch.object(release, "check_runner", return_value=["doctor: tinykg match is False"]) as check_mock,
        ):
            with self.assertRaisesRegex(common.CutError, "has 0 runner archives, not one"):
                release.rehearse(self.root, TARGET, work)
            check_mock.assert_not_called()
            assets.append(runner_stub)
            doctor_mock.reset_mock()
            with self.assertRaisesRegex(common.CutError, "runner archive failed its check:\n  doctor: tinykg match is False"):
                release.rehearse(self.root, TARGET, work)
            doctor_mock.assert_called_once_with(unpacked_stub, release=True, executable="metacodes-runner")
            check_mock.assert_called_once_with(unpacked_stub, runner_stub, work / "runner-check")

    def test_rehearse_packages_and_verifies_base_consumer(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("fix: internal change")
        work = Path(self._tmp.name) / "work-base"
        work.mkdir(exist_ok=True)
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if argv and argv[0] == "zig":
                return subprocess.CompletedProcess(argv, 0)
            return real_run(argv, *args, **kwargs)

        fake_pins = [f"-Dlean-kernel-sha256={'a' * 64}"]
        base_stub = work / "dist" / "metacodes_base-0.13.1.tar.gz"
        with (
            mock.patch.object(release.subprocess, "run", side_effect=fake_run),
            mock.patch.object(release.kernel_pins, "pins", return_value=fake_pins),
            mock.patch.object(release, "package_languages", return_value=[]),
            mock.patch.object(release, "verify_dist", return_value=[]),
            mock.patch.object(release, "assets_in", return_value=[base_stub]),
            mock.patch.object(release, "verify_base_consumer", return_value="metacodes_base-0.1.0-fake") as verify_mock,
        ):
            outcome = release.rehearse(self.root, TARGET, work)
        self.assertIn("rehearsed a formal AgentCore 0.13.1", outcome)
        self.assertTrue(base_stub.is_file())
        self.assertTrue((work / "dist" / "metacodes_base-0.13.1.tar.gz.sha256").is_file())
        verify_mock.assert_called_once_with(work / "tree", base_stub, work / "base-consumer", zig="zig")

    def test_lean_kernel_and_runtime_license_changes_move_input_digest(self) -> None:
        before = release.input_digest(self.root)
        lean_file = self.root / "control-plane" / "lean" / "Kernel.lean"
        lean_file.parent.mkdir(parents=True, exist_ok=True)
        lean_file.write_text("def x := 1\n", encoding="utf-8")
        self.commit("feat: lean source")
        after_lean = release.input_digest(self.root)
        self.assertNotEqual(before, after_lean)
        license_file = self.root / "vendor" / "lean-runtime" / "lean4-LICENSE"
        license_file.parent.mkdir(parents=True, exist_ok=True)
        license_file.write_text("Apache-2.0\n", encoding="utf-8")
        self.commit("chore: lean runtime license")
        self.assertNotEqual(after_lean, release.input_digest(self.root))

    def test_empty_unreleased_changelog_rehearses_without_relaxing_apply_cut(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("fix: internal change without host changelog")
        before = common.read(self.root, contract.SDK_CHANGELOG)

        outcome = self.run_rehearse()
        self.assertIn("rehearsed a formal AgentCore 0.13.1", outcome)
        self.assertEqual(common.read(self.root, contract.SDK_CHANGELOG), before)
        self.assertEqual(git(self.root, "tag", "-l", "agentcore-v0.13.1"), "")
        with self.assertRaisesRegex(common.CutError, "a release needs release notes"):
            release.apply_cut(self.root, "0.13.1", "2026-11-02")

    def test_abi_bump_rehearses_when_migration_entry_is_missing(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.11.0-dev")
        set_revision(self.root, 27)
        self.commit("feat: bump abi")

        outcome = self.run_rehearse()
        self.assertIn("rehearsed a formal AgentCore 0.14.0", outcome)

        common.write(self.root, SDK_FRAGMENT, SDK_FRAGMENT_BODY)
        self.commit("docs: non-migration fragment only")
        outcome = self.run_rehearse()
        self.assertIn("rehearsed a formal AgentCore 0.14.0", outcome)

        with self.assertRaisesRegex(common.CutError, r"\*\.migration\.md"):
            release.apply_cut(self.root, "0.14.0", "2026-11-02")

    def test_malformed_changelog_is_still_refused_by_rehearse(self) -> None:
        self.release_built()
        rc.apply_version(self.root, "0.10.1-dev")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        common.write(self.root, f"{contract.SDK_FRAGMENTS_DIR}/1.bogus.md", "- bad.\n")
        self.commit("fix: bogus fragment")
        with self.assertRaisesRegex(common.CutError, "invalid fragment name"):
            self.run_rehearse()

        (self.root / contract.SDK_FRAGMENTS_DIR / "1.bogus.md").unlink()
        common.write(self.root, contract.SDK_CHANGELOG, "# AgentCore changelog\n")
        self.commit("fix: missing unreleased")
        with self.assertRaisesRegex(common.CutError, "expected exactly one '## Unreleased'"):
            self.run_rehearse()


class WorkflowTest(unittest.TestCase):
    """The door is only a door if the release path goes through it."""

    def setUp(self) -> None:
        self.text = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")

    def test_nothing_is_drafted_before_the_door(self) -> None:
        door = self.text.index("agentcore_release.py verify-dist")
        self.assertLess(self.text.index("agentcore_release.py fetch-published-sums"), door)
        self.assertLess(door, self.text.index("scripts/release_sums.py \"$RUNNER_TEMP/dist\""))
        self.assertLess(door, self.text.index("gh release create"))
        self.assertLess(door, self.text.index("gh release upload"))

    def test_rehearsals_share_a_cancellable_concurrency_group_while_releases_never_cancel(self) -> None:
        import yaml
        workflow = yaml.safe_load(self.text)
        triggers = workflow.get(True, workflow.get("on"))
        self.assertEqual(triggers["workflow_dispatch"]["inputs"]["dry_run"]["type"], "boolean")
        concurrency = workflow["concurrency"]
        group_expr = concurrency["group"]
        cancel_expr = concurrency["cancel-in-progress"]
        self.assertTrue(group_expr.startswith("${{") and group_expr.endswith("}}"))
        self.assertTrue(cancel_expr.startswith("${{") and cancel_expr.endswith("}}"))

        def eval_expr(raw: str, event_name: str, dry_run: bool | None, tag: str, ref_name: str):
            body = raw.strip()[3:-2].strip()
            py = (
                body.replace("&&", " and ")
                .replace("||", " or ")
                .replace("github.event_name", "event_name")
                .replace("inputs.dry_run", "dry_run")
                .replace("inputs.tag", "tag")
                .replace("github.ref_name", "ref_name")
            )
            return eval(
                py,
                {"__builtins__": {}, "format": lambda tmpl, *args: tmpl.format(*args)},
                {"event_name": event_name, "dry_run": dry_run, "tag": tag, "ref_name": ref_name},
            )

        for event_name, dry_run, tag, ref_name, expect_group, expect_cancel in (
            ("push", None, "", "0.19.3", "release-0.19.3", False),
            ("push", None, "", "agentcore-v0.25.0", "release-agentcore-v0.25.0", False),
            ("workflow_dispatch", False, "0.19.3", "0.19.3", "release-0.19.3", False),
            ("workflow_dispatch", False, "0.19.3", "main", "release-0.19.3", False),
            ("workflow_dispatch", False, "agentcore-v0.25.0", "main", "release-agentcore-v0.25.0", False),
            ("workflow_dispatch", True, "0.19.3", "main", "release-rehearsal", True),
            ("workflow_dispatch", True, "agentcore-v0.25.0", "main", "release-rehearsal", True),
            ("workflow_dispatch", True, "main", "main", "release-rehearsal", True),
            ("workflow_dispatch", True, "a" * 40, "main", "release-rehearsal", True),
            ("schedule", None, "", "main", "release-rehearsal", True),
        ):
            with self.subTest(event=event_name, dry_run=dry_run, tag=tag, ref=ref_name):
                self.assertEqual(eval_expr(group_expr, event_name, dry_run, tag, ref_name), expect_group)
                self.assertIs(bool(eval_expr(cancel_expr, event_name, dry_run, tag, ref_name)), expect_cancel)

    def node_removal(self) -> tuple[list[dict], dict]:
        import yaml
        steps = yaml.safe_load(self.text)["jobs"]["publish"]["steps"]
        step, = [s for s in steps if "metacodes-node-" in s.get("run", "")]
        return steps, step

    def test_the_node_packages_pass_the_door_and_are_not_drafted(self) -> None:
        steps, removal = self.node_removal()

        def at(command: str) -> int:
            return next(i for i, step in enumerate(steps) if command in step.get("run", ""))

        self.assertEqual(removal["if"], "env.RELEASE_PRODUCT == 'agentcore'")
        self.assertNotIn("continue-on-error", removal)
        self.assertLess(at("agentcore_release.py verify-dist"), steps.index(removal))
        self.assertLess(steps.index(removal), at("scripts/release_sums.py"))
        self.assertLess(steps.index(removal), at("gh release create"))

    @unittest.skipIf(os.name == "nt", "the job runs in bash on Linux")
    def test_only_the_node_packages_are_removed(self) -> None:
        _, removal = self.node_removal()
        kept = {
            "metask-agentcore-0.13.0-x86_64-linux-gnu.tar.gz",
            "metacodes-0.13.0-py3-none-manylinux_2_31_x86_64.whl",
            "metacodes_base-0.13.0.tar.gz",
        }
        nodes = {"metacodes-node-0.13.0-x86_64-linux-gnu.tgz", "metacodes-node-0.13.0-aarch64-windows-msvc.tgz"}
        with tempfile.TemporaryDirectory() as tmp:
            dist = Path(tmp) / "dist"
            dist.mkdir()
            for name in kept | nodes:
                (dist / name).write_bytes(b"x")
                (dist / f"{name}.sha256").write_bytes(b"x")
            command = ["bash", "-e", "-c", removal["run"]]
            env = dict(os.environ, RUNNER_TEMP=tmp)
            subprocess.run(command, env=env, check=True)
            self.assertEqual({path.name for path in dist.iterdir()}, kept | {f"{name}.sha256" for name in kept})
            self.assertNotEqual(subprocess.run(command, env=env, capture_output=True).returncode, 0)

    def test_a_manual_publish_names_the_artifact_npm_stage_uploads(self) -> None:
        import yaml
        steps = yaml.safe_load(self.text)["jobs"]["npm-stage"]["steps"]
        upload, = [s for s in steps if s.get("uses", "").startswith("actions/upload-artifact@")]
        self.assertEqual(upload["with"]["name"], npm_publish.NPM_ARTIFACT)

    def test_a_job_after_a_skippable_job_checks_its_own_needs(self) -> None:
        import yaml
        jobs = yaml.safe_load(self.text)["jobs"]

        def needs(name):
            value = jobs[name].get("needs", [])
            return [value] if isinstance(value, str) else value

        skippable = {name for name, job in jobs.items() if "if" in job}
        for name in jobs:
            seen, stack = set(), list(needs(name))
            while stack:
                upstream = stack.pop()
                if upstream not in seen:
                    seen.add(upstream)
                    stack.extend(needs(upstream))
            if not (seen - set(needs(name))) & skippable:
                continue
            with self.subTest(job=name):
                condition = str(jobs[name].get("if", ""))
                self.assertIn("!cancelled()", condition)
                for upstream in needs(name):
                    self.assertIn(f"needs.{upstream}.result", condition)

    def test_each_tag_builds_only_its_product(self) -> None:
        self.assertIn('tags: ["[0-9]+.[0-9]+.[0-9]+", "agentcore-v[0-9]+.[0-9]+.[0-9]+"]', self.text)
        self.assertEqual(self.text.count("if: env.RELEASE_PRODUCT != 'metacodes'"), 6)
        self.assertEqual(self.text.count("agentcore_release.py package-languages"), 2)
        self.assertEqual(self.text.count("agentcore_release.py package-base"), 1)
        self.assertIn('agentcore_release.py package-base --sdk-prefix "$RUNNER_TEMP/sdk" --dist "$RUNNER_TEMP/dist" --verify-consumer', self.text)
        self.assertIn('base_archive="metacodes_base-${RELEASE_REF#agentcore-v}.tar.gz"', self.text)
        self.assertEqual(self.text.count("zig build agentcore:archive agentcore:runner-archive -Dtarget"), 3)
        self.assertEqual(self.text.count("agentcore:archive"), 3)
        self.assertEqual(self.text.count('-Dagentcore-archive-dir="$RUNNER_TEMP/tui-sdk-dist"'), 0)
        self.assertNotIn("fetch-reused", self.text)
        self.assertIn('verify-dist --product "$RELEASE_PRODUCT"', self.text)
        self.assertIn("zig build agentcore:gate -Dtarget=${{ matrix.zig_target }} -Doptimize=ReleaseSafe --test-timeout 5m $KERNEL_BIN_PIN", self.text)
        self.assertIn('zig build agentcore:archive agentcore:runner-archive -Dtarget=${{ matrix.zig_target }} -Doptimize=ReleaseSafe --prefix "$RUNNER_TEMP/sdk" -Dagentcore-archive-dir="$RUNNER_TEMP/dist" $KERNEL_BIN_PIN', self.text)
        self.assertIn("zig build agentcore:gate -Dtarget=x86_64-windows-msvc -Doptimize=ReleaseSafe --test-timeout 5m %KERNEL_BIN_PIN%", self.text)
        self.assertIn('zig build agentcore:archive agentcore:runner-archive -Dtarget=x86_64-windows-msvc -Doptimize=ReleaseSafe --prefix "%RUNNER_TEMP%\\sdk" -Dagentcore-archive-dir="%RUNNER_TEMP%\\dist" %KERNEL_BIN_PIN%', self.text)
        self.assertIn('npm_publish.py stage --product "$RELEASE_PRODUCT"', self.text)

    def test_an_agentcore_draft_never_becomes_the_latest_release(self) -> None:
        self.assertIn('echo "RELEASE_LATEST=false" >> "$GITHUB_ENV"', self.text)
        self.assertEqual(self.text.count('--latest="$RELEASE_LATEST"'), 2)

    @unittest.skipIf(os.name == "nt", "the job runs in bash on Linux")
    def test_publishing_agentcore_hands_latest_back_to_the_newest_cli_release(self) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "release-latest.yml").read_text(encoding="utf-8"))
        self.assertEqual(workflow[True]["release"]["types"], ["published"])
        job = workflow["jobs"]["latest"]
        self.assertEqual(job["if"], "startsWith(github.event.release.tag_name, 'agentcore-v')")
        self.assertEqual(job["permissions"], {"contents": "write"})
        script = job["steps"][0]["run"]
        fake = """#!/usr/bin/env python3
import json, os, subprocess, sys
argv = sys.argv[1:]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write(json.dumps(argv) + "\\n")
if argv[:2] == ["release", "list"]:
    assert "--exclude-drafts" in argv and "--exclude-pre-releases" in argv, argv
    jq = argv[argv.index("--jq") + 1]
    tags = json.loads(os.environ["FAKE_TAGS"])
    print(subprocess.run(["jq", "-r", jq], input=json.dumps([{"tagName": t} for t in tags]), capture_output=True, text=True, check=True).stdout, end="")
"""
        for tags, latest in (
            (["agentcore-v0.19.0", "0.9.0", "0.15.0", "0.10.0", "fork/v0.18.0-fork.1"], "0.15.0"),
            (["agentcore-v0.19.0"], None),
        ):
            with self.subTest(tags), tempfile.TemporaryDirectory() as tmp:
                bindir = Path(tmp) / "bin"
                bindir.mkdir()
                (bindir / "gh").write_text(fake, encoding="utf-8")
                (bindir / "gh").chmod(0o755)
                log = Path(tmp) / "log"
                env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_LOG=str(log), FAKE_TAGS=json.dumps(tags))
                proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
                calls = [json.loads(line) for line in log.read_text().splitlines()]
                if latest is None:
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertNotIn("edit", [call[1] for call in calls])
                else:
                    self.assertEqual(proc.returncode, 0, proc.stderr)
                    self.assertEqual(calls[-1], ["release", "edit", latest, "--latest"])

    def test_the_nightly_rehearsal_never_drafts(self) -> None:
        self.assertIn("  schedule:\n    - cron: ", self.text)
        import yaml
        jobs = yaml.safe_load(self.text)["jobs"]
        for name in ("publish", "npm"):
            with self.subTest(job=name):
                self.assertIn("(github.event_name == 'push' || (github.event_name == 'workflow_dispatch' && !inputs.dry_run))", jobs[name]["if"])

    def test_the_rehearsal_runs_in_ci(self) -> None:
        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("scripts/ci_sdk_bindings.sh", ci)
        sdk = (ROOT / "scripts" / "ci_sdk_bindings.sh").read_text(encoding="utf-8")
        self.assertIn("agentcore_release.py rehearse", sdk)

    def zig_calls_before_the_bundle(self, target: str) -> list[str]:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "zig.log"
            fake = bin_dir / "zig"
            fake.write_text(
                "#!/bin/sh\n"
                f"printf '%s\\n' \"$*\" >> '{log}'\n"
                f"if command -v rg >/dev/null 2>&1; then echo rg=found >> '{log}'; else echo rg=missing >> '{log}'; fi\n"
                "[ \"$2\" = agentcore:bundle ] && exit 1\n"
                "exit 0\n",
                encoding="utf-8",
            )
            fake.chmod(0o755)
            path = os.pathsep.join([str(bin_dir), os.path.dirname(sys.executable), "/usr/bin", "/bin"])
            env = {**os.environ, "PATH": path, "RUNNER_TEMP": tmp}
            result = subprocess.run(["bash", str(ROOT / "scripts" / "ci_sdk_bindings.sh"), target],
                                    env=env, capture_output=True, text=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            return log.read_text(encoding="utf-8").splitlines()

    @unittest.skipIf(os.name == "nt", "the local stub uses a POSIX shell")
    def test_sdk_bindings_repeated_runs_ignore_stale_runner_temp_and_preserve_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            runner_temp = root / "runner temp"
            runner_temp.mkdir()
            stale = runner_temp / "sdk-bindings.previous"
            stale.mkdir()
            (stale / "prior-job").write_text("preserve", encoding="utf-8")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            fake = bin_dir / "zig"
            fake.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$ZIG_CALLS"\nexit 7\n', encoding="utf-8")
            fake.chmod(0o755)
            calls = root / "zig.calls"
            env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                       RUNNER_TEMP=str(runner_temp), ZIG_CALLS=str(calls),
                       HOME=str(root / "home"), METACODES_HOME=str(root / "metacodes-home"))
            prefixes = []
            for _ in range(2):
                result = subprocess.run(["bash", str(ROOT / "scripts/ci_sdk_bindings.sh"), "x86_64-windows-msvc"],
                                        env=env, capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, 7, result.stderr)
                command = calls.read_text(encoding="utf-8").splitlines()[-1]
                prefixes.append(Path(command.split(" --prefix ", 1)[1]))
            self.assertNotEqual(prefixes[0], prefixes[1])
            self.assertTrue(all(prefix.parent.parent == runner_temp for prefix in prefixes))
            self.assertTrue(all(not prefix.parent.exists() for prefix in prefixes))
            self.assertEqual((stale / "prior-job").read_text(encoding="utf-8"), "preserve")

    @unittest.skipIf(os.name == "nt", "the SDK job runs the script in bash")
    def test_the_sdk_jobs_run_the_abi_suite_on_linux_and_macos(self) -> None:
        for target in ("x86_64-linux-gnu", "aarch64-macos"):
            with self.subTest(target=target):
                self.assertEqual(self.zig_calls_before_the_bundle(target)[:2],
                                 [f"build agentcore:test -Dtarget={target} -Doptimize=ReleaseSafe --test-timeout 5m --summary all",
                                  "rg=found"])
        self.assertFalse(any("agentcore:test" in call for call in self.zig_calls_before_the_bundle("x86_64-windows-msvc")))


class LockedBundleTest(unittest.TestCase):
    """A lock entry fetches exactly the bundle it pins, or nothing."""

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.published = self.tmp / "published"
        self.archive = self.make_archive()

    def make_archive(self, **fixture) -> Path:
        where = Path(tempfile.mkdtemp(dir=self.tmp))
        options = {"overrides": {"lib/libmetask_agentcore.a": "static\n"}}
        options.update(fixture)
        bundle = release_archive._sdk_fixture(where, "linux", TARGET, **options)
        (bundle / "lib" / "libmetask_agentcore.so").chmod(0o755)
        manifest = json.loads((bundle / "manifest.json").read_text(encoding="utf-8"))
        manifest["build"] = {"optimize": "ReleaseSafe", "strip": True}
        (bundle / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
        archive, _ = release_archive.write_archive(bundle, where / "dist", "agentcore", None)
        return archive

    def candidates(self, *archives: Path):
        def found(pin, work):
            self.assertEqual(pin.commit, release_archive.COMMIT)
            for archive in archives:
                copy = Path(tempfile.mkdtemp(dir=work)) / archive.name
                shutil.copyfile(archive, copy)
                yield copy
        return found

    def lock(self, **changes) -> release.Lock:
        entry = release.lock_of(self.archive, release.REPOSITORY).as_json()
        entry.update(changes)
        return release.parse_lock(entry)

    def test_a_development_archive_locks_by_commit_and_fetches_back(self) -> None:
        entry = release.lock_of(self.archive.parent, release.REPOSITORY).as_json()
        self.assertEqual(entry, {
            "schema": release.LOCK_SCHEMA,
            "repository": "metask-ai/metacodes",
            "commit": release_archive.COMMIT,
            "target": TARGET,
            "abi_revision": 26,
            "sha256": release_archive.sha256_file(self.archive),
        })
        bundle = release.fetch_bundle(release.parse_lock(entry), self.tmp / "out", self.candidates(self.archive))
        self.assertEqual(bundle, self.tmp / "out" / f"metask-agentcore-0.1.0-dev+0123456789ab-{TARGET}")
        release_archive.load_bundle(bundle, "agentcore")
        self.assertTrue(os.access(bundle / "lib" / "libmetask_agentcore.so", os.X_OK))
        self.assertFalse(os.access(bundle / "lib" / "libmetask_agentcore.a", os.X_OK))
        self.assertFalse(os.access(bundle / "README.md", os.X_OK))
        self.assertEqual(release.fetch_bundle(release.parse_lock(entry), self.tmp / "out", self.candidates(self.archive)), bundle)

    def test_only_the_locked_bytes_are_accepted(self) -> None:
        rebuilt = self.make_archive(overrides={"lib/libmetask_agentcore.a": "rebuilt\n"})
        bundle = release.fetch_bundle(self.lock(), self.tmp / "out", self.candidates(rebuilt, self.archive))
        self.assertEqual((bundle / "lib" / "libmetask_agentcore.a").read_text(encoding="utf-8"), "static\n")
        with self.assertRaisesRegex(common.CutError, f"has the locked SHA-256 .*{re.escape(rebuilt.name)} has "):
            release.fetch_bundle(self.lock(), self.tmp / "out", self.candidates(rebuilt))
        with self.assertRaisesRegex(common.CutError, "nothing was published"):
            release.fetch_bundle(self.lock(), self.tmp / "out", self.candidates())

    def waiting(self, *answers):
        """Candidates that answer in turn (archives, or an error to raise), and a fake clock."""
        calls, naps, now = [], [], [0.0]

        def found(pin, work):
            answer = answers[min(len(calls), len(answers) - 1)]
            calls.append(answer)
            if isinstance(answer, Exception):
                raise answer
            yield from self.candidates(*answer)(pin, work)

        def sleep(seconds):
            naps.append(seconds)
            now[0] += seconds
        return found, calls, naps, dict(sleep=sleep, clock=lambda: now[0])

    def test_the_uploading_job_waits_for_its_bundle_to_be_listed(self) -> None:
        refused = release.DownloadRefused("listed but could not be downloaded")
        found, calls, naps, timing = self.waiting((), refused, (self.archive,))
        with mock.patch("sys.stderr", new_callable=io.StringIO) as err:
            bundle = release.fetch_bundle(self.lock(), self.tmp / "out", found, wait=60, **timing)
        release_archive.load_bundle(bundle, "agentcore")
        self.assertEqual((len(calls), naps), (3, [2.0, 4.0]))
        self.assertIn("nothing was published; asking again in 2s", err.getvalue())
        self.assertIn("could not be downloaded; asking again in 4s", err.getvalue())

    def test_waiting_is_bounded_and_ends_with_the_original_refusal(self) -> None:
        found, calls, naps, timing = self.waiting(())
        with mock.patch("sys.stderr", new_callable=io.StringIO):
            with self.assertRaisesRegex(common.CutError, "nothing was published"):
                release.fetch_bundle(self.lock(), self.tmp / "out", found, wait=60, **timing)
        self.assertEqual((len(calls), naps), (6, [2.0, 4.0, 8.0, 16.0, 30.0]))
        found, calls, naps, timing = self.waiting(())
        with self.assertRaisesRegex(common.CutError, "nothing was published"):
            release.fetch_bundle(self.lock(), self.tmp / "out", found, **timing)
        self.assertEqual((len(calls), naps), (1, []))

    def test_waiting_never_accepts_other_bytes(self) -> None:
        rebuilt = self.make_archive(overrides={"lib/libmetask_agentcore.a": "rebuilt\n"})
        found, calls, naps, timing = self.waiting((rebuilt,), (self.archive,))
        with self.assertRaisesRegex(common.CutError, f"{re.escape(rebuilt.name)} has "):
            release.fetch_bundle(self.lock(), self.tmp / "out", found, wait=60, **timing)
        self.assertEqual((len(calls), naps), (1, []))

        def other_bytes_then_refused(pin, work):
            calls.append(None)
            yield from self.candidates(rebuilt)(pin, work)
            raise release.DownloadRefused("another run could not be downloaded")
        calls.clear()
        with self.assertRaisesRegex(common.CutError, f"{re.escape(rebuilt.name)} has .*could not be downloaded") as raised:
            release.fetch_bundle(self.lock(), self.tmp / "out", other_bytes_then_refused, wait=60, **timing)
        self.assertNotIsInstance(raised.exception, release.DownloadRefused)
        self.assertEqual((len(calls), naps), (1, []))

    def test_the_lock_pins_target_revision_and_commit(self) -> None:
        cases = (
            ({"abi_revision": 27}, "lock pins revision 27"),
            ({"target": "x86_64-linux-gnu"}, "the lock for x86_64-linux-gnu"),
            ({"commit": "f" * 40}, "not the development build of f{40}"),
        )
        for changes, message in cases:
            with self.subTest(changes=changes), self.assertRaisesRegex(common.CutError, message):
                release.unpack_locked(self.archive, self.lock(**changes), self.tmp / "out")
        self.assertFalse((self.tmp / "out" / f"metask-agentcore-0.1.0-dev+0123456789ab-{TARGET}").exists())

    def test_a_lock_entry_has_one_exact_shape(self) -> None:
        entry = self.lock().as_json()
        cases = (
            (dict(entry, version="0.18.0"), "exactly"),
            ({k: v for k, v in entry.items() if k != "commit"}, "exactly"),
            (dict(entry, extra=1), "exactly"),
            (dict(entry, schema="v0"), "schema"),
            (dict(entry, commit="0123456789ab"), "full 40-hex"),
            (dict({k: v for k, v in entry.items() if k != "commit"}, version="0.18.1-dev"), "released X.Y.Z"),
            (dict(entry, abi_revision=True), "positive integer"),
            (dict(entry, sha256="A" * 64), "64 lowercase hex"),
            (dict(entry, repository="metacodes"), "OWNER/NAME"),
        )
        for data, message in cases:
            with self.subTest(data=data), self.assertRaisesRegex(common.CutError, message):
                release.parse_lock(data)

    def test_the_consumer_links_against_the_fetched_bundle(self) -> None:
        bundle = release.fetch_bundle(self.lock(), self.tmp / "out", self.candidates(self.archive))
        argv = release.consumer_link_argv(bundle, "zig", ROOT)
        self.assertEqual(argv[:5], ["zig", "build", "--build-file", str(ROOT / "tests/agentcore_artifact_consumer/build.zig"), "link"])
        self.assertIn(f"-Dbundle-root={bundle}", argv)
        self.assertIn("-Dlibrary-file=libmetask_agentcore.a", argv)
        self.assertIn("-Dshared-library-file=libmetask_agentcore.so", argv)
        self.assertIn("-Doptimize=ReleaseSafe", argv)
        self.assertIn("-Dexpected-strip=true", argv)


class MaintenanceLineTest(Tree):
    """A `release/X.Y` branch from the main-project tag that built an AgentCore
    before it had tags of its own delivers development bundles."""

    WORKFLOW = "name: AgentCore development bundles\n"
    MIRROR = common.VERSION_ZIG

    def setUp(self) -> None:
        super().setUp()
        if self.MIRROR != common.VERSION_ZIG:
            (self.root / self.MIRROR).parent.mkdir(parents=True, exist_ok=True)
            git(self.root, "mv", common.VERSION_ZIG, self.MIRROR)
        (self.root / rc.CHANGELOG).write_text("# Changelog\n\n## Unreleased\n", encoding="utf-8")
        self.commit("docs: changelog")
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        built = contract.load_ledger(self.root).latest
        common.write(self.root, contract.LEDGER, contract.dump_ledger(contract.Ledger((dataclasses.replace(built, tag="0.10.0"),))))
        rc.apply_version(self.root, "0.10.0")
        self.commit("release: 0.10.0")
        git(self.root, "tag", "0.10.0")
        rc.apply_version(self.root, "0.11.0-dev")
        release.apply_reopen(self.root, release.reopen_target(self.root, "minor"))
        self.commit("chore: reopen 0.11.0-dev")

    def gate(self) -> str:
        return check_version_state.check(self.root, "release/0.13", {})

    def test_the_branch_starts_at_the_tag_that_built_the_newest_patch(self) -> None:
        self.assertEqual(rc.maintenance_base(self.root, "0.13"), ("0.10.0", "0.13.0"))
        for minor, message in (("0.12", "no AgentCore 0.12.Z"), ("0.13.0", "X.Y"), ("v0.13", "X.Y")):
            with self.subTest(minor=minor), self.assertRaisesRegex(common.CutError, message):
                rc.maintenance_base(self.root, minor)

    def test_a_fix_on_the_bare_tag_cannot_ship(self) -> None:
        git(self.root, "switch", "-q", "-c", "release/0.13", "0.10.0")
        self.commit_fix()
        self.assertIn("mid-flight", self.gate())

    def test_an_opened_line_takes_fixes_and_builds_their_bundles(self) -> None:
        git(self.root, "switch", "-q", "-c", "release/0.13", "0.10.0")
        repinned = []
        self.assertEqual(rc.open_maintenance(self.root, "0.10.0", "0.13.0", self.WORKFLOW, repinned.append), ("0.10.1-dev", "0.13.1-dev"))
        self.assertEqual(repinned, [self.root])
        self.assertEqual(contract.sdk_version(self.root), "0.13.1-dev")
        self.assertEqual(rc.current_versions(self.root), ("0.10.1-dev", "0.10.1-dev"))
        self.assertIn('"0.10.1-dev"', (self.root / self.MIRROR).read_text(encoding="utf-8"))
        self.assertEqual((self.root / rc.DEV_WORKFLOW).read_text(encoding="utf-8"), self.WORKFLOW)
        self.assertIn("## Unreleased", contract.text_of((self.root / contract.SDK_CHANGELOG).read_bytes()))
        self.commit("chore: open maintenance line release/0.13")
        self.commit_fix()
        self.assertEqual(self.gate(), "")
        self.assertEqual(release.state_findings(self.root, ["0.10.0"]), [])

    def test_a_tag_whose_newest_agentcore_is_another_is_refused(self) -> None:
        git(self.root, "switch", "-q", "-c", "release/0.12", "0.10.0")
        with self.assertRaisesRegex(common.CutError, "does not carry AgentCore 0.12.4"):
            rc.open_maintenance(self.root, "0.10.0", "0.12.4", self.WORKFLOW, lambda root: None)

    def commit_fix(self) -> None:
        (self.root / "src" / "lib.zig").write_text("pub const x = 3;\n", encoding="utf-8")
        self.commit("fix: a patch for the maintained line")


class PrePackageMaintenanceLineTest(MaintenanceLineTest):
    """Tags before the package split (0.13.0 and older) keep the version mirror in `src/`."""

    MIRROR = rc.PRE_PACKAGE_VERSION_ZIG


class AgentCoreMaintenanceLineTest(Tree):
    WORKFLOW = "name: AgentCore development bundles\n"

    def setUp(self) -> None:
        super().setUp()
        (self.root / rc.CHANGELOG).write_text("# Changelog\n\n## Unreleased\n", encoding="utf-8")
        self.commit("docs: changelog")
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.commit("release(agentcore): 0.13.0")
        git(self.root, "tag", "agentcore-v0.13.0")
        release.apply_reopen(self.root, release.reopen_target(self.root, "minor"))
        self.commit("chore: reopen agentcore 0.14.0-dev")

    def gate(self) -> str:
        return check_version_state.check(self.root, "release/0.13", {})

    def commit_fix(self) -> None:
        (self.root / "src" / "lib.zig").write_text("pub const x = 3;\n", encoding="utf-8")
        self.commit("fix: a patch for the maintained line")

    def test_the_branch_starts_at_the_agentcore_tag(self) -> None:
        self.assertEqual(rc.maintenance_base(self.root, "0.13"), ("agentcore-v0.13.0", "0.13.0"))

    def test_a_fix_on_the_bare_tag_cannot_ship(self) -> None:
        git(self.root, "switch", "-q", "-c", "release/0.13", "agentcore-v0.13.0")
        self.commit_fix()
        self.assertIn("agentcore is 0.13.0 (no -dev)", self.gate())

    def test_an_opened_line_reopens_agentcore_alone(self) -> None:
        git(self.root, "switch", "-q", "-c", "release/0.13", "agentcore-v0.13.0")
        self.assertEqual(rc.open_maintenance(self.root, "agentcore-v0.13.0", "0.13.0", self.WORKFLOW, lambda root: None), ("0.10.0-dev", "0.13.1-dev"))
        self.assertEqual(rc.current_versions(self.root), ("0.10.0-dev", "0.10.0-dev"))
        self.assertEqual(contract.sdk_version(self.root), "0.13.1-dev")
        self.commit("chore: open maintenance line release/0.13")
        self.commit_fix()
        self.assertEqual(self.gate(), "")
        self.assertEqual(release.state_findings(self.root, ["agentcore-v0.13.0"]), [])


class DevelopmentWorkflowTest(unittest.TestCase):
    def setUp(self) -> None:
        import yaml
        self.workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "agentcore-dev.yml").read_text(encoding="utf-8"))
        self.job = self.workflow["jobs"]["bundle"]

    def test_every_main_and_maintenance_commit_builds_the_pr_platforms(self) -> None:
        self.assertEqual(self.workflow[True]["push"]["branches"], ["main", "release/*", "!release/*.*.*"])
        targets = [row["target"] for row in self.job["strategy"]["matrix"]["include"]]
        self.assertEqual(targets, ["x86_64-linux-gnu", "aarch64-macos", "x86_64-windows-msvc"])
        release_yml = (ROOT / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")
        self.assertIn("agentcore:archive agentcore:runner-archive -Dtarget=x86_64-windows-msvc", release_yml)

    def test_the_published_bundle_is_fetched_back_and_linked(self) -> None:
        steps = self.job["steps"]
        upload = next(i for i, step in enumerate(steps) if str(step.get("uses", "")).startswith("actions/upload-artifact@"))
        self.assertEqual(steps[upload]["with"]["name"], "${{ env.ARTIFACT }}")
        self.assertEqual(self.job["env"]["ARTIFACT"], "metask-agentcore-dev-${{ github.sha }}-${{ matrix.target }}")
        self.assertEqual(release.dev_artifact_name("${{ github.sha }}", "${{ matrix.target }}"), self.job["env"]["ARTIFACT"])
        self.assertEqual(steps[upload]["with"]["retention-days"], 90)
        fetch = steps[upload + 1]["run"]
        self.assertIn(".agentcore-tools/scripts/agentcore_release.py --repo-root . fetch-bundle", fetch)
        self.assertIn("--link-consumer", fetch)
        self.assertIn("--wait-published 60", fetch)

    def test_main_tools_are_checked_out_after_the_build(self) -> None:
        steps = self.job["steps"]
        names = [step.get("name", step.get("uses", "")) for step in steps]
        tools = next(i for i, step in enumerate(steps) if step.get("with", {}).get("path") == ".agentcore-tools")
        self.assertEqual(steps[tools]["with"]["ref"], "${{ github.event.repository.default_branch }}")
        self.assertLess(names.index("Build the Lean kernel and its pin"), names.index("Build the AgentCore archive"))
        self.assertLess(names.index("Build the AgentCore archive"), tools)
        self.assertLess(tools, names.index("Lock entry"))
        archive_step = steps[names.index("Build the AgentCore archive")]
        self.assertIn("-Dlean-kernels=on", archive_step["run"])
        self.assertIn("$KERNEL_PINS", archive_step["run"])
        pins_step = steps[names.index("Build the Lean kernel and its pin")]
        self.assertIn("set -euo pipefail", pins_step["run"])
        self.assertIn("pins=$(", pins_step["run"])
        self.assertNotIn("KERNEL_PINS=$(", pins_step["run"])

    def test_base_package_job_packages_and_verifies_dev_archive(self) -> None:
        job = self.workflow["jobs"]["base-package"]
        self.assertEqual(job["runs-on"], "ubuntu-latest")
        self.assertEqual(job["env"]["ARTIFACT"], "metacodes_base-dev-${{ github.sha }}")
        self.assertEqual(release.dev_base_artifact_name("${{ github.sha }}"), job["env"]["ARTIFACT"])
        steps = job["steps"]
        version_step = next(step for step in steps if step.get("name") == "Development version")
        self.assertIn("packages/base/build.zig.zon", version_step["run"])
        package_step = next(step for step in steps if step.get("name") == "Package and verify metacodes_base")
        self.assertIn(".agentcore-tools/scripts/agentcore_release.py --repo-root . package-base", package_step["run"])
        self.assertIn("--verify-consumer", package_step["run"])
        upload = next(step for step in steps if str(step.get("uses", "")).startswith("actions/upload-artifact@"))
        self.assertEqual(upload["with"]["name"], "${{ env.ARTIFACT }}")
        self.assertEqual(upload["with"]["retention-days"], 90)

    @unittest.skipIf(os.name == "nt", "bash workflow step check runs on POSIX")
    def test_kernel_pins_step_fails_closed_when_kernels_are_missing_or_mismatched(self) -> None:
        pins_step = next(
            step for step in self.job["steps"]
            if step.get("name") == "Build the Lean kernel and its pin"
        )
        script = pins_step["run"].replace("${{ matrix.python }}", sys.executable)
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            fake_bin = tmp / "bin"
            fake_bin.mkdir()
            zig_stub = fake_bin / "zig"
            zig_stub.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            zig_stub.chmod(0o755)
            runner_temp = tmp / "runner-temp"
            runner_temp.mkdir()
            github_env = tmp / "github-env"
            env = dict(
                os.environ,
                PATH=f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}",
                RUNNER_TEMP=str(runner_temp),
                GITHUB_ENV=str(github_env),
            )
            missing = subprocess.run(
                ["bash", "-e", "-o", "pipefail", "-c", script],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(missing.returncode, 0)
            self.assertFalse(github_env.exists() and github_env.read_text(encoding="utf-8").strip())

            libexec = runner_temp / "kernels" / "libexec" / "metacodes"
            libexec.mkdir(parents=True)
            expected_pins = []
            for option, stem in (("lean-kernel-sha256", "metacodes-lean-kernel"),):
                binary = libexec / stem
                payload = f"payload-{stem}\n".encode("utf-8")
                binary.write_bytes(payload)
                digest = hashlib.sha256(payload).hexdigest()
                (libexec / f"{stem}.provenance.json").write_text(
                    json.dumps({"binary_sha256": digest}),
                    encoding="utf-8",
                )
                expected_pins.append(f"-D{option}={digest}")

            bad_sidecar = libexec / "metacodes-lean-kernel.provenance.json"
            good_sidecar_text = bad_sidecar.read_text(encoding="utf-8")
            bad_sidecar.write_text(json.dumps({"binary_sha256": "0" * 64}), encoding="utf-8")
            mismatched = subprocess.run(
                ["bash", "-e", "-o", "pipefail", "-c", script],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(mismatched.returncode, 0)
            self.assertFalse(github_env.exists() and github_env.read_text(encoding="utf-8").strip())

            bad_sidecar.write_text(good_sidecar_text, encoding="utf-8")
            valid = subprocess.run(
                ["bash", "-e", "-o", "pipefail", "-c", script],
                cwd=ROOT,
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(valid.returncode, 0, valid.stderr)
            self.assertEqual(
                github_env.read_text(encoding="utf-8").strip(),
                f"KERNEL_PINS={' '.join(expected_pins)}",
            )


class IntelReleaseWorkflowTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        import yaml

        workflow = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8"))
        cls.jobs = workflow["jobs"]

    def test_release_tests_run_alongside_packaging_and_gate_the_draft(self) -> None:
        test_posix = self.jobs["test-posix"]
        test_win = self.jobs["test-windows"]
        posix = self.jobs["build-posix"]
        win = self.jobs["build-windows"]
        publish = self.jobs["publish"]
        self.assertEqual(
            {(r["os"], r["arch"], r["runner"], r["zig_target"]) for r in test_posix["strategy"]["matrix"]["include"]},
            {(r["os"], r["arch"], r["runner"], r["zig_target"]) for r in posix["strategy"]["matrix"]["include"]},
        )
        self.assertIs(test_posix["strategy"]["fail-fast"], False)
        self.assertEqual(test_posix["env"]["ZIG_TARGET"], "${{ matrix.zig_target }}")
        self.assertEqual(test_win["runs-on"], win["runs-on"])
        for job in (test_posix, test_win):
            self.assertNotIn("if", job)
            self.assertEqual(job["needs"], posix["needs"])
            self.assertNotIn("continue-on-error", job)
        self.assertNotIn("continue-on-error", posix)
        self.assertEqual(set(publish["needs"]), {
            "release-source", "test-posix", "test-windows", "build-posix", "build-windows",
            "windows-arm-cross", "test-windows-arm",
        })
        self.assertNotRegex(publish["if"], r"\b(always|failure)\s*\(")
        for need in publish["needs"]:
            self.assertIn(f"needs.{need}.result == 'success'", publish["if"])

        for job in ("build-posix", "build-windows"):
            with self.subTest(job=job):
                steps = self.jobs[job]["steps"]
                self.assertFalse([s for s in steps if s.get("run", "").startswith("zig build test ")])
                cleans = [s for s in steps if "git status --porcelain" in s.get("run", "")]
                self.assertTrue(cleans)
                for each in cleans:
                    self.assertNotIn("if", each)
                gate, = [s for s in steps if "agentcore:gate" in s.get("run", "")]
                archive, = [s for s in steps if s.get("name") == "Archive (CLI unit)"]
                clean_positions = [i for i, step in enumerate(steps) if step in cleans]
                self.assertTrue(any(steps.index(gate) < i < steps.index(archive) for i in clean_positions))

        for job in ("test-posix", "test-windows"):
            with self.subTest(job=job):
                steps = self.jobs[job]["steps"]
                suite, = [s for s in steps if s.get("run", "").startswith("zig build test ")]
                cleans = [s for s in steps if "git status --porcelain" in s.get("run", "")]
                self.assertTrue(cleans)
                clean = cleans[0]
                self.assertIn("-Doptimize=ReleaseSafe", suite["run"])
                self.assertIn("--test-timeout 5m", suite["run"])
                self.assertIn("-Dlean-kernels=on", suite["run"])
                self.assertIn("--summary all", suite["run"])
                self.assertNotIn("continue-on-error", suite)
                self.assertNotIn("if", suite)
                self.assertNotIn("if", clean)
                self.assertLess(steps.index(suite), steps.index(clean))
                if job == "test-windows":
                    self.assertEqual(suite.get("shell"), "cmd")

    def test_windows_arm64_sdk_checks_remain_a_release_gate(self) -> None:
        job = self.jobs["windows-arm-cross"]
        self.assertEqual(job["strategy"]["matrix"]["target"], [
            "aarch64-windows-gnu", "aarch64-windows-msvc",
        ])
        self.assertNotIn("if", job)
        self.assertNotIn("continue-on-error", job)
        build, = [s for s in job["steps"] if s.get("run", "").startswith("zig build ")]
        self.assertIn("agentcore:sdk-check", build["run"])
        self.assertIn("-Dtarget=${{ matrix.target }}", build["run"])
        self.assertIn("-Doptimize=ReleaseSafe", build["run"])
        self.assertNotIn("if", build)
        self.assertNotIn("continue-on-error", build)
        self.assertIn("windows-arm-cross", self.jobs["publish"]["needs"])
        self.assertFalse(any(s.get("uses", "").startswith("actions/upload-artifact@")
                             for s in job["steps"]))

    def test_the_windows_arm64_sdk_is_packaged_and_run_before_it_is_published(self) -> None:
        build = self.jobs["build-windows-arm"]
        test = self.jobs["test-windows-arm"]
        self.assertEqual(build["if"], "needs.release-source.outputs.product != 'metacodes'")
        self.assertEqual(build["runs-on"], "windows-latest")
        self.assertEqual(test["runs-on"], "windows-11-arm")
        self.assertIn("build-windows-arm", test["needs"])
        archive, = [s for s in build["steps"] if "agentcore:archive" in s.get("run", "")]
        self.assertIn("agentcore:archive agentcore:runner-archive -Dtarget=aarch64-windows-msvc -Doptimize=ReleaseSafe", archive["run"])
        self.assertIn("%KERNEL_BIN_PIN%", archive["run"])
        self.assertFalse([s for s in build["steps"] if "release_archive.py" in s.get("run", "")])
        upload, = [s for s in build["steps"] if s.get("uses", "").startswith("actions/upload-artifact@")]
        download, = [s for s in test["steps"] if s.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(upload["with"]["name"], download["with"]["name"])
        self.assertTrue(upload["with"]["name"].startswith("archives-"))
        self.assertIn("scripts/ci_windows_sdk_archives.sh", test["steps"][-1]["run"])
        for job in (build, test):
            self.assertNotIn("continue-on-error", job)
            for step in job["steps"]:
                self.assertNotIn("continue-on-error", step)
        for name, need in (("npm-stage", "build-windows-arm"), ("publish", "test-windows-arm")):
            with self.subTest(job=name):
                self.assertIn(need, self.jobs[name]["needs"])
                self.assertIn(f"(needs.{need}.result == 'success' || needs.release-source.outputs.product == 'metacodes')", self.jobs[name]["if"])

    def test_only_the_packaging_legs_produce_release_archives(self) -> None:
        posix = self.jobs["build-posix"]["steps"]
        for test_job in ("test-posix", "test-windows"):
            for step in self.jobs[test_job]["steps"]:
                self.assertNotIn("release:archive", step.get("run", ""))
                self.assertFalse(step.get("uses", "").startswith("actions/upload-artifact@"))
        upload, = [s for s in posix if s.get("uses", "").startswith("actions/upload-artifact@")]
        self.assertEqual(upload["with"]["name"], "archives-${{ matrix.os }}-${{ matrix.arch }}")
        self.assertNotIn("if", upload)
        for command, condition in (
            ("zig build release:verify", "env.RELEASE_PRODUCT != 'agentcore'"),
            ("zig build agentcore:gate", None),
            ("doctor --strict", "env.RELEASE_PRODUCT != 'agentcore'"),
            ("agentcore:archive", "env.RELEASE_PRODUCT != 'metacodes'"),
        ):
            with self.subTest(command=command):
                self.assertTrue(any(command in s.get("run", "") and s.get("if") == condition
                                    for s in posix[:posix.index(upload)]))

    def test_builds_tests_and_the_draft_check_out_the_same_source_commit(self) -> None:
        pin = "${{ needs.release-source.outputs.sha }}"
        self.assertIn("sha", self.jobs["release-source"]["outputs"])
        for name in ("build-posix", "test-posix", "build-windows", "test-windows", "windows-arm-cross", "build-windows-arm", "test-windows-arm", "publish"):
            with self.subTest(job=name):
                job = self.jobs[name]
                needs = job["needs"]
                self.assertIn("release-source", [needs] if isinstance(needs, str) else needs)
                checkout, = [s for s in job["steps"] if s.get("uses", "").startswith("actions/checkout@")]
                self.assertEqual(checkout["with"]["ref"], pin)
                verify = job["steps"][job["steps"].index(checkout) + 1]
                self.assertEqual(verify["env"]["RELEASE_SHA"], pin)
                self.assertIn('test "$(git rev-parse HEAD)" = "$RELEASE_SHA"', verify["run"])
        download, = [s for s in self.jobs["publish"]["steps"]
                     if s.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(download["with"]["pattern"], "archives-*")
        self.assertNotIn("run-id", download["with"])

    @unittest.skipIf(os.name == "nt", "the draft release runs in bash on Linux")
    def test_a_whole_platform_cannot_disappear_from_the_draft(self) -> None:
        steps = self.jobs["publish"]["steps"]
        check = next(s for s in steps if s.get("name") == "Require the product's archive for every release platform")
        verify = next(s for s in steps if "agentcore_release.py verify-dist" in s.get("run", ""))
        self.assertLess(steps.index(check), steps.index(verify))
        self.assertNotIn("if", check)
        targets = ("x86_64-linux-gnu.tar.gz", "aarch64-linux-gnu.tar.gz", "x86_64-macos.tar.gz",
                   "aarch64-macos.tar.gz")
        for product, ref, prefix in (("metacodes", "0.14.0", "metacodes-0.14.0"), ("agentcore", "agentcore-v0.19.0", "metask-agentcore-0.19.0")):
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                env = dict(os.environ, RUNNER_TEMP=tmp, RELEASE_REF=ref, RELEASE_PRODUCT=product)
                archives = [dist / f"{prefix}-{target}" for target in targets]
                if product == "metacodes":
                    archives += [dist / f"{prefix}-{target[: -len('.tar.gz')]}.tar.xz" for target in targets]
                abi = "msvc" if product == "agentcore" else "gnu"
                archives.append(dist / f"{prefix}-x86_64-windows-{abi}.zip")
                if product == "metacodes":
                    lean_prefix = f"metacodes-lean-kernel-{ref}"
                    archives += [dist / f"{lean_prefix}-{target}" for target in targets]
                    archives += [dist / f"{lean_prefix}-{target[: -len('.tar.gz')]}.tar.xz" for target in targets]
                    archives.append(dist / f"{lean_prefix}-x86_64-windows-gnu.zip")
                if product == "agentcore":
                    archives.append(dist / f"{prefix}-aarch64-windows-msvc.zip")
                    archives.append(dist / "metacodes_base-0.19.0.tar.gz")
                for archive in archives:
                    archive.write_bytes(b"archive")
                subprocess.run(["bash", "-c", check["run"]], env=env, check=True)
                for archive in archives:
                    with self.subTest(product=product, missing=archive.name):
                        archive.unlink()
                        failed = subprocess.run(["bash", "-c", check["run"]], env=env, capture_output=True)
                        self.assertNotEqual(failed.returncode, 0)
                        archive.write_bytes(b"archive")

    @unittest.skipIf(os.name == "nt", "release-source runs in bash on Linux")
    def test_an_event_or_full_sha_is_immutable_and_other_refs_need_resolution(self) -> None:
        request = next(s for s in self.jobs["release-source"]["steps"] if s.get("id") == "request")
        self.assertEqual(request["env"]["REQUESTED_REF"], "${{ inputs.tag }}")
        sha = "ab" * 20
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            for event_ref, requested, expected in (
                ("refs/tags/0.14.0", "", f"sha={sha}"),
                ("refs/heads/main", "", f"sha={sha}"),
                ("refs/heads/main", "main", f"sha={sha}"),
                ("refs/heads/main", "refs/heads/main", f"sha={sha}"),
                ("refs/tags/0.14.0", "0.14.0", f"sha={sha}"),
                ("refs/heads/0.14.0", "0.14.0", "ref=refs/tags/0.14.0"),
                ("refs/heads/main", "0.14.0", "ref=refs/tags/0.14.0"),
                ("refs/heads/main", "agentcore-v0.19.0", "ref=refs/tags/agentcore-v0.19.0"),
                ("refs/heads/main", "another-branch", "ref=another-branch"),
                ("refs/heads/main", "CD" * 20, "sha=" + "cd" * 20),
            ):
                with self.subTest(event_ref=event_ref, requested=requested):
                    output.write_text("", encoding="utf-8")
                    env = dict(os.environ, GITHUB_SHA=sha, GITHUB_REF=event_ref,
                               GITHUB_REF_NAME=event_ref.split("/", 2)[-1], REQUESTED_REF=requested,
                               GITHUB_OUTPUT=str(output))
                    subprocess.run(["bash", "-c", request["run"]], env=env, check=True)
                    self.assertEqual(output.read_text().splitlines(), [expected])

    @unittest.skipIf(os.name == "nt", "release-source runs in bash on Linux")
    def test_the_ref_names_the_product_it_releases(self) -> None:
        step = next(s for s in self.jobs["release-source"]["steps"] if s.get("id") == "product")
        self.assertEqual(self.jobs["release-source"]["outputs"]["product"], "${{ steps.product.outputs.product }}")
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "output"
            for ref, expected in (
                ("0.16.0", "metacodes"),
                ("agentcore-v0.19.0", "agentcore"),
                ("main", "all"),
                ("ab" * 20, "all"),
                ("agentcore-v0.19", "all"),
                ("v0.16.0", "all"),
            ):
                with self.subTest(ref):
                    output.write_text("", encoding="utf-8")
                    env = dict(os.environ, RELEASE_REF=ref, GITHUB_OUTPUT=str(output), GITHUB_STEP_SUMMARY=str(Path(tmp) / "summary"))
                    subprocess.run(["bash", "-c", step["run"]], env=env, check=True)
                    self.assertEqual(output.read_text().splitlines(), [f"product={expected}"])

    @unittest.skipIf(os.name == "nt", "release-source runs in bash on Linux")
    def test_retry_uses_the_original_commit_and_refuses_a_missing_pin(self) -> None:
        steps = self.jobs["release-source"]["steps"]
        source = next(s for s in steps if s.get("id") == "source")
        checkout, = [s for s in steps if s.get("uses", "").startswith("actions/checkout@")]
        save, = [s for s in steps if s.get("uses", "").startswith("actions/upload-artifact@")]
        restore, = [s for s in steps if s.get("uses", "").startswith("actions/download-artifact@")]
        self.assertEqual(checkout["with"]["ref"], "${{ steps.request.outputs.sha || steps.request.outputs.ref }}")
        self.assertEqual(checkout["if"], "steps.request.outputs.sha != '' || github.run_attempt == '1'")
        self.assertEqual(save["if"], "steps.request.outputs.sha == '' && github.run_attempt == '1'")
        self.assertEqual(restore["if"], "steps.request.outputs.sha == '' && github.run_attempt != '1'")
        self.assertEqual(save["with"]["name"], restore["with"]["name"])
        self.assertEqual(restore["with"]["run-id"], "${{ github.run_id }}")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git(root, "init", "-q")
            git(root, "config", "user.email", "test@metacodes.local")
            git(root, "config", "user.name", "metacodes-test")
            git(root, "commit", "--allow-empty", "-qm", "first")
            first = git(root, "rev-parse", "HEAD")
            git(root, "tag", "-am", "annotated", "0.14.0")
            tag_object = git(root, "rev-parse", "refs/tags/0.14.0")
            output = root / "output"
            env = dict(os.environ, RUNNER_TEMP=tmp, GITHUB_OUTPUT=str(output), PINNED_SHA="",
                       GITHUB_STEP_SUMMARY=str(root / "summary"), GITHUB_RUN_ATTEMPT="1")
            subprocess.run(["bash", "-c", source["run"]], cwd=root, env=dict(env, PINNED_SHA=tag_object), check=True)
            self.assertEqual(output.read_text().splitlines(), [f"sha={first}"])
            output.write_text("", encoding="utf-8")
            subprocess.run(["bash", "-c", source["run"]], cwd=root, env=env, check=True)
            self.assertEqual(output.read_text().splitlines(), [f"sha={first}"])
            git(root, "commit", "--allow-empty", "-qm", "branch advanced")
            env["GITHUB_RUN_ATTEMPT"] = "2"
            output.write_text("", encoding="utf-8")
            wrong_checkout = subprocess.run(["bash", "-c", source["run"]], cwd=root,
                                            env=dict(env, PINNED_SHA=tag_object), capture_output=True)
            self.assertNotEqual(wrong_checkout.returncode, 0)
            self.assertEqual(output.read_text(), "")
            subprocess.run(["bash", "-c", source["run"]], cwd=root, env=env, check=True)
            self.assertEqual(output.read_text().splitlines(), [f"sha={first}"])
            pin = Path(save["with"]["path"].replace("${{ runner.temp }}", tmp))
            self.assertEqual(str(pin.parent), restore["with"]["path"].replace("${{ runner.temp }}", tmp))
            for bad_pin in ("main\n", None):
                with self.subTest(bad_pin=bad_pin):
                    if bad_pin is None:
                        pin.unlink()
                    else:
                        pin.write_text(bad_pin, encoding="utf-8")
                    output.write_text("", encoding="utf-8")
                    failed = subprocess.run(["bash", "-c", source["run"]], cwd=root, env=env, capture_output=True)
                    self.assertNotEqual(failed.returncode, 0)
                    self.assertEqual(output.read_text(), "")


class ReleaseCheckTest(Tree):
    """0.19.0 and 0.19.1: `main` changed the AgentCore inputs while the release
    PR's CI ran, so the merge was not the AgentCore its ledger entry records."""

    def cut(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.commit("release(agentcore): 0.13.0")

    def check(self, version: str = "0.13.0") -> int:
        with mock.patch("sys.stdout", io.StringIO()), mock.patch("sys.stderr", io.StringIO()) as err:
            code = release.main(["--repo-root", str(self.root), "release-check", "--version", version])
        self.err = err.getvalue()
        return code

    def test_the_cut_tree_matches_its_entry(self) -> None:
        self.cut()
        self.assertEqual(self.check(), 0, self.err)

    def test_a_change_beside_the_inputs_keeps_it(self) -> None:
        self.cut()
        (self.root / "doc" / "note.md").write_text("still not an input\n", encoding="utf-8")
        self.commit("docs: x")
        self.assertEqual(self.check(), 0, self.err)

    def test_a_changed_input_after_the_cut_is_refused(self) -> None:
        self.cut()
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("feat: x")
        self.assertEqual(self.check(), 1)
        self.assertIn("the AgentCore inputs differ", self.err)

    def test_another_version_is_refused(self) -> None:
        self.cut()
        self.assertEqual(self.check("0.13.1"), 1)
        self.assertIn("not the released 0.13.1", self.err)
        self.assertEqual(release.tag_findings(self.root, "0.13.0"), [])


FAKE_BASE_GH = r"""#!/usr/bin/env python3
import json, os, subprocess, sys
argv = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(argv) + "\n")
jq = argv[argv.index("--jq") + 1] if "--jq" in argv else None
if argv[:2] == ["pr", "list"]:
    sys.exit(subprocess.run(["jq", "-r", jq, os.environ["FAKE_GH_PULLS"]]).returncode)
if argv[0] == "api" and argv[1].endswith("/status"):
    sys.exit(subprocess.run(["jq", "-r", jq], input=os.environ["FAKE_GH_STATUS"].encode()).returncode)
if argv[0] == "api" and "/statuses/" in argv[1] or argv[:2] == ["pr", "comment"]:
    sys.exit(0)
sys.exit("unexpected gh " + " ".join(argv))
"""


@unittest.skipIf(os.name == "nt", "POSIX executable fixture")
class ReleaseBaseWorkflowTest(Tree):
    """agentcore-release-base.yml on a push to `main`: each open AgentCore
    release PR is merged with the pushed `main` and checked against its own
    ledger entry, so a stale cut turns red at once instead of after its CI."""

    STEP = "Merge each open AgentCore release PR with main and check its ledger entry"

    def setUp(self) -> None:
        super().setUp()
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        if not shutil.which("jq"):
            self.skipTest("jq is not installed")
        self.workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "agentcore-release-base.yml").read_text(encoding="utf-8"))
        git(self.root, "checkout", "-q", "-b", "release/agentcore-0.13.0")
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.head = self.commit("release(agentcore): 0.13.0")
        git(self.root, "update-ref", "refs/pull/7/head", self.head)
        git(self.root, "checkout", "-q", "main")

    def run_step(self, pulls, status=None):
        script = next(s["run"] for s in self.workflow["jobs"]["check"]["steps"] if s.get("name") == self.STEP)
        tmp = Path(self._tmp.name)
        work = tmp / "work"
        shutil.rmtree(work, ignore_errors=True)
        subprocess.run(["git", "clone", "-q", str(self.root), str(work)], check=True)
        (work / "scripts").symlink_to(ROOT / "scripts")
        bindir = tmp / "bin"
        bindir.mkdir(exist_ok=True)
        (bindir / "gh").write_text(FAKE_BASE_GH, encoding="utf-8")
        (bindir / "gh").chmod(0o755)
        (tmp / "pulls.json").write_text(json.dumps(pulls), encoding="utf-8")
        log = tmp / "calls.jsonl"
        log.write_text("", encoding="utf-8")
        runner_temp = tmp / "runner"
        runner_temp.mkdir(exist_ok=True)
        env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_GH_LOG=str(log), FAKE_GH_PULLS=str(tmp / "pulls.json"),
                   FAKE_GH_STATUS=json.dumps({"statuses": [{"context": "agentcore-release-base", "state": status}] if status else []}),
                   GH_REPO="o/r", MAIN_SHA=git(self.root, "rev-parse", "main"), RUNNER_TEMP=str(runner_temp),
                   GITHUB_SERVER_URL="https://github.com", GITHUB_RUN_ID="1",
                   GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        proc = subprocess.run(["bash", "-c", script], cwd=str(work), env=env, capture_output=True, text=True)
        calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
        self.statuses = [arg.split("=", 1)[1] for c in calls if c[0] == "api" and "/statuses/" in c[1] for arg in c if arg.startswith("state=")]
        self.status_urls = [c[1] for c in calls if c[0] == "api" and "/statuses/" in c[1]]
        self.comments = [c for c in calls if c[:2] == ["pr", "comment"]]
        return proc

    def pr(self, **changes):
        pr = {"number": 7, "title": "release(agentcore): 0.13.0", "isCrossRepository": False}
        pr.update(changes)
        return pr

    def test_a_release_pr_that_still_matches_main_is_green(self) -> None:
        (self.root / "doc" / "note.md").write_text("docs only\n", encoding="utf-8")
        self.commit("docs: x")
        proc = self.run_step([self.pr()])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual((self.statuses, self.status_urls), (["success"], [f"repos/o/r/statuses/{self.head}"]))
        self.assertEqual(self.comments, [])

    def test_main_changing_an_input_turns_it_red_and_says_so_once(self) -> None:
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("feat: x")
        proc = self.run_step([self.pr()])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.statuses, ["failure"])
        self.assertEqual(len(self.comments), 1)
        self.assertIn("the AgentCore inputs differ", self.comments[0][self.comments[0].index("--body") + 1])
        self.run_step([self.pr()], status="failure")
        self.assertEqual((self.statuses, self.comments), (["failure"], []))

    def test_a_conflict_with_main_turns_it_red(self) -> None:
        (self.root / contract.SDK_CHANGELOG).write_text("# AgentCore changelog\n\nrewritten on main\n", encoding="utf-8")
        self.commit("docs: rewrite the changelog")
        proc = self.run_step([self.pr()])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(self.statuses, ["failure"])
        self.assertIn("no longer merges cleanly", self.comments[0][self.comments[0].index("--body") + 1])

    def test_other_prs_are_left_alone(self) -> None:
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("feat: x")
        proc = self.run_step([self.pr(title="release: 0.16.0"), self.pr(isCrossRepository=True)])
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("no open AgentCore release PR", proc.stdout)
        self.assertEqual((self.statuses, self.comments), ([], []))


@unittest.skipIf(os.name == "nt", "POSIX executable fixture")
class ReleaseTagLedgerStepTest(Tree):
    """release-tag.yml after tagging an AgentCore release: 0.19.0 merged with
    #1169 inside, and release.yml built it until a maintainer cancelled it."""

    STEP = "AgentCore inputs at the merge commit must match the ledger"

    def run_step(self):
        try:
            import yaml
        except ImportError:  # requirements-dev.txt
            self.skipTest("PyYAML is not installed")
        workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "release-tag.yml").read_text(encoding="utf-8"))
        script = next(s["run"] for s in workflow["jobs"]["tag"]["steps"] if s.get("name") == self.STEP)
        tmp = Path(self._tmp.name)
        (self.root / "scripts").symlink_to(ROOT / "scripts")
        bindir = tmp / "bin"
        bindir.mkdir()
        (bindir / "gh").write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$FAKE_GH_LOG"\n', encoding="utf-8")
        (bindir / "gh").chmod(0o755)
        log = tmp / "gh.log"
        env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_GH_LOG=str(log), GH_REPO="o/r",
                   MERGE_SHA=git(self.root, "rev-parse", "HEAD"), VERSION="0.13.0", PR_NUMBER="1168")
        proc = subprocess.run(["bash", "-c", script], cwd=str(self.root), env=env, capture_output=True, text=True)
        return proc, log.read_text(encoding="utf-8").splitlines() if log.exists() else []

    def test_a_merge_that_matches_its_entry_goes_on_to_the_build(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        self.commit("release(agentcore): 0.13.0")
        proc, gh = self.run_step()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(gh, [])

    def test_a_merge_with_changed_inputs_starts_no_build_and_says_why(self) -> None:
        release.apply_cut(self.root, "0.13.0", "2026-11-01")
        (self.root / "src" / "lib.zig").write_text("pub const x = 2;\n", encoding="utf-8")
        self.commit("release(agentcore): 0.13.0 (squashed onto a newer main)")
        proc, gh = self.run_step()
        self.assertEqual(proc.returncode, 1)
        self.assertIn("the AgentCore inputs differ", proc.stderr)
        self.assertEqual(gh[:5], ["pr", "comment", "1168", "--repo", "o/r"])
        self.assertIn("`release.yml` was not started", "\n".join(gh))


class InstalledTuiStartsWorkflowTest(unittest.TestCase):
    STEP = "The installed terminal interface starts"
    CASES = (
        ("0.17.0", "metacodes 0.17.0", 0, True),
        ("0.17.1-dev+0123456789ab", "metacodes 0.17.1-dev+0123456789ab", 0, True),
        ("0.17.1-dev+0123456789ab", "metacodes 0.17.1-dev", 0, False),
        ("0.17.0", "metacodes 0.16.0", 0, False),
        ("0.17.0", "metacodes 0.17.0", 3, False),
        ("0.17.0", None, 0, False),
    )

    @classmethod
    def setUpClass(cls) -> None:
        import yaml

        cls.jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8"))["jobs"]

    def step(self, job: str) -> dict:
        steps = self.jobs[job]["steps"]
        names = [step.get("name") for step in steps]
        at = names.index(self.STEP)
        self.assertEqual(names[at - 1], "The archive installs")
        return steps[at]

    def test_every_native_cli_job_starts_the_installed_interface(self) -> None:
        for job, shell in (("build-posix", "bash"), ("build-windows", "pwsh")):
            with self.subTest(job=job):
                step = self.step(job)
                self.assertEqual(step["if"], "env.RELEASE_PRODUCT != 'agentcore'")
                self.assertEqual(step["shell"], shell)
                self.assertNotIn("continue-on-error", step)
        self.assertEqual({row["os"] for row in self.jobs["build-posix"]["strategy"]["matrix"]["include"]}, {"Linux", "macOS"})

    def run_step(self, argv: list[str], exe: str, version: str, printed: str | None, code: int) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            prefix = Path(tmp) / "installed"
            (prefix / "bin").mkdir(parents=True)
            (prefix / "manifest.json").write_text(json.dumps({"release": {"version": version}}), encoding="utf-8")
            if printed is not None:
                tui = prefix / "bin" / exe
                tui.write_text(f"#!/bin/sh\n[ \"$*\" = --version ] || exit 9\necho '{printed}'\nexit {code}\n", encoding="utf-8")
                tui.chmod(0o755)
            return subprocess.run(argv, env=dict(os.environ, RUNNER_TEMP=tmp), capture_output=True, text=True)

    def check(self, argv: list[str], exe: str) -> None:
        for version, printed, code, starts in self.CASES:
            with self.subTest(version=version, printed=printed, code=code):
                proc = self.run_step(argv, exe, version, printed, code)
                self.assertEqual(proc.returncode == 0, starts, proc.stdout + proc.stderr)

    @unittest.skipIf(os.name == "nt", "the POSIX units run it in bash")
    def test_the_posix_step_requires_the_release_version(self) -> None:
        script = self.step("build-posix")["run"]
        self.check(["bash", "-c", script], "metacodes")

    @unittest.skipIf(os.name == "nt" or shutil.which("pwsh") is None, "needs pwsh and a shell script standing in for the .exe")
    def test_the_windows_step_requires_the_release_version(self) -> None:
        script = "$ErrorActionPreference = 'stop'\n" + self.step("build-windows")["run"]
        self.check(["pwsh", "-NoProfile", "-NonInteractive", "-Command", script], "metacodes.exe")


class InstalledTuiFirstFrameWorkflowTest(unittest.TestCase):
    STEP = "The installed terminal interface draws its first frame"
    SCRIPT = ROOT / "apps/cli/tui-rs/scripts/first-frame.sh"
    NAME = "the_installed_tui_draws_its_first_frame_and_exits"

    @classmethod
    def setUpClass(cls) -> None:
        import yaml

        cls.jobs = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8"))["jobs"]

    def test_every_native_cli_job_draws_the_installed_interface_after_it_starts(self) -> None:
        for job, exe in (("build-posix", "metacodes"), ("build-windows", "metacodes.exe")):
            with self.subTest(job=job):
                steps = self.jobs[job]["steps"]
                names = [step.get("name") for step in steps]
                at = names.index(self.STEP)
                self.assertEqual(names[at - 1], "The installed terminal interface starts")
                step = steps[at]
                self.assertEqual(step["if"], "env.RELEASE_PRODUCT != 'agentcore'")
                self.assertEqual(step["shell"], "bash")
                self.assertEqual(step["timeout-minutes"], 20)
                self.assertNotIn("continue-on-error", step)
                self.assertIn('rustup toolchain install "$TUI_RUST_TOOLCHAIN" --profile minimal', step["run"])
                self.assertEqual(step["env"]["RUSTUP_TOOLCHAIN"], "${{ env.TUI_RUST_TOOLCHAIN }}")
                self.assertEqual(step["env"]["CARGO_TARGET_DIR"], "${{ runner.temp }}/tui-first-frame")
                self.assertIn(f'apps/cli/tui-rs/scripts/first-frame.sh "$RUNNER_TEMP/installed/bin/{exe}"', step["run"])

    def test_the_script_names_the_test_the_crate_has(self) -> None:
        script = self.SCRIPT.read_text(encoding="utf-8")
        self.assertIn(f"name={self.NAME}\n", script)
        test = (ROOT / "apps/cli/tui-rs/tests/installed_first_frame.rs").read_text(encoding="utf-8")
        self.assertIn(f"fn {self.NAME}()", test)

    @unittest.skipIf(os.name == "nt", "a shell script stands in for cargo")
    def test_the_script_passes_only_when_the_test_ran_and_passed_on_that_binary(self) -> None:
        cases = (
            ("ok", True, True),
            ("ok", False, False),
            ("fail", True, False),
            ("none", True, False),
            ("wrong-binary", True, False),
        )
        for mode, exists, passes in cases:
            with self.subTest(mode=mode, exists=exists), tempfile.TemporaryDirectory() as tmp:
                bindir = Path(tmp) / "bin"
                bindir.mkdir()
                cargo = bindir / "cargo"
                cargo.write_text(
                    "#!/bin/sh\n"
                    "[ \"$TTY_SKIP_MODEL\" = 1 ] || exit 7\n"
                    "case \"$FAKE_MODE\" in\n"
                    f"  ok) [ \"$METACODES_TUI_INSTALLED\" = \"$FAKE_TUI\" ] && echo 'test {self.NAME} ... ok' && exit 0; exit 8 ;;\n"
                    f"  wrong-binary) [ \"$METACODES_TUI_INSTALLED\" = \"$FAKE_TUI\" ] || exit 8; echo 'test other ... ok'; exit 0 ;;\n"
                    f"  fail) echo 'test {self.NAME} ... FAILED'; exit 101 ;;\n"
                    "  none) echo 'running 0 tests'; exit 0 ;;\n"
                    "esac\n",
                    encoding="utf-8")
                cargo.chmod(0o755)
                tui = Path(tmp) / "installed" / "bin" / "metacodes-tui"
                tui.parent.mkdir(parents=True)
                if exists:
                    tui.write_text("", encoding="utf-8")
                env = dict(os.environ, PATH=f"{bindir}{os.pathsep}{os.environ['PATH']}", FAKE_MODE=mode, FAKE_TUI=str(tui))
                env.pop("TTY_SKIP_MODEL", None)
                env.pop("METACODES_TUI_INSTALLED", None)
                proc = subprocess.run(["bash", str(self.SCRIPT), str(tui)], env=env, capture_output=True, text=True)
                self.assertEqual(proc.returncode == 0, passes, proc.stdout + proc.stderr)


class BasePackageArchiveTest(Tree):
    def test_rewrite_base_zon_vendors_hl_and_rejects_escaping_paths(self) -> None:
        original = (self.root / "packages/base/build.zig.zon").read_text(encoding="utf-8")
        rewritten = release.rewrite_base_zon(original)
        self.assertIn('.hl = .{ .path = "vendor/highlight-zig" }', rewritten)
        self.assertIn('"LICENSE",', rewritten)
        self.assertIn('"vendor/highlight-zig",', rewritten)
        self.assertNotIn("../../lib/highlight-zig", rewritten)

        with self.assertRaisesRegex(common.CutError, "expected one .hl path dependency"):
            release.rewrite_base_zon('.{ .paths = .{ "build.zig" }, .dependencies = .{} }\n')

        extra_escape = original.replace(
            '.hl = .{ .path = "../../lib/highlight-zig" },',
            '.hl = .{ .path = "../../lib/highlight-zig" },\n        .other = .{ .path = "../other" },',
        )
        with self.assertRaisesRegex(common.CutError, "non-self-contained .path dependencies"):
            release.rewrite_base_zon(extra_escape)

        abs_escape = original.replace(
            '.hl = .{ .path = "../../lib/highlight-zig" },',
            '.hl = .{ .path = "../../lib/highlight-zig" },\n        .other = .{ .path = "/tmp/other" },',
        )
        with self.assertRaisesRegex(common.CutError, "non-self-contained .path dependencies"):
            release.rewrite_base_zon(abs_escape)

    def test_package_base_layout_normalizes_text_keeps_binary_and_is_reproducible(self) -> None:
        (self.root / "packages/base/src/root.zig").write_bytes(b"pub const base_ok = true;\r\n")
        (self.root / "lib/highlight-zig/src/blob.bin").write_bytes(b"\x00\r\n\x01")
        self.commit("test: crlf text and binary blob")

        dist1 = Path(self._tmp.name) / "dist1"
        dist2 = Path(self._tmp.name) / "dist2"
        a1 = release.package_base(self.root, dist1, version="0.13.0")
        a2 = release.package_base(self.root, dist2, version="0.13.0")
        self.assertEqual(a1.name, "metacodes_base-0.13.0.tar.gz")
        self.assertEqual(a1.read_bytes(), a2.read_bytes())
        self.assertEqual((dist1 / f"{a1.name}.sha256").read_bytes(), (dist2 / f"{a2.name}.sha256").read_bytes())

        members = release.read_archive(a1)
        prefix = "metacodes_base-0.13.0/"
        self.assertEqual(members[f"{prefix}LICENSE"], b"MIT\n")
        self.assertEqual(members[f"{prefix}src/root.zig"], b"pub const base_ok = true;\n")
        self.assertEqual(members[f"{prefix}vendor/highlight-zig/src/blob.bin"], b"\x00\r\n\x01")
        self.assertIn(f"{prefix}vendor/highlight-zig/build.zig.zon", members)
        self.assertNotIn(f"{prefix}src/code/runtime.zig", members)
        self.assertNotIn(f"{prefix}vendor/highlight-zig/.gitignore", members)
        zon_text = members[f"{prefix}build.zig.zon"].decode("utf-8")
        self.assertIn('"LICENSE"', zon_text)
        self.assertIn('"vendor/highlight-zig"', zon_text)

    def test_package_base_default_version_uses_dev_commit_and_sdk_manifest(self) -> None:
        head = git(self.root, "rev-parse", "HEAD")
        dist = Path(self._tmp.name) / "dist-dev"
        archive = release.package_base(self.root, dist)
        self.assertEqual(archive.name, f"metacodes_base-0.13.0-dev+{head[:12]}.tar.gz")

        sdk_prefix = Path(self._tmp.name) / "sdk"
        bundle_dir = sdk_prefix / "agentcore" / "bundle"
        bundle_dir.mkdir(parents=True)
        (bundle_dir / "manifest.json").write_text(json.dumps({"version": "0.13.0"}), encoding="utf-8")
        dist_sdk = Path(self._tmp.name) / "dist-sdk"
        archive_sdk = release.package_base(self.root, dist_sdk, sdk_prefix=sdk_prefix)
        self.assertEqual(archive_sdk.name, "metacodes_base-0.13.0.tar.gz")

    def test_package_base_refuses_missing_root_license(self) -> None:
        git(self.root, "rm", "LICENSE")
        self.commit("test: drop root license")
        with self.assertRaisesRegex(common.CutError, "missing required file LICENSE"):
            release.package_base(self.root, Path(self._tmp.name) / "dist-nolicense", version="0.13.0")

    @unittest.skipIf(os.name == "nt", "symlink test runs on POSIX")
    def test_package_base_refuses_symlinks(self) -> None:
        link = self.root / "packages/base/src/escape.zig"
        link.symlink_to(self.root / "LICENSE")
        self.commit("test: symlink in base")
        with self.assertRaisesRegex(common.CutError, "cannot archive symlink"):
            release.package_base(self.root, Path(self._tmp.name) / "dist-sym", version="0.13.0")

    def test_real_repo_base_archive_fetches_and_runs_consumer(self) -> None:
        zig = shutil.which("zig")
        if zig is None:
            self.skipTest("zig is not installed")
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            dist = tmp_path / "dist"
            archive = release.package_base(ROOT, dist, version="0.0.0-test")
            had_zig_pkg = (ROOT / "zig-pkg").exists()
            package_hash = release.verify_base_consumer(ROOT, archive, tmp_path / "consumer", zig=zig)
            self.assertTrue(package_hash.startswith("metacodes_base-"), package_hash)
            if not had_zig_pkg:
                self.assertFalse((ROOT / "zig-pkg").exists())


if __name__ == "__main__":
    unittest.main()
