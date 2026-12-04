from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_scope  # noqa: E402


class BundleScopeReplayTest(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.git("init", "-q")
        self.git("config", "user.name", "scope fixture")
        self.git("config", "user.email", "scope@example.invalid")
        layers = '.{ .packages = .{\n'
        for name, path, root, dependencies in (
            ("base", "packages/base/", "packages/base/src/root.zig", ()),
            ("kernel", "packages/kernel/", "packages/kernel/src/root.zig", ("base",)),
            ("agentcore", "packages/agentcore/", "packages/agentcore/root.zig", ("base", "kernel")),
            ("runner", "packages/runner/", "packages/runner/src/root.zig", ("base", "kernel")),
            ("cli", "apps/cli/", "apps/cli/src/main.zig", ("base",)),
        ):
            deps = ", ".join(f'"{dep}"' for dep in dependencies)
            layers += f'.{{ .name = "{name}", .paths = .{{"{path}"}}, .root = "{root}", .allowed_dependencies = .{{{deps}}} }},\n'
            self.write(root, 'test "fixture" {}\n')
        layers += '} }\n'
        self.write("layers.zon", layers)
        self.write("layer_baseline.zon", ".{}\n")
        self.write("build.zig", "\n".join(f'const s = b.step("test:{name}", "");'
                                           for name in ("base", "kernel", "agentcore", "runner", "cli")))
        self.write("apps/cli/src/main.zig", 'const base = @import("metacodes-base");\ntest "cli" { _ = base; }\n')
        self.write("apps/cli/agentcore.lock.json", json.dumps({"fixture": "locked kernel"}))
        self.write("tests/tty/cases/test_fixture.py", "pass\n")
        self.commit("isolated CLI fixture")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", *args], cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def replay_change(self, *paths: str, expected_scope="packages"):
        for rel in paths:
            with (self.root / rel).open("a", encoding="utf-8") as handle:
                handle.write("\n")
        head = self.commit("change fixture inputs")
        scope, reason, changes, layout, requirement = ci_scope._replay_decision(
            self.root, head, None, False, ci_scope.RELEASE_DOCS)
        self.assertEqual(scope, expected_scope, reason)
        files, read = ci_scope.tree_sources(self.root, head)
        graph = ci_scope.suite_graph(files, read, layout())
        self.assertFalse(graph.binary.unknown)
        chosen = ci_scope.select(scope, changes, layout(), graph=graph, requirement=requirement)
        replay = ci_scope.replay_tests(self.root, [head], None, True)[0]
        self.assertEqual(replay.tty_cases, 1 if chosen.tty else 0)
        return chosen

    def test_isolated_kernel_change_does_not_select_cli_or_tty(self) -> None:
        chosen = self.replay_change("packages/kernel/src/root.zig")
        self.assertNotIn("cli", chosen.packages)
        self.assertNotIn("test:cli", chosen.package_tests)
        self.assertIn("test:kernel", chosen.package_tests)
        self.assertIn("test:runner", chosen.package_tests)
        self.assertFalse(chosen.tty)

    def test_lock_change_selects_cli_integration_product_and_all_tty(self) -> None:
        chosen = self.replay_change("apps/cli/agentcore.lock.json")
        self.assertIn("test:cli", chosen.package_tests)
        self.assertTrue(chosen.integration and chosen.product and chosen.tty)
        self.assertEqual((chosen.tty_domains, chosen.tty_cases), ((), ()))

    def test_cli_and_kernel_change_selects_cli_integration_product_and_all_tty(self) -> None:
        chosen = self.replay_change("packages/kernel/src/root.zig", "apps/cli/src/main.zig")
        self.assertTrue(chosen.integration and chosen.product and chosen.tty)
        self.assertIn("test:cli", chosen.package_tests)

    def test_a_base_change_still_selects_both_kernel_and_cli(self) -> None:
        chosen = self.replay_change("packages/base/src/root.zig", expected_scope="full")
        self.assertIn("kernel", chosen.packages)
        self.assertIn("cli", chosen.packages)
        self.assertTrue(chosen.complete)
        self.assertTrue(chosen.tty)

    def test_a_remaining_source_dependency_keeps_cli_protection(self) -> None:
        layers = (self.root / "layers.zon").read_text(encoding="utf-8")
        self.write("layers.zon", layers.replace('.allowed_dependencies = .{"base"} },\n} }',
                                                 '.allowed_dependencies = .{"base", "kernel"} },\n} }'))
        self.write("apps/cli/src/main.zig", 'const kernel = @import("metacodes-kernel");\npub fn main() void { _ = kernel; }\n')
        self.commit("CLI still uses kernel sources")
        chosen = self.replay_change("packages/kernel/src/root.zig")
        self.assertIn("test:cli", chosen.package_tests)
        self.assertTrue(chosen.tty)


if __name__ == "__main__":
    unittest.main()
