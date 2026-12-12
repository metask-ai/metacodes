from __future__ import annotations

import json
import re
import unittest
from pathlib import Path
from typing import Dict, List, Mapping, Tuple

ROOT = Path(__file__).resolve().parents[2]
CONTRACT_PATH = ROOT / "tests/contract/bench_consumer.json"
ARGUMENTS_PATH = ROOT / "packages/runner/src/arguments.zig"
TYPES_PATH = ROOT / "packages/ai/src/types.zig"
EFFORT_PATH = ROOT / "packages/base/src/util/reasoning_effort.zig"
TEAMWORK_CMD_PATH = ROOT / "packages/teamwork/src/command.zig"
SCHEMA_SOURCES = (
    ROOT / "packages/guard/src/tools/observation.zig",
    ROOT / "packages/guard/src/core/tool_observation_journal.zig",
    ROOT / "packages/guard/src/core/execution_effect.zig",
)
SCHEMA_CONST_RE = re.compile(r'pub const ([A-Z0-9_]+) = "(metacodes[^"]+)";')


def load_contract(path: Path = CONTRACT_PATH) -> Dict[str, object]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("schema") != "metacodes.bench-consumer-contract/v1":
        raise AssertionError(f"unexpected contract schema: {data.get('schema')!r}")
    return data


def enum_members(source: str, enum_header: str) -> List[str]:
    body = source.split(enum_header, 1)[1].split("pub fn", 1)[0]
    return re.findall(r"^\s+([a-z][a-z0-9_]*),$", body, re.MULTILINE)


def current_schema_constants(sources: Mapping[str, str]) -> Dict[Tuple[str, str], str]:
    constants: Dict[Tuple[str, str], str] = {}
    for name, text in sources.items():
        for const_name, value in SCHEMA_CONST_RE.findall(text):
            if re.search(r"_V\d+$", const_name):
                continue
            constants[(name, const_name)] = value
    return constants


def check_cli_contract(
    contract: Mapping[str, object],
    arguments_text: str,
    types_text: str,
    effort_text: str,
    teamwork_text: str,
) -> List[str]:
    errors: List[str] = []
    for flag in contract["cli_flags"]:
        if f'std.mem.eql(u8, arg, "{flag}")' not in arguments_text:
            errors.append(f"missing runner CLI flag {flag}")
    previews = set(enum_members(types_text, "pub const PreviewFeature = enum {"))
    for feature in contract["preview_features"]:
        if feature not in previews:
            errors.append(f"missing PreviewFeature.{feature}")
    efforts = set(enum_members(effort_text, "pub const ReasoningEffort = enum {"))
    for effort in contract["reasoning_efforts"]:
        if effort not in efforts:
            errors.append(f"missing ReasoningEffort.{effort}")
    for flag in contract["teamwork_flags"]:
        if f'eq(arg, "{flag}")' not in teamwork_text:
            errors.append(f"missing teamwork CLI flag {flag}")
    return errors


def check_schema_contract(
    contract: Mapping[str, object],
    sources: Mapping[str, str],
) -> List[str]:
    errors: List[str] = []
    constants = current_schema_constants(sources)
    accepted = set(contract["accepted_event_schemas"])
    emitted_formal_batch = constants.get(("observation.zig", "FORMAL_BATCH_SCHEMA_VERSION"))
    expected_formal_batch = contract["current_formal_batch_schema"]
    if emitted_formal_batch != expected_formal_batch:
        errors.append(
            f"FORMAL_BATCH_SCHEMA_VERSION drifted: emitted {emitted_formal_batch!r}, "
            f"bench consumer expects {expected_formal_batch!r}"
        )
    if expected_formal_batch not in accepted:
        errors.append(f"current_formal_batch_schema {expected_formal_batch!r} missing from accepted_event_schemas")
    for (filename, const_name), value in sorted(constants.items()):
        if value not in accepted:
            errors.append(f"{filename}:{const_name}={value!r} is not accepted by bench consumer contract")
    return errors


class BenchConsumerContractTest(unittest.TestCase):
    def test_every_bench_cli_flag_preview_and_effort_is_supported(self) -> None:
        contract = load_contract()
        self.assertTrue(contract["cli_flags"])
        self.assertTrue(contract["preview_features"])
        self.assertTrue(contract["reasoning_efforts"])
        self.assertTrue(contract["teamwork_flags"])
        errors = check_cli_contract(
            contract,
            ARGUMENTS_PATH.read_text(encoding="utf-8"),
            TYPES_PATH.read_text(encoding="utf-8"),
            EFFORT_PATH.read_text(encoding="utf-8"),
            TEAMWORK_CMD_PATH.read_text(encoding="utf-8"),
        )
        self.assertEqual(errors, [])

    def test_every_current_zig_event_schema_is_accepted_by_bench_consumer(self) -> None:
        contract = load_contract()
        sources = {path.name: path.read_text(encoding="utf-8") for path in SCHEMA_SOURCES}
        constants = current_schema_constants(sources)
        self.assertGreaterEqual(len(constants), 10, constants)
        self.assertIn(("observation.zig", "SCHEMA_VERSION"), constants)
        self.assertIn(("observation.zig", "FORMAL_BATCH_SCHEMA_VERSION"), constants)
        self.assertIn(("tool_observation_journal.zig", "SCHEMA_VERSION"), constants)
        self.assertIn(("execution_effect.zig", "SCHEMA_VERSION"), constants)
        self.assertEqual(check_schema_contract(contract, sources), [])

    def test_schema_bump_and_flag_removal_are_rejected(self) -> None:
        contract = load_contract()
        sources = {path.name: path.read_text(encoding="utf-8") for path in SCHEMA_SOURCES}
        bumped = dict(sources)
        bumped["observation.zig"] = bumped["observation.zig"].replace(
            'pub const FORMAL_BATCH_SCHEMA_VERSION = "metacodes-project-formal-decision-batch-v6";',
            'pub const FORMAL_BATCH_SCHEMA_VERSION = "metacodes-project-formal-decision-batch-v7";',
            1,
        )
        schema_errors = check_schema_contract(contract, bumped)
        self.assertTrue(any("metacodes-project-formal-decision-batch-v7" in err for err in schema_errors), schema_errors)

        arguments_text = ARGUMENTS_PATH.read_text(encoding="utf-8").replace(
            'std.mem.eql(u8, arg, "--stall-gate")',
            'std.mem.eql(u8, arg, "--removed-flag")',
            1,
        )
        types_text = TYPES_PATH.read_text(encoding="utf-8").replace("    execute_code,\n", "", 1)
        teamwork_text = TEAMWORK_CMD_PATH.read_text(encoding="utf-8").replace(
            'eq(arg, "--request-file")',
            'eq(arg, "--removed-request-file")',
            1,
        )
        effort_text = EFFORT_PATH.read_text(encoding="utf-8").replace("    high,\n", "", 1)
        cli_errors = check_cli_contract(contract, arguments_text, types_text, effort_text, teamwork_text)
        self.assertIn("missing ReasoningEffort.high", cli_errors)
        self.assertIn("missing runner CLI flag --stall-gate", cli_errors)
        self.assertIn("missing PreviewFeature.execute_code", cli_errors)
        self.assertIn("missing teamwork CLI flag --request-file", cli_errors)


if __name__ == "__main__":
    unittest.main()
