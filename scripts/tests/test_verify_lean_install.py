from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Dict, List, Optional, Sequence

from scripts import verify_lean_install as vli

EXPECTED = "ab" * 32
EXE = "metacodes.exe" if os.name == "nt" else "metacodes"


class FakeMetacodes:
    def __init__(self, archive_pin: bool = True, install_exit: int = 0, installed_state: str = "installed_ok",
                 doctor_exit: int = 0, doctor_state: str = "installed_ok", sha256: str = EXPECTED) -> None:
        self.archive_pin = archive_pin
        self.install_exit = install_exit
        self.installed_state = installed_state
        self.doctor_exit = doctor_exit
        self.doctor_state = doctor_state
        self.sha256 = sha256
        self.installed: Optional[Path] = None
        self.calls: List[List[str]] = []
        self.envs: List[Dict[str, str]] = []

    def __call__(self, argv: Sequence[str], env: Dict[str, str], cwd: Path) -> "subprocess.CompletedProcess[str]":
        argv = list(argv)
        self.calls.append(argv)
        self.envs.append(env)
        prefix = Path(argv[0]).parent.parent
        args = argv[3:]
        if args == ["lean", "status", "--json"]:
            if self.installed is None:
                body = {"state": "not_installed", "installed": False, "location": "none", "path": None,
                        "sha256": None, "expected_sha256": EXPECTED, "provenance": None, "archive_pin": self.archive_pin}
            else:
                body = {"state": self.installed_state, "installed": self.installed_state == "installed_ok", "location": "prefix",
                        "path": str(self.installed), "sha256": self.sha256, "expected_sha256": EXPECTED, "provenance": True,
                        "archive_pin": self.archive_pin}
            return subprocess.CompletedProcess(argv, 0, json.dumps(body) + "\n", "")
        if args[:3] == ["lean", "install", "--from"]:
            if self.install_exit != 0:
                return subprocess.CompletedProcess(argv, self.install_exit, "", "error: lean install failed (ArchivePinMissing): this build has no Lean archive pin\n")
            kernel = prefix / "libexec" / "metacodes" / "metacodes-lean-kernel"
            kernel.parent.mkdir(parents=True, exist_ok=True)
            kernel.write_bytes(b"kernel")
            self.installed = kernel
            return subprocess.CompletedProcess(argv, 0, f"status: installed\nlocation: prefix\npath: {kernel}\nsource: local\n", "")
        if args == ["doctor", "--json", "--strict"]:
            checks = [{"name": name, "state": self.doctor_state, "match": self.doctor_state == "installed_ok",
                       "provenance": self.doctor_state == "installed_ok"} for name in vli.KERNEL_CHECKS]
            return subprocess.CompletedProcess(argv, self.doctor_exit, json.dumps({"checks": checks}) + "\n", "")
        return subprocess.CompletedProcess(argv, 2, "", f"unexpected {args}\n")


class VerifyLeanInstallTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.prefix = root / "installed"
        (self.prefix / "bin").mkdir(parents=True)
        (self.prefix / "bin" / EXE).write_bytes(b"exe")
        self.archive = root / "metacodes-lean-kernel-0.18.3-aarch64-macos.tar.xz"
        self.archive.write_bytes(b"archive")
        self.vector_calls: List[Path] = []

    def vectors(self, code: int = 0):
        def check(kernel: Path) -> int:
            self.vector_calls.append(kernel)
            return code
        return check

    def test_a_pinned_build_installs_the_archive_and_passes_status_doctor_and_rule_vectors(self) -> None:
        fake = FakeMetacodes()
        findings = vli.verify(self.prefix, self.archive, run=fake, vectors=self.vectors())
        self.assertEqual(findings, [])
        commands = [call[3:5] for call in fake.calls]
        self.assertEqual(commands, [["lean", "status"], ["lean", "install"], ["lean", "status"], ["doctor", "--json"]])
        install = fake.calls[1]
        self.assertEqual(install[-1], str(self.archive.resolve()))
        self.assertEqual(len(self.vector_calls), 1)
        self.assertEqual(self.vector_calls[0].name, "metacodes-lean-kernel")
        self.assertNotEqual(Path(fake.calls[0][0]).parent.parent, self.prefix)
        self.assertFalse((self.prefix / "libexec").exists())

    def test_the_commands_run_with_a_temporary_home_and_no_keys_or_kernel_overrides(self) -> None:
        fake = FakeMetacodes()
        saved = dict(os.environ)
        self.addCleanup(lambda: (os.environ.clear(), os.environ.update(saved)))
        os.environ["OPENAI_API_KEY"] = "fixture-value"
        os.environ["METACODES_LEAN_KERNEL_PATH"] = "/somewhere/kernel"
        os.environ["METACODES_LEAN_KERNEL_SHA256"] = EXPECTED
        self.assertEqual(vli.verify(self.prefix, self.archive, run=fake, vectors=self.vectors()), [])
        for env, call in zip(fake.envs, fake.calls):
            self.assertNotIn("OPENAI_API_KEY", env)
            self.assertNotIn("METACODES_LEAN_KERNEL_PATH", env)
            self.assertNotIn("METACODES_LEAN_KERNEL_SHA256", env)
            self.assertEqual(env["TTY_SKIP_MODEL"], "1")
            self.assertEqual(env["METACODES_LEAN_KERNEL_BASE"], vli.CLOSED_LOOPBACK)
            self.assertNotEqual(Path(env["HOME"]), Path.home())
            self.assertEqual(call[1], "--state-dir")

    def test_a_build_without_an_archive_pin_fails(self) -> None:
        findings = vli.verify(self.prefix, self.archive, run=FakeMetacodes(archive_pin=False), vectors=self.vectors())
        self.assertEqual(len(findings), 1)
        self.assertIn("archive_pin is False", findings[0])
        self.assertEqual(self.vector_calls, [])

    def test_a_failed_install_fails_with_its_output(self) -> None:
        findings = vli.verify(self.prefix, self.archive, run=FakeMetacodes(install_exit=1), vectors=self.vectors())
        self.assertEqual(len(findings), 1)
        self.assertIn("ArchivePinMissing", findings[0])
        self.assertEqual(self.vector_calls, [])

    def test_a_kernel_that_does_not_match_its_pin_fails(self) -> None:
        findings = vli.verify(self.prefix, self.archive, run=FakeMetacodes(installed_state="digest_mismatch", sha256="cd" * 32), vectors=self.vectors())
        self.assertTrue(any("state 'digest_mismatch'" in finding for finding in findings), findings)
        self.assertTrue(any("does not match expected_sha256" in finding for finding in findings), findings)

    def test_a_doctor_that_does_not_report_installed_ok_fails(self) -> None:
        findings = vli.verify(self.prefix, self.archive, run=FakeMetacodes(doctor_exit=1, doctor_state="corrupt"), vectors=self.vectors())
        self.assertTrue(any(finding.startswith("doctor --json --strict: exit 1") for finding in findings), findings)
        self.assertEqual(sum("doctor: " in finding and "'corrupt'" in finding for finding in findings), 2, findings)

    def test_a_kernel_that_fails_the_rule_vectors_fails(self) -> None:
        findings = vli.verify(self.prefix, self.archive, run=FakeMetacodes(), vectors=self.vectors(1))
        self.assertEqual(findings, ["rule vectors against the installed kernel exited 1"])

    def test_a_missing_executable_or_archive_fails_before_running_anything(self) -> None:
        fake = FakeMetacodes()
        self.assertEqual(len(vli.verify(self.prefix, self.archive.with_name("absent.tar.xz"), run=fake, vectors=self.vectors())), 1)
        (self.prefix / "bin" / EXE).unlink()
        self.assertEqual(len(vli.verify(self.prefix, self.archive, run=fake, vectors=self.vectors())), 1)
        self.assertEqual(fake.calls, [])

    def test_main_needs_exactly_a_prefix_and_an_archive(self) -> None:
        self.assertEqual(vli.main(["verify_lean_install.py"]), 2)
        self.assertEqual(vli.main(["verify_lean_install.py", "a", "b", "c"]), 2)


class ReleaseWorkflowRunsItTest(unittest.TestCase):
    STEP = "The Lean kernel archive installs and passes the rule vectors"

    @classmethod
    def setUpClass(cls) -> None:
        import yaml

        root = Path(__file__).resolve().parents[2]
        cls.jobs = yaml.safe_load((root / ".github/workflows/release.yml").read_text(encoding="utf-8"))["jobs"]

    def test_every_native_cli_job_installs_its_lean_archive_after_installing_the_unit(self) -> None:
        for job, archive in (("build-posix", "metacodes-lean-kernel-*-${{ matrix.zig_target }}.tar.xz"), ("build-windows", "metacodes-lean-kernel-*-x86_64-windows-gnu.zip")):
            with self.subTest(job=job):
                names = [step.get("name") for step in self.jobs[job]["steps"]]
                self.assertEqual(names.count(self.STEP), 1)
                at = names.index(self.STEP)
                self.assertLess(names.index("The archive installs"), at)
                step = self.jobs[job]["steps"][at]
                self.assertEqual(step["if"], "env.RELEASE_PRODUCT != 'agentcore'")
                self.assertEqual(step["shell"], "bash")
                self.assertNotIn("continue-on-error", step)
                self.assertIn("set -euo pipefail", step["run"])
                self.assertIn("scripts/verify_lean_install.py \"$RUNNER_TEMP/installed\"", step["run"])
                self.assertIn(archive, step["run"])
    def test_the_unit_install_names_the_cli_archive_so_the_lean_archive_beside_it_is_not_picked(self) -> None:
        for job, archive in (("build-posix", "metacodes-$version-${{ matrix.zig_target }}.tar"), ("build-windows", "metacodes-$version-x86_64-windows-gnu.zip")):
            with self.subTest(job=job):
                step = next(step for step in self.jobs[job]["steps"] if step.get("name") == "The archive installs")
                self.assertIn(archive, step["run"])
                self.assertNotIn("metacodes-*", step["run"])
                self.assertNotIn("continue-on-error", step)

    def test_the_lean_prefix_is_the_kernels_stage_build_the_agentcore_gate_reuses(self) -> None:
        for job, step_name in (("build-posix", "Build, archive, and pin the Lean kernel"), ("build-windows", "Build the Lean kernel")):
            with self.subTest(job=job):
                step = next(step for step in self.jobs[job]["steps"] if step.get("name") == step_name)
                self.assertIn("zig build kernels:stage -Dlean-kernels=on -Doptimize=ReleaseSafe --prefix", step["run"])
                self.assertIn("lean-prefix", step["run"])
                self.assertNotIn("build-lean-kernel.sh", step["run"])

    def test_the_cli_jobs_cover_every_native_platform(self) -> None:
        self.assertEqual({(row["os"], row["arch"]) for row in self.jobs["build-posix"]["strategy"]["matrix"]["include"]},
                         {("Linux", "X64"), ("Linux", "ARM64"), ("macOS", "ARM64"), ("macOS", "X64")})


if __name__ == "__main__":
    unittest.main()
