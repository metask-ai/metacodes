import tempfile
import unittest
from pathlib import Path

from scripts.verify_kernel_provenance import CHECK_NAMES, evaluate, sha256_file


class VerifyKernelProvenanceTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.kernel = Path(directory.name) / "metacodes-lean-kernel"
        self.kernel.write_bytes(b"kernel")
        self.digest = sha256_file(self.kernel)
        self.kernel_pair = (self.kernel, self.digest)

    def _report(self, **override):
        checks = [{"name": "ripgrep", "resolved_path": None}]
        for name in CHECK_NAMES:
            check = {
                "name": name,
                "resolved_path": str(self.kernel),
                "sha256": self.digest,
                "expected_sha256": self.digest,
                "match": True,
                "source": "env",
                "provenance": True,
            }
            if name == "project_kernel":
                check.update(override)
            checks.append(check)
        return {"checks": checks}

    def test_an_accepted_sidecar_has_no_findings(self):
        self.assertEqual(evaluate(self._report(), self.kernel_pair), [])

    def test_a_rejected_sidecar_is_named_with_its_loader(self):
        findings = evaluate(self._report(provenance=False), self.kernel_pair)
        self.assertEqual(len(findings), 1)
        self.assertIn("provenance is False", findings[0])
        self.assertIn("rejected by the project_kernel loader", findings[0])

    def test_the_pair_digest_must_be_what_doctor_holds_the_file_to(self):
        findings = evaluate(self._report(expected_sha256=None, match=None), self.kernel_pair)
        self.assertEqual(len(findings), 1)
        self.assertIn("holds the file to None with match=None", findings[0])
        findings = evaluate(self._report(match=False), self.kernel_pair)
        self.assertEqual(len(findings), 1)
        self.assertIn("match=False", findings[0])

    def test_every_deviation_is_named(self):
        findings = evaluate(self._report(resolved_path="/elsewhere/kernel", source="adjacent", sha256="00" * 32, match=False, provenance=None), self.kernel_pair)
        self.assertEqual(len(findings), 5)
        self.assertTrue(any("expected 'env'" in f for f in findings))
        self.assertTrue(any("doctor hashed" in f for f in findings))
        self.assertTrue(any("resolved to" in f for f in findings))
        self.assertTrue(any("provenance is None" in f for f in findings))

    def test_a_missing_check_and_a_malformed_report_are_findings(self):
        self.assertEqual(
            evaluate({"checks": []}, self.kernel_pair),
            ["formal_kernel: doctor reports no such check", "project_kernel: doctor reports no such check"],
        )
        self.assertEqual(evaluate({"nope": 1}, self.kernel_pair), ["doctor: report has no checks array"])

    def test_both_logical_checks_are_verified(self):
        self.assertEqual(CHECK_NAMES, ("formal_kernel", "project_kernel"))
