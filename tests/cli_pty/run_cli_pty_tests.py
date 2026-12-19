#!/usr/bin/env python3
import argparse
import importlib.util
import os
import signal
import sys
import time
import traceback

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.stderr.reconfigure(encoding="utf-8", errors="replace")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from pty_cli import IS_WINDOWS, SkipTest, release_case_dirs  # noqa: E402

CASE_TIMEOUT_S = 300
BESIDE = ("metacodes-runner", "tui_stub")


class CaseTimeout(Exception):
    pass


def emit(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def load_cases():
    cases = []
    cases_dir = os.path.join(HERE, "cases")
    sys.path.insert(0, cases_dir)
    for name in sorted(os.listdir(cases_dir)):
        if not (name.startswith("test_") and name.endswith(".py")):
            continue
        spec = importlib.util.spec_from_file_location(name[:-3], os.path.join(cases_dir, name))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        for attr in sorted(dir(module)):
            if attr.startswith("test_") and callable(getattr(module, attr)):
                cases.append((f"{name[:-3]}.{attr}", getattr(module, attr)))
    return cases


def on_alarm(signum, frame):
    raise CaseTimeout(f"the case ran longer than {CASE_TIMEOUT_S}s")


def main():
    parser = argparse.ArgumentParser(description="Run the CLI cases that need a pseudo terminal.")
    parser.add_argument("--bin", required=True)
    parser.add_argument("-k", dest="pattern", default="")
    args = parser.parse_args()

    bin_path = os.path.abspath(args.bin)
    if not os.path.isfile(bin_path):
        emit(f"no binary at {bin_path}")
        return 2
    suffix = ".exe" if IS_WINDOWS else ""
    missing = [name for name in BESIDE if not os.path.isfile(os.path.join(os.path.dirname(bin_path), name + suffix))]
    if missing:
        emit(f"build {', '.join(missing)} beside {bin_path} first (zig build dev runner test:harness)")
        return 2
    if signal.getsignal(signal.SIGINT) == signal.SIG_IGN:
        signal.signal(signal.SIGINT, signal.default_int_handler)
    if not IS_WINDOWS:
        signal.signal(signal.SIGALRM, on_alarm)

    passed, skipped, failed = [], [], []
    for name, case in load_cases():
        if args.pattern not in name:
            continue
        emit(f"▶ {name}")
        started = time.monotonic()
        if not IS_WINDOWS:
            signal.alarm(CASE_TIMEOUT_S)
        try:
            case(bin_path)
        except SkipTest as reason:
            skipped.append(name)
            emit(f"⊘ {name}: {reason}")
        except BaseException:
            failed.append(name)
            emit(f"✗ {name} ({time.monotonic() - started:.1f}s)\n{traceback.format_exc()}")
            if sys.exc_info()[0] is KeyboardInterrupt:
                break
        else:
            passed.append(name)
            emit(f"✓ {name} ({time.monotonic() - started:.1f}s)")
        finally:
            if not IS_WINDOWS:
                signal.alarm(0)
            release_case_dirs()

    emit(f"\n{len(passed)} passed, {len(skipped)} skipped, {len(failed)} failed")
    for name in failed:
        emit(f"  failed: {name}")
    if not passed and not failed:
        emit("no case ran")
        return 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
