from __future__ import annotations

import csv
import ctypes
import os
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
if os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") != "1":
    sys.path.insert(0, str(ROOT / "sdk/python/src"))

from metacodes import _native as n  # noqa: E402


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

    def test_kernel_alias_coverage(self):
        source = (ROOT / "packages/guard/src/permission/mode.zig").read_text()
        parser = source.split("pub fn parseStrict(", 1)[1].split("pub fn disabledReason(", 1)[0]
        names = set(re.findall(r'std\.mem\.eql\(u8, \w+, "([^"]+)"\)', parser))
        covered = {case["name"] for case in permission_cases() if int(case["code"])}
        self.assertTrue(names <= covered, names - covered)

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
