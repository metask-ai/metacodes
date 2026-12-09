import json
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest.mock import patch

from bench.harbor import cli
from bench.harbor.bench import data
from bench.harbor.bench.runner import RunManager
from bench.harbor.bench.workbench import Workbench
from bench.harbor.bench.primary_scores import FRONTIER, INDEX_TASKS, atlas_criteria, read_report, report
from bench.harbor.suites import FRONTIER_HARNESS_EVAL_1_1


def slots(value):
    return {str(slot): {"outcome": "graded", "score": value} for slot in range(1, 4)}


class PrimaryScoresTest(unittest.TestCase):
    def test_three_component_index_uses_task_then_equal_suite_means(self):
        suites = {}
        for (suite, size), value in zip(INDEX_TASKS.items(), (0.9, 1, 0)):
            tasks = atlas_criteria() if suite == "swe-atlas-qna-aa" else range(size)
            suites[suite] = {"tasks": {str(task): slots(value) for task in tasks}}
        suites[FRONTIER] = {"tasks": {task: slots(0) for task in FRONTIER_HARNESS_EVAL_1_1}}
        tb = suites["terminal-bench-4.1"]
        tb["tasks"]["0"] = {"1": {"outcome": "reward_hacking", "cost_usd": 0},
                            "2": {"outcome": "blocked"}, "3": {"outcome": "timeout", "fallback": True}}
        tb["tasks"]["1"] = {key: {**value, "cost_usd": 2} for key, value in slots(1).items()}
        result = report({"variant": "test", "suites": suites})
        self.assertAlmostEqual(result["local_index"], 100 * (0.9 + 65 / 66) / 3)
        terminal = result["suites"]["terminal-bench-4.1"]
        self.assertEqual(terminal["cost_usd"], 1)
        self.assertAlmostEqual(terminal["refusal_rate"], 2 / 198)
        self.assertNotIn("reward_hacking_rate", terminal)
        self.assertIsNone(result["index_metrics"]["agent_seconds"])
        del tb["tasks"]["0"]["1"]
        self.assertIsNone(report({"variant": "test", "suites": suites})["local_index"])

    def test_cli_reads_final_slots_without_starting_a_service(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "grades.json"
            path.write_text(json.dumps({"variant": "example", "suites": {}}), encoding="utf-8")
            output = StringIO()
            with redirect_stdout(output):
                self.assertEqual(cli.main(["score-primary", "--results", str(path)]), 0)
            self.assertEqual(json.loads(output.getvalue())["suites"][FRONTIER]["expected_tasks"], 62)
            path.write_text('{"variant":"a","variant":"b","suites":{}}', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "duplicate key"):
                read_report(path)

    def test_rejects_nonbinary_verdict_and_replaced_attempt_in_final_slot(self):
        task = next(iter(atlas_criteria()))
        for attempts in (slots(0.5), {"4": {"outcome": "graded", "score": 0}}, {"1": {"outcome": "replaced"}}):
            with self.subTest(attempts=attempts), self.assertRaises(ValueError):
                report({"variant": "test", "suites": {"swe-atlas-qna-aa": {"tasks": {task: attempts}}}})

    def test_imported_variants_survive_invalid_update_and_reload(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict("os.environ", {
            "METACODES_BENCH_URL": "", "METACODES_BENCH_PRIMARY_RESULTS": "",
        }), redirect_stdout(StringIO()), redirect_stderr(StringIO()):
            state = Path(directory)
            grades = state / "grades.json"
            args = ["import-primary", "--state-dir", directory, "--results", str(grades)]
            for name in ("A / max", "B / low", "A / max"):
                grades.write_text(json.dumps({"variant": name, "suites": {}}))
                self.assertEqual(cli.main(args), 0)
            grades.write_text('{"variant":"A / max","suites":{"invalid":{}}}')
            self.assertEqual(cli.main(args), 1)
            manager = RunManager(state / "jobs", state / "bench" / "workbench.json")
            board = Workbench(data.Library([state / "jobs"]), manager)
            try:
                self.assertEqual([r["variant"] for r in board.primary_board()["variants"]], ["A / max", "B / low"])
            finally:
                board.close()

    def test_atlas_pinned_criteria_majority_polarity_and_tracked_changes(self):
        criteria = atlas_criteria()
        self.assertEqual((len(criteria), sum(map(len, criteria.values()))), (124, 1306))
        tasks = {task: slots(1) for task in criteria}
        task = next(task for task, rules in criteria.items() if "negative" in rules.values())
        votes = {key: [polarity == "positive"] * 3 + [polarity == "negative"] * 2
                 for key, polarity in criteria[task].items()}
        row = {"outcome": "graded", "tracked_files_modified": False, "rubric_votes": votes}
        tasks[task]["1"] = row
        doc = {"variant": "test", "suites": {"swe-atlas-qna-aa": {"tasks": tasks}}}

        def score():
            return report(doc)["suites"]["swe-atlas-qna-aa"]["score"]

        self.assertEqual(score(), 1)
        row["tracked_files_modified"] = True
        self.assertAlmostEqual(score(), 1 - 1 / 372)
        row["tracked_files_modified"] = False
        key = next(key for key, polarity in criteria[task].items() if polarity == "negative")
        votes[key] = [True] * 3 + [False] * 2
        self.assertAlmostEqual(score(), 1 - 1 / 372)
        votes[key].pop()
        with self.assertRaisesRegex(ValueError, "five boolean votes"):
            score()
