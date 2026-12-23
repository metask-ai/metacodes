import argparse
import os
import shutil
import struct
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tests", "cli_pty"))

from pty_cli import cli, isolated_env  # noqa: E402
from slow_mock_server import SlowMockServer, text_turn  # noqa: E402

ANSWER = "stack probe answered"
PROMPT = "hello probe"
STACK_OVERFLOW = (0xC00000FD, -1073741571)
KIB = 1024
STEP = 16 * KIB
FLOOR = 64 * KIB
CEILING = 16 * KIB * KIB


def stack_reserve_offset(data):
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError("not a PE image")
    optional = pe + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    if magic != 0x20B:
        raise ValueError("not a PE32+ image")
    return optional + 72


def read_reserve(path):
    with open(path, "rb") as f:
        data = f.read(4096)
    return struct.unpack_from("<Q", data, stack_reserve_offset(data))[0]


def write_reserve(path, reserve):
    with open(path, "r+b") as f:
        data = f.read(4096)
        offset = stack_reserve_offset(data)
        f.seek(offset)
        f.write(struct.pack("<QQ", reserve, min(4096, reserve)))


def trial(exe, extra_env, args, reserve):
    write_reserve(exe, reserve)
    home = tempfile.mkdtemp(prefix="stack-probe-home-")
    work = tempfile.mkdtemp(prefix="stack-probe-work-")
    try:
        with SlowMockServer([text_turn(ANSWER)]) as srv:
            env = isolated_env(srv.url, dict(extra_env, HOME=home, METACODES_HOME=os.path.join(home, ".metacodes")))
            answers = [("claude-test", PROMPT + "\r"), (ANSWER, "/exit\r")]
            try:
                code, out = cli(exe, args + ["--base-url", srv.url], env, answers, timeout=90, cwd=work, size=(30, 120))
            except AssertionError as timed_out:
                return "timeout", str(timed_out)[-400:]
        text = out.decode("utf-8", "replace")
        if code in STACK_OVERFLOW or "Stack overflow" in text or "has overflowed its stack" in text:
            return "overflow", text[-400:]
        if code == 0 and ANSWER in text:
            return "ok", ""
        return f"exit {code}", text[-400:]
    finally:
        shutil.rmtree(home, ignore_errors=True)
        shutil.rmtree(work, ignore_errors=True)


def probe(label, exe, extra_env, args):
    original = read_reserve(exe)
    print(f"== {label}: {exe}")
    print(f"   SizeOfStackReserve in the image: {original} bytes ({original / KIB / KIB:.2f} MiB)")
    results = {}

    def run(reserve):
        outcome, tail = trial(exe, extra_env, args, reserve)
        results[reserve] = outcome
        print(f"   reserve {reserve // KIB:>6} KiB: {outcome}", flush=True)
        if outcome not in ("ok", "overflow") and tail:
            print("     " + tail.replace("\n", "\n     "))
        return outcome

    try:
        start = original
        if run(start) != "ok":
            start = CEILING
            if start == original or run(start) != "ok":
                print(f"   {label}: even a {start // KIB} KiB stack did not finish the session; no measurement")
                return None
        low, high = FLOOR, start
        if run(low) == "ok":
            print(f"   {label}: a {low // KIB} KiB stack is enough")
            return low
        while high - low > STEP:
            mid = (low + high) // 2 // STEP * STEP
            outcome = run(mid)
            if outcome == "ok":
                high = mid
            elif outcome == "overflow":
                low = mid
            else:
                print(f"   {label}: inconclusive at {mid // KIB} KiB ({outcome}); stopping")
                return None
        confirm = run(high)
        if confirm != "ok":
            print(f"   {label}: {high // KIB} KiB did not pass a second time ({confirm})")
            return None
        print(f"   {label}: the main thread needs more than {low // KIB} KiB and at most {high // KIB} KiB "
              f"for a start, one turn against a loopback mock and /exit")
        return high
    finally:
        write_reserve(exe, original)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--product", required=True, help="bin/metacodes.exe of an unpacked release archive")
    parser.add_argument("--tui", help="a metacodes-tui.exe to measure the same way")
    parser.add_argument("--bundle-bin", help="the AgentCore bundle's bin directory, for --tui")
    options = parser.parse_args()
    args = ["--permission", "bypassPermissions", "--model", "claude-test"]
    needed = {"metacodes.exe (release)": probe("metacodes.exe (release)", options.product, {}, args)}
    if options.tui:
        tools = {
            "RG_BIN": os.path.join(options.bundle_bin, "rg.exe"),
            "METACODES_SANDBOX_HELPER": os.path.join(options.bundle_bin, "metacodes-fs-helper.exe"),
        }
        copy = os.path.join(tempfile.mkdtemp(prefix="stack-probe-tui-"), "metacodes-tui.exe")
        shutil.copy2(options.tui, copy)
        needed["metacodes-tui.exe"] = probe("metacodes-tui.exe", copy, tools, args)
    print("== summary")
    for label, value in needed.items():
        print(f"   {label}: " + ("no measurement" if value is None else f"at most {value // KIB} KiB"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
