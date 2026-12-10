import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import suites
from bench.harbor.adapters.graders.swe_atlas_aa_grader import grade
from bench.harbor.suites import artificial_analysis as aa


class UpstreamBenchTest(unittest.TestCase):
    def test_sync_publishes_only_after_all_pages_validate(self):
        with tempfile.TemporaryDirectory() as directory:
            sync = aa.LeaderboardSync(Path(directory))
            self.assertEqual(sync.board()["status"], "unconfigured")
            sync.key_file.write_text("example")

            def page(key, n):
                return {"coding_agent_index_version": "2.1", "pagination": {"page": n, "total_pages": 2},
                        "data": [{"id": str(n), "agent": {"name": "test"}, "model_label": str(n)}]}

            with patch.object(aa, "_api_page", side_effect=page) as fetch:
                sync.refresh()
                self.assertEqual(fetch.call_count, 2)
            saved = sync.cache.read_bytes()
            self.assertEqual(len(sync.board()["rows"]), 2)
            with patch.object(aa, "_api_page", side_effect=[page("", 1), page("", 1)]), self.assertRaises(ValueError):
                sync.refresh()
            self.assertEqual(sync.cache.read_bytes(), saved)
            self.assertNotIn("example", saved.decode())

    def test_registry_task_selection_and_default_judge(self):
        suite = suites.get("terminal-bench-4.1")
        ctx = suites.Context({}, Path("."))
        self.assertEqual(suites.harbor_dataset_args(suite, ctx), ["-d", "terminal-bench/terminal-bench@4.1.0"])
        tasks = suites.validate_tasks(suite, ctx, ["coq-block-bound"])
        self.assertEqual(suites.task_filters(suite, tasks), ["terminal-bench/coq-block-bound"])
        self.assertEqual(suites.infer(suite.dataset), suite.id)
        with self.assertRaises(ValueError):
            suites.validate_tasks(suite, ctx, ["*"])
        atlas = suites.get("swe-atlas-qna-aa")
        self.assertEqual(suites.judge(atlas, {}, imported_model="other")["model"], "gpt-6-luna")
        custom = suites.judge(atlas, {"judges": {atlas.id: {"model": "other"}}})
        self.assertTrue(suites.routed_judge_label(custom)["custom_judge"])

    def test_five_judge_votes_and_negative_polarity(self):
        spec = {"prompt": "Q", "rubric": [
            {"id": "pos", "title": "1.2: x", "annotations": {"type": "positive hli verifier"}},
            {"id": "neg", "title": "2: y", "annotations": {"type": "negative hli verifier"}}],
            "judge": {"model_id": "openai/gpt-6-luna", "max_completion_tokens": 16384, "reasoning_effort": "xhigh",
                      "votes_per_criterion": 5, "max_retries": 0, "system_prompt": "grade", "response_format": {},
                      "user_prompt_template": "{problem_statement} {model_answer} {answer_date} {title}"}}
        votes = iter([True, True, True, False, False, True, True, False, False, False])

        def cast(request):
            self.assertIn("2026-12-09", request["messages"][1]["content"])
            self.assertEqual(request["reasoning_effort"], "xhigh")
            return next(votes)

        score, ballots = grade(spec, "gpt-6-luna", "answer", "2026-12-09", cast)
        self.assertEqual(score, 1)
        self.assertEqual([len(v) for v in ballots.values()], [5, 5])
        self.assertEqual(grade(spec, "gpt-6-luna", "answer", "today", lambda _: True)[0], 0)
        requests = []
        grade(spec, "other", "answer", "today", lambda r: requests.append(r) or True)
        self.assertEqual([r["model"] for r in requests], ["other"] * 10)
        self.assertNotIn("reasoning_effort", requests[0])
