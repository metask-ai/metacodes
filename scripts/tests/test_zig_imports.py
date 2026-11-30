from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_scope  # noqa: E402
import zig_imports  # noqa: E402

MODULES = {"metacodes-low": "low/root.zig", "metacodes-mid": "mid/root.zig"}
SOURCES = {
    "low/root.zig": (
        'pub const util = struct {\n'
        '    pub const a = @import("util/a.zig");\n'
        '    pub const deep = struct { pub const b = @import("util/b.zig"); };\n'
        '};\n'
        'pub const c = @import("c.zig");\n'
        'pub const again = @import("c.zig").inner;\n'
        'test { _ = util.a; }\n'
    ),
    "low/util/a.zig": 'pub fn f() u8 { return 1; }\ntest "a" {}\ntest "a two" {}\n',
    "low/util/b.zig": 'const a = @import("a.zig");\ntest "b" {}\n',
    "low/c.zig": 'pub const inner = @import("util/b.zig");\n',
    "mid/root.zig": 'pub const uses = @import("uses.zig");\npub const low_a = @import("metacodes-low").util.a;\n',
    "mid/uses.zig": (
        'const a = @import("metacodes-low").util.a;\n'
        'const b = @import("metacodes-low").util.deep.b.f;\n'
        'const n = @import("metacodes-low").util;\n'
        'const s = @import("std");\n'
        '// const gone = @import("gone.zig");\n'
        'const text =\n'
        '    \\\\@import("gone.zig")\n'
        ';\n'
        'const quoted = "@import(\\"gone.zig\\")";\n'
        'const o = @import("build_info");\n'
        'const e = @embedFile("data.txt");\n'
        'test "uses" {}\n'
    ),
    "mid/twice.zig": 'const a = @import("metacodes-mid").low_a;\nconst bare = @import("metacodes-low");\n',
    "mid/through.zig": 'const b = @import("metacodes-low").again;\n',
}


def build(sources=SOURCES, modules=MODULES) -> zig_imports.Graph:
    return zig_imports.build_graph(sources.__getitem__, sorted(sources), modules)


class GraphTest(unittest.TestCase):
    def test_relative_imports_and_the_module_they_form(self) -> None:
        graph = build()
        self.assertEqual(graph.errors, [])
        self.assertEqual(graph.edges["low/util/b.zig"], {"low/util/a.zig"})
        self.assertEqual(graph.module_files("low/root.zig"),
                         {"low/root.zig", "low/util/a.zig", "low/util/b.zig", "low/c.zig"})

    def test_a_member_chain_resolves_through_the_root_to_the_file(self) -> None:
        graph = build()
        self.assertEqual(graph.edges["mid/uses.zig"],
                         {"low/util/a.zig", "low/util/b.zig", "low/root.zig", "build.zig", "mid/data.txt"})
        self.assertEqual(graph.local["mid/uses.zig"], set())

    def test_a_re_export_of_a_re_export_is_followed_and_its_file_kept(self) -> None:
        graph = build()
        self.assertEqual(graph.edges["mid/twice.zig"], {"low/util/a.zig", "low/root.zig"})
        self.assertEqual(graph.edges["mid/through.zig"], {"low/c.zig", "low/util/b.zig"})

    def test_comments_and_strings_are_not_imports(self) -> None:
        self.assertNotIn("mid/gone.zig", build().edges["mid/uses.zig"])

    def test_tests_namespaces_and_embeds(self) -> None:
        graph = build()
        self.assertEqual((graph.tests["low/util/a.zig"], graph.tests["low/root.zig"], graph.tests["low/c.zig"]), (2, 1, 0))
        self.assertEqual(graph.embedded(), {"mid/data.txt"})
        self.assertEqual(zig_imports.module_namespace("low/root.zig", "low/util/a.zig"), "util.a")
        self.assertEqual(zig_imports.module_namespace("apps/cli/src/main.zig", "apps/cli/src/main.zig"), "main")

    def test_a_dependent_is_always_in_the_reverse_closure(self) -> None:
        graph = build()
        for changed in graph.files:
            reached = graph.reverse_closure([changed])
            for source, targets in graph.edges.items():
                if targets & reached:
                    self.assertIn(source, reached, f"{source} imports a file that reaches {changed}")
        self.assertEqual(graph.reverse_closure(["low/util/a.zig"]),
                         {"low/util/a.zig", "low/util/b.zig", "low/c.zig", "low/root.zig", "mid/root.zig",
                          "mid/uses.zig", "mid/twice.zig", "mid/through.zig"})
        self.assertEqual(graph.reverse_closure(["low/c.zig"]), {"low/c.zig", "low/root.zig", "mid/root.zig",
                                                                "mid/through.zig", "mid/twice.zig", "mid/uses.zig"})

    def test_what_cannot_be_resolved_is_an_error(self) -> None:
        for source, wanted in (
            ('const x = @import("missing.zig");\n', "missing.zig"),
            ('const x = @import("unheard_of");\n', "unheard_of"),
            ('const x = @import("metacodes-low").c.nope;\n', None),
            ('const p = "a.txt";\nconst x = @embedFile(p);\n', "not a string literal"),
        ):
            graph = build({**SOURCES, "mid/new.zig": source})
            if wanted is None:
                self.assertEqual(graph.errors, [])
                self.assertEqual(graph.edges["mid/new.zig"], {"low/c.zig"})
            else:
                self.assertEqual(len(graph.errors), 1, source)
                self.assertIn(wanted, graph.errors[0])

    def test_a_re_export_cycle_is_an_error(self) -> None:
        graph = build({"x/root.zig": 'pub const a = @import("metacodes-x").a;\n',
                       "x/use.zig": 'const a = @import("metacodes-x").a;\n'}, {"metacodes-x": "x/root.zig"})
        self.assertTrue(any("hops" in error for error in graph.errors))


class TreeTest(unittest.TestCase):
    def test_the_tree_s_graph_resolves_every_import(self) -> None:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None))
        listed = subprocess.run(["git", "ls-files", "-z"], cwd=str(ROOT), capture_output=True, check=True).stdout
        paths = [path for path in ci_scope.graph_sources(listed.decode("utf-8").split("\0")) if (ROOT / path).is_file()]
        graph = zig_imports.build_graph(ci_scope.tree_reader(ROOT, None), paths, ci_scope.import_modules(layout))
        self.assertEqual(graph.errors, [])
        for package, root in ci_scope.inline_roots(layout).items():
            self.assertIn(root, graph.files, package)
            self.assertGreater(sum(graph.tests.get(path, 0) for path in graph.module_files(root)), 0, package)


if __name__ == "__main__":
    unittest.main()
