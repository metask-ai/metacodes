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


def crossings(root: Path, files: List[str]) -> List[str]:
    root = root.resolve()
    bench = root / BENCH
    repository_roots = {name.split("/")[0] for name in files if "/" in name} - {BENCH}
    found = []
    for name in files:
        path = root / name
        inside = name.startswith(BENCH + "/")
        if name.endswith(".py"):
            roots = imported_roots(path.read_text(encoding="utf-8", errors="replace"))
            if inside:
                found += [f"{name} imports {other}" for other in sorted(roots & repository_roots)]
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
            "bench/tests/test_x.py": "import tests.tty.tty_driver\n",
            "bench/workbuddy/overlay/agent.py": "from workbuddy_bench import agents\n",
            "scripts/eval/run.py": "import bench.harbor.cli\n",
            "scripts/eval/ok.py": "from scripts.eval import model\n",
            "scripts/eval/model.py": "",
            "tests/tty/tty_driver.py": "",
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
            "scripts/eval/run.py imports bench",
            "apps/cli/src/assets.zig reads bench/harbor/cli.py",
            "build.zig reads bench/assets.zig",
        ]))


if __name__ == "__main__":
    unittest.main()
