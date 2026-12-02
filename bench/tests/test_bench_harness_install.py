from __future__ import annotations

import asyncio
import json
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


class FakeEnvironment:
    def __init__(self):
        self.uploads = []

    async def upload_dir(self, source, target):
        self.uploads.append((Path(source), target))


class FakeAgent:
    def __init__(self):
        self.commands = []

    async def exec_as_root(self, environment, command):
        self.commands.append(("root", command))

    async def exec_as_agent(self, environment, command):
        self.commands.append(("agent", command))


class PlaceTest(unittest.TestCase):
    def test_copies_a_prepared_harness_and_links_its_launchers(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(harness_install, "ROOT", Path(temporary)):
            spec = harness_install.harness("claude-code", "2.1.334")
            agent, environment = FakeAgent(), FakeEnvironment()
            self.assertFalse(asyncio.run(harness_install.place(agent, environment, spec)))
            self.assertEqual([], environment.uploads)
            spec.directory.mkdir(parents=True)
            (spec.directory / harness_install.COMPLETE).touch()
            self.assertTrue(asyncio.run(harness_install.place(agent, environment, spec)))
            self.assertEqual([(spec.directory, "/opt/metacodes-harness")], environment.uploads)
            self.assertIn("ln -sf", agent.commands[1][1])
            self.assertIn("/usr/local/bin/", agent.commands[1][1])
            self.assertEqual("agent", agent.commands[2][0])


if __name__ == "__main__":
    unittest.main()
