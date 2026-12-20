from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

PATH_VAR = "METACODES_LEAN_KERNEL_PATH"
SHA_VAR = "METACODES_LEAN_KERNEL_SHA256"
CHECK_NAMES = ("formal_kernel", "project_kernel")
KERNEL_ENV = (
    PATH_VAR,
    SHA_VAR,
    "METACODES_LEAN_KERNEL_TIMEOUT_MS",
    "METACODES_FORMAL_KERNEL_PATH",
    "METACODES_FORMAL_KERNEL_SHA256",
    "METACODES_FORMAL_KERNEL_TIMEOUT_MS",
    "METACODES_PROJECT_KERNEL_PATH",
    "METACODES_PROJECT_KERNEL_SHA256",
    "METACODES_PROJECT_KERNEL_TIMEOUT_MS",
)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 16), b""):
            digest.update(chunk)
    return digest.hexdigest()


def evaluate(report: object, kernel: tuple[Path, str]) -> list[str]:
    checks = report.get("checks") if isinstance(report, dict) else None
    if not isinstance(checks, list):
        return ["doctor: report has no checks array"]
    by_name = {check.get("name"): check for check in checks if isinstance(check, dict)}
    path, digest = kernel
    findings: list[str] = []
    for name in CHECK_NAMES:
        check = by_name.get(name)
        if check is None:
            findings.append(f"{name}: doctor reports no such check")
            continue
        resolved = check.get("resolved_path")
        if not isinstance(resolved, str) or Path(resolved).absolute() != path.absolute():
            findings.append(f"{name}: resolved to {resolved!r}, expected {path}")
        if check.get("source") != "env":
            findings.append(f"{name}: source is {check.get('source')!r}, expected 'env'")
        if check.get("sha256") != digest:
            findings.append(f"{name}: doctor hashed {check.get('sha256')!r}, the file is {digest}")
        if check.get("expected_sha256") != digest or check.get("match") is not True:
            findings.append(f"{name}: doctor holds the file to {check.get('expected_sha256')!r} with match={check.get('match')!r}, expected the pair's digest and true")
        if check.get("provenance") is not True:
            findings.append(
                f"{name}: provenance is {check.get('provenance')!r}, expected true "
                f"({path}.provenance.json was rejected by the {name} loader)"
            )
    return findings


def run(executable: Path, kernel: tuple[Path, str]) -> list[str]:
    path, digest = kernel
    env = {key: value for key, value in os.environ.items() if key not in KERNEL_ENV}
    env[PATH_VAR] = str(path.absolute())
    env[SHA_VAR] = digest
    with tempfile.TemporaryDirectory() as neutral_cwd:
        completed = subprocess.run(
            [str(executable), "doctor", "--json"],
            cwd=neutral_cwd,
            env=env,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=120,
        )
    if completed.returncode != 0:
        return [f"doctor exited {completed.returncode}: {completed.stderr.strip()[:200]}"]
    try:
        report = json.loads(completed.stdout)
    except json.JSONDecodeError:
        return [f"doctor stdout is not JSON: {completed.stdout[:200]!r}"]
    return evaluate(report, kernel)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    parser.add_argument("--kernel", type=Path, required=True)
    args = parser.parse_args(argv[1:])
    if not args.executable.is_file():
        print(f"{args.executable} is not a file", file=sys.stderr)
        return 2
    if not args.kernel.is_file():
        print(f"lean_kernel: {args.kernel} is not a file", file=sys.stderr)
        return 2
    executable = args.executable.resolve()
    kernel = (args.kernel.absolute(), sha256_file(args.kernel))
    findings = run(executable, kernel)
    for finding in findings:
        print(finding)
    if not findings:
        print(f"lean_kernel {kernel[0]} sha256={kernel[1]} provenance=true")
    return 1 if findings else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
