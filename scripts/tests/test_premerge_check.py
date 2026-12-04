import contextlib
from datetime import datetime, timezone
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import premerge_check as pm

FAKE_ZIG = """#!/bin/sh
[ "$1 $2" = "build gate:static" ] || exit 2
echo ran >> "$ZIG_MARK"
shift 2
echo "options $*" >> "$ZIG_MARK"
[ -e guard ] || exit 0
for case in cases/*; do
  grep -qx "$(basename "$case")" registry || { echo "unregistered $case" >> "$ZIG_MARK"; exit 1; }
done
"""


def run_record(head, created_at, run_id=1, event="pull_request"):
    return {"id": run_id, "head_sha": head, "event": event, "created_at": created_at}


class Repo:
    def __init__(self, root: Path):
        self.root = root
        self.remote = root / "remote.git"
        self.work = root / "work"
        subprocess.check_call(["git", "init", "-q", "--bare", "-b", "main", str(self.remote)])
        subprocess.check_call(["git", "init", "-q", "-b", "main", str(self.work)])
        self.git("config", "user.name", "premerge test")
        self.git("config", "user.email", "test@example.invalid")
        self.git("remote", "add", "upstream", str(self.remote))
        self.fork = root / "fork.git"
        subprocess.check_call(["git", "init", "-q", "--bare", "-b", "main", str(self.fork)])
        self.git("remote", "add", "origin", str(self.fork))

    def git(self, *args, date=None):
        env = dict(os.environ)
        if date:
            env["GIT_COMMITTER_DATE"] = env["GIT_AUTHOR_DATE"] = date
        return subprocess.check_output(["git", *args], cwd=self.work, text=True, env=env,
                                       stderr=subprocess.DEVNULL).strip()

    def commit(self, files, message, date):
        for name, text in files.items():
            path = self.work / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git("add", "-A")
        self.git("commit", "-qm", message, date=date)
        return self.git("rev-parse", "HEAD")


class RunSelectionTest(unittest.TestCase):
    def test_newest_pull_request_run_of_the_head(self):
        runs = [run_record("a" * 40, "2026-12-03T14:39:00Z", 1),
                run_record("a" * 40, "2026-12-03T15:10:00Z", 2),
                run_record("a" * 40, "2026-12-03T16:00:00Z", 3, event="push"),
                run_record("b" * 40, "2026-12-03T16:30:00Z", 4)]
        self.assertEqual(pm.last_ci_run(runs, "a" * 40)["id"], 2)
        self.assertIsNone(pm.last_ci_run(runs, "c" * 40))


@unittest.skipIf(os.name == "nt", "the fake zig is a POSIX shell script")
class PremergeCheckTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Repo(Path(tmp.name))
        bin_dir = Path(tmp.name) / "bin"
        bin_dir.mkdir()
        (bin_dir / "zig").write_text(FAKE_ZIG)
        (bin_dir / "zig").chmod(0o755)
        self.mark = Path(tmp.name) / "zig-mark"
        patcher = patch.dict(os.environ, {"PATH": str(bin_dir) + os.pathsep + os.environ["PATH"],
                                          "ZIG_MARK": str(self.mark)})
        patcher.start()
        self.addCleanup(patcher.stop)
        r = self.repo
        r.commit({"cases/test_a": "", "README": "base"}, "base", "2026-12-03T14:00:00Z")
        r.git("push", "-q", "upstream", "main")
        r.git("switch", "-qc", "guard")
        self.head = r.commit({"guard": "", "registry": "test_a\n"}, "add the registry guard", "2026-12-03T14:30:00Z")
        r.git("push", "-q", "upstream", "HEAD:refs/pull/1110/head")
        r.git("push", "-q", "origin", "main", "guard")
        r.git("switch", "-q", "main")
        self.labels = set()

    def check(self, runs):
        out = io.StringIO()
        cwd = os.getcwd()
        os.chdir(self.repo.work)
        try:
            with patch.object(pm, "repository_url", return_value=str(self.repo.remote)), \
                 patch.object(pm, "pr_head", return_value=self.head), \
                 patch.object(pm, "pr_labels", return_value=self.labels), \
                 patch.object(pm, "ci_runs", return_value=runs), contextlib.redirect_stdout(out):
                code = pm.main(["--pr", "1110", "--head", self.head])
        finally:
            os.chdir(cwd)
        zig = self.mark.read_text() if self.mark.exists() else ""
        return code, out.getvalue() + zig

    def land_on_main(self, files, message, date):
        sha = self.repo.commit(files, message, date)
        self.repo.git("push", "-q", "upstream", "main")
        return sha

    def test_main_unchanged_since_ci_skips_the_check(self):
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 0)
        self.assertIn("no check needed", out)
        self.assertNotIn("ran", out)

    def test_a_case_landed_after_ci_that_the_head_does_not_register_fails(self):
        self.land_on_main({"cases/test_feedback": ""}, "add a TTY case", "2026-12-03T14:48:00Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 1)
        self.assertIn("main moved since CI run", out)
        self.assertIn("add a TTY case", out)
        self.assertIn("ran", out)
        self.assertIn("unregistered cases/test_feedback", out)
        self.assertIn("gate:static fails", out)
        self.assertEqual(self.repo.git("worktree", "list").count("\n"), 0)

    def test_a_compatible_main_commit_passes_on_the_merge(self):
        self.land_on_main({"README": "docs"}, "docs", "2026-12-03T14:48:00Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 0)
        self.assertIn("ran", out)
        self.assertIn("gate:static passes", out)

    def test_layer_check_compares_against_the_target_main(self):
        main = self.land_on_main({"README": "docs"}, "docs", "2026-12-03T14:48:00Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 0)
        self.assertIn("options -Dlayer-base=%s\n" % main, out)

    def test_layer_labels_carry_over_as_in_ci(self):
        self.labels = {"cli-internal-growth", "layer-widening", "bug"}
        main = self.land_on_main({"README": "docs"}, "docs", "2026-12-03T14:48:00Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 0)
        self.assertIn("options -Dlayer-base=%s -Dlayer-allow-cli-internal-growth=true -Dlayer-allow-widening=true\n" % main, out)

    def test_main_commit_within_the_slack_of_the_run_is_checked(self):
        self.land_on_main({"README": "docs"}, "docs", "2026-12-03T14:38:30Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 0)
        self.assertIn("main moved since CI run", out)

    def test_without_a_ci_run_the_merge_is_checked(self):
        code, out = self.check([])
        self.assertEqual(code, 0)
        self.assertIn("no pull_request CI run", out)
        self.assertIn("gate:static passes", out)

    def test_a_fork_origin_without_pull_refs_still_sees_the_target_main(self):
        self.land_on_main({"cases/test_feedback": ""}, "add a TTY case", "2026-12-03T14:48:00Z")
        self.assertNotIn("refs/pull/1110/head", self.repo.git("ls-remote", "origin"))
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 1)
        self.assertIn("unregistered cases/test_feedback", out)

    def test_a_conflict_with_main_fails_before_the_guards(self):
        self.land_on_main({"registry": "other\n"}, "conflicting registry", "2026-12-03T14:48:00Z")
        code, out = self.check([run_record(self.head, "2026-12-03T14:39:00Z")])
        self.assertEqual(code, 1)
        self.assertIn("does not merge cleanly", out)

    def test_a_moved_head_is_refused(self):
        with patch.object(pm, "pr_head", return_value="f" * 40), contextlib.redirect_stdout(io.StringIO()) as out:
            code = pm.main(["--pr", "1110", "--head", self.head])
        self.assertEqual(code, 1)
        self.assertIn("review and validate the new head first", out.getvalue())

    def test_commits_since_counts_first_parent_main_only(self):
        self.land_on_main({"README": "x"}, "x", "2026-12-03T15:00:00Z")
        since = pm.main_commits_since(self.repo.work, "main", datetime(2026, 12, 3, 14, 39, tzinfo=timezone.utc))
        self.assertEqual(len(since), 1)


if __name__ == "__main__":
    unittest.main()
