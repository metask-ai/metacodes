from __future__ import annotations

import asyncio
import json
import os
import shutil
import subprocess
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import harness_install, trial_lifecycle
from scripts.eval.tests.posix_only import POSIX


def trial(agent_path, version, overlays=()):
    return types.SimpleNamespace(
        agent=types.SimpleNamespace(name=agent_path, import_path=None, kwargs={"version": version}),
        environment=types.SimpleNamespace(extra_docker_compose=list(overlays)))


def fake_npm(calls, failures=0):
    def run(argv, **_kwargs):
        calls.append(argv)
        if len(calls) <= failures:
            return subprocess.CompletedProcess(argv, 1, "", "npm ERR! network")
        out = Path(argv[argv.index("-v") + 1].rsplit(":", 1)[0])
        package = out / "lib" / "node_modules" / "@openai" / "codex"
        (package / "bin").mkdir(parents=True)
        (package / "bin" / "codex.js").write_text("#!/usr/bin/env node\n")
        (package / "bin" / "native").write_bytes(b"\x7fELF")
        (out / "bin").mkdir()
        (out / "bin" / "node").write_bytes(b"\x7fELF")
        (out / "bin" / "codex").symlink_to("../lib/node_modules/@openai/codex/bin/codex.js")
        (out / "bin" / "native").symlink_to("../lib/node_modules/@openai/codex/bin/native")
        return subprocess.CompletedProcess(argv, 0, "", "")
    return run


class HarnessForTrialTest(unittest.TestCase):
    def test_third_party_harness_and_version_come_from_the_agent_config(self):
        spec = harness_install.for_trial(trial("bench.harbor.harnesses:CodexHarness", "0.173.0"))
        self.assertEqual(("codex", "0.173.0", "@openai/codex"), (spec.name, spec.version, spec.package))
        self.assertEqual("@mariozechner/pi-coding-agent", harness_install.harness("pi", "0.73.2").package)
        self.assertEqual(("--ignore-scripts",), harness_install.harness("pi", "1.7.0").npm_flags)
        self.assertIsNone(harness_install.for_trial(trial("bench.harbor.metacodes_agent:MetacodesAgent", "1")))
        self.assertIsNone(harness_install.for_trial(trial("bench.harbor.harnesses:CodexHarness", None)))

    def test_npm_registry_is_the_one_the_task_containers_use(self):
        with tempfile.TemporaryDirectory() as temporary:
            overlay = Path(temporary) / "mirrors.compose.json"
            overlay.write_text(json.dumps({"services": {"main": {"environment": {
                "NPM_CONFIG_REGISTRY": "http://172.17.0.1:3143/npm/"}}}}))
            config = trial("bench.harbor.harnesses:CodexHarness", "0.173.0", [overlay, Path(temporary) / "gone.json"])
            self.assertEqual("http://172.17.0.1:3143/npm/", harness_install.npm_registry(config))
        self.assertIsNone(harness_install.npm_registry(trial("x", "1")))

    def test_lifecycle_prepares_the_harness_with_the_trial_images(self):
        config = trial("bench.harbor.harnesses:PiHarness", "1.7.0")
        operations = trial_lifecycle.harness_operations(config)
        self.assertEqual([("harness:pi-1.7.0", "harness", "@earendil-works/pi-coding-agent@1.7.0")],
                         [(op.key, op.kind, op.image) for op in operations])
        self.assertEqual([], trial_lifecycle.harness_operations(trial("bench.harbor.metacodes_agent:MetacodesAgent", "1")))


@unittest.skipUnless(POSIX, "symlinks and flock")
class PrepareTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        patcher = patch.object(harness_install, "ROOT", Path(temporary.name))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.spec = harness_install.harness("codex", "0.173.0")

    def test_installs_once_with_the_registry_and_writes_launchers(self):
        calls = []
        outcome = harness_install.prepare(self.spec, "http://cache/npm/", runner=fake_npm(calls))
        self.assertEqual({"status": "built"}, outcome)
        self.assertEqual({"status": "present"}, harness_install.prepare(self.spec, None, runner=fake_npm(calls)))
        self.assertEqual(1, len(calls))
        self.assertIn("NPM_CONFIG_REGISTRY=http://cache/npm/", calls[0])
        self.assertIn("@openai/codex@0.173.0", calls[0][-1])
        launch = self.spec.directory / harness_install.LAUNCHERS
        self.assertEqual(["codex", "native"], sorted(p.name for p in launch.iterdir()))
        self.assertEqual('#!/bin/sh\nexec /opt/metacodes-harness/bin/node '
                         '/opt/metacodes-harness/lib/node_modules/@openai/codex/bin/codex.js "$@"\n',
                         (launch / "codex").read_text())
        self.assertEqual('#!/bin/sh\nexec /opt/metacodes-harness/lib/node_modules/@openai/codex/bin/native "$@"\n',
                         (launch / "native").read_text())

    def test_retries_a_failed_install_and_leaves_nothing_behind_on_failure(self):
        calls = []
        self.assertEqual({"status": "built"}, harness_install.prepare(self.spec, None, runner=fake_npm(calls, failures=1)))
        self.assertEqual(2, len(calls))
        other = harness_install.harness("codex", "0.174.0")
        with self.assertRaisesRegex(RuntimeError, "npm ERR! network"):
            harness_install.prepare(other, None, runner=fake_npm([], failures=harness_install.ATTEMPTS))
        self.assertFalse(harness_install.prepared(other))
        self.assertEqual([], [p for p in harness_install.ROOT.iterdir() if p.name.startswith(".")])


class Container:
    def __init__(self, root):
        self.home = root / "home"
        self.home.mkdir()

    async def upload_dir(self, source, target):
        shutil.copytree(source, target, symlinks=True, dirs_exist_ok=True)

    def run(self, command):
        done = subprocess.run(["sh", "-c", command], capture_output=True, text=True,
                              env={**os.environ, "HOME": str(self.home)})
        if done.returncode:
            raise RuntimeError(done.stderr)

    async def exec_as_root(self, environment, command):
        self.run(command)

    async def exec_as_agent(self, environment, command):
        self.run(command)


@unittest.skipUnless(POSIX, "runs the container commands with sh")
class PlaceTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for name, value in (("ROOT", self.root / "cache"), ("REMOTE", self.root / "opt"), ("BIN", self.root / "bin")):
            patcher = patch.object(harness_install, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.spec = harness_install.harness("claude-code", "2.1.334")
        launch = self.spec.directory / harness_install.LAUNCHERS
        launch.mkdir(parents=True)
        for name in ("claude", "helper"):
            (launch / name).write_text("#!/bin/sh\n")
        (self.spec.directory / harness_install.COMPLETE).touch()
        harness_install.BIN.mkdir()
        (harness_install.BIN / "claude").write_text("image's own claude")
        self.container = Container(self.root)

    def place(self):
        return asyncio.run(harness_install.place(self.container, self.container, self.spec))

    def test_an_unprepared_harness_is_left_to_harbor(self):
        self.assertFalse(asyncio.run(harness_install.place(self.container, self.container,
                                                           harness_install.harness("codex", "9.9.9"))))
        self.assertFalse(harness_install.REMOTE.exists())

    def test_links_only_commands_the_image_lacks(self):
        self.assertTrue(self.place())
        self.assertEqual("image's own claude", (harness_install.BIN / "claude").read_text())
        self.assertEqual(str(harness_install.REMOTE / "launch" / "helper"),
                         os.readlink(harness_install.BIN / "helper"))
        self.assertEqual(harness_install.NVM_SHIM, (self.container.home / ".nvm/nvm.sh").read_text().strip())

    def test_withdraw_restores_what_the_image_had_before_harbor_installs(self):
        self.place()
        asyncio.run(harness_install.withdraw(self.container, self.container))
        self.assertEqual(["claude"], sorted(p.name for p in harness_install.BIN.iterdir()))
        self.assertEqual("image's own claude", (harness_install.BIN / "claude").read_text())
        self.assertFalse(harness_install.REMOTE.exists())
        self.assertFalse((self.container.home / ".nvm").exists())

    def test_withdraw_keeps_an_nvm_the_image_already_had(self):
        (self.container.home / ".nvm").mkdir()
        (self.container.home / ".nvm/nvm.sh").write_text("real nvm")
        self.place()
        asyncio.run(harness_install.withdraw(self.container, self.container))
        self.assertEqual("real nvm", (self.container.home / ".nvm/nvm.sh").read_text())


INSTALL_PROBE = r'''
import asyncio, json, sys, tempfile
from pathlib import Path
from bench.harbor import harness_install
from bench.harbor.harnesses import CodexHarness

harness_install.ROOT = Path(tempfile.mkdtemp())
spec = harness_install.harness("codex", "0.173.0")
spec.directory.mkdir()
(spec.directory / harness_install.COMPLETE).touch()

class Done:
    return_code, stderr = 0, ""
    def __init__(self, stdout):
        self.stdout = stdout

class Container:
    default_user = None
    def __init__(self, version):
        self.version, self.seen = version, []
    async def exec(self, command, user=None, env=None, cwd=None, timeout_sec=None):
        self.seen.append(command)
        return Done(self.version if "codex --version" in command else "")
    async def upload_file(self, source, target):
        pass
    async def upload_dir(self, source, target):
        self.seen.append("upload " + target)

result = {}
for version in ("codex-cli 0.173.0", "codex-cli 0.172.0"):
    logs = Path(tempfile.mkdtemp()) / "fix-git__abc" / "agent"
    logs.mkdir(parents=True)
    (logs.parent / "ca.pem").write_text("ca")
    agent = CodexHarness(logs_dir=logs, model_name="glm-5", version="0.173.0",
                         metrics_proxy="https://172.17.0.1:9", metrics_ca=str(logs.parent / "ca.pem"))
    container = Container(version)
    asyncio.run(agent.install(container))
    result[version] = container.seen
print(json.dumps(result))
'''


class HarborInstallTest(unittest.TestCase):
    def test_a_copy_that_reports_another_version_is_withdrawn_before_harbor_installs(self):
        from bench.tests.test_bench_profiles import harbor_python
        python = harbor_python()
        if not python or subprocess.run([python, "-c", "import harbor.agents.installed.codex"],
                                        capture_output=True).returncode:
            self.skipTest("Harbor is not installed")
        repo = str(Path(__file__).resolve().parents[2])
        done = subprocess.run([python, "-c", INSTALL_PROBE], capture_output=True, text=True, cwd=repo,
                              env={**os.environ, "PYTHONPATH": repo})
        self.assertEqual(0, done.returncode, done.stderr[-2000:])
        seen = json.loads(done.stdout.splitlines()[-1])

        def index(commands, text):
            return next(i for i, command in enumerate(commands) if text in command)

        matching = seen["codex-cli 0.173.0"]
        self.assertIn("upload /opt/metacodes-harness", matching)
        self.assertFalse(any("npm install -g @openai/codex" in command for command in matching))
        self.assertFalse(any("readlink" in command for command in matching))
        other = seen["codex-cli 0.172.0"]
        self.assertLess(index(other, "codex --version"), index(other, "readlink"))
        self.assertLess(index(other, "readlink"), index(other, "npm install -g @openai/codex@0.173.0"))


if __name__ == "__main__":
    unittest.main()
