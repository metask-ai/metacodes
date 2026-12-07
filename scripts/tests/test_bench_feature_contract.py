from __future__ import annotations

import ast
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class BenchFeatureContractTest(unittest.TestCase):
    def test_every_feature_flag_is_one_metacodes_parses(self):
        tree = ast.parse((ROOT / "bench/harbor/command.py").read_text(encoding="utf-8"))
        features = next(ast.literal_eval(node.value) for node in tree.body
                        if isinstance(node, ast.Assign)
                        and any(isinstance(target, ast.Name) and target.id == "ADVANCED_FEATURES"
                                for target in node.targets))
        self.assertTrue(features)
        arguments = (ROOT / "packages/runner/src/arguments.zig").read_text(encoding="utf-8")
        types = (ROOT / "packages/ai/src/types.zig").read_text(encoding="utf-8")
        preview = types.split("pub const PreviewFeature = enum {", 1)[1].split("pub fn", 1)[0]
        for name, entry in features.items():
            flag = entry["flag"]
            with self.subTest(feature=name):
                if flag.startswith("--preview="):
                    self.assertIn(flag[len("--preview="):] + ",", preview)
                else:
                    self.assertIn('std.mem.eql(u8, arg, "' + flag + '")', arguments)


if __name__ == "__main__":
    unittest.main()
