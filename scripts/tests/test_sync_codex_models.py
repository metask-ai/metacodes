from __future__ import annotations

import io
import json
import shutil
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

from scripts import sync_codex_models


def sample_catalog() -> dict:
    return {
        "models": [
            {
                "slug": "gpt-6.2-sol",
                "display_name": "GPT-6.2-Sol",
                "visibility": "list",
                "priority": 2,
                "context_window": 500000,
            },
            {
                "slug": "gpt-6.3-astra",
                "display_name": "GPT-6.3-Astra",
                "visibility": "list",
                "priority": 1,
                "context_window": 272000,
            },
            {
                "slug": "gpt-6.1-terra",
                "display_name": "GPT-6.1 Terra",
                "visibility": "list",
                "priority": 3,
                "context_window": 500000,
            },
            {
                "slug": "gpt-daybreak-blue-latest",
                "display_name": "Daybreak Blue",
                "visibility": "hide",
                "priority": 4,
                "context_window": 272000,
            },
            {
                "slug": "gpt-5.5",
                "display_name": "GPT-5.5",
                "visibility": "list",
                "priority": 5,
                "context_window": 272000,
            },
        ]
    }


class SyncCodexModelsTest(unittest.TestCase):
    def test_parse_filters_sorts_normalizes_and_excludes(self) -> None:
        parsed = sync_codex_models.parse_catalog(sample_catalog())
        self.assertEqual(
            parsed,
            [
                sync_codex_models.ModelSpec("gpt-6.3-astra", "GPT-6.3 Astra", 272000),
                sync_codex_models.ModelSpec("gpt-6.2-sol", "GPT-6.2 Sol", 500000),
                sync_codex_models.ModelSpec("gpt-6.1-terra", "GPT-6.1 Terra", 500000),
            ],
        )

    def test_validation_rejects_malformed_inputs(self) -> None:
        cases = [
            {},
            {"models": []},
            {"models": [{"slug": "gpt-5.5", "display_name": "GPT-5.5", "visibility": "list", "priority": 1, "context_window": 272000}]},
            {"models": [{"slug": "a", "display_name": "A", "visibility": "hide", "priority": 1, "context_window": 272000}]},
            {"models": [{"slug": "a", "display_name": "A", "visibility": "list", "priority": True, "context_window": 272000}]},
            {"models": [{"slug": "a", "display_name": "A", "visibility": "list", "priority": 1, "context_window": 0}]},
            {"models": [{"slug": "a", "display_name": "A", "visibility": "list", "priority": 1, "context_window": True}]},
            {"models": [{"slug": 'bad"slug', "display_name": "A", "visibility": "list", "priority": 1, "context_window": 272000}]},
            {"models": [{"slug": "a", "display_name": "", "visibility": "list", "priority": 1, "context_window": 272000}]},
            {
                "models": [
                    {"slug": "dup", "display_name": "A", "visibility": "list", "priority": 1, "context_window": 272000},
                    {"slug": "dup", "display_name": "B", "visibility": "list", "priority": 2, "context_window": 272000},
                ]
            },
        ]
        for bad in cases:
            with self.assertRaises(ValueError):
                sync_codex_models.parse_catalog(bad)

    def test_round_trip_and_check_cli(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "models.json"
            target = root / "chatgpt_codex_models.zig"
            source.write_text(json.dumps(sample_catalog()), encoding="utf-8")

            stdout = io.StringIO()
            with redirect_stdout(stdout):
                rc = sync_codex_models.main(
                    ["--source", str(source), "--commit", "abcdef0123456789", "--target", str(target)]
                )
            self.assertEqual(rc, 0)
            self.assertTrue(target.exists())

            commit, parsed = sync_codex_models.parse_existing_zig(
                target.read_text(encoding="utf-8")
            )
            self.assertEqual(commit, "abcdef0123456789")
            self.assertEqual([m.request_model_id for m in parsed], ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-terra"])

            rc_ok = sync_codex_models.main(
                ["--check", "--source", str(source), "--commit", "abcdef0123456789", "--target", str(target)]
            )
            self.assertEqual(rc_ok, 0)

            updated = sample_catalog()
            updated["models"].append(
                {
                    "slug": "gpt-6.4-sol",
                    "display_name": "GPT-6.4-Sol",
                    "visibility": "list",
                    "priority": 0,
                    "context_window": 1000000,
                }
            )
            source.write_text(json.dumps(updated), encoding="utf-8")

            err = io.StringIO()
            with redirect_stderr(err):
                rc_diff = sync_codex_models.main(
                    ["--check", "--source", str(source), "--commit", "9999999999999999", "--target", str(target)]
                )
            self.assertEqual(rc_diff, 1)
            self.assertIn("Added: gpt-6.4-sol", err.getvalue())
            self.assertIn("Default model changes: gpt-6.3-astra -> gpt-6.4-sol", err.getvalue())

            issue_out = io.StringIO()
            with redirect_stdout(issue_out):
                rc_issue = sync_codex_models.main(
                    [
                        "--check",
                        "--issue-text",
                        "--source",
                        str(source),
                        "--commit",
                        "9999999999999999",
                        "--target",
                        str(target),
                    ]
                )
            self.assertEqual(rc_issue, 1)
            self.assertIn("python3 scripts/sync_codex_models.py", issue_out.getvalue())
            self.assertIn("gpt-6.4-sol", issue_out.getvalue())

    @unittest.skipIf(shutil.which("zig") is None, "zig is not installed")
    def test_generated_zig_passes_zig_fmt(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / "models.json"
            target = root / "chatgpt_codex_models.zig"
            source.write_text(json.dumps(sample_catalog()), encoding="utf-8")
            rc = sync_codex_models.main(
                ["--source", str(source), "--commit", "abcdef0123456789", "--target", str(target)]
            )
            self.assertEqual(rc, 0)
            fmt = subprocess.run(["zig", "fmt", "--check", str(target)], capture_output=True, text=True)
            self.assertEqual(fmt.returncode, 0, fmt.stderr)

    def test_checked_in_target_parses_cleanly(self) -> None:
        commit, models = sync_codex_models.parse_existing_zig(
            sync_codex_models.TARGET.read_text(encoding="utf-8")
        )
        self.assertIsNotNone(commit)
        self.assertGreater(len(models), 0)
        self.assertNotIn("gpt-5.5", [m.request_model_id for m in models])


if __name__ == "__main__":
    unittest.main()
