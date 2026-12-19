from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import ci_scope  # noqa: E402
import zig_closure  # noqa: E402

MODULE_ROOT = """const std = @import("std");
pub const a = @import("a.zig");
pub const helper = helperFn;
pub const ns = struct {
    pub const b = @import("b.zig");
    pub const c = @import("c.zig");
};
pub const lower = @import("lower");
fn helperFn() void {
    _ = @import("d.zig");
}
"""
LOWER_ROOT = """pub const deep = struct {
    pub const e = @import("deep/e.zig");
};
"""
FIXTURE = {
    "m/root.zig": MODULE_ROOT,
    "m/a.zig": "pub fn run() void {}\n",
    "m/b.zig": "pub fn run() void {}\n",
    "m/c.zig": "const x = @import(\"c_inner.zig\");\npub fn run() void { x.go(); }\n",
    "m/c_inner.zig": "pub fn go() void {}\n",
    "m/d.zig": "pub fn run() void {}\n",
    "lower/root.zig": LOWER_ROOT,
    "lower/deep/e.zig": "pub fn run() void {}\n",
    "tools/probe.zig": "const m = @import(\"m\");\npub fn main() void { m.a.run(); }\n",
    "data/table.json": "{}\n",
    "data/more/x.json": "{}\n",
}
ROOTS = zig_closure.Roots(
    modules={"m": "m/root.zig", "lower": "lower/root.zig", "options": None},
    binaries={"probe": "tools/probe.zig"},
    environment={"FIXTURE_PROBE_BIN": "tools/probe.zig"},
    test_prefixes=("tests/",),
)


def closure_of(test: str, extra: dict = None) -> zig_closure.Closure:
    files = dict(FIXTURE)
    files.update(extra or {})
    return zig_closure.Graph({path: path for path in files}, files.__getitem__, ROOTS).closure(test)


class ParseTest(unittest.TestCase):
    def test_comments_and_multiline_strings_do_not_import(self) -> None:
        parsed = zig_closure.parse('// @import("x.zig")\nconst s =\n    \\\\@import("y.zig")\n;\nconst a = @import("a.zig");\n')
        self.assertEqual(parsed.uses, [])
        self.assertEqual(parsed.table.members["a"], zig_closure.Ref("a.zig", ()))

    def test_aliases_follow_their_member_chains(self) -> None:
        parsed = zig_closure.parse('const m = @import("m");\nconst ns = m.ns;\nfn f() void { ns.b.run(); m.a.run(); x.m.a(); }\n')
        self.assertEqual(parsed.uses, [zig_closure.Ref("m", ("ns", "b", "run")), zig_closure.Ref("m", ("a", "run"))])

    def test_a_bare_alias_use_is_the_whole_target(self) -> None:
        parsed = zig_closure.parse('const m = @import("m");\ntest { std.testing.refAllDecls(m); }\n')
        self.assertEqual(parsed.uses, [zig_closure.Ref("m", ())])

    def test_public_aliases_are_exports_and_private_ones_are_not(self) -> None:
        parsed = zig_closure.parse('pub const a = @import("a.zig");\nconst b = @import("b.zig");\n')
        self.assertEqual(parsed.exports, [zig_closure.Ref("a.zig", ())])

    def test_an_inventory_holds_nothing_but_its_imports(self) -> None:
        self.assertTrue(zig_closure.inventory_only('//! inventory\ntest {\n    _ = @import("a_test.zig");\n}\n'))
        self.assertTrue(zig_closure.inventory_only('comptime {\n    _ = @import("a_test.zig");\n}\n'))
        for text in ('pub const std_options = .{};\ntest { _ = @import("a_test.zig"); }\n',
                     'test { _ = @import("a_test.zig").inner; }\n',
                     'test { std.testing.refAllDecls(@This()); }\n'):
            with self.subTest(text=text):
                self.assertFalse(zig_closure.inventory_only(text))
        for root in ci_scope.SUITE_ROOTS:
            with self.subTest(root=root):
                self.assertTrue(zig_closure.inventory_only((ROOT / root).read_text(encoding="utf-8")))

    def test_inventory_lists_the_files_a_suite_root_imports(self) -> None:
        text = 'test {\n    _ = @import("component/a_test.zig");\n    _ = @import("integration/b_test.zig");\n}\n'
        self.assertEqual(zig_closure.inventory("tests/integration_suite.zig", text),
                         ("tests/component/a_test.zig", "tests/integration/b_test.zig"))


class ClosureTest(unittest.TestCase):
    def test_a_member_use_reaches_only_the_file_it_names(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const m = @import("m");\ntest { m.a.run(); }\n'})
        self.assertEqual(found.unknown, ())
        self.assertEqual(found.files, {"tests/t.zig", "m/root.zig", "m/a.zig"})

    def test_a_namespace_use_reaches_every_file_in_it_and_their_imports(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const m = @import("m");\nconst ns = m.ns;\ntest { _ = ns; }\n'})
        self.assertEqual(found.files, {"tests/t.zig", "m/root.zig", "m/b.zig", "m/c.zig", "m/c_inner.zig"})

    def test_re_exports_are_followed_into_lower_modules(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const m = @import("m");\ntest { m.lower.deep.e.run(); }\n'})
        self.assertEqual(found.files, {"tests/t.zig", "m/root.zig", "lower/root.zig", "lower/deep/e.zig"})

    def test_a_use_the_root_does_not_re_export_takes_the_whole_root(self) -> None:
        for source in ('const m = @import("m");\ntest { m.helper(); }\n',
                       'const m = @import("m");\ntest { std.testing.refAllDecls(m); }\n',
                       'const m = @import("m");\ntest { m.missing.run(); }\n'):
            with self.subTest(source=source):
                found = closure_of("tests/t.zig", {"tests/t.zig": source})
                self.assertTrue({"m/a.zig", "m/b.zig", "m/c_inner.zig", "m/d.zig", "lower/deep/e.zig"} <= found.files)

    def test_a_relative_import_reaches_the_file_and_what_it_imports(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const c = @import("../m/c.zig");\ntest { c.run(); }\n'})
        self.assertEqual(found.files, {"tests/t.zig", "m/c.zig", "m/c_inner.zig"})

    def test_a_struct_with_fields_or_methods_takes_its_whole_file(self) -> None:
        worker = ('const dep = @import("dep.zig");\n'
                  'pub const Worker = struct {\n    count: u8 = 0,\n    pub fn run(_: *@This()) void { dep.run(); }\n};\n'
                  'pub const Exports = struct {\n    pub const a = @import("a.zig");\n    pub const inner = struct {\n'
                  '        pub const b = @import("b.zig");\n    };\n};\n')
        extra = {"w/root.zig": worker, "w/dep.zig": "pub fn run() void {}\n", "w/a.zig": "\n", "w/b.zig": "\n"}
        files = dict(FIXTURE, **extra)
        roots = zig_closure.Roots(dict(ROOTS.modules, w="w/root.zig"), {}, {}, ("tests/",))
        files["tests/t.zig"] = 'const Worker = @import("w").Worker;\ntest { var w: Worker = .{}; w.run(); }\n'
        files["tests/u.zig"] = 'const w = @import("w");\ntest { _ = w.Exports.inner.b; }\n'
        graph = zig_closure.Graph({path: path for path in files}, files.__getitem__, roots)
        self.assertIn("w/dep.zig", graph.closure("tests/t.zig").files)
        self.assertEqual(graph.closure("tests/u.zig").files, {"tests/u.zig", "w/root.zig", "w/b.zig"})

    def test_an_import_of_an_expression_is_unknown(self) -> None:
        for source in ('const path = "../m/a.zig";\nconst a = @import(path);\ntest { a.run(); }\n',
                       'const a = @import("../m/" ++ "a.zig");\ntest { a.run(); }\n',
                       'const name = "x.json";\nconst j = @embedFile(name);\n'):
            with self.subTest(source=source):
                self.assertNotEqual(closure_of("tests/t.zig", {"tests/t.zig": source}).unknown, ())

    def test_generated_modules_name_no_file(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const o = @import("options");\nconst std = @import("std");\n'
                                                         'test { _ = o.version; _ = std.mem; }\n'})
        self.assertEqual((found.files, found.unknown), ({"tests/t.zig"}, ()))

    def test_what_the_scan_cannot_follow_is_unknown(self) -> None:
        for source in ('const x = @import("unmapped");\ntest { x.run(); }\n',
                       'const x = @import("gone.zig");\ntest { x.run(); }\n',
                       'test { _ = "zig-out/bin/unmapped_tool"; }\n',
                       'test { _ = "zig-out/lib/libx.a"; }\n'):
            with self.subTest(source=source):
                self.assertNotEqual(closure_of("tests/t.zig", {"tests/t.zig": source}).unknown, ())

    def test_a_test_that_runs_a_built_binary_depends_on_its_closure(self) -> None:
        for value in ("zig-out/bin/probe", "zig-out/bin/probe.exe", "FIXTURE_PROBE_BIN"):
            with self.subTest(value=value):
                found = closure_of("tests/t.zig", {"tests/t.zig": f'test {{ _ = "{value}"; }}\n'})
                self.assertEqual(found.unknown, ())
                self.assertEqual(found.files, {"tests/t.zig", "tools/probe.zig", "m/root.zig", "m/a.zig"})

    def test_repository_paths_a_test_names_are_its_inputs(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'test { _ = "data/table.json"; _ = "data/more/"; }\n'})
        self.assertEqual(found.files, {"tests/t.zig", "data/table.json", "data/more/x.json"})
        walked = closure_of("tests/t.zig", {"tests/t.zig": 'test { for ([_][]const u8{ "data", "m" }) |dir| _ = dir; }\n'})
        self.assertTrue({"data/table.json", "data/more/x.json", "m/a.zig", "m/root.zig"} <= walked.files)
        everything = closure_of("tests/t.zig", {"tests/t.zig": 'test { _ = "."; }\n'})
        self.assertIn("lower/deep/e.zig", everything.files)
        empty = closure_of("tests/t.zig", {"tests/t.zig": 'test { _ = ""; _ = "/"; }\n'})
        self.assertEqual(empty.files, {"tests/t.zig"})
        product = closure_of("m/a.zig", {"m/a.zig": 'pub fn run() void { _ = "data/table.json"; }\n'})
        self.assertEqual(product.files, {"m/a.zig"})

    def test_embedded_files_and_modules_are_inputs(self) -> None:
        found = closure_of("tests/t.zig", {"tests/t.zig": 'const j = @embedFile("../data/table.json");\n'})
        self.assertEqual(found.files, {"tests/t.zig", "data/table.json"})

    def test_reaching_selects_a_test_whose_closure_holds_a_change_or_is_unknown(self) -> None:
        closures = {"a": zig_closure.Closure(frozenset({"x.zig"})), "b": zig_closure.Closure(frozenset({"y.zig"})),
                    "c": zig_closure.Closure(frozenset(), ("doubt",))}
        self.assertEqual(zig_closure.reaching(closures, ["x.zig"]), {"a", "c"})
        self.assertEqual(zig_closure.reaching(closures, []), {"c"})


def base_package_roots() -> set[str]:
    base = ROOT / "packages" / "base"
    build = (base / "build.zig").read_text(encoding="utf-8")
    dependencies = dict(re.findall(r'\.(\w+) = \.\{ \.path = "([^"]+)" \}', (base / "build.zig.zon").read_text(encoding="utf-8")))
    roots = [base / path for path in re.findall(r'\bb\.path\("([^"]+)"\)', build)]
    roots += [base / dependencies[name] / path for name, path in re.findall(r'b\.dependency\("(\w+)", \.\{\}\)\.path\("([^"]+)"\)', build)]
    return {root.resolve().relative_to(ROOT).as_posix() for root in roots}


def tracked_tree() -> ci_scope.SuiteGraph:
    layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None))
    return ci_scope.suite_graph(*ci_scope.tree_sources(ROOT, None), layout)


class RepositoryTest(unittest.TestCase):
    graph: ci_scope.SuiteGraph

    @classmethod
    def setUpClass(cls) -> None:
        cls.graph = tracked_tree()

    def test_every_suite_test_and_the_binary_have_a_known_closure(self) -> None:
        self.assertGreater(len(self.graph.suites), 100)
        unknown = {test: found.unknown for test, found in self.graph.suites.items() if found.unknown}
        self.assertEqual(unknown, {}, "map the module or binary in ci_scope.TEST_MODULES / TEST_BINARIES")
        self.assertEqual(self.graph.binary.unknown, ())
        self.assertIn("apps/metacodes/main.zig", self.graph.binary.files)
        self.assertIn("apps/cli/src/main.zig", self.graph.binary.files)
        self.assertIn("packages/runner/src/startup.zig", self.graph.binary.files)

    def test_each_closure_holds_the_test_and_every_file_it_imports_relatively(self) -> None:
        for test, found in self.graph.suites.items():
            with self.subTest(test=test):
                self.assertIn(test, found.files)
                text = (ROOT / test).read_text(encoding="utf-8")
                for spec in re.findall(r'@import\("([^"]+\.zig)"\)', text):
                    target = str(Path(test).parent / spec)
                    self.assertIn(str(Path(target).resolve().relative_to(ROOT)), found.files)

    def test_a_test_that_runs_the_cli_binary_depends_on_all_of_it(self) -> None:
        runners = [test for test in self.graph.suites if "METACODES_TEST_CLI_BIN" in (ROOT / test).read_text(encoding="utf-8")]
        self.assertTrue(runners)
        for test in runners:
            with self.subTest(test=test):
                self.assertLessEqual(self.graph.binary.files, self.graph.suites[test].files)

    def test_changing_a_file_selects_every_test_that_uses_it(self) -> None:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None))
        cases = (
            ("packages/coding/src/core/agent_loop.zig", "tests/component/execute_code_test.zig"),
            ("packages/coding/src/tools/task_batch.zig", "tests/component/task_batch_test.zig"),
            ("packages/runner/src/model_listing.zig", "apps/cli/tests/component/picker_reasoning_test.zig"),
            ("apps/cli/src/repl/model_picker.zig", "apps/cli/tests/component/picker_reasoning_test.zig"),
            ("apps/cli/src/repl/picker_catalog.zig", "apps/cli/tests/component/picker_reasoning_test.zig"),
            ("tests/_harness/mock_sse_server.zig", "tests/integration/http_stream_e2e_test.zig"),
        )
        for changed, user in cases:
            with self.subTest(changed=changed):
                self.assertIn(user, self.graph.suites)
                kinds = {changed: ci_scope.path_kind(changed, layout)}
                skipped = ci_scope.unaffected_suite_tests([("M", changed)], kinds, self.graph)
                self.assertNotIn(user, skipped)
                self.assertEqual(set(skipped) & zig_closure.reaching(self.graph.suites, [changed]), set())
        jev = "packages/jev/src/client.zig"
        skipped = ci_scope.unaffected_suite_tests([("M", jev)], {jev: "package"}, self.graph)
        for guard in ("tests/component/redirect_credential_test.zig", "tests/component/http_send_failure_test.zig"):
            self.assertNotIn(guard, skipped)
        apart = "packages/lsp/src/client.zig"
        skipped = ci_scope.unaffected_suite_tests([("M", apart)], {apart: "package"}, self.graph)
        self.assertIn("tests/component/kg_task_projection_test.zig", skipped)
        self.assertNotIn("tests/component/execute_code_test.zig", skipped)

    def test_the_module_and_binary_roots_are_the_ones_build_zig_wires(self) -> None:
        build = "\n".join(path.read_text(encoding="utf-8")
                           for path in [ROOT / "build.zig", *sorted((ROOT / "build").glob("*.zig"))])
        packaged = base_package_roots()
        release_roots = set(re.findall(r'addReleaseExecutable\(b, "([^"]+)", "([^"]+)"', build))
        for name, root in ci_scope.TEST_MODULES.items():
            with self.subTest(module=name):
                self.assertIn(f'"{name}"', build)
                if root is not None:
                    self.assertTrue(f'b.path("{root}")' in build or root in packaged, root)
        for name, root in ci_scope.TEST_BINARIES.items():
            with self.subTest(binary=name):
                if (name, root) in release_roots:
                    factory = build.split("fn addReleaseExecutable(", 1)[1].split("\nfn ", 1)[0]
                    self.assertIn(".root_source_file = b.path(source)", factory)
                    self.assertIn(".name = name, .root_module = mod", factory)
                else:
                    self.assertIn(f'.name = "{name}"', build)
                    self.assertIn(f'b.path("{root}")', build)
        for suite in ci_scope.SUITE_ROOTS:
            with self.subTest(suite=suite):
                self.assertIn(f'b.path("{suite}")', build)
                self.assertRegex(build, rf'addAggregateSuiteRun\(b, \w+, "{re.escape(str(Path(suite).parent))}/"')

    def test_the_tree_at_a_revision_reads_what_the_working_tree_does(self) -> None:
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=str(ROOT), capture_output=True, text=True, check=True).stdout.strip()
        files, read = ci_scope.tree_sources(ROOT, head)
        committed = subprocess.run(["git", "show", f"{head}:{ci_scope.SUITE_ROOTS[0]}"], cwd=str(ROOT),
                                   capture_output=True, text=True, check=True).stdout
        self.assertEqual(read(ci_scope.SUITE_ROOTS[0]), committed)
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, head))
        self.assertIn(ci_scope.LAUNCHER_BINARY if "launcher" in layout.products else ci_scope.CLI_MODULE, files)
        self.assertIn(ci_scope.CLI_MODULE, files)


    def test_every_inline_binary_root_is_in_the_tree_and_holds_tests(self) -> None:
        layout = ci_scope.load_layout(ci_scope.tree_reader(ROOT, None))
        files, read = ci_scope.tree_sources(ROOT, None)
        graph = ci_scope.suite_graph(files, read, layout)
        self.assertEqual({module.package for module in graph.inline}, {package for package, _ in ci_scope.inline_roots(layout)})
        for module in graph.inline:
            with self.subTest(package=module.package):
                self.assertGreater(sum(module.tests.get(path, 0) for path in module.binary), 0)


class InlineModuleTest(unittest.TestCase):
    def test_a_range_bound_keeps_its_import_alias(self) -> None:
        source = 'const helper = @import("helper.zig");\ntest { const s = "abc"; _ = s[0..helper.end()]; _ = 1.5e+3; }\n'
        self.assertIn(zig_closure.Ref("helper.zig", ("end",)), zig_closure.parse(source).uses)
        self.assertEqual([kind for kind, text in zig_closure.tokenize("0..9 1.5 0x1f") if kind == "number"],
                         ["number", "number", "number", "number"])

    def test_the_files_a_root_s_test_block_always_analyses(self) -> None:
        files = {
            "m/root.zig": ('pub const ns = struct { pub const a = @import("a.zig"); };\n'
                           'pub const b = @import("b.zig");\npub const lazy = struct { pub const c = @import("c.zig"); };\n'
                           'fn later() void { _ = @import("d.zig"); }\n'
                           'test { std.testing.refAllDecls(@This()); std.testing.refAllDecls(ns); _ = &@import("e.zig"); }\n'),
            **{f"m/{name}.zig": 'test "x" {}\n' for name in "abcde"},
        }
        graph = zig_closure.Graph({path: path for path in files}, files.__getitem__, ROOTS)
        self.assertEqual(graph.eager_files("m/root.zig"), {"m/a.zig", "m/b.zig", "m/e.zig"})

    def test_only_a_test_block_that_always_runs_its_references_counts(self) -> None:
        names = {name: 'test "x" {}\n' for name in "abcdefg"}
        for root, eager in (
            ('pub const a = @import("a.zig");\nconst sample = a;\n'
             'test { std.testing.refAllDecls(@TypeOf(sample)); }\n', set()),
            ('const builtin = @import("builtin");\n'
             'test { if (builtin.os.tag == .linux) { _ = @import("b.zig"); } }\n', set()),
            ('const builtin = @import("builtin");\n'
             'test { if (builtin.os.tag == .linux) _ = @import("b.zig"); }\n', set()),
            ('test { _ = @import("c.zig"); if (true) return error.SkipZigTest; }\n', set()),
            ('test { comptime { _ = @import("d.zig"); } }\n', set()),
            ('const hidden = @import("e.zig");\npub const shown = @import("f.zig");\n'
             'test { std.testing.refAllDecls(@This()); }\n', {"m/f.zig"}),
            ('pub const ns = struct { pub const g = @import("g.zig"); };\n'
             'test "all" { std.testing.refAllDecls(ns); _ = &@import("a.zig"); }\n', {"m/g.zig", "m/a.zig"}),
            ('pub const Box = struct { test { _ = @import("b.zig"); } };\n', set()),
        ):
            files = {"m/root.zig": root, **{f"m/{name}.zig": text for name, text in names.items()}}
            graph = zig_closure.Graph({path: path for path in files}, files.__getitem__, ROOTS)
            with self.subTest(root=root):
                self.assertEqual(graph.eager_files("m/root.zig"), eager)

    def test_an_alias_declared_after_its_use_is_still_a_dependency(self) -> None:
        files = {"m/root.zig": 'test { _ = helper.end(); }\nconst helper = @import("helper.zig");\n',
                 "m/helper.zig": "pub fn end() usize { return 1; }\n"}
        graph = zig_closure.Graph({path: path for path in files}, files.__getitem__, ROOTS)
        found = graph.closure("m/root.zig")
        self.assertIn("m/helper.zig", found.files)
        self.assertEqual(found.unknown, ())
        self.assertEqual(graph.module_files("m/root.zig"), {"m/root.zig", "m/helper.zig"})

    def test_tests_and_the_files_a_module_root_reaches_by_relative_imports(self) -> None:
        files = dict(FIXTURE)
        files["m/a.zig"] = 'pub fn run() void {}\ntest "a" {}\ntest {}\nconst s = "test";\n'
        graph = zig_closure.Graph({path: path for path in files}, files.__getitem__, ROOTS)
        self.assertEqual((graph.tests("m/a.zig"), graph.tests("m/b.zig"), graph.tests("data/table.json")), (2, 0, 0))
        self.assertEqual(graph.module_files("m/root.zig"),
                         {"m/root.zig", "m/a.zig", "m/b.zig", "m/c.zig", "m/c_inner.zig", "m/d.zig"})


if __name__ == "__main__":
    unittest.main()
