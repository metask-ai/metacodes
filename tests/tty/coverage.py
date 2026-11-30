#!/usr/bin/env python3
import argparse
import concurrent.futures
import datetime
import glob
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SCHEMA = "metacodes.tty-coverage/v1"
COVERAGE_DIR_ENV = "METACODES_TTY_COVERAGE_DIR"
CASE_TIMEOUT = 1200


def case_modules():
    return sorted(os.path.basename(path)[:-3] for path in glob.glob(os.path.join(HERE, "cases", "test_*.py")))


def runs_alone(module):
    with open(os.path.join(HERE, "cases", module + ".py"), encoding="utf-8") as handle:
        return "runs_alone(" in handle.read()


def run_case(binary, module, work):
    directory = os.path.join(work, module)
    os.makedirs(directory)
    env = dict(os.environ, TTY_SKIP_MODEL="1", **{COVERAGE_DIR_ENV: directory})
    for name in ("TTY_SHARD", "TTY_DOMAINS", "TTY_CASES"):
        env.pop(name, None)
    started = time.monotonic()
    with open(os.path.join(work, module + ".log"), "wb") as log:
        try:
            code = subprocess.run([sys.executable, os.path.join(HERE, "run_tty_tests.py"), "--bin", binary,
                                   "--cases", module], cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT,
                                  timeout=CASE_TIMEOUT, check=False).returncode
        except subprocess.TimeoutExpired:
            code = -1
    return module, code, time.monotonic() - started


def reached(directory):
    found = set()
    for path in glob.glob(os.path.join(directory, "*.pcs")):
        with open(path, "rb") as handle:
            data = handle.read()
        found.update(value - 1 for value in struct.unpack(f"<{len(data) // 8}Q", data) if value)
    return found


def source_files(binary, addresses):
    ordered = sorted(addresses)
    lines = subprocess.run(["addr2line", "-e", binary], input="\n".join(hex(a) for a in ordered),
                           capture_output=True, text=True, check=True).stdout.splitlines()
    if len(lines) != len(ordered):
        raise RuntimeError(f"addr2line answered {len(lines)} lines for {len(ordered)} addresses")
    root = os.path.realpath(ROOT) + os.sep
    files = {}
    for address, line in zip(ordered, lines):
        path = line.rsplit(":", 1)[0]
        if not os.path.isabs(path):
            continue
        real = os.path.realpath(path)
        if real.startswith(root):
            files[address] = os.path.relpath(real, root).replace(os.sep, "/")
    return files


def render(commit, collected, modules, failed, files):
    lines = ["{", f'  "schema": {json.dumps(SCHEMA)},', f'  "commit": {json.dumps(commit)},',
             f'  "collected": {json.dumps(collected)},', f'  "cases": {json.dumps(modules)},',
             f'  "failed": {json.dumps(failed)},', '  "files": {']
    entries = [f"    {json.dumps(path)}: {json.dumps(sorted(files[path]))}" for path in sorted(files)]
    lines.append(",\n".join(entries))
    lines.extend(["  }", "}"])
    return "\n".join(lines) + "\n"


def collect(args):
    binary = os.path.abspath(args.bin)
    if not os.access(binary, os.X_OK):
        print(f"no binary at {binary}", file=sys.stderr)
        return 2
    modules = case_modules()
    work = tempfile.mkdtemp(prefix="tty-coverage-")
    started = time.monotonic()
    results = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as pool:
        results.extend(pool.map(lambda module: run_case(binary, module, work),
                                [module for module in modules if not runs_alone(module)]))
    results.extend(run_case(binary, module, work) for module in modules if runs_alone(module))
    retried = [module for module, code, _ in results if code != 0]
    results = [result for result in results if result[1] == 0]
    for module in retried:
        shutil.move(os.path.join(work, module), os.path.join(work, module + ".first"))
        shutil.move(os.path.join(work, module + ".log"), os.path.join(work, module + ".first.log"))
        results.append(run_case(binary, module, work))
    by_module = {module: reached(os.path.join(work, module)) for module in modules}
    if not any(by_module.values()):
        print(f"no case recorded an address; was the binary built with -Dtty-coverage? logs: {work}", file=sys.stderr)
        return 1
    names = source_files(binary, set().union(*by_module.values()))
    files = {}
    for module, addresses in by_module.items():
        for path in {names[address] for address in addresses if address in names}:
            files.setdefault(path, set()).add(module)
    failed = sorted(module for module, code, _ in results if code != 0)
    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True,
                            check=True).stdout.strip()
    collected = datetime.datetime.now(datetime.timezone.utc).date().isoformat()
    with open(args.output, "w", encoding="utf-8") as handle:
        handle.write(render(commit, collected, modules, failed, files))
    for module, code, seconds in sorted(results):
        print(f"{module}: exit {code}, {seconds:.1f}s, {len(by_module[module])} addresses")
    print(f"{len(modules)} case files, {len(files)} source files, retried alone: {', '.join(retried) or 'none'}, "
          f"{len(failed)} failed "
          f"({', '.join(failed) or 'none'}), {time.monotonic() - started:.0f}s")
    if failed:
        print(f"logs of the failed case files: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog="coverage.py")
    commands = parser.add_subparsers(dest="command", required=True)
    collect_parser = commands.add_parser("collect", help="run every case file and write the coverage map")
    collect_parser.add_argument("--bin", required=True, help="metacodes-debug built with -Dtty-coverage")
    collect_parser.add_argument("--jobs", type=int, default=4)
    collect_parser.add_argument("--output", default=os.path.join(HERE, "coverage.json"))
    args = parser.parse_args(argv)
    return collect(args)


if __name__ == "__main__":
    sys.exit(main())
