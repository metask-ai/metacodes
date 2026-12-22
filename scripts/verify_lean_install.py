#!/usr/bin/env python3
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence

SCRIPTS = Path(__file__).resolve().parent
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import verify_lean_kernel_vectors  # noqa: E402

USAGE = "usage: verify_lean_install.py <installed-prefix> <lean-kernel-archive>"
KERNEL_CHECKS = ("formal_kernel", "project_kernel")
CLOSED_LOOPBACK = "http://127.0.0.1:9"
DROPPED_ENV_PREFIXES = ("METACODES_LEAN_KERNEL_", "METACODES_FORMAL_KERNEL", "METACODES_PROJECT_KERNEL", "METACODES_KG_")
DROPPED_ENV = (
    "KIMI_API_KEY",
    "DEEPSEEK_API_KEY",
    "MOONSHOT_API_KEY",
    "OPENAI_API_KEY",
    "ANTHROPIC_API_KEY",
    "LLM_API_KEY",
    "METASK_API_KEY",
    "RG_BIN",
)

Runner = Callable[[Sequence[str], Dict[str, str], Path], "subprocess.CompletedProcess[str]"]
VectorCheck = Callable[[Path], int]


def run_command(argv: Sequence[str], env: Dict[str, str], cwd: Path) -> "subprocess.CompletedProcess[str]":
    return subprocess.run(list(argv), env=env, cwd=cwd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300, check=False)


def run_vectors(kernel: Path) -> int:
    return verify_lean_kernel_vectors.main(["verify_lean_kernel_vectors.py", str(kernel)])


def isolated_env(home: Path) -> Dict[str, str]:
    env = {
        key: value
        for key, value in os.environ.items()
        if key not in DROPPED_ENV and not key.startswith(DROPPED_ENV_PREFIXES)
    }
    env.update(
        {
            "HOME": str(home),
            "USERPROFILE": str(home),
            "TTY_SKIP_MODEL": "1",
            "METACODES_KG_AUTOSTART": "0",
            "METACODES_JEV_URL": "off",
            "METACODES_NO_PROBE": "1",
            "METACODES_LEAN_KERNEL_BASE": CLOSED_LOOPBACK,
            "METACODES_LEAN_KERNEL_FALLBACK_BASE": CLOSED_LOOPBACK,
        }
    )
    return env


def parse_json(text: str, what: str, findings: List[str]) -> Optional[dict]:
    try:
        value = json.loads(text)
    except json.JSONDecodeError:
        findings.append(f"{what}: stdout is not JSON: {text[:200]!r}")
        return None
    if not isinstance(value, dict):
        findings.append(f"{what}: stdout is not a JSON object")
        return None
    return value


def describe(completed: "subprocess.CompletedProcess[str]") -> str:
    return f"exit {completed.returncode}; stdout {completed.stdout.strip()[:300]!r}; stderr {completed.stderr.strip()[:300]!r}"


def under(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
    except ValueError:
        return False
    return True


def verify(prefix: Path, archive: Path, run: Runner = run_command, vectors: VectorCheck = run_vectors) -> List[str]:
    exe_name = "metacodes.exe" if os.name == "nt" else "metacodes"
    if not (prefix / "bin" / exe_name).is_file():
        return [f"{prefix}: no bin/{exe_name}"]
    if not archive.is_file():
        return [f"{archive}: no such archive"]
    findings: List[str] = []
    with tempfile.TemporaryDirectory(prefix="verify-lean-install-") as scratch:
        work = Path(scratch)
        copy = work / "prefix"
        shutil.copytree(prefix, copy, symlinks=True)
        home = work / "home"
        state = work / "state"
        home.mkdir()
        state.mkdir()
        exe = str(copy / "bin" / exe_name)
        env = isolated_env(home)

        def metacodes(*args: str) -> "subprocess.CompletedProcess[str]":
            return run([exe, "--state-dir", str(state), *args], env, work)

        before = metacodes("lean", "status", "--json")
        if before.returncode != 0:
            return [f"lean status before install: {describe(before)}"]
        status = parse_json(before.stdout, "lean status before install", findings)
        if status is None:
            return findings
        if status.get("archive_pin") is not True:
            findings.append(f"lean status before install: archive_pin is {status.get('archive_pin')!r}, expected true")
        if status.get("state") != "not_installed":
            findings.append(f"lean status before install: state is {status.get('state')!r}, expected 'not_installed'")
        if findings:
            return findings

        installed = metacodes("lean", "install", "--from", str(archive.resolve()))
        if installed.returncode != 0:
            return [f"lean install --from {archive.name}: {describe(installed)}"]
        for needle in ("status: installed", "source: local"):
            if needle not in installed.stdout:
                findings.append(f"lean install --from {archive.name}: stdout lacks {needle!r}: {installed.stdout.strip()[:300]!r}")

        after = metacodes("lean", "status", "--json")
        if after.returncode != 0:
            return findings + [f"lean status after install: {describe(after)}"]
        status = parse_json(after.stdout, "lean status after install", findings)
        if status is None:
            return findings
        kernel_path = status.get("path")
        if status.get("state") != "installed_ok" or status.get("installed") is not True:
            findings.append(f"lean status after install: state {status.get('state')!r}, installed {status.get('installed')!r}")
        if status.get("location") != "prefix":
            findings.append(f"lean status after install: location is {status.get('location')!r}, expected 'prefix'")
        expected = status.get("expected_sha256")
        if not isinstance(expected, str) or len(expected) != 64 or status.get("sha256") != expected:
            findings.append(f"lean status after install: sha256 {status.get('sha256')!r} does not match expected_sha256 {expected!r}")
        if status.get("provenance") is not True:
            findings.append(f"lean status after install: provenance is {status.get('provenance')!r}, expected true")
        if not isinstance(kernel_path, str) or not Path(kernel_path).is_file() or not under(Path(kernel_path), copy / "libexec" / "metacodes"):
            findings.append(f"lean status after install: path {kernel_path!r} is not a file under {copy / 'libexec' / 'metacodes'}")
            kernel_path = None

        doctor = metacodes("doctor", "--json", "--strict")
        report = parse_json(doctor.stdout, "doctor --json --strict", findings)
        if doctor.returncode != 0:
            findings.append(f"doctor --json --strict: {describe(doctor)}")
        if report is not None:
            checks = report.get("checks")
            by_name = {check.get("name"): check for check in checks if isinstance(check, dict)} if isinstance(checks, list) else {}
            for name in KERNEL_CHECKS:
                check = by_name.get(name)
                if check is None:
                    findings.append(f"doctor: no {name} check")
                    continue
                if check.get("state") != "installed_ok" or check.get("match") is not True or check.get("provenance") is not True:
                    findings.append(f"doctor: {name} state {check.get('state')!r}, match {check.get('match')!r}, provenance {check.get('provenance')!r}")

        if kernel_path is not None:
            code = vectors(Path(kernel_path))
            if code != 0:
                findings.append(f"rule vectors against the installed kernel exited {code}")
    return findings


def main(argv: List[str]) -> int:
    if len(argv) != 3:
        print(USAGE, file=sys.stderr)
        return 2
    findings = verify(Path(argv[1]), Path(argv[2]))
    for finding in findings:
        print(f"verify_lean_install: {finding}", file=sys.stderr)
    if findings:
        return 1
    print(f"verify_lean_install: {Path(argv[2]).name} installs into a copy of {argv[1]}, lean status and doctor report installed_ok, and the installed kernel passes the rule vectors")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
