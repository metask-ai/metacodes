import json
import re
import shutil
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EQUIVALENTS = "tests/tty/kernel_equivalents.json"
CASES = "tests/tty/cases"
SCHEMA = "metacodes.tty-kernel-equivalents/v1"
KINDS = {"tui", "harness", "mixed", "kernel"}
NEEDS_KERNEL_TESTS = {"mixed", "kernel"}
CONTRACT_SCENARIOS = "tests/contract/scenarios/"
TEST_DECLARATION = re.compile(r'^\s*test "((?:[^"\\]|\\.)*)"', re.M)


def declared_tests(path: Path) -> set:
    return set(TEST_DECLARATION.findall(path.read_text(encoding="utf-8")))


def reference_problem(root: Path, reference: str) -> str:
    if reference.startswith(CONTRACT_SCENARIOS):
        return "" if (root / reference).is_dir() else f"no contract scenario {reference}"
    path, separator, name = reference.partition(": ")
    if not separator or not name:
        return f"not '<file>: <test name>' or a contract scenario: {reference}"
    if path.startswith("apps/"):
        return f"names a TUI test, not a kernel one: {reference}"
    if not (root / path).is_file():
        return f"no file {path}"
    if name not in declared_tests(root / path):
        return f'no test "{name}" in {path}'
    return ""


def problems(root: Path) -> list:
    data = json.loads((root / EQUIVALENTS).read_text(encoding="utf-8"))
    if data.get("schema") != SCHEMA:
        return [f"{EQUIVALENTS}: schema is not {SCHEMA}"]
    entries = data.get("cases")
    if not isinstance(entries, dict):
        return [f"{EQUIVALENTS}: no cases object"]
    found = []
    cases = {path.stem for path in (root / CASES).glob("test_*.py")}
    for case in sorted(cases - entries.keys()):
        found.append(f"{case}: a TTY case with no entry in {EQUIVALENTS}")
    for case in sorted(entries.keys() - cases):
        found.append(f"{case}: an entry for a TTY case that does not exist")
    for case, entry in sorted(entries.items()):
        kind = entry.get("kind")
        if kind not in KINDS:
            found.append(f"{case}: kind {kind!r} is not one of {sorted(KINDS)}")
            continue
        references = entry.get("kernel_tests", [])
        if kind in NEEDS_KERNEL_TESTS and not references:
            found.append(f"{case}: a {kind} case names no kernel test")
        if kind not in NEEDS_KERNEL_TESTS and references:
            found.append(f"{case}: a {kind} case names kernel tests")
        for reference in references:
            problem = reference_problem(root, reference)
            if problem:
                found.append(f"{case}: {problem}")
    return found


class RepositoryTest(unittest.TestCase):
    def test_every_tty_case_is_mapped_and_every_named_kernel_test_exists(self):
        self.assertEqual([], problems(ROOT))


class MutationTest(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        data = json.loads((ROOT / EQUIVALENTS).read_text(encoding="utf-8"))
        self.data = data
        for case in data["cases"]:
            self.write(f"{CASES}/{case}.py", "")
        for entry in data["cases"].values():
            for reference in entry.get("kernel_tests", []):
                if reference.startswith(CONTRACT_SCENARIOS):
                    (self.root / reference).mkdir(parents=True, exist_ok=True)
                    continue
                path = reference.partition(": ")[0]
                target = self.root / path
                if not target.exists():
                    self.write(path, (ROOT / path).read_text(encoding="utf-8"))
        self.save()

    def write(self, relative: str, text: str):
        target = self.root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def save(self):
        self.write(EQUIVALENTS, json.dumps(self.data, ensure_ascii=False))

    def mixed_case(self):
        return next(case for case, entry in sorted(self.data["cases"].items()) if entry["kind"] == "mixed")

    def test_the_copy_is_clean(self):
        self.assertEqual([], problems(self.root))

    def test_a_case_whose_entry_is_removed_fails(self):
        case = self.mixed_case()
        del self.data["cases"][case]
        self.save()
        self.assertEqual([f"{case}: a TTY case with no entry in {EQUIVALENTS}"], problems(self.root))

    def test_a_new_case_that_is_not_registered_fails(self):
        self.write(f"{CASES}/test_brand_new.py", "")
        self.assertEqual([f"test_brand_new: a TTY case with no entry in {EQUIVALENTS}"], problems(self.root))

    def test_a_named_kernel_test_that_is_renamed_fails(self):
        case = self.mixed_case()
        reference = next(r for r in self.data["cases"][case]["kernel_tests"] if not r.startswith(CONTRACT_SCENARIOS))
        path, _, name = reference.partition(": ")
        source = self.root / path
        source.write_text(source.read_text(encoding="utf-8").replace(f'test "{name}"', f'test "{name} renamed"'), encoding="utf-8")
        self.assertIn(f'{case}: no test "{name}" in {path}', problems(self.root))

    def test_a_mixed_case_without_kernel_tests_fails(self):
        case = self.mixed_case()
        self.data["cases"][case]["kernel_tests"] = []
        self.save()
        self.assertEqual([f"{case}: a mixed case names no kernel test"], problems(self.root))

    def test_a_tui_test_is_not_a_kernel_equivalent(self):
        case = self.mixed_case()
        self.data["cases"][case]["kernel_tests"] = ["apps/cli/tests/component/openrouter_login_test.zig: anything"]
        self.save()
        self.assertEqual([f"{case}: names a TUI test, not a kernel one: apps/cli/tests/component/openrouter_login_test.zig: anything"], problems(self.root))


if __name__ == "__main__":
    unittest.main()
