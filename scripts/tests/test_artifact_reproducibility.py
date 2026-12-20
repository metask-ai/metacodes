"""Release-gate evidence for location-independent shipped artifacts."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from scripts.eval.experiment import formal_kernel_identity
from scripts.stage_tinykg_binary import TinyKgContract, stage


PROJECT_ROOT = Path(__file__).resolve().parents[2]


class TinyKgArtifactReproducibilityTest(unittest.TestCase):
    def test_two_isolated_stages_preserve_attested_bytes_and_receipts(self) -> None:
        binary_raw = os.environ.get("METACODES_TEST_TINYKG_BIN")
        expected_sha256 = os.environ.get("METACODES_TEST_TINYKG_SHA256")
        self.assertTrue(binary_raw, "METACODES_TEST_TINYKG_BIN is required")
        self.assertTrue(expected_sha256, "METACODES_TEST_TINYKG_SHA256 is required")
        binary = Path(binary_raw).resolve()
        contract_path = PROJECT_ROOT / "deps/tinykg.json"
        contract = TinyKgContract.load(contract_path)

        with tempfile.TemporaryDirectory(prefix="metacodes-repro-a-") as first_dir, tempfile.TemporaryDirectory(
            prefix="metacodes-repro-deliberately-longer-b-"
        ) as second_dir:
            roots = (Path(first_dir), Path(second_dir))
            artifacts = []
            receipts = []
            for root in roots:
                artifact = root / "out" / ("tinykg.exe" if os.name == "nt" else "tinykg")
                receipt = root / "out" / "tinykg.provenance.json"
                stage(
                    binary=binary,
                    expected_sha256=expected_sha256,
                    contract_path=contract_path,
                    target="native-test",
                    output=artifact,
                    receipt=receipt,
                )
                artifacts.append(artifact)
                receipts.append(receipt)
            payloads = [artifact.read_bytes() for artifact in artifacts]
            self.assertGreater(len(payloads[0]), 0)
            self.assertEqual(
                hashlib.sha256(payloads[0]).hexdigest(),
                hashlib.sha256(payloads[1]).hexdigest(),
                "staging changed the maintainer-attested TinyKG bytes",
            )
            self.assertEqual(payloads[0], payloads[1])
            self.assertEqual(receipts[0].read_bytes(), receipts[1].read_bytes())
            receipt = json.loads(receipts[0].read_text(encoding="utf-8"))
            self.assertEqual(expected_sha256, receipt["binary_sha256"])
            self.assertEqual(f"tinykg {contract.tinykg_version}", receipt["binary_version"])

            versions = [
                subprocess.run(
                    [str(artifact), "version"],
                    cwd=PROJECT_ROOT,
                    text=True,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    timeout=30,
                    check=False,
                )
                for artifact in artifacts
            ]
            for result in versions:
                self.assertEqual(0, result.returncode, result.stdout)
                self.assertIn("tinykg", result.stdout.lower())
            self.assertEqual(versions[0].stdout, versions[1].stdout)


class FormalKernelArtifactIdentityReproducibilityTest(unittest.TestCase):
    def test_two_isolated_complete_builds_share_identity_and_bind_time_receipts(
        self,
    ) -> None:
        bash = shutil.which("bash")
        self.assertIsNotNone(bash, "bash is required for formal artifact evidence")
        lake = os.environ.get("LAKE") or str(Path.home() / ".elan/bin/lake")
        self.assertTrue(
            Path(lake).is_file() and os.access(lake, os.X_OK),
            f"lake is required for formal artifact evidence: {lake}",
        )
        build_script = PROJECT_ROOT / "scripts/build-lean-kernel.sh"

        with tempfile.TemporaryDirectory(
            prefix="metacodes-formal-repro-a-"
        ) as first_dir, tempfile.TemporaryDirectory(
            prefix="metacodes-formal-repro-deliberately-longer-b-"
        ) as second_dir:
            roots = (Path(first_dir), Path(second_dir))
            artifacts = []
            for root in roots:
                (root / "scripts").mkdir()
                shutil.copy2(build_script, root / "scripts/build-lean-kernel.sh")
                shutil.copy2(
                    PROJECT_ROOT / "scripts/check_kernel_self_contained.py",
                    root / "scripts/check_kernel_self_contained.py",
                )
                shutil.copy2(
                    PROJECT_ROOT / "scripts/verify_install_prefix.py",
                    root / "scripts/verify_install_prefix.py",
                )
                shutil.copytree(
                    PROJECT_ROOT / "control-plane/lean",
                    root / "control-plane/lean",
                    ignore=shutil.ignore_patterns(".lake"),
                )
                artifacts.append(root / "out/metacodes-lean-kernel")
            results = []
            for artifact in artifacts:
                env = os.environ.copy()
                env["LAKE"] = lake
                isolated_script = artifact.parents[1] / "scripts/build-lean-kernel.sh"
                results.append(
                    subprocess.run(
                        [str(bash), str(isolated_script), str(artifact)],
                        cwd=artifact.parents[1],
                        env=env,
                        text=True,
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT,
                        timeout=300,
                        check=False,
                    )
                )
            for result in results:
                self.assertEqual(0, result.returncode, result.stdout)

            payloads = [artifact.read_bytes() for artifact in artifacts]
            manifests = [
                Path(f"{artifact}.provenance.json").read_bytes()
                for artifact in artifacts
            ]
            identities = [formal_kernel_identity(artifact) for artifact in artifacts]
            self.assertEqual(payloads[0], payloads[1])
            self.assertEqual(
                hashlib.sha256(payloads[0]).hexdigest(),
                hashlib.sha256(payloads[1]).hexdigest(),
            )
            self.assertEqual(manifests[0], manifests[1])
            self.assertEqual(
                identities[0]["artifact_fingerprint"],
                identities[1]["artifact_fingerprint"],
            )

            for artifact, identity in zip(artifacts, identities):
                manifest = json.loads(
                    Path(identity["provenance_path"]).read_text(encoding="utf-8")
                )
                receipt = json.loads(
                    Path(identity["build_receipt_path"]).read_text(encoding="utf-8")
                )
                self.assertNotIn("built_at_utc", manifest)
                self.assertEqual(
                    "metacodes-lean-kernel-build-receipt-v1", receipt["schema_version"]
                )
                self.assertEqual(
                    identity["provenance_sha256"],
                    receipt["artifact_manifest_sha256"],
                )
                self.assertEqual(
                    hashlib.sha256(artifact.read_bytes()).hexdigest(),
                    receipt["binary_sha256"],
                )


if __name__ == "__main__":
    unittest.main()
