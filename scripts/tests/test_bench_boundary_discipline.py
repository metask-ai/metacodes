from __future__ import annotations

import ast
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Iterable, List, Set

ROOT = Path(__file__).resolve().parents[2]
BENCH = "bench"
EMBED = re.compile(r'@embedFile\("([^"]+)"\)')
BUILD_PATH = re.compile(r'\bb\.path\("([^"]+)"\)')
KERNEL_SOURCE_ROOTS = {"apps", "packages", "scripts"}


def tracked_files(root: Path) -> List[str]:
    listed = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=root,
                            capture_output=True, check=True).stdout.decode()
    return sorted(name for name in listed.split("\0") if name and (root / name).is_file())


def imported_roots(source: str) -> Set[str]:
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return set()
    roots = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            roots.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            roots.add(node.module.split(".")[0])
    return roots


def zig_references(path: Path, root: Path, source: str) -> Iterable[Path]:
    yield from ((path.parent / target).resolve() for target in EMBED.findall(source))
    yield from ((root / target).resolve() for target in BUILD_PATH.findall(source))


def repository_path_literals(source: str, repository_roots: Set[str]) -> Set[str]:
    tree = ast.parse(source)
    candidates = []
    for node in ast.walk(tree):
        if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Div):
            candidates.append(node.right)
        elif isinstance(node, ast.Call):
            name = node.func.id if isinstance(node.func, ast.Name) else getattr(node.func, "attr", "")
            if name in {"Path", "PurePath", "PurePosixPath", "PureWindowsPath", "open", "join", "joinpath"}:
                candidates.extend(node.args)
    return {node.value for node in candidates
            if isinstance(node, ast.Constant) and isinstance(node.value, str)
            and node.value.replace("\\", "/").split("/")[0] in repository_roots}


def crossings(root: Path, files: List[str]) -> List[str]:
    root = root.resolve()
    bench = root / BENCH
    repository_roots = {name.split("/")[0] for name in files if "/" in name} - {BENCH}
    found = []
    for name in files:
        path = root / name
        inside = name.startswith(BENCH + "/")
        if name.endswith(".py"):
            source = path.read_text(encoding="utf-8", errors="replace")
            roots = imported_roots(source)
            if inside:
                found += [f"{name} imports {other}" for other in sorted(roots & repository_roots)]
                found += [f"{name} references repository path {target}"
                          for target in sorted(repository_path_literals(source, repository_roots & KERNEL_SOURCE_ROOTS))]
            elif BENCH in roots:
                found.append(f"{name} imports bench")
        elif name.endswith(".zig") and not inside:
            source = path.read_text(encoding="utf-8", errors="replace")
            found += [f"{name} reads {target.relative_to(root).as_posix()}"
                      for target in zig_references(path, root, source)
                      if target == bench or bench in target.parents]
    return found


class BenchBoundaryTest(unittest.TestCase):
    def test_bench_and_the_rest_of_the_repository_do_not_reach_into_each_other(self) -> None:
        self.assertEqual(crossings(ROOT, tracked_files(ROOT)), [])

    def test_every_crossing_is_found(self) -> None:
        sources = {
            "bench/harbor/cli.py": "from scripts.eval import model\nimport json\nfrom bench.harbor import x\n",
            "bench/tests/test_x.py": 'import tests.tty.tty_driver\n(root / "apps" / "cli" / "src" / "main.zig").read_text()\nPath("packages/ai/src/types.zig").read_text()\n',
            "bench/workbuddy/overlay/agent.py": "from workbuddy_bench import agents\n",
            "scripts/eval/run.py": "import bench.harbor.cli\n",
            "scripts/eval/ok.py": "from scripts.eval import model\n",
            "scripts/eval/model.py": "",
            "tests/tty/tty_driver.py": "",
            "packages/ai/src/types.zig": "",
            "apps/cli/src/assets.zig": '.{ .bytes = @embedFile("../../../bench/harbor/cli.py") }\n',
            "build.zig": 'b.createModule(.{ .root_source_file = b.path("bench/assets.zig") });\n',
            "bench/assets.zig": "",
            "apps/cli/src/other.zig": '@embedFile("data.txt")\n',
            "apps/cli/src/data.txt": "",
        }
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for name, text in sources.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text, encoding="utf-8")
            found = crossings(root, sorted(sources))
        self.assertEqual(sorted(found), sorted([
            "bench/harbor/cli.py imports scripts",
            "bench/tests/test_x.py imports tests",
            "bench/tests/test_x.py references repository path apps",
            "bench/tests/test_x.py references repository path packages/ai/src/types.zig",
            "scripts/eval/run.py imports bench",
            "apps/cli/src/assets.zig reads bench/harbor/cli.py",
            "build.zig reads bench/assets.zig",
        ]))

    def test_bench_cannot_read_kernel_source_through_path_literals(self) -> None:
        roots = {"apps", "packages", "scripts"}
        for source, expected in (
            ('(root / "apps" / "cli" / "src" / "main.zig").read_text()', {"apps"}),
            ('(root / "packages/ai/src/types.zig").read_text()', {"packages/ai/src/types.zig"}),
            ('Path("packages\\\\ai\\\\src\\\\types.zig").read_bytes()', {"packages\\ai\\src\\types.zig"}),
            ('(root / "workbuddy" / "trace.py").read_text()', set()),
            ('message = "supports apps and packages"', set()),
            ('url = "packages/ab/cd/demo.tar.gz"', set()),
            ('marker = "apps/cli/src/main.zig"', set()),
        ):
            with self.subTest(source=source):
                self.assertEqual(repository_path_literals(source, roots), expected)


if __name__ == "__main__":
    unittest.main()
