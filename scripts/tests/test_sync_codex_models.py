from __future__ import annotations

import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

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
            {"models": [{"slug": "a", "display_name": "A", "visibility": "list", "priority": 1, "context_window": sync_codex_models.U32_MAX + 1}]},
            {"models": [{"slug": "a", "display_name": "A", "visibility": "list", "priority": 1, "context_window": True}]},
            {"models": [{"slug": 'bad"slug', "display_name": "A", "visibility": "list", "priority": 1, "context_window": 272000}]},
            {"models": [{"slug": "   ", "display_name": "A", "visibility": "list", "priority": 1, "context_window": 272000}]},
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

            hidden_only = sample_catalog()
            hidden_only["models"].append(
                {
                    "slug": "internal-hidden-model",
                    "display_name": "Hidden",
                    "visibility": "hide",
                    "priority": 99,
                    "context_window": 272000,
                }
            )
            source.write_text(json.dumps(hidden_only), encoding="utf-8")
            rc_hidden = sync_codex_models.main(
                ["--check", "--source", str(source), "--commit", "1111111111111111", "--target", str(target)]
            )
            self.assertEqual(rc_hidden, 0)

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

    def test_errors_exit_2_without_writing_issue_stdout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            missing = root / "missing.json"
            bad_json = root / "bad.json"
            bad_target = root / "bad.zig"
            good_source = root / "good.json"
            bad_json.write_text("{not json", encoding="utf-8")
            bad_target.write_text("pub const broken = 1;\n", encoding="utf-8")
            good_source.write_text(json.dumps(sample_catalog()), encoding="utf-8")

            for argv in (
                ["--check", "--issue-text", "--source", str(missing), "--target", str(bad_target)],
                ["--check", "--issue-text", "--source", str(bad_json), "--target", str(bad_target)],
                ["--check", "--issue-text", "--source", str(good_source), "--target", str(bad_target)],
                ["--check", "--issue-text", "--source", str(good_source), "--target", str(root / "no-target.zig")],
            ):
                out = io.StringIO()
                err = io.StringIO()
                with redirect_stdout(out), redirect_stderr(err):
                    rc = sync_codex_models.main(argv)
                self.assertEqual(rc, 2)
                self.assertEqual(out.getvalue(), "")
                self.assertIn("error:", err.getvalue())

    def test_fetch_upstream_only_sends_token_to_github_api(self) -> None:
        seen = []

        class FakeResponse:
            def __init__(self, payload: bytes) -> None:
                self.payload = payload

            def __enter__(self) -> FakeResponse:
                return self

            def __exit__(self, *args: object) -> None:
                return None

            def read(self) -> bytes:
                return self.payload

        def fake_urlopen(req, timeout=30):
            seen.append((req.full_url, dict(req.header_items())))
            if "api.github.com" in req.full_url:
                return FakeResponse(json.dumps([{"sha": "219674a394f68f29af6b2a10225c5bd176c9b74c"}]).encode("utf-8"))
            return FakeResponse(json.dumps(sample_catalog()).encode("utf-8"))

        with mock.patch.dict(os.environ, {"GITHUB_TOKEN": "ghs_secret_token"}):
            with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
                sha, data = sync_codex_models.fetch_upstream()

        self.assertEqual(sha, "219674a394f68f29af6b2a10225c5bd176c9b74c")
        self.assertIn("models", data)
        self.assertEqual(len(seen), 2)
        api_url, api_headers = seen[0]
        raw_url, raw_headers = seen[1]
        self.assertTrue(api_url.startswith("https://api.github.com/"))
        self.assertEqual(api_headers.get("Authorization"), "Bearer ghs_secret_token")
        self.assertTrue(raw_url.startswith("https://raw.githubusercontent.com/"))
        self.assertNotIn("Authorization", raw_headers)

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
