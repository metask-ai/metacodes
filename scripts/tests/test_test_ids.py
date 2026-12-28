import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import yaml

from scripts import test_id_baseline as baseline
from scripts import test_id_inventory as inventory
from scripts.test_id_replay import replay_steps
from scripts import test_ids

ROOT = Path(__file__).resolve().parents[2]


def ids(*lines):
    return test_ids.parse_ids("".join(line + "\n" for line in lines))


def raw(*records, root=""):
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "zig-suite-Debug--1.tsv").write_text(f"root\t{root}\n" + "".join(f"pass\t{name}\n" for name in records),
                                                       encoding="utf-8")
        return test_ids.collect(Path(tmp))[0]


def missing(base, head, renamed=(), removed=None):
    return [change.key for change in test_ids.compare(base, head, list(renamed), removed or {}).missing]


class EntryTest(unittest.TestCase):
    def test_a_zig_entry_is_the_test_name_and_its_file(self):
        self.assertEqual(test_ids.zig_entry("core.agent_loop.test.stops at max turns"), ("zig:stops at max turns", "core.agent_loop"))
        self.assertEqual(test_ids.zig_entry("main.S.test.in struct"), ("zig:in struct", "main.S"))
        self.assertEqual(test_ids.zig_entry("sub.b.test.name with .test. inside"), ("zig:name with .test. inside", "sub.b"))
        self.assertEqual(test_ids.zig_entry("main.decltest.foo"), ("zig:decltest foo", "main"))
        self.assertEqual(test_ids.zig_entry("sub.b.test_3"), ("zig:<unnamed>", "sub.b"))

    def test_the_test_root_qualifies_the_namespace(self):
        self.assertEqual(test_ids.zig_entry("platform.process.test.echo", "src"), ("zig:echo", "src.platform.process"))
        self.assertEqual(test_ids.zig_entry("process.test.echo", "src/platform"), ("zig:echo", "src.platform.process"))
        self.assertEqual(test_ids.python_entry("test_analysis.AnalysisTest.test_x", "scripts/eval/tests"),
                         ("py:AnalysisTest.test_x", "scripts.eval.tests.test_analysis"))

    def test_a_python_entry_is_the_class_method_and_its_module(self):
        self.assertEqual(test_ids.python_entry("scripts.tests.test_ci_scope.ScopeTest.test_docs"), ("py:ScopeTest.test_docs", "scripts.tests.test_ci_scope"))
        self.assertEqual(test_ids.python_entry("test_analysis.AnalysisTest.test_x"), ("py:AnalysisTest.test_x", "test_analysis"))


class CollectTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.raw = Path(self.tmp.name)

    def write(self, name, text):
        (self.raw / name).write_text(text, encoding="utf-8")

    def test_records_become_sorted_counts_with_skips_apart(self):
        self.write("zig-metacodes-core-test-Debug-0of2--a1.tsv", "root\tsrc\npass\tcore.a.test.same name\nskip\tcore.b.test.skipped\n")
        self.write("zig-metacodes-core-test-Debug-1of2--b2.tsv", "root\tsrc\npass\ttools.a.test.same name\npass\tcore.a.test_0\n")
        self.write("zig-provider-test-Debug--c3.tsv", "root\tsrc/provider\npass\tcapability.test.unique\n")
        self.write("py-scripts-tests--abc.tsv", "root\t\npass\tscripts.tests.test_x.XTest.test_one\n")
        counts, sources = test_ids.collect(self.raw)
        self.assertEqual(test_ids.format_ids(counts),
                         "py:XTest.test_one\tscripts.tests.test_x\tpass\t1\n"
                         "zig:<unnamed>\tsrc.core.a\tpass\t1\n"
                         "zig:same name\tsrc.core.a\tpass\t1\n"
                         "zig:same name\tsrc.tools.a\tpass\t1\n"
                         "zig:skipped\tsrc.core.b\tskip\t1\n"
                         "zig:unique\tsrc.provider.capability\tpass\t1\n")
        self.assertEqual(sources, {"zig-metacodes-core-test-Debug": Counter({"pass": 3, "skip": 1}),
                                   "zig-provider-test-Debug": Counter({"pass": 1}),
                                   "py-scripts-tests": Counter({"pass": 1})})

    def test_a_failed_run_is_not_a_test_id_set(self):
        self.write("zig-suite-Debug--1.tsv", "root\tsrc\nfail\tcore.a.test.broken\n")
        with self.assertRaisesRegex(test_ids.TestIdError, "1 tests failed"):
            test_ids.collect(self.raw)

    def test_malformed_and_missing_records_fail(self):
        with self.assertRaisesRegex(test_ids.TestIdError, "no test ID records"):
            test_ids.collect(self.raw)
        self.write("zig-suite-Debug--1.tsv", "root\tsrc\nok core.a.test.x\n")
        with self.assertRaisesRegex(test_ids.TestIdError, "malformed record"):
            test_ids.collect(self.raw)
        self.write("zig-suite-Debug--1.tsv", "pass\tcore.a.test.x\n")
        with self.assertRaisesRegex(test_ids.TestIdError, "without the test root"):
            test_ids.collect(self.raw)

    def test_a_unittest_run_records_what_it_ran(self):
        with tempfile.TemporaryDirectory() as tmp:
            suite_dir = Path(tmp) / "suite"
            suite_dir.mkdir()
            (suite_dir / "test_sample.py").write_text(
                "import unittest\n"
                "class SampleTest(unittest.TestCase):\n"
                "    def test_runs(self):\n        pass\n"
                "    @unittest.skip('no')\n    def test_skipped(self):\n        pass\n",
                encoding="utf-8")
            raw_dir = Path(tmp) / "raw"
            raw_dir.mkdir()
            program = ("import sys, unittest\nsys.path.insert(0, sys.argv[1])\nfrom scripts import test_ids\n"
                       "suite = unittest.defaultTestLoader.discover(sys.argv[2])\n"
                       "unittest.TextTestRunner(resultclass=test_ids.recording_result_class('sample', 'suite')).run(suite)\n")
            subprocess.run([sys.executable, "-c", program, str(ROOT), str(suite_dir)], check=True, capture_output=True,
                           env={**os.environ, test_ids.IDS_DIR_ENV: str(raw_dir)})
            counts, sources = test_ids.collect(raw_dir)
        self.assertEqual(test_ids.format_ids(counts),
                         "py:SampleTest.test_runs\tsuite.test_sample\tpass\t1\npy:SampleTest.test_skipped\tsuite.test_sample\tskip\t1\n")
        self.assertEqual(list(sources), ["py-sample"])

    def test_without_the_directory_nothing_is_recorded(self):
        with mock.patch.dict(os.environ, {test_ids.IDS_DIR_ENV: ""}):
            self.assertIsNone(test_ids.recording_result_class("sample"))


class CompareTest(unittest.TestCase):
    BASE = ids("zig:a\tx\tpass\t1", "zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1",
               "tty:test_t\ttest_menu\tlisted\t1")

    def test_moving_a_file_changes_nothing(self):
        base = raw("core.x.test.a", "core.x.test.b", "core.x.test.b")
        self.assertEqual(missing(base, raw("kernel.x.test.a", "kernel.x.test.b", "kernel.x.test.b")), [])
        self.assertEqual(missing(base, raw("core.y.test.a", "core.y.test.b", "core.y.test.b")), [])

    def test_a_deleted_test_is_missing(self):
        head = ids("zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1")
        result = test_ids.compare(self.BASE, head, [], {})
        self.assertEqual([change.key for change in result.missing], ["zig:a"])
        self.assertIn("zig:a", test_ids.render(result, self.BASE, head, "", True))

    def test_one_of_two_same_named_tests_deleted_is_missing(self):
        self.assertEqual(missing(raw("x.a.test.dup", "x.b.test.dup"), raw("x.a.test.dup")), ["zig:dup @x.b"])

    def test_a_same_count_swap_of_unnamed_tests_is_missing(self):
        self.assertEqual(missing(raw("core.a.test_0", "core.b.test_0"), raw("core.b.test_0", "core.c.test_0")), ["zig:<unnamed> @core.a"])

    def test_a_swap_between_same_named_files_in_other_directories_is_missing(self):
        base = raw("provider.openai.root.test_0", "provider.anthropic.root.test_0")
        head = raw("provider.anthropic.root.test_0", "provider.gemini.root.test_0")
        self.assertEqual(missing(base, head), ["zig:<unnamed> @provider.openai.root"])

    def test_one_file_compiled_into_two_roots_is_one_place(self):
        def run(cc_names, platform_names):
            cc, platform = raw(*cc_names, root="src"), raw(*platform_names, root="src/platform")
            return Counter(cc) + Counter(platform)

        base = run(["platform.process.test_0", "platform.fs.test_0"], ["process.test_0", "fs.test_0"])
        self.assertEqual(test_ids.locations(base), {"zig:<unnamed>": {"src.platform.process", "src.platform.fs"}})
        head = run(["base.platform.process.test_0", "base.platform.fs.test_0"], ["process.test_0", "fs.test_0"])
        self.assertEqual(missing(base, head), ["zig:<unnamed> @src.platform.fs", "zig:<unnamed> @src.platform.process"])
        self.assertEqual(missing(base, head, [("@src.platform", "@src.base.platform")]), [])

    def test_a_new_file_whose_namespace_ends_like_another_is_not_that_file(self):
        self.assertEqual(missing(raw("a.test.dup", "b.test.dup"), raw("a.test.dup", "b.test.dup", "sub.a.test.dup")), [])
        self.assertEqual(missing(raw("root.test_0", "alpha.root.test_0"), raw("alpha.root.test_0", "beta.alpha.root.test_0")),
                         ["zig:<unnamed> @root"])

    def test_a_partial_move_keeps_every_run_of_the_test(self):
        base = raw("old.test.a", "old.test.a")
        head = raw("old.test.a", "new.test.a")
        self.assertEqual(missing(base, head, [("@old", "@new")]), [])

    def test_a_directory_move_is_explained_by_one_namespace_entry(self):
        base = raw("core.tools.a.test_0", "core.tools.b.test_0", "core.c.test_0")
        head = raw("coding.tools.a.test_0", "coding.tools.b.test_0", "core.c.test_0")
        result = test_ids.compare(base, head, [("@core.tools", "@coding.tools"), ("@gone", "@elsewhere")], {})
        self.assertEqual((result.missing, result.unused), ([], ["tests/test_ids/renamed.tsv: @gone → @elsewhere"]))

    def test_a_same_count_swap_of_same_named_tests_is_missing(self):
        self.assertEqual(missing(raw("x.a.test.dup", "x.b.test.dup"), raw("x.b.test.dup", "x.c.test.dup")), ["zig:dup @x.a"])

    def test_a_new_test_with_an_existing_name_does_not_hide_or_fake_a_loss(self):
        self.assertEqual(missing(raw("x.a.test.dup"), raw("x.a.test.dup", "x.b.test.dup")), [])
        self.assertEqual(missing(raw("x.a.test.dup"), raw("x.c.test.dup", "x.b.test.dup")), ["zig:dup @x.a"])

    def test_a_moved_same_named_test_is_explained_by_a_rename(self):
        base, head = raw("x.a.test.dup", "x.b.test.dup"), raw("x.b.test.dup", "x.a2.test.dup")
        result = test_ids.compare(base, head, [("zig:dup @x.a", "zig:dup @x.a2")], {})
        self.assertEqual((result.missing, [change.key for change in result.renamed]), ([], ["zig:dup @x.a"]))

    def test_a_test_that_now_skips_no_longer_runs(self):
        head = ids("zig:a\tx\tskip\t1", "zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1")
        result = test_ids.compare(self.BASE, head, [], {})
        self.assertEqual([(change.key, change.note) for change in result.missing], [("zig:a", "no longer runs")])

    def test_a_skipped_test_that_now_runs_is_added(self):
        head = ids("zig:a\tx\tpass\t1", "zig:b\tx\tpass\t2", "zig:c\ty\tpass\t1", "py:T.test_x\ttest_t\tpass\t1")
        result = test_ids.compare(self.BASE, head, [], {})
        self.assertEqual((result.missing, [change.key for change in result.added]), ([], ["zig:c"]))

    def test_a_rename_entry_explains_a_renamed_test(self):
        head = ids("zig:a2\tx\tpass\t1", "zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1")
        result = test_ids.compare(self.BASE, head, [("zig:a", "zig:a2")], {})
        self.assertEqual((result.missing, result.added), ([], []))
        self.assertEqual([(change.key, change.head) for change in result.renamed], [("zig:a", (1, 0))])

    def test_a_rename_to_a_test_that_does_not_run_explains_nothing(self):
        head = ids("zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1")
        result = test_ids.compare(self.BASE, head, [("zig:a", "zig:a2")], {"py:T.test_gone": "reason"})
        self.assertEqual([change.key for change in result.missing], ["zig:a"])
        self.assertEqual(len(result.unused), 2)

    def test_a_removed_entry_explains_a_deleted_test(self):
        head = ids("zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1")
        result = test_ids.compare(self.BASE, head, [], {"zig:a": "duplicate of zig:b", "py:T.test_x": "script deleted"})
        self.assertEqual(result.missing, [])
        self.assertEqual([change.note for change in result.removed], ["script deleted", "duplicate of zig:b"])

    def test_tty_cases_are_reported_not_enforced(self):
        head = ids("zig:a\tx\tpass\t1", "zig:b\tx\tpass\t2", "zig:c\ty\tskip\t1", "py:T.test_x\ttest_t\tpass\t1",
                   "tty:test_u\ttest_menu\tlisted\t1")
        result = test_ids.compare(self.BASE, head, [], {})
        self.assertEqual((result.missing, result.tty_missing, result.tty_added), ([], ["tty:test_t"], ["tty:test_u"]))

    def test_cli_compare_fails_only_when_enforced(self):
        with tempfile.TemporaryDirectory() as tmp:
            base, head = Path(tmp) / "base.tsv", Path(tmp) / "head.tsv"
            base.write_text(test_ids.format_ids(self.BASE), encoding="utf-8")
            head.write_text("zig:b\tx\tpass\t2\n", encoding="utf-8")
            argv = ["compare", "--base", str(base), "--head", str(head), "--root", tmp]
            with mock.patch("sys.stdout"):
                self.assertEqual(test_ids.main(argv), 0)
                self.assertEqual(test_ids.main(argv + ["--enforce"]), 1)


class ExplanationTest(unittest.TestCase):
    def write(self, root, renamed="", removed=""):
        for rel, text in ((test_ids.RENAMED, renamed), (test_ids.REMOVED, removed)):
            (Path(root) / rel).parent.mkdir(parents=True, exist_ok=True)
            (Path(root) / rel).write_text(text, encoding="utf-8")

    def check(self, renamed="", removed=""):
        with tempfile.TemporaryDirectory() as tmp:
            self.write(tmp, renamed, removed)
            return test_ids.read_explanations(Path(tmp))

    def test_well_formed_files_parse(self):
        self.assertEqual(self.check("zig:a\tzig:b\n", "py:T.test_x\tthe script is gone\n"),
                         ([("zig:a", "zig:b")], {"py:T.test_x": "the script is gone"}))

    def test_malformed_files_fail(self):
        for renamed, removed, message in (
            ("zig:a zig:b\n", "", "expected"),
            ("", "zig:a\t\n", "expected"),
            ("a\tzig:b\n", "", "does not start"),
            ("zig:a\tzig:a\n", "", "renamed to itself"),
            ("zig:a\tpy:T.a\n", "", "different kinds"),
            ("@core\tzig:a\n", "", "mixes a namespace move"),
            ("", "@core\treason\n", "does not start"),
            ("", "zig:a\tx\nzig:a\ty\n", "listed twice"),
        ):
            with self.subTest(renamed=renamed, removed=removed):
                with self.assertRaisesRegex(test_ids.TestIdError, message):
                    self.check(renamed, removed)

    def test_only_explanations_added_since_the_base_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            def git(*argv):
                subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *argv], cwd=tmp, check=True, capture_output=True)
            git("init", "-q")
            self.write(tmp, "zig:old\tzig:new\n", "zig:dup @x.a\tmerged into b\n")
            git("add", "-A")
            git("commit", "-qm", "base")
            self.write(tmp, "zig:old\tzig:new\nzig:x\tzig:y\n", "zig:dup @x.a\tmerged into b\nzig:gone\tobsolete\n")
            renamed, removed = test_ids.read_explanations(Path(tmp), "HEAD")
        self.assertEqual((renamed, removed), ([("zig:x", "zig:y")], {"zig:gone": "obsolete"}))
        base, head = raw("x.a.test.dup", "x.b.test.dup", "x.c.test.dup"), raw("x.b.test.dup")
        self.assertEqual(missing(base, head, renamed, removed), ["zig:dup @x.a", "zig:dup @x.c"])

    def test_the_repository_files_are_well_formed(self):
        self.assertEqual(test_ids.main(["check"]), 0)


class BaseTest(unittest.TestCase):
    def query(self, path):
        if "/commits/" in path:
            return [{"merged_at": "x", "merge_commit_sha": "b" * 40, "head": {"sha": "h" * 40}}]
        if "event=pull_request" in path:
            return {"workflow_runs": [{"id": 7}]}
        if "head_sha=" in path:
            return {"workflow_runs": []}
        return {"workflow_runs": [{"id": 9, "created_at": "2026-11-24"}]}

    def test_the_base_pull_requests_run_on_the_same_tree_is_used(self):
        found = {7: (ids("zig:a\tx\tpass\t1"), {"tree": "t"})}
        base = test_ids.find_base("o/r", "b" * 40, "t", self.query, lambda repo, run: found.get(run))
        self.assertEqual((base.counts, base.exact), (ids("zig:a\tx\tpass\t1"), True))
        self.assertIn("run 7 on the same tree", base.note)

    def test_another_tree_falls_back_to_mains_latest_run_for_a_report_only(self):
        found = {7: (ids("zig:a\tx\tpass\t1"), {"tree": "other"}), 9: (ids("zig:b\tx\tpass\t1"), {"tree": "u", "commit": "c" * 40})}
        base = test_ids.find_base("o/r", "b" * 40, "t", self.query, lambda repo, run: found.get(run))
        self.assertEqual((base.counts, base.exact), (ids("zig:b\tx\tpass\t1"), False))
        head = ids("zig:b\tx\tpass\t1")
        report, failed = test_ids.ci_report(head, base, [], {}, enforced=False)
        self.assertFalse(failed)
        self.assertIn("main's run 9", report)
        report, failed = test_ids.ci_report(head, base, [], {}, enforced=True)
        self.assertTrue(failed)
        self.assertIn("only with IDs recorded on its base's own tree", report)

    def test_an_exact_base_fails_a_migration_pr_only_when_a_test_is_missing(self):
        base = test_ids.Base(ids("zig:a\tx\tpass\t1", "zig:b\tx\tpass\t1"), "", True)
        self.assertFalse(test_ids.ci_report(ids("zig:a\tx\tpass\t1"), base, [], {}, enforced=False)[1])
        self.assertTrue(test_ids.ci_report(ids("zig:a\tx\tpass\t1"), base, [], {}, enforced=True)[1])
        self.assertFalse(test_ids.ci_report(base.counts, base, [], {}, enforced=True)[1])

    def test_no_recorded_ids_compares_nothing(self):
        base = test_ids.find_base("o/r", "b" * 40, "t", self.query, lambda repo, run: None)
        self.assertIsNone(base.counts)
        self.assertIn("nothing to compare", base.note)

    def test_a_narrowed_run_compares_nothing_and_fails_only_a_migration_pr(self):
        # scripts/ci_scope.py ran part of the suite: its IDs would read as
        # missing tests, so no head list is read and no base is looked up.
        for labels, status in (([], 0), ([test_ids.MIGRATION_LABEL], 1)):
            with self.subTest(labels=labels), tempfile.TemporaryDirectory() as tmp:
                summary = Path(tmp) / "summary.md"
                with mock.patch.object(test_ids, "pr_labels", return_value=labels), \
                        mock.patch.object(test_ids, "judge", side_effect=AssertionError("compared")):
                    code = test_ids.main(["ci-compare", "--head", str(Path(tmp) / "absent.tsv"), "--base", "HEAD^1",
                                          "--repository", "o/r", "--pr", "1", "--summary", str(summary),
                                          "--scope-complete", "false"])
                self.assertEqual(code, status)
                self.assertIn("not compared", summary.read_text(encoding="utf-8"))


class MigrationBaselineTest(unittest.TestCase):
    def setUp(self):
        stdout = mock.patch.object(sys, "stdout", new_callable=io.StringIO)
        stdout.start()
        self.addCleanup(stdout.stop)
        self.root = Path(self.enter_temp())
        previous = Path.cwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, previous)
        self.git('init', '-q', '-b', 'main')
        self.git('config', 'user.name', 'baseline test')
        self.git('config', 'user.email', 'baseline@example.com')
        Path('scripts').mkdir()
        shutil.copy(ROOT / 'scripts/test_ids.py', 'scripts')
        Path('tests/test_ids').mkdir(parents=True)
        Path(baseline.SOURCES).write_text('units\tzig-suite-0of1\tsrc\t1\nproduct\tpy-eval\ttests\t1\n'
                                          'checks\tpy-scripts-tests\ttests\t1\npr-checks\tzig-layer\tsrc\t1\n')
        for rel in (test_ids.RENAMED, test_ids.REMOVED):
            rel.touch()
        self.git('add', '.')
        self.git('commit', '-qm', 'base')
        self.base = self.git('rev-parse', 'HEAD')
        self.git('checkout', '-qb', 'feature')
        self.git('commit', '-q', '--allow-empty', '-m', 'feature')
        feature = self.git('rev-parse', 'HEAD')
        self.git('checkout', '-q', 'main')
        self.git('checkout', '-qb', 'tested')
        self.git('merge', '-q', '--no-ff', '-m', 'tested merge', 'feature')
        merge = self.git('rev-parse', 'HEAD')
        self.git('update-ref', 'refs/heads/main', feature)
        event = self.root / 'event.json'
        event.write_text(json.dumps({'pull_request': {'base': {'sha': self.base}, 'head': {'sha': feature}}}))
        env = mock.patch.dict(os.environ, GITHUB_EVENT_PATH=str(event), GITHUB_SHA=merge, GITHUB_RUN_ID='123',
                              GITHUB_REPOSITORY='o/r', GITHUB_OUTPUT=str(self.root / 'output'), REPLAY_RESULT='success',
                              GITHUB_STEP_SUMMARY=str(self.root / 'summary'))
        env.start()
        self.addCleanup(env.stop)
        self.pin = baseline.pins()
        pinned = mock.patch.dict(os.environ, {'PIN_' + k.upper(): v for k, v in self.pin.items()})
        pinned.start()
        self.addCleanup(pinned.stop)
        raw = self.root / 'raw'
        for leg, source, location, name in [('units', 'zig-suite-0of1', 'src', 'suite.test.one'),
                                            ('product', 'py-eval', 'tests', 'eval.A.test_one'),
                                            ('checks', 'py-scripts-tests', 'tests', 'scripts.B.test_two'),
                                            ('checks', 'zig-layer', 'src', 'suite.test.one')]:
            directory = raw / ('migration-raw-' + leg)
            directory.mkdir(parents=True, exist_ok=True)
            (directory / (source + '--1.tsv')).write_text(f'root\t{location}\npass\t{name}\n')
            (directory / 'revision.json').write_text(json.dumps([self.base, self.pin['tree'], leg]))
        core_dir = raw / 'migration-raw-core'
        core_dir.mkdir(parents=True, exist_ok=True)
        (core_dir / 'revision.json').write_text(json.dumps([self.base, self.pin['tree'], 'core']))
        self.head = self.root / 'head' / baseline.TSV
        self.head.parent.mkdir()
        self.head.write_text(test_ids.format_ids(test_ids.collect(raw)[0]))
        self.stamp_head()
        self.args = SimpleNamespace(raw=raw, head=self.head, directory=self.root / 'baseline', mode='replay',
                                    scope='full', complete='true', fast='false')

    def enter_temp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        return temp.name

    def stamp_head(self):
        (self.head.parent / baseline.META).write_text(json.dumps(dict(commit=self.pin['merge'], tree=self.pin['head_tree'],
            verified_full_run=123, sha256=baseline.sha256(self.head))))

    def git(self, *args):
        return subprocess.check_output(['git', *args], text=True).strip()

    def test_missing_cache_collects_first_parent_after_main_moves_and_rejects_lost_test(self):
        with mock.patch.object(baseline.ids, 'candidate_runs', return_value=[]):
            baseline.plan(self.args)
        self.assertIn('mode=replay', Path(os.environ['GITHUB_OUTPUT']).read_text())
        self.assertNotEqual(self.git('rev-parse', 'main'), self.pin['base'])
        self.assertEqual(baseline.compare(self.args), 0)
        self.head.write_text(self.head.read_text().replace('zig:one\tsrc.suite\tpass\t2\n', ''))
        self.stamp_head()
        self.assertEqual(baseline.compare(self.args), 1)
        self.assertIn('zig:one', Path(os.environ['GITHUB_STEP_SUMMARY']).read_text(encoding='utf-8'))

    def test_failed_replay_missing_shard_wrong_tree_and_partial_scope_fail(self):
        with mock.patch.dict(os.environ, REPLAY_RESULT='failure'), self.assertRaisesRegex(ValueError, 'collection failed'):
            baseline.compare(self.args)
        self.args.complete = 'false'
        with self.assertRaisesRegex(ValueError, 'partial'):
            baseline.compare(self.args)
        self.args.complete = 'true'
        check_stamp = self.args.raw / 'migration-raw-checks/revision.json'
        original = check_stamp.read_text()
        check_stamp.write_text('[]')
        with self.assertRaisesRegex(ValueError, 'wrong checks'):
            baseline.compare(self.args)
        check_stamp.write_text(original)
        nested = self.args.raw / 'migration-raw-checks/nested'
        nested.mkdir()
        extra = nested / 'py-scripts-tests--extra.tsv'
        extra.write_text('root\ttests\npass\tscripts.B.test_extra\n')
        with self.assertRaisesRegex(ValueError, 'unexpected raw test source'):
            baseline.compare(self.args)
        extra.unlink()
        (self.args.raw / 'migration-raw-checks/zig-layer--1.tsv').unlink()
        with self.assertRaisesRegex(ValueError, 'inventory mismatch'):
            baseline.compare(self.args)

    def test_cache_and_replay_both_reject_losing_one_execution(self):
        run = dict(id=88, conclusion='success', path='.github/workflows/ci.yml', repository={'full_name': 'o/r'},
                   event='pull_request', head_sha=self.git('rev-parse', 'HEAD^2'))
        def download(producer, name, target):
            self.assertEqual((producer, name), (run, 'test-ids'))
            target.mkdir()
            shutil.copy(self.head, target / baseline.TSV)
            (target / baseline.META).write_text(json.dumps(dict(commit=self.pin['merge'], tree=self.pin['tree'],
                verified_full_run=88, repository='o/r', scope='full', sha256=baseline.sha256(self.head))))
            return True
        revision = dict(tree={'sha': self.pin['tree']}, parents=[{'sha': self.base}, {'sha': run['head_sha']}])
        with mock.patch.object(baseline.ids, 'candidate_runs', return_value=[run]), \
                mock.patch.object(baseline.ids, 'github_json', return_value=revision), \
                mock.patch.object(baseline, 'download', side_effect=download):
            baseline.plan(self.args)
        self.assertIn('mode=cache', Path(os.environ['GITHUB_OUTPUT']).read_text())
        self.args.mode = 'cache'
        self.assertEqual(baseline.compare(self.args), 0)
        with mock.patch.dict(os.environ, PIN_TREE='other'), self.assertRaisesRegex(ValueError, 'plan differs'):
            baseline.compare(self.args)
        self.head.write_text(self.head.read_text().replace('zig:one\tsrc.suite\tpass\t2\n', 'zig:one\tsrc.suite\tpass\t1\n'))
        self.stamp_head()
        for mode in ('cache', 'replay'):
            with self.subTest(mode=mode):
                self.args.mode = mode
                summary = Path(os.environ['GITHUB_STEP_SUMMARY'])
                summary.write_text('')
                self.assertEqual(baseline.compare(self.args), 1)
                self.assertIn('zig:one', summary.read_text(encoding='utf-8'))

    def test_main_artifacts_missing_pr_only_sources_trigger_replay(self):
        run = dict(id=88, conclusion='success', path='.github/workflows/ci.yml', repository={'full_name': 'o/r'},
                   head_branch='main', head_sha=self.base)
        def download(producer, name, target):
            self.assertEqual(name, 'test-ids')
            target.mkdir()
            aggregate = target / baseline.TSV
            aggregate.write_text(self.head.read_text().replace('zig:one\tsrc.suite\tpass\t2\n', 'zig:one\tsrc.suite\tpass\t1\n'))
            (target / baseline.META).write_text(json.dumps(dict(commit=self.base, tree=self.pin['tree'],
                verified_full_run=88, repository='o/r', scope='full', sha256=baseline.sha256(aggregate))))
            return True
        for event in ('schedule', 'workflow_dispatch'):
            with self.subTest(event=event), mock.patch.object(baseline, 'download', side_effect=download), \
                    mock.patch.object(baseline.ids, 'github_json', return_value={'tree': {'sha': self.pin['tree']}}), \
                    mock.patch.object(baseline.ids, 'candidate_runs', return_value=[dict(run, event=event)]):
                Path(os.environ['GITHUB_OUTPUT']).write_text('')
                baseline.plan(self.args)
                self.assertIn('mode=replay', Path(os.environ['GITHUB_OUTPUT']).read_text())

    def test_replay_includes_the_pr_layer_gate_on_checks(self):
        workflow = yaml.safe_load((ROOT / '.github/workflows/ci.yml').read_text())
        for leg in baseline.LEGS:
            steps = replay_steps(workflow, leg)
            gate = next(step for step in steps if step.get('name') == 'Layer baseline only shrinks')
            self.assertTrue(gate['if'].startswith(('true' if leg == 'checks' else 'false') + ' &&'))
            self.assertIn('zig build layer:check', gate['run'])
            core = next(step for step in steps if step.get('name') == 'ReleaseSafe core gate')
            self.assertTrue(core['if'].startswith(('true' if leg == 'core' else 'false') + ' &&'))

    def test_replay_handles_pre_split_base_without_core_leg(self):
        workflow = yaml.safe_load((ROOT / '.github/workflows/ci.yml').read_text())
        include = workflow['jobs']['gates-linux']['strategy']['matrix']['include']
        workflow['jobs']['gates-linux']['strategy']['matrix']['include'] = [row for row in include if row['leg'] != 'core']
        steps = replay_steps(workflow, 'core')
        self.assertEqual(len(steps), 1)
        self.assertIn('mkdir -p "$RUNNER_TEMP/test-ids"', steps[0]['run'])

    def test_attest_requires_all_four_linux_legs_on_head(self):
        with mock.patch.dict(os.environ, GITHUB_EVENT_NAME='pull_request'):
            raw = self.root / 'attest-raw'
            for leg, source, location, name in [('units', 'zig-suite-0of1', 'src', 'suite.test.one'),
                                                ('product', 'py-eval', 'tests', 'eval.A.test_one'),
                                                ('checks', 'py-scripts-tests', 'tests', 'scripts.B.test_two'),
                                                ('checks', 'zig-layer', 'src', 'suite.test.one')]:
                directory = raw / ('test-ids-raw-' + leg)
                directory.mkdir(parents=True, exist_ok=True)
                (directory / (source + '--1.tsv')).write_text(f'root\t{location}\npass\t{name}\n')
            meta_dir = self.root / 'attest-meta'
            meta_dir.mkdir()
            (meta_dir / baseline.TSV).write_text(test_ids.format_ids(test_ids.collect(raw)[0]))
            (meta_dir / baseline.META).write_text(json.dumps(dict(commit=self.pin['merge'], tree=self.pin['head_tree'])))
            attest_args = SimpleNamespace(raw=raw, directory=meta_dir)
            with self.assertRaisesRegex(ValueError, 'incomplete Linux inventory'):
                baseline.attest(attest_args)
            Path(baseline.SOURCES).write_text(
                'units\tzig-suite-0of1\tsrc\t1\nproduct\tpy-eval\ttests\t1\n'
                'checks\tpy-scripts-tests\ttests\t1\npr-checks\tzig-layer\tsrc\t1\n'
                'core\tzig-core-0of1\tsrc\t1\n'
            )
            self.git('add', baseline.SOURCES)
            self.git('commit', '-qm', 'add core leg to head inventory')
            head_sha = self.git('rev-parse', 'HEAD')
            head_tree = self.git('rev-parse', 'HEAD^{tree}')
            core_dir = raw / 'test-ids-raw-core'
            core_dir.mkdir(parents=True, exist_ok=True)
            (core_dir / 'zig-core-0of1--1.tsv').write_text('root\tsrc\npass\tcore.test.one\n')
            (meta_dir / baseline.TSV).write_text(test_ids.format_ids(test_ids.collect(raw)[0]))
            (meta_dir / baseline.META).write_text(json.dumps(dict(commit=head_sha, tree=head_tree)))
            baseline.attest(attest_args)
            attested = json.loads((meta_dir / baseline.META).read_text())
            self.assertEqual(attested['verified_full_run'], 123)


class ScriptSuiteInventoryTest(unittest.TestCase):
    WORKFLOW = """\
name: CI
jobs:
  scope:
    runs-on: ubuntu-latest
    steps:
      - run: true
  gates-linux:
    strategy:
      matrix:
        include:
          - leg: units
            units: true
          - leg: product
            product: true
          - leg: checks
            checks: true
          - leg: core
            core: true
    env:
      FAST_PATH: ${{ needs.release-fast-path.outputs.fast }}
      SUITES: ${{ needs.scope.outputs.suites }}
      PACKAGE_TESTS: ${{ needs.scope.outputs.package_tests }}
      SCRIPT_TESTS: ${{ needs.scope.outputs.script_tests }}
    steps: &gates-steps
      - name: Source-level guards
        run: zig build gate:static
      - name: Record the executed test IDs
        run: echo "METACODES_TEST_IDS_DIR=$RUNNER_TEMP/test-ids" >> "$GITHUB_ENV"
      - name: Suites
        if: matrix.units && env.FAST_PATH != 'true' && env.PACKAGE_TESTS == ''
        run: zig build test:units test:integration -j"$ZIG_BUILD_JOBS" --test-timeout 5m --summary all
      - name: Affected
        if: matrix.units && env.PACKAGE_TESTS != ''
        run: zig build test:units
      - name: Product
        if: (matrix.product || matrix.checks) && env.SUITES != 'false'
        run: python3 -m unittest scripts.tests.test_bench scripts.tests.test_more && python3 bench/tests/run.py
      - name: Changed
        if: matrix.checks && env.SCRIPT_TESTS != ''
        run: python3 -m unittest scripts.tests.test_changed
      - name: Docs
        if: matrix.checks && runner.os == 'Linux'
        run: |
          zig build release:docs:check --prefix "$RUNNER_TEMP/docs"
          # the unit tests
          python3 -m unittest scripts.tests.test_docs -v
      - name: macOS
        if: matrix.checks && runner.os == 'macOS'
        run: python3 -m unittest scripts.tests.test_mac
"""
    RUNS = 'gate:static\t0\tscripts.tests.test_scan\n' \
           'test:units\t1\tscripts.tests.test_a\ntest:units\t2\tscripts.tests.test_b\n' \
           'test:integration\t2\tscripts.tests.test_b\nrelease:docs:check\t3\tscripts.tests.test_c\n'

    def runs(self, workflow, leg):
        found = {}
        for line in self.RUNS.splitlines():
            step, index, module = line.split('\t')
            found.setdefault(step, set()).add((int(index), module))
        return inventory.script_suite_runs(workflow, leg, found)

    def check(self, sources, workflow=WORKFLOW):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / '.github/workflows').mkdir(parents=True)
            (root / '.github/workflows/ci.yml').write_text(workflow)
            (root / 'tests/test_ids').mkdir(parents=True)
            (root / inventory.SOURCES).write_text(sources)
            (root / 'runs.tsv').write_text(self.RUNS)
            with mock.patch.object(inventory, 'ROOT', root), \
                 mock.patch.object(sys, 'stderr', new_callable=io.StringIO) as stderr:
                status = inventory.inventory(SimpleNamespace(script_suite_runs=root / 'runs.tsv'))
            return status, stderr.getvalue()

    def test_each_leg_counts_the_unittest_runs_its_full_scope_steps_write(self):
        self.assertEqual(self.runs(self.WORKFLOW, 'units'), ['Suites: scripts.tests.test_a', 'Suites: scripts.tests.test_b'])
        self.assertEqual(self.runs(self.WORKFLOW, 'product'), ['Product: scripts.tests.test_bench'])
        self.assertEqual(self.runs(self.WORKFLOW, 'checks'), ['Product: scripts.tests.test_bench',
                                                              'Docs: scripts.tests.test_c', 'Docs: scripts.tests.test_docs'])

    def test_a_condition_it_cannot_decide_fails_instead_of_guessing(self):
        workflow = self.WORKFLOW.replace("if: matrix.checks && runner.os == 'Linux'", 'if: matrix.checks && cancelled()')
        with self.assertRaisesRegex(inventory.InventoryError, 'cannot tell whether the checks leg runs "Docs"'):
            self.runs(workflow, 'checks')
        self.assertEqual(len(self.runs(workflow, 'units')), 2)

    def test_a_count_the_list_misses_fails_with_the_count_to_set(self):
        listed = 'units\tpy-scripts-tests\t.\t2\nproduct\tpy-scripts-tests\t.\t1\nunits\tzig-suite\tsrc\t1\n'
        self.assertEqual(self.check(listed + 'checks\tpy-scripts-tests\t.\t3\n'), (0, ''))
        self.assertEqual(self.check(listed + 'checks\tpy-scripts-tests\t.\t2\npr-checks\tpy-scripts-tests\t.\t1\n'), (0, ''))
        status, message = self.check(listed + 'checks\tpy-scripts-tests\t.\t2\n')
        self.assertEqual(status, 1)
        self.assertIn('checks\tpy-scripts-tests\t.\t3  (listed 2)', message)
        self.assertIn('Docs: scripts.tests.test_c', message)
        self.assertNotIn('units\tpy-scripts-tests', message)

    def test_gate_static_runs_the_check_on_the_whole_build_graph(self):
        build = (ROOT / 'build.zig').read_text(encoding='utf-8')
        self.assertIn('addScriptSuiteInventoryCheck(b, gate_static_step);\n}', build)
        self.assertIn('"scripts/test_id_inventory.py"', build)


if __name__ == "__main__":
    unittest.main()
