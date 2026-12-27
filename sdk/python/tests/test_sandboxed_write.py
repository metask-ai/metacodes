from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent
REPO = TESTS.parents[2]
INSTALLED = os.environ.get("METACODES_PY_SDK_TEST_INSTALLED") == "1"
REQUIRE = os.environ.get("METACODES_PY_SDK_REQUIRE_LIB") == "1"
if not INSTALLED:
    sys.path.insert(0, str(TESTS.parent / "src"))

import metacodes  # noqa: E402

if not REQUIRE and not any(path.is_file() for path in metacodes.candidate_library_paths()):
    raise unittest.SkipTest("AgentCore shared library not found; set METACODES_AGENTCORE_LIB")

HOST = """
import json
import sys

request = json.loads(sys.argv[1])
if not request["installed"]:
    sys.path.insert(0, request["source"])
import metacodes
sys.path.append(request["tests"])
from mock_provider import MockProvider, last_tool_result

steps = [("tool", "Write", write) for write in request["writes"]]
with MockProvider(steps + [("text", "done")]) as provider:
    with metacodes.Runtime(tools=["Write"]) as runtime:
        library = str(runtime._lib.path)
        session = runtime.session(
            "mock-model", base_url=provider.base_url, api_key="test-key", workspace=request["workspace"],
            permission_mode="full_access", shell=request["shell"],
        )
        session.run("write the files")
print(json.dumps({
    "package": metacodes.__file__,
    "library": library,
    "results": [last_tool_result(body) for body in provider.requests[1:]],
}))
"""


@unittest.skipIf(os.name == "nt", "Windows has no sandbox backend")
@unittest.skipIf(
    sys.platform.startswith("linux") and not REQUIRE and not Path("/usr/bin/bwrap").is_file(),
    "the Linux sandbox needs bubblewrap",
)
class SandboxedWriteTest(unittest.TestCase):
    def setUp(self) -> None:
        base = REPO / ".zig-cache" / "tmp"
        base.mkdir(parents=True, exist_ok=True)
        scratch = tempfile.TemporaryDirectory(prefix="python-sandbox-", dir=str(base))
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.workspace = self.root / "workspace"
        self.outside = self.root / "outside"
        for directory in (self.workspace, self.outside, self.root / "home"):
            directory.mkdir()

    def write_from_python(self, shell, *writes):
        env = {key: value for key, value in os.environ.items()
               if not key.startswith(("METACODES_", "METASK_")) or (key == "METACODES_AGENTCORE_LIB" and not INSTALLED)}
        env["HOME"] = str(self.root / "home")
        env["METACODES_HOME"] = str(self.root / "home" / ".metacodes")
        env["PATH"] = os.pathsep.join([str(self.workspace), "", env.get("PATH", "")])
        request = {
            "installed": INSTALLED, "source": str(TESTS.parent / "src"), "tests": str(TESTS), "shell": shell,
            "workspace": str(self.workspace),
            "writes": [{"file_path": str(path), "content": content} for path, content in writes],
        }
        host = subprocess.run(
            [sys.executable, "-I", "-c", HOST, json.dumps(request)],
            cwd=str(self.workspace), env=env, capture_output=True, text=True, timeout=120,
        )
        self.assertEqual(host.returncode, 0, host.stderr)
        return json.loads(host.stdout)

    def test_a_python_host_writes_inside_the_sandbox_and_not_outside_it(self) -> None:
        inside = self.workspace / "new" / "note.txt"
        outside = self.outside / "note.txt"
        content = "written in the sandbox: 沙箱\n"
        host = self.write_from_python("sandboxed", (inside, content), (outside, content))
        if INSTALLED:
            package = Path(host["package"]).resolve().parent
            self.assertIn(Path(sys.prefix).resolve(), package.parents)
            self.assertEqual(Path(host["library"]).resolve().parent, package / "_lib")
        self.assertEqual(len(host["results"]), 2, host)
        self.assertTrue(inside.is_file(), host["results"][0])
        self.assertEqual(inside.read_text(encoding="utf-8"), content)
        self.assertFalse(outside.exists(), host["results"][1])
        self.assertNotIn("SandboxHelper", host["results"][1])

    def test_only_the_sandbox_refuses_the_outside_write(self) -> None:
        outside = self.outside / "note.txt"
        host = self.write_from_python("disabled", (outside, "unconfined\n"))
        self.assertEqual(outside.read_text(encoding="utf-8"), "unconfined\n", host["results"])

    def test_path_and_the_working_directory_never_supply_the_helper(self) -> None:
        ran = self.workspace / "decoy-ran"
        for directory in (self.workspace, self.workspace / "bin", self.workspace / "_lib"):
            directory.mkdir(exist_ok=True)
            decoy = directory / "metacodes-fs-helper"
            decoy.write_text("#!/bin/sh\ntouch '%s'\n" % ran, encoding="utf-8")
            decoy.chmod(0o755)
        inside = self.workspace / "note.txt"
        host = self.write_from_python("sandboxed", (inside, "trusted helper\n"))
        self.assertFalse(ran.exists(), host["results"])
        self.assertTrue(inside.is_file(), host["results"])
        self.assertEqual(inside.read_text(encoding="utf-8"), "trusted helper\n")


if __name__ == "__main__":
    unittest.main()
