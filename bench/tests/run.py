#!/usr/bin/env python3
from __future__ import annotations

import argparse
import concurrent.futures
import subprocess
import sys
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parents[1]
UNIT_TIMEOUT_S = 20 * 60


def first_test(suite):
    for item in suite:
        found = first_test(item) if isinstance(item, unittest.TestSuite) else item
        if found is not None:
            return found
    return None


def units(modules) -> list:
    found = []
    for module in modules:
        test = first_test(module)
        if test is None:
            continue
        name = type(test).__module__
        if getattr(sys.modules.get(name), "SPLIT_BY_CLASS", False) is True:
            for item in module:
                case = first_test(item) if isinstance(item, unittest.TestSuite) else item
                if case is not None:
                    found.append((f"{type(case).__module__}.{type(case).__qualname__}", item.countTestCases()))
        else:
            found.append((test._testMethodName if name == "unittest.loader" else name, module.countTestCases()))
    return sorted(found, key=lambda unit: unit[1], reverse=True)


def discover() -> list:
    sys.path.insert(0, str(ROOT))
    return [module for module in unittest.defaultTestLoader.discover(str(TESTS), top_level_dir=str(ROOT))
            if module.countTestCases()]


def run_unit(name: str, verbose: bool):
    command = [sys.executable, "-m", "unittest", *(["-v"] if verbose else []), name]
    try:
        done = subprocess.run(command, cwd=str(ROOT), capture_output=True, text=True, timeout=UNIT_TIMEOUT_S)
        return name, done.returncode, done.stdout + done.stderr
    except subprocess.TimeoutExpired as exc:
        output = "".join(part for part in (exc.stdout, exc.stderr) if isinstance(part, str))
        return name, 1, f"{output}\nTimeout after {UNIT_TIMEOUT_S}s running {name}\n"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Run the bench unit suites in parallel processes.")
    parser.add_argument("--jobs", type=int, default=4)
    parser.add_argument("-v", "--verbose", action="store_true")
    args = parser.parse_args(argv)
    planned = units(discover())
    if not planned:
        print("no bench test modules found", file=sys.stderr)
        return 1
    print(f"bench suites: {sum(count for _, count in planned)} tests in {len(planned)} units, "
          f"{args.jobs} workers", file=sys.stderr)
    failed = False
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        for future in concurrent.futures.as_completed([pool.submit(run_unit, name, args.verbose)
                                                       for name, _ in planned]):
            name, code, output = future.result()
            failed = failed or code != 0
            print(f"=== {name} ({'PASS' if code == 0 else f'FAIL rc={code}'}) ===", file=sys.stderr)
            print(output, file=sys.stderr, end="" if output.endswith("\n") else "\n")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
