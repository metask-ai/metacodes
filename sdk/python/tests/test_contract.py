from __future__ import annotations

import csv
import json
import ctypes
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
if os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") != "1":
    sys.path.insert(0, str(ROOT / "sdk/python/src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from metacodes import _native as n  # noqa: E402
from mock_provider import MockProvider  # noqa: E402


def permission_cases():
    with (ROOT / "tests/contract/abi/permission_modes.tsv").open() as source:
        return list(csv.DictReader(source, delimiter="\t"))


class ContractTest(unittest.TestCase):
    def test_permission_names(self):
        for case in permission_cases():
            with self.subTest(name=case["name"]):
                self.assertEqual(n.permission_mode_code(case["name"]), int(case["sdk_code"]) or None)
                if int(case["code"]):
                    self.assertEqual(n.PERMISSION_MODE_NAMES[int(case["code"])], case["canonical"])

    def test_python_abi_constants(self):
        snapshot = (ROOT / "tests/contract/abi/agentcore_h.txt").read_text()
        constants = dict(re.findall(r"^const METASK_AGENTCORE_(\w+) = (\d+)$", snapshot, re.M))
        for name, value in vars(n).items():
            if name.isupper() and isinstance(value, int):
                candidates = [name, name + "_V1"]
                key = next((key for key in candidates if key in constants), None)
                self.assertIsNotNone(key, name)
                self.assertEqual(value, int(constants[key]), name)
        for mapping, prefix in [
            (n.STATUS_NAMES, "STATUS_"),
            (n.PROVIDERS, "PROVIDER_"),
            (n.STOP_REASONS, "STOP_"),
            (n.SHELL_POLICIES, "SHELL_"),
        ]:
            for left, right in mapping.items():
                name, value = (right, left) if isinstance(left, int) else (left, right)
                self.assertEqual(value, int(constants[prefix + name.upper()]), name)
        for code, name in n.PERMISSION_MODE_NAMES.items():
            key = {1: "DEFAULT", 2: "ACCEPT_EDITS", 3: "AUTO", 4: "DONT_ASK", 5: "FULL_ACCESS"}[code]
            self.assertEqual(code, int(constants["PERMISSION_" + key]), name)

    def test_python_abi_structures(self):
        snapshot = (ROOT / "tests/contract/abi/agentcore_h.txt").read_text()
        structures = {}
        for block in snapshot.split("\n\n"):
            match = re.match(r"struct metask_agentcore_(\w+) size (\d+) align (\d+)\n", block)
            if match:
                fields = re.findall(r"^\s+(\d+)\s+(\d+) (\w+):", block, re.M)
                structures[match[1]] = (int(match[2]), int(match[3]), fields)
        for name, value in vars(n).items():
            if not isinstance(value, type) or value is ctypes.Structure or not issubclass(value, ctypes.Structure):
                continue
            snake = re.sub(r"(?<!^)(?=[A-Z])", "_", name).lower()
            key = snake if name == "ApiV1" else snake + "_v1"
            self.assertIn(key, structures, name)
            size, alignment, fields = structures[key]
            self.assertEqual(ctypes.sizeof(value), size, name)
            self.assertEqual(ctypes.alignment(value), alignment, name)
            self.assertEqual(len(value._fields_), len(fields), name)
            for (field, kind), (offset, width, expected) in zip(value._fields_, fields):
                if not field.startswith("slot"):
                    self.assertEqual(field, expected, name)
                self.assertEqual(getattr(value, field).offset, int(offset), name + "." + field)
                self.assertEqual(ctypes.sizeof(kind), int(width), name + "." + field)


class MissingLibraryTest(unittest.TestCase):
    def test_a_missing_library_names_how_to_install_the_sdk_again(self):
        with self.assertRaises(FileNotFoundError) as caught:
            n.load(str(ROOT / "missing" / "libmetask_agentcore.so"))
        message = str(caught.exception)
        for hint in ("METACODES_AGENTCORE_LIB", "scripts/install.sh --sdk <AgentCore bundle>", "--dev --with-sdk", "install.ps1 -Sdk <AgentCore bundle>"):
            self.assertIn(hint, message)


class SetRouteFixtureTest(unittest.TestCase):
    def test_the_web_search_set_route_request_matches_the_fixture(self):
        from metacodes import _client
        from metacodes import WebSearchBackend

        fixture = json.loads((ROOT / "sdk/fixtures/agentcore-json-tables-v1.json").read_text())["session_set_route_request"]
        backend = WebSearchBackend(
            fixture["web_search"]["base_url"], model=fixture["web_search"]["model"], api_key=fixture["web_search"]["api_key"]
        )
        request = _client._route_request(
            n.PROVIDERS["openai"], n.OPENAI_PROTOCOL_RESPONSES, fixture["base_url"], fixture["api_key"], fixture["model"], backend._request()
        )
        self.assertEqual(json.dumps(request), json.dumps(fixture))


class MockProviderBindTest(unittest.TestCase):
    def test_mock_provider_bind_skips_reverse_dns_lookup(self):
        with mock.patch("socket.getfqdn", side_effect=AssertionError("unexpected reverse DNS lookup")):
            with MockProvider([("text", "ok")]) as provider:
                self.assertTrue(provider.base_url.startswith("http://127.0.0.1:"))


class AgentCoreErrorRefusalTest(unittest.TestCase):
    def test_ambiguous_session_error_lists_candidates(self):
        candidates = [
            {"session_id": "s-1", "display_label": "Fix login", "match_reason": "title_prefix"},
            {"session_id": "s-2", "title": "Fix cache", "match_reason": "id_prefix"},
        ]
        err = n.AgentCoreError(
            "transcript.resolve_session_id",
            4,
            "multiple sessions matched",
            {
                "error": "ambiguous_session",
                "query": "fix",
                "total": 4,
                "candidates": candidates,
                "truncated_count": 2,
            },
        )
        msg = str(err)
        self.assertEqual(
            msg,
            "transcript.resolve_session_id failed: STALE_RUN: multiple sessions matched "
            "(candidates: s-1 (Fix login, title_prefix), s-2 (Fix cache, id_prefix) (+2 more))",
        )
        self.assertEqual(err.refusal["error"], "ambiguous_session")
        self.assertEqual(err.candidates, candidates)

    def test_no_matching_session_error_reports_query_and_total(self):
        err = n.AgentCoreError(
            "transcript.resolve_session_id",
            4,
            "",
            {"error": "no_matching_session", "query": "missing", "total": 3},
        )
        msg = str(err)
        self.assertEqual(
            msg,
            "transcript.resolve_session_id failed: STALE_RUN (query='missing', total=3)",
        )
        self.assertEqual(err.candidates, [])
        self.assertEqual(n.AgentCoreError("runtime.create", 1, "bad").candidates, [])
