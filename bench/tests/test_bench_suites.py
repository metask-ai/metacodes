"""Benchmark catalog of the Bench workbench: suite -> real Harbor/WorkBuddy child.

Each suite is proven end to end with stand-in executables: the HTTP launch of
a suite reaches the worker's actual argv (dataset reference and `-i` task
filters), the WorkBuddy runner writes the job/model configuration the
official runner reads and its results appear in the job view, and the
catalog shown to the page and CLI reflects each suite's readiness. No
provider, Docker or Harbor process is used.
"""
from __future__ import annotations

import asyncio
import contextlib
import importlib.util
import io
import json
import os
import re
import shutil
import socket
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import cli, suites
from bench.harbor import command as cmd
from bench.harbor.adapters import gaia2_cli
from bench.harbor.suites import workbuddy as wb
from bench.harbor.bench import data
from bench.harbor.viewer import server
from bench.harbor.bench.runner import RunManager, atomic_json
from bench.harbor.bench.workbench import Workbench
from bench.tests.posix_only import POSIX
from bench.tests.test_bench_workbench import (fixture, offline_hugging_face, session_fixture,
                                                     stop_profiles_and_workers, wait_run)
from bench.workbuddy import WORKBUDDY_JUDGE_KEY_ENV, WORKBUDDY_PINNED_COMMIT

REPO = Path(__file__).resolve().parents[2]

FAKE_UV = '''#!{python}
import json, os, pathlib, sys
args = sys.argv[1:]
slug = args[args.index('--job') + 1]
cwd = pathlib.Path.cwd()
job = json.loads((cwd / 'configs/jobs' / (slug + '.yaml')).read_text())
model = json.loads((cwd / 'configs/models' / (slug + '.yaml')).read_text())
jobs_dir = pathlib.Path(job['jobs_dir'])
judge_path = cwd / 'configs/models' / (slug + '-judge.yaml')
judge = json.loads(judge_path.read_text()) if judge_path.exists() else None
family, version = job['harness'].split('/')
version_path = cwd / 'configs/harnesses' / family / 'versions' / (version + '.yaml')
settings_file = json.loads(version_path.read_text())['harness'].get('settings_file') if version_path.is_file() and family != 'metacodes' else None
spec = model['model']
(jobs_dir.parent / 'observed.json').write_text(json.dumps({{
    'argv': args, 'cwd': str(cwd), 'job': job, 'model': model, 'judge': judge,
    'harness_version': version_path.read_text() if version_path.is_file() else None,
    'claude_settings': json.loads((cwd / settings_file).read_text()) if settings_file else None,
    'host_credentials': sorted(name for name in ('CODEX_AUTH_JSON_PATH', 'ANTHROPIC_API_KEY') if name in os.environ),
    'base_url': os.environ.get(spec['backend_url_env']),
    'judge_base_url': os.environ.get(judge['model']['backend_url_env']) if judge else None,
    'key_matches': os.environ.get(spec['backend_key_env']) == os.environ.get('FAKE_EXPECT_ACCOUNT_KEY'),
    'judge_key': os.environ.get('{judge}'), 'metask_key': 'METASK_API_KEY' in os.environ,
    'shard_concurrency': os.environ.get('SHARD_CONCURRENCY'), 'platform': os.environ.get('DOCKER_DEFAULT_PLATFORM')}}))
for run in ('2026-11-18__10-00-00',):
    for name in job['task_selection']['names']:
        trial = jobs_dir / run / (name + '__wb1')
        trial.mkdir(parents=True)
        (trial / 'config.json').write_text('{{}}')
        (trial / 'result.json').write_text(json.dumps({{'task_name': name,
            'started_at': '2026-11-18T10:00:00Z', 'finished_at': '2026-11-18T10:02:00Z',
            'verifier_result': {{'rewards': {{'reward': 1.0 if name.startswith('bug') else 0.0}}}}}}))
'''


def fake_adapter(module_name, tasks, **suite):
    """A harbor-local adapter module as the adapter interface defines it."""
    module = types.ModuleType("bench.harbor.adapters." + module_name)
    module.SUITE = suite

    def prepare(dest):
        for task in tasks:
            (Path(dest) / task).mkdir(parents=True, exist_ok=True)
            (Path(dest) / task / "task.toml").write_text("[task]\n")
        return Path(dest)

    module.prepare = prepare
    return module


ADAPTER_IDS = ("humaneval", "mbpp", "mbpp-sanitized", "alfworld", "searchqa", "livemath")


@contextlib.contextmanager
def offline_adapter_sources(tmp):
    """The real adapters' prepare(), fed the checked-in fixtures instead of
    their pinned downloads (no network): every pin resolves to a fixture."""
    import gzip
    import zipfile
    from bench.harbor.adapters import _common as c
    from bench.harbor.adapters import alfworld, humaneval, livemath, mbpp, mbpp_sanitized, searchqa
    from bench.tests.test_harbor_dataset_adapters import FIXTURES, searchqa_zip

    tmp = Path(tmp)
    tmp.mkdir(parents=True, exist_ok=True)
    he = tmp / humaneval.PIN.name
    with gzip.open(he, "wb") as handle:
        handle.write((FIXTURES / "humaneval.sample.jsonl").read_bytes())
    games = json.loads((FIXTURES / "alfworld.sample.json").read_text())["games"]
    archive = tmp / alfworld.PIN.name
    with zipfile.ZipFile(archive, "w") as zf:
        for name, body in games.items():
            zf.writestr(name, json.dumps(body))
    sources = {humaneval.PIN.name: he, mbpp.PIN.name: FIXTURES / "mbpp.sample.jsonl",
               mbpp_sanitized.PIN.name: FIXTURES / "sanitized-mbpp.sample.json", alfworld.PIN.name: archive}
    sets = json.loads((FIXTURES / "livemath.sample.json").read_text())
    for name, _, _ in livemath.SETS:
        path = tmp / f"{name}_en.jsonl"
        path.write_text("".join(json.dumps(row) + "\n" for row in sets[name]))
        sources[path.name] = path
    qa = tmp / "searchqa-test.zip"
    searchqa_zip(qa)
    remote = c.RemoteZip(c.FileRangeSource(qa))
    digest = searchqa.subset_digest(searchqa.select_subset(remote, 3, None))

    def fetch(pin, cache):
        return sources[pin.name]

    with patch.object(c, "fetch", fetch), patch.object(searchqa, "SUBSET_SIZE", 3), \
            patch.object(searchqa, "SUBSET_SHA256", digest), \
            patch.object(c, "HttpRangeSource", lambda url, size: c.FileRangeSource(qa)):
        yield


class CatalogTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.ctx = suites.Context({}, self.root, env={})

    def test_every_requested_category_has_its_benchmark(self):
        categories = dict((c[0], c[1]) for c in suites.CATEGORIES)
        expected = {"humaneval": "代码生成", "mbpp": "基础编程", "alfworld": "交互规划", "searchqa": "问答",
                    "livemath": "数学推理", "aime": "竞赛数学", "aime-2025": "竞赛数学",
                    "terminal-bench-2.0": "终端工程", "terminal-bench-2.1": "终端工程",
                    "frontier-harness-eval-1.1": "终端工程",
                    "gaia2-cli": "通用 Agent", "workbuddy-code": "办公 Agent"}
        for suite_id, category in expected.items():
            self.assertEqual(categories[suites.get(suite_id).category], category, suite_id)

    def test_registry_task_ids_match_harbor_0_26(self):
        tb21, tb20 = suites.get("terminal-bench-2.1"), suites.get("terminal-bench-2.0")
        self.assertEqual((len(tb21.tasks), len(tb20.tasks)), (89, 89))
        self.assertIn("install-windows-3.11", tb20.tasks)
        self.assertEqual((tb21.dataset, tb20.dataset), ("terminal-bench/terminal-bench-2-1", "terminal-bench@2.0"))
        # Hub tasks are matched as org/name, legacy-registry ones by bare name.
        self.assertEqual(suites.task_filters(tb21, ["fix-git"]), ["terminal-bench/fix-git"])
        self.assertEqual(suites.task_filters(tb20, ["fix-git"]), ["fix-git"])
        fhe = suites.get("frontier-harness-eval-1.1")
        self.assertEqual((len(fhe.tasks), fhe.dataset), (62, "frontier-harness-eval/frontier-harness-eval@v1.1.0"))
        self.assertEqual(suites.task_filters(fhe, ["mvcc-lsm-compaction"]), ["terminal-bench/mvcc-lsm-compaction"])
        aime, aime25 = suites.get("aime"), suites.get("aime-2025")
        self.assertEqual((aime.dataset, aime25.dataset), ("aime@1.0", "aime@1.0"))
        self.assertEqual(len(aime.tasks), 60)
        self.assertEqual(sorted(t for t in aime.tasks if re.fullmatch(r"aime_\d+", t)),
                         sorted(f"aime_{n}" for n in range(60, 90)))
        self.assertEqual(set(aime25.tasks), {f"aime_i-{n}" for n in range(1, 16)} | {f"aime_ii-{n}" for n in range(1, 16)})
        self.assertLess(set(aime25.tasks), set(aime.tasks))
        self.assertEqual(suites.task_filters(aime25, ["aime_ii-15"]), ["aime_ii-15"])

    def test_task_ids_are_strict_per_suite(self):
        tb = suites.get("terminal-bench-2.1")
        self.assertEqual(suites.validate_tasks(tb, self.ctx, ["terminal-bench/fix-git"]), ["fix-git"])
        for bad in (["aime_60"], ["fix-git", "fix-git"], ["fix-*"], [], list(tb.tasks) + ["x"]):
            with self.assertRaises(ValueError, msg=bad):
                suites.validate_tasks(tb, self.ctx, bad)
        with self.assertRaises(ValueError):
            suites.validate_tasks(suites.get("aime-2025"), self.ctx, ["aime_60"])
        self.assertEqual(len(suites.validate_tasks(suites.get("aime"), self.ctx, list(suites.get("aime").tasks))), 60)

    def test_missing_adapter_is_listed_as_not_yet_available(self):
        # Every catalogued adapter exists now; a missing module still lists.
        with patch.dict(sys.modules, {"bench.harbor.adapters.humaneval": None}):
            entry = suites.public(suites.get("humaneval"), self.ctx)
        self.assertFalse(entry["ready"] or entry["available"])
        self.assertIn("adapters/humaneval.py", entry["reasons"][0])
        self.assertIsNone(entry["task_count"])

    def test_every_adapter_suite_maps_to_its_module(self):
        harbor_local = [s for s in suites.ALL if s.runner == suites.HARBOR_LOCAL]
        self.assertEqual({s.id for s in harbor_local}, set(ADAPTER_IDS) | {"gaia2-cli"})
        for suite in harbor_local:
            module = suites.adapter_module(suite)
            self.assertIsNotNone(module, suite.id)
            # The hyphenated id names the underscored module (mbpp-sanitized).
            self.assertEqual(getattr(module, "SUITE_ID", suite.id), suite.id)
            self.assertEqual(suites.get(suite.id).category, suite.category)
        self.assertEqual(suites.get("mbpp-sanitized").category, suites.get("mbpp").category)
        alfworld = suites.public(suites.get("alfworld"), self.ctx)
        self.assertIn("amd64", alfworld["arch"])
        self.assertTrue(alfworld["available"])

    def test_registered_adapter_prepares_and_lists_local_tasks(self):
        adapter = fake_adapter("humaneval", ["humaneval-0", "humaneval-1", "bad name"],
                               name="HumanEval+", default_tasks=["humaneval-1"], max_tasks=2, max_concurrency=99)
        with patch.dict(sys.modules, {adapter.__name__: adapter}):
            suite = suites.resolved(suites.get("humaneval"))
            self.assertEqual((suite.name, suite.max_tasks, suite.max_concurrency), ("HumanEval+", 2, 99))
            self.assertIn("尚未准备", suites.readiness(suite, self.ctx)[0])
            adapter.prepare(self.ctx.dataset_dir(suite))
            self.assertEqual(suites.task_ids(suite, self.ctx), ["humaneval-0", "humaneval-1"])
            self.assertEqual(suites.readiness(suite, self.ctx), [])
            self.assertEqual(suites.harbor_dataset_args(suite, self.ctx),
                             ["-p", str((self.root / "datasets" / "humaneval").resolve())])
            with self.assertRaises(ValueError):
                suites.validate_tasks(suite, self.ctx, ["humaneval-0", "humaneval-1", "humaneval-2"])

    def test_gaia2_cli_lists_generated_dirs_and_needs_a_judge_key_only_for_providers(self):
        dataset = self.root / "gaia2-cli"
        for name in ("gaia2-search-0001-abc", "gaia2-time-0002-def"):
            (dataset / name).mkdir(parents=True)
            (dataset / name / "task.toml").write_text("[task]\n")
        suite = suites.resolved(suites.get("gaia2-cli"))
        # A small default sample: one scenario per config.
        self.assertEqual(sorted(t.split("-")[1] for t in suite.default_tasks), sorted(gaia2_cli.CONFIGS))
        self.assertTrue(all(suites.TASK.fullmatch(t) for t in suite.default_tasks))
        # Metask authentication: the judge goes through the run's relay.
        ctx = suites.Context({"datasets": {"gaia2-cli": str(dataset)}}, self.root, env={})
        self.assertEqual(suites.task_ids(suite, ctx), ["gaia2-search-0001-abc", "gaia2-time-0002-def"])
        self.assertEqual(suites.readiness(suite, ctx), [])
        # Provider authentication keeps the external judge key (HOST_ENV).
        ctx.cfg = {**ctx.cfg, "auth_mode": "provider"}
        self.assertIn("OPENAI_API_KEY", " ".join(suites.readiness(suite, ctx)))
        ctx.env = {"OPENAI_API_KEY": "judge"}
        self.assertEqual(suites.readiness(suite, ctx), [])
        self.assertEqual(suites.harbor_dataset_args(suite, ctx), ["-p", str(dataset.resolve())])
        source = self.root / "harbor"
        self.assertEqual(gaia2_cli.adapter_command(source, self.root / "out", "uv"),
                         ["uv", "run", "--frozen", "--no-dev", "--extra", "huggingface", "--project", str(source),
                          "python", str(source / "adapters/gaia2/run_adapter.py"), "--cli", "--output-dir",
                          str(self.root / "out"), "--overwrite", "--revision", gaia2_cli.HF_REVISION])

    def test_tau3_domains_split_the_pinned_dataset_and_need_a_user_simulator_key(self):
        domains = [suites.get("tau3-" + d.replace("_", "-")) for d in suites.TAU3_DOMAINS]
        pinned = suites.REGISTRY_TASKS[suites.TAU3_BENCH_REF]["tasks"]
        self.assertEqual(sorted(t for s in domains for t in s.tasks), sorted(pinned))
        self.assertEqual([len(s.tasks) for s in domains], [50, 114, 114, 97])
        suite = domains[0]
        self.assertEqual(suites.harbor_dataset_args(suite, suites.Context({}, self.root)),
                         ["-d", "sierra-research/tau3-bench@1"])
        self.assertEqual(suites.task_filters(suite, ["tau3-bench__tau3-airline-0"]),
                         ["sierra-research/tau3-bench__tau3-airline-0"])
        self.assertEqual(suites.host_env(suite), ("OPENAI_API_KEY", "OPENAI_BASE_URL", "TAU2_USER_MODEL",
                                                  "TAU2_USER_REASONING_EFFORT", "TAU2_NL_ASSERTIONS_MODEL"))
        for cfg in ({}, {"auth_mode": "provider"}):
            ctx = suites.Context(cfg, self.root, env={})
            self.assertIn("OPENAI_API_KEY", " ".join(suites.readiness(suite, ctx)))
            ctx.env = {"OPENAI_API_KEY": "user-sim"}
            self.assertEqual(suites.readiness(suite, ctx), [])
        self.assertEqual(suites.host_env(suites.get("swe-bench-verified")), ())

    def test_gaia2_judge_follows_authentication_and_configuration(self):
        suite = suites.resolved(suites.get("gaia2-cli"))
        env = {"api_key": "OPENAI_API_KEY", "base_url": "OPENAI_BASE_URL", "model": "JUDGE_MODEL",
               "ca_file": "SSL_CERT_FILE"}
        self.assertEqual(suites.judge(suite, {}), {"model": "glm-5.3-flash", "env": env})
        self.assertEqual(suites.judge(suite, {"judges": {"gaia2-cli": {"model": "metask/glm-9"}}})["model"], "glm-9")
        self.assertIsNone(suites.judge(suite, {"auth_mode": "provider"}))
        self.assertIsNone(suites.judge(suites.get("aime"), {}))
        for bad in ({"model": "x y"}, {"model": 3}, {"model": "m", "key": "k"}, "glm"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                suites.judge(suite, {"judges": {"gaia2-cli": bad}})
        self.assertEqual(suites.judge_label(suite, {"auth_mode": "provider"}, env={}),
                         {"model": "openai/gpt-4o-mini", "via": "host_env"})
        self.assertEqual(suites.judge_label(suite, {"auth_mode": "provider"}, env={"JUDGE_MODEL": "x/y"}),
                         {"model": "x/y", "via": "host_env"})

    def test_old_jobs_infer_their_suite(self):
        self.assertEqual(suites.infer("terminal-bench/terminal-bench-2-1"), "terminal-bench-2.1")
        self.assertEqual(suites.infer("/data/datasets/gaia2-cli"), "gaia2-cli")
        self.assertIsNone(suites.infer("aime"))  # aime and aime-2025 share it
        self.assertEqual(suites.label("aime-2025")["category_name"], "竞赛数学")

    def test_workbuddy_platform_matches_the_stager(self):
        from bench.workbuddy.stage_artifacts import TARGET_PLATFORM
        self.assertEqual(wb.TARGET_PLATFORM, TARGET_PLATFORM)

    def test_published_boards_name_catalog_suites_and_cite_their_source(self):
        from bench.harbor.suites import leaderboards
        boards = leaderboards.boards()
        self.assertTrue(boards)
        for board in boards:
            with self.subTest(board=board["title"]):
                self.assertTrue(board["suites"])
                self.assertTrue(set(board["suites"]) <= set(suites.BY_ID))
                source = board["source"]
                self.assertTrue(source["url"].startswith("https://"))
                self.assertRegex(source["retrieved"], r"^\d{4}-\d{2}-\d{2}$")
                self.assertTrue(source["name"] and source["metric"])
                self.assertTrue(board["entries"])
                for suite_id in board["suites"] if board.get("tasks") else ():
                    self.assertLessEqual(set(board["tasks"]), set(suites.BY_ID[suite_id].tasks))
                for entry in board["entries"]:
                    self.assertTrue(entry["harness"])
                    self.assertTrue(0 <= entry["score"] <= 100)
                    cost = entry.get("cost_per_task_usd")
                    self.assertTrue(cost is None or cost >= 0)


FAKE_GIT = '''#!{python}
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["FAKE_TOOL_LOG"], "a") as log:
    log.write(json.dumps(["git", args]) + "\\n")
if args[:1] == ["init"]:
    pathlib.Path(args[-1], ".git").mkdir(parents=True)
    sys.exit(0)
repo = pathlib.Path(args[1])
rest = args[2:]
if rest[:1] == ["fetch"]:
    if os.environ.get("FAKE_GIT_FAIL"):
        print("fatal: unable to access", file=sys.stderr); sys.exit(128)
    (repo / ".git" / "FETCH").write_text(rest[-1])
elif "checkout" in rest:
    commit = (repo / ".git" / "FETCH").read_text()
    (repo / ".git" / "HEAD_SHA").write_text(os.environ.get("FAKE_GIT_HEAD", commit))
    (repo / "adapters" / "gaia2").mkdir(parents=True)
    (repo / "adapters" / "gaia2" / "run_adapter.py").write_text("# Harbor's adapter\\n")
elif rest == ["rev-parse", "HEAD"]:
    print((repo / ".git" / "HEAD_SHA").read_text())
'''

# Harbor's run_adapter.py as uv would run it: one task per config (or
# `--limit` tasks), written into --output-dir.
FAKE_ADAPTER_UV = '''#!{python}
import json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["FAKE_TOOL_LOG"], "a") as log:
    log.write(json.dumps(["uv", args, os.getcwd(), os.environ.get("UV_DEFAULT_INDEX")]) + "\\n")
out = pathlib.Path(args[args.index("--output-dir") + 1])
configs = ["execution", "search", "adaptability", "time", "ambiguity"]
if "--configs" in args:
    configs = [a for a in args[args.index("--configs") + 1:] if not a.startswith("--")]
names = ["gaia2-%s-%04d-abc" % (config, n) for config in configs for n in range(2)]
if "--limit" in args:
    names = names[:int(args[args.index("--limit") + 1])]
for name in names:
    (out / name / "tests").mkdir(parents=True)
    (out / name / "task.toml").write_text("[task]\\n")
    (out / name / "tests" / "test-cli.sh").write_text("exit 0\\n")
'''


@unittest.skipUnless(POSIX, "fake git and uv are POSIX executables")
class Gaia2PrepareTest(unittest.TestCase):
    """`bench prepare --suite gaia2-cli` with no manual steps: Harbor at the
    pinned commit, its adapter through uv, reused once complete."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for name, body in (("git", FAKE_GIT), ("uv", FAKE_ADAPTER_UV)):
            (self.bin / name).write_text(body.format(python=sys.executable))
            (self.bin / name).chmod(0o755)
        self.log = self.root / "tools.log"
        env = patch.dict(os.environ, {"PATH": str(self.bin) + os.pathsep + "/usr/bin:/bin",
                                      "METACODES_BENCH_EXTRA_PATH": "", "FAKE_TOOL_LOG": str(self.log)})
        env.start()
        self.addCleanup(env.stop)
        os.environ.pop(gaia2_cli.SOURCE_ENV, None)
        probe = patch.object(gaia2_cli, "hf_reachable", lambda timeout=10: None)
        probe.start()
        self.addCleanup(probe.stop)
        self.state = self.root / "state"

    def calls(self, tool):
        if not self.log.exists():
            return []
        return [row for row in map(json.loads, self.log.read_text().splitlines()) if row[0] == tool]

    def prepare(self):
        with contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()) as err:
            code = cli.main(["prepare", "--state-dir", str(self.state), "--suite", "gaia2-cli", "--json"])
        self.assertEqual(code, 0, err.getvalue())
        return json.loads(out.getvalue()), err.getvalue()

    def test_prepare_fetches_the_pinned_harbor_runs_the_adapter_once_and_reuses_both(self):
        prepared, _ = self.prepare()
        source = (self.state / "bench" / "sources" / ("harbor-" + gaia2_cli.HARBOR_COMMIT)).resolve()
        dataset = (self.state / "bench" / "datasets" / "gaia2-cli").resolve()
        self.assertEqual(prepared, {"suite": "gaia2-cli", "dataset": str(dataset), "task_count": 10})
        fetches = [args for _, args in self.calls("git") if "fetch" in args]
        self.assertEqual(len(fetches), 1)
        self.assertEqual(fetches[0][-3:], ["1", gaia2_cli.HARBOR_REPO, gaia2_cli.HARBOR_COMMIT])  # --depth 1
        self.assertTrue((source / "adapters/gaia2/run_adapter.py").is_file())
        [(_, argv, cwd, index)] = self.calls("uv")
        self.assertEqual(Path(cwd).resolve(), source)
        self.assertIsNone(index)
        self.assertEqual(argv[:9], ["run", "--frozen", "--no-dev", "--extra", "huggingface", "--project",
                                    str(source), "python", str(source / "adapters/gaia2/run_adapter.py")])
        self.assertIn("--cli", argv)
        self.assertEqual(argv[argv.index("--revision") + 1], gaia2_cli.HF_REVISION)
        self.assertNotIn("--limit", argv)  # the full set by default
        # The catalog lists the generated tasks; the default sample exists.
        ctx = suites.Context({}, self.state / "bench", env={})
        suite = suites.resolved(suites.get("gaia2-cli"))
        self.assertEqual(len(suites.task_ids(suite, ctx)), 10)
        self.assertEqual(suites.readiness(suite, ctx), [])
        # Again: the checkout and the dataset are reused, nothing runs.
        prepared_again, log = self.prepare()
        self.assertEqual(prepared_again, prepared)
        self.assertIn("GAIA2 数据集已是最新", log)
        self.assertEqual(len([a for _, a in self.calls("git") if "fetch" in a]), 1)
        self.assertEqual(len(self.calls("uv")), 1)
        # A damaged dataset is rebuilt from the same checkout (no new fetch).
        shutil.rmtree(dataset / "gaia2-time-0000-abc")
        self.prepare()
        self.assertEqual(len(self.calls("uv")), 2)
        self.assertEqual(len([a for _, a in self.calls("git") if "fetch" in a]), 1)

    def test_configured_subset_and_pypi_mirror_reach_the_adapter(self):
        config = self.state / "bench" / "workbench.json"
        atomic_json(config, {"prepare": {"gaia2-cli": {"configs": ["time", "search"], "limit": 3}},
                             "pypi_index": "https://pypi.mirror.invalid/simple"})
        prepared, _ = self.prepare()
        self.assertEqual(prepared["task_count"], 3)
        [(_, argv, _, index)] = self.calls("uv")
        self.assertEqual(index, "https://pypi.mirror.invalid/simple")
        self.assertNotIn("--frozen", argv)  # the lock names pypi.org files
        self.assertEqual(argv[argv.index("--configs") + 1:argv.index("--configs") + 3], ["search", "time"])
        self.assertEqual(argv[argv.index("--limit") + 1], "3")
        # Changing the options regenerates.
        atomic_json(config, {"prepare": {"gaia2-cli": {"configs": ["time"]}}})
        self.assertEqual(self.prepare()[0]["task_count"], 2)
        self.assertEqual(len(self.calls("uv")), 2)
        atomic_json(config, {"prepare": {"gaia2-cli": {"configs": ["nope"]}}})
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(cli.main(["prepare", "--state-dir", str(self.state), "--suite", "gaia2-cli"]), 1)
        self.assertIn("prepare.gaia2-cli.configs", err.getvalue())

    def test_a_wrong_checkout_or_failed_fetch_is_refused_and_nothing_is_kept(self):
        for env, message in (({"FAKE_GIT_HEAD": "0" * 40}, "版本不符"), ({"FAKE_GIT_FAIL": "1"}, "拉取 Harbor 源码失败")):
            with self.subTest(env=env), patch.dict(os.environ, env):
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                    code = cli.main(["prepare", "--state-dir", str(self.state), "--suite", "gaia2-cli"])
                self.assertEqual(code, 1)
                self.assertIn(message, err.getvalue())
                self.assertEqual(list((self.state / "bench" / "sources").iterdir()), [])
                self.assertEqual(self.calls("uv"), [])

    def test_readiness_explains_what_preparing_needs(self):
        suite = suites.resolved(suites.get("gaia2-cli"))
        ctx = suites.Context({}, self.root / "empty", env={})
        with patch.object(gaia2_cli, "tool", lambda name: None), \
                patch.object(gaia2_cli, "cached_hf_problem", lambda: "无法连接 Hugging Face（https://huggingface.co）"):
            reasons = suites.readiness(suite, ctx)
        text = " ".join(reasons)
        self.assertIn("metacodes-bench prepare --suite gaia2-cli", reasons[0])
        self.assertIn("需要 uv、git", text)
        self.assertIn("Hugging Face", text)
        self.assertIn("HF_ENDPOINT", text)
        # A configured Harbor checkout needs no git.
        with patch.dict(os.environ, {gaia2_cli.SOURCE_ENV: str(self.root)}), \
                patch.object(gaia2_cli, "tool", lambda name: None if name == "uv" else "/usr/bin/" + name), \
                patch.object(gaia2_cli, "cached_hf_problem", lambda: None):
            self.assertIn("需要 uv（", " ".join(suites.readiness(suite, ctx)))
        # Preparing without uv says so before anything is fetched.
        with patch.object(gaia2_cli, "tool", lambda name: None if name == "uv" else shutil.which(name)):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                code = cli.main(["prepare", "--state-dir", str(self.state), "--suite", "gaia2-cli"])
        self.assertEqual(code, 1)
        self.assertIn("需要 uv", err.getvalue())
        self.assertEqual(self.calls("git"), [])
        # Hugging Face unreachable: refused before cloning, with the reason.
        with patch.object(gaia2_cli, "hf_reachable", lambda timeout=10: "无法连接 Hugging Face（x）"):
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()) as err:
                code = cli.main(["prepare", "--state-dir", str(self.state), "--suite", "gaia2-cli"])
        self.assertEqual(code, 1)
        self.assertIn("Hugging Face", err.getvalue())
        self.assertEqual(self.calls("git"), [])


class McpForwardingTest(unittest.TestCase):
    """GAIA2 CLI's sidecar tools reach metacodes' own MCP configuration."""

    def test_mcp_servers_config_maps_harbor_transports(self):
        servers = [{"name": "are", "transport": "streamable-http", "url": "http://are-sidecar:8000/mcp"},
                   types.SimpleNamespace(name="legacy", transport="sse", url="http://x/sse", headers={"X-A": "1"}),
                   {"name": "local", "transport": "stdio", "command": "tool", "args": ["--serve"]}]
        self.assertEqual(cmd.mcp_servers_config(servers), {
            "are": {"type": "http", "url": "http://are-sidecar:8000/mcp"},
            "legacy": {"type": "sse", "url": "http://x/sse", "headers": {"X-A": "1"}},
            "local": {"type": "stdio", "command": "tool", "args": ["--serve"]}})
        with self.assertRaises(ValueError):
            cmd.mcp_servers_config([{"name": "x", "transport": "streamable-http"}])

    def test_agent_declares_mcp_server_support(self):
        # Harbor 0.26 refuses a task with MCP servers (GAIA2 CLI mode) before
        # setup unless the agent declares capabilities.mcp_servers; a real
        # run on relay-4090 failed exactly so.
        with stubbed_harbor() as agent_module:
            self.assertTrue(agent_module.MetacodesAgent.capabilities.get("mcp_servers"))

    def test_agent_puts_harbor_trials_under_the_live_concurrency_file(self):
        with patch.dict(os.environ, {"METACODES_BENCH_CONCURRENCY_FILE": "/run/concurrency"}), \
                stubbed_harbor():
            self.assertTrue(hasattr(sys.modules["harbor.trial.queue"].TrialQueue, "_run_trial"))
        with patch.dict(os.environ), stubbed_harbor():
            os.environ.pop("METACODES_BENCH_CONCURRENCY_FILE", None)
            self.assertFalse(hasattr(sys.modules["harbor.trial.queue"].TrialQueue, "_run_trial"))

    def test_agent_uploads_task_mcp_servers_in_the_trial_config(self):
        with stubbed_harbor() as agent_module:
            agent = agent_module.MetacodesAgent.__new__(agent_module.MetacodesAgent)
            agent.__dict__.update(
                logs_dir=Path("/tmp/trial-x/agent"), mcp_servers=[types.SimpleNamespace(
                    name="are", transport="streamable-http", url="http://are-sidecar:8000/mcp", headers={})],
                config_source=None, _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes", _provider=None, _metrics_proxy=None, _teamwork=False,
                _model_prices=None,
                _account_gateway=None)
            environment = CapturingEnvironment()
            asyncio.run(agent.run("solve it", environment, None))
        configs = [json.loads(body) for path, body in environment.uploads if "metacodes-config-" in path]
        self.assertEqual(configs, [{"mcpServers": {"are": {"type": "http", "url": "http://are-sidecar:8000/mcp"}}}])
        self.assertTrue(any('/config.json"' in c for c in environment.agent_commands))


    def test_agent_writes_the_models_price_into_the_trial_config(self):
        with stubbed_harbor() as agent_module:
            agent = agent_module.MetacodesAgent.__new__(agent_module.MetacodesAgent)
            agent.__dict__.update(
                logs_dir=Path("/tmp/trial-x/agent"), mcp_servers=[], config_source=None, _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes",
                _provider=None, _metrics_proxy=None, _teamwork=False, _account_gateway=None,
                _model_prices={"m": {"input": 0.15, "output": 0.6}})
            environment = CapturingEnvironment()
            asyncio.run(agent.run("solve it", environment, None))
        configs = [json.loads(body) for path, body in environment.uploads if "metacodes-config-" in path]
        self.assertEqual(configs, [{"model_prices": {"m": {"input": 0.15, "output": 0.6}}}])

    def test_a_teamwork_trial_killed_on_timeout_still_keeps_its_run_records(self):
        with stubbed_harbor() as agent_module, tempfile.TemporaryDirectory() as tmp:
            agent = agent_module.MetacodesAgent.__new__(agent_module.MetacodesAgent)
            agent.__dict__.update(
                logs_dir=Path(tmp) / "trial-x" / "agent", mcp_servers=[], config_source=None,
                _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes", _provider=None, _metrics_proxy=None, _teamwork=True, _account_gateway=None,
                _model_prices=None)

            async def killed(environment, command):
                raise asyncio.TimeoutError("agent timeout")

            agent.exec_as_agent = killed
            environment = CapturingEnvironment()
            with self.assertRaises(asyncio.TimeoutError):
                asyncio.run(agent.run("solve it", environment, None))
        kept = [c for c in environment.root_commands if "teamwork-run" in c]
        self.assertEqual(len(kept), 1)
        self.assertIn("--exclude=worktree", kept[0])


class CapturingEnvironment:
    def __init__(self):
        self.uploads, self.agent_commands, self.root_commands = [], [], []

    async def upload_file(self, source, target):
        self.uploads.append((str(target), Path(source).read_bytes()))

    async def exec(self, command, cwd=None, env=None, timeout_sec=None, user=None):
        self.root_commands.append(command)
        return types.SimpleNamespace(return_code=0, stdout="", stderr="")


@contextlib.contextmanager
def stubbed_harbor():
    """Load metacodes_agent.py against minimal Harbor doubles."""
    names = ("harbor", "harbor.agents", "harbor.agents.capabilities", "harbor.agents.installed",
             "harbor.agents.installed.base", "harbor.environments", "harbor.environments.base",
             "harbor.models", "harbor.models.agent", "harbor.models.agent.context", "harbor.models.trajectories",
             "harbor.trial", "harbor.trial.queue")
    modules = {name: types.ModuleType(name) for name in names}
    modules["harbor.agents.capabilities"].AgentCapabilities = lambda **kw: kw

    class BaseInstalledAgent:
        async def exec_as_root(self, environment, command):
            environment.agent_commands.append(command)

        async def exec_as_agent(self, environment, command):
            environment.agent_commands.append(command)

    modules["harbor.agents.installed.base"].BaseInstalledAgent = BaseInstalledAgent
    modules["harbor.agents.installed.base"].with_prompt_template = lambda f: f
    modules["harbor.environments.base"].BaseEnvironment = object
    modules["harbor.models.agent.context"].AgentContext = object
    modules["harbor.trial.queue"].TrialQueue = type("TrialQueue", (), {})
    for name in ("Agent", "FinalMetrics", "Observation", "ObservationResult", "Step", "ToolCall", "Trajectory"):
        setattr(modules["harbor.models.trajectories"], name, type(name, (), {}))
    with patch.dict(sys.modules, modules):
        spec = importlib.util.spec_from_file_location("metacodes_agent_mcp_probe",
                                                      REPO / "bench/harbor/metacodes_agent.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        yield module


def workbuddy_bundle(bundle, machine=62):
    """A Linux bundle stage_artifacts accepts: ELF64 headers of `machine`,
    the source commits and the licenses it stages."""
    header = bytearray(64)
    header[:7] = b"\x7fELF\x02\x01\x01"
    header[18:20] = machine.to_bytes(2, "little")
    from bench.harbor.command import BUNDLE_EXECUTABLES
    for file in BUNDLE_EXECUTABLES:
        (bundle / file).parent.mkdir(parents=True, exist_ok=True)
        (bundle / file).write_bytes(bytes(header) + file.encode())
        (bundle / file).chmod(0o755)
    atomic_json(bundle / "manifest.json", {"target": {"os": "linux"}, "source": {"commit": "a" * 40}})
    atomic_json(bundle / "vendor/tinykg/tinykg.provenance.json", {"source_commit": "b" * 40})
    (bundle / "share/licenses").mkdir(parents=True, exist_ok=True)
    for _, _, name in wb.BUNDLE_LICENSES:
        (bundle / "share/licenses" / name).write_text(name + "\n")
    return bundle


def workbuddy_checkout(root, *, head=WORKBUDDY_PINNED_COMMIT, subset="code"):
    repo = root / "workbuddy-bench"
    (repo / ".git").mkdir(parents=True)
    (repo / ".git/HEAD").write_text(head + "\n")
    (repo / ".venv").mkdir()
    atomic_json(repo / wb.OVERLAY, {"workbuddy_commit": WORKBUDDY_PINNED_COMMIT})
    shutil.copytree(wb.OVERLAY_SOURCE, repo, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "*.pyo"))
    for task in ("bug_fix-easy-alpha", "data_quality-hard-beta", "data_quality-hard-gamma"):
        (repo / wb.dataset_rel(subset) / task).mkdir(parents=True)
        (repo / wb.dataset_rel(subset) / task / "task.toml").write_text("[task]\n")
    return repo


@unittest.skipUnless(POSIX, "fake executables and worker signals are POSIX")
class SuiteLaunchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        config, self.binary_dir = fixture(self.root)
        offline_hugging_face(self)
        uv = self.binary_dir / "uv"
        uv.write_text(FAKE_UV.format(python=sys.executable, judge=WORKBUDDY_JUDGE_KEY_ENV))
        uv.chmod(0o755)
        env = patch.dict(os.environ, {"PATH": str(self.binary_dir) + os.pathsep + os.environ.get("PATH", ""),
                                      "TOKENJOY_API_KEY": "private-test-value"})
        env.start()
        self.addCleanup(env.stop)
        self.manager = RunManager(self.root / "jobs", config)
        self.http = server.make_server(Workbench(data.Library([self.manager.jobs_dir]), self.manager), "127.0.0.1", 0)
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.addCleanup(self.http.server_close)
        self.addCleanup(self.http.shutdown)
        self.addCleanup(stop_profiles_and_workers, self.manager)
        self.client = cli.Client(f"http://127.0.0.1:{self.http.server_address[1]}/")

    def launch(self, **request):
        run = self.client.request("api/runs", {"model": "tokenjoy/test-model", "attempts": 1, "concurrency": 1, **request})
        final = wait_run(self.manager, run["name"])
        self.assertEqual(final["status"], "finished", final)
        argv = json.loads((self.manager.jobs_dir / run["name"] / "argv.json").read_text())
        return run, argv

    def filters(self, argv):
        return [argv[i + 1] for i, a in enumerate(argv) if a == "-i"]

    def test_catalog_lists_categorized_suites_and_their_tasks(self):
        catalog = self.client.request("api/workbench")
        self.assertEqual([c["id"] for c in catalog["categories"]], list(suites.CATEGORY_IDS))
        by_id = {s["id"]: s for s in catalog["suites"]}
        self.assertTrue(by_id["aime-2025"]["ready"])
        self.assertEqual(by_id["aime-2025"]["task_count"], 30)
        self.assertTrue(by_id["mbpp"]["available"] and not by_id["mbpp"]["ready"])  # not prepared yet
        self.assertTrue(catalog["ready"])  # the default suite, as before
        tasks = self.client.request("api/suite?id=terminal-bench-2.0")
        self.assertEqual(len(tasks["tasks"]), 89)
        self.assertIn("fix-git", tasks["default_tasks"])
        with self.assertRaises(ValueError):
            self.client.request("api/suite?id=no-such-suite")

    def test_aime_2025_reaches_harbor_with_its_dataset_and_filters(self):
        run, argv = self.launch(suite="aime-2025", tasks=["aime_i-1", "aime_ii-15"], concurrency=8)
        self.assertEqual(argv[argv.index("-d") + 1], "aime@1.0")
        self.assertEqual(self.filters(argv), ["aime_i-1", "aime_ii-15"])
        self.assertEqual(argv[argv.index("-n") + 1], "8")
        self.assertEqual((run["suite"], run["category"]), ("aime-2025", "competition-math"))
        job = self.client.request("api/job?name=" + run["name"])
        self.assertEqual((job["suite_name"], job["category_name"]), ("AIME 2025", "竞赛数学"))
        overview = self.client.request("api/jobs")["jobs"][0]
        self.assertEqual(overview["category"], "competition-math")

    def test_terminal_bench_versions_and_legacy_dataset_request(self):
        _, argv = self.launch(suite="terminal-bench-2.0", tasks=["fix-git", "install-windows-3.11"])
        self.assertEqual(argv[argv.index("-d") + 1], "terminal-bench@2.0")
        self.assertEqual(self.filters(argv), ["fix-git", "install-windows-3.11"])
        _, argv = self.launch(dataset="terminal-bench/terminal-bench-2-1", tasks=["fix-git"])
        self.assertEqual(argv[argv.index("-d") + 1], "terminal-bench/terminal-bench-2-1")
        self.assertEqual(self.filters(argv), ["terminal-bench/fix-git"])

    def test_suite_requests_are_validated_before_spawn(self):
        base = {"model": "tokenjoy/test-model", "attempts": 1, "concurrency": 1}
        for override in ({"suite": "aime", "tasks": ["fix-git"]}, {"suite": "nope", "tasks": ["fix-git"]},
                         {"suite": "aime", "dataset": "terminal-bench/terminal-bench-2-1", "tasks": ["aime_60"]},
                         {"dataset": "aime@1.0", "tasks": ["aime_60"]},
                         {"suite": "terminal-bench-2.1", "tasks": ["fix-git"], "concurrency": 0},
                         {"suite": "aime-2025", "tasks": list(suites.AIME_2025) + ["aime_60"]},
                         {"suite": "humaneval", "tasks": ["humaneval-0"]},
                         {"suite": "workbuddy-code", "tasks": ["bug_fix-easy-alpha"]}):
            with self.assertRaises(ValueError, msg=override):
                self.client.request("api/runs", {**base, **override})
        self.assertEqual(self.manager.runs(), [])

    def test_prepared_adapter_suite_runs_from_its_local_dataset(self):
        adapter = fake_adapter("humaneval", ["humaneval-0", "humaneval-7"])
        with patch.dict(sys.modules, {adapter.__name__: adapter}):
            with contextlib.redirect_stdout(io.StringIO()) as out:
                code = cli.main(["prepare", "--state-dir", str(self.root / "state"), "--suite", "humaneval", "--json"])
            self.assertEqual(code, 0)
            prepared = json.loads(out.getvalue())
            self.assertEqual(prepared["task_count"], 2)
            cfg = json.loads(self.manager.config_path.read_text())
            cfg["datasets"] = {"humaneval": prepared["dataset"]}
            atomic_json(self.manager.config_path, cfg)
            run, argv = self.launch(suite="humaneval", tasks=["humaneval-7"])
        self.assertEqual(argv[argv.index("-p") + 1], prepared["dataset"])
        self.assertNotIn("-d", argv)
        self.assertEqual(self.filters(argv), ["humaneval-7"])

    def test_each_adapter_suite_is_ready_after_prepare_and_runs_its_local_dataset(self):
        state = self.root / "state"
        catalog = self.client.request("api/workbench")
        before = {s["id"]: s for s in catalog["suites"]}
        with offline_adapter_sources(self.root / "sources"):
            for suite_id in ADAPTER_IDS:
                with self.subTest(suite=suite_id):
                    self.assertFalse(before[suite_id]["ready"])
                    with contextlib.redirect_stdout(io.StringIO()) as out:
                        code = cli.main(["prepare", "--state-dir", str(state), "--suite", suite_id, "--json"])
                    self.assertEqual(code, 0)
                    prepared = json.loads(out.getvalue())
                    self.assertGreater(prepared["task_count"], 0)
                    cfg = json.loads(self.manager.config_path.read_text())
                    cfg.setdefault("datasets", {})[suite_id] = prepared["dataset"]
                    atomic_json(self.manager.config_path, cfg)
        catalog = self.client.request("api/workbench")
        by_id = {s["id"]: s for s in catalog["suites"]}
        for suite_id in ADAPTER_IDS:
            with self.subTest(suite=suite_id):
                entry = by_id[suite_id]
                self.assertTrue(entry["ready"], entry["reasons"])
                listing = self.client.request("api/suite?id=" + suite_id)
                self.assertEqual(len(listing["tasks"]), entry["task_count"])
                task = listing["tasks"][-1]
                run, argv = self.launch(suite=suite_id, tasks=[task])
                dataset = state.resolve() / "bench" / "datasets" / suite_id
                self.assertEqual(argv[argv.index("-p") + 1], str(dataset))
                self.assertNotIn("-d", argv)
                self.assertEqual(self.filters(argv), [task])
                self.assertTrue((dataset / task / "task.toml").is_file())
                self.assertEqual(run["suite"], suite_id)

    def test_cli_runs_a_suite_with_its_default_sample(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            code = cli.main(["run", "--state-dir", str(self.root / "state"), "--url", self.client.url,
                             "--suite", "aime-2025", "--model", "tokenjoy/test-model", "--wait", "--json"])
        self.assertEqual(code, 0, out.getvalue())
        record = json.loads(out.getvalue())
        argv = json.loads((self.manager.jobs_dir / record["name"] / "argv.json").read_text())
        self.assertEqual(self.filters(argv), list(suites.AIME_2025))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            cli.main(["info", "--state-dir", str(self.root / "state"), "--url", self.client.url])
        self.assertIn("竞赛数学：", out.getvalue())
        self.assertIn("aime-2025", out.getvalue())

    def test_workbuddy_launch_runs_the_official_runner_and_shows_its_trials(self):
        state, upstream, _ = session_fixture(self.root)
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        repo = workbuddy_checkout(self.root)
        cfg = json.loads(self.manager.config_path.read_text())
        cfg.update(auth_mode="metask", account_state_dir=str(state), workbuddy_checkout=str(repo),
                   bundle=str(workbuddy_bundle(self.root / "wb-bundle")))
        atomic_json(self.manager.config_path, cfg)
        with patch.dict(os.environ, {"METASK_SITE_URL": f"http://127.0.0.1:{upstream.server_port}",
                                     "FAKE_EXPECT_ACCOUNT_KEY": "session-access",
                                     WORKBUDDY_JUDGE_KEY_ENV: "judge-secret"}):
            catalog = self.client.request("api/workbench")
            by_id = {s["id"]: s for s in catalog["suites"]}
            self.assertTrue(by_id["workbuddy-code"]["ready"], by_id["workbuddy-code"]["reasons"])
            self.assertEqual(by_id["workbuddy-code"]["task_count"], 3)
            self.assertNotIn("LLM judge", " ".join(by_id["workbuddy-web"]["reasons"]))
            with self.assertRaises(ValueError):
                self.client.request("api/runs", {"suite": "workbuddy-code", "model": "metask/session-model",
                                                 "tasks": ["not-a-workbuddy-task"]})
            run = self.client.request("api/runs", {"suite": "workbuddy-code", "model": "metask/session-model",
                                                   "tasks": ["bug_fix-easy-alpha", "data_quality-hard-beta"],
                                                   "attempts": 1, "concurrency": 2})
            final = wait_run(self.manager, run["name"])
        self.assertEqual(final["status"], "finished", final)
        job_root = self.manager.jobs_dir / run["name"]
        observed = json.loads((job_root / "observed.json").read_text())
        slug = "metacodes-" + run["name"]
        self.assertEqual(observed["argv"][:2] + observed["argv"][3:], ["run", "--frozen", "scripts/run.sh", "--job", slug])
        self.assertEqual(Path(observed["cwd"]).resolve(), repo.resolve())
        job = observed["job"]
        # The trials mount the image staged from the run's bundle.
        self.assertEqual((job["harness"], job["dataset"], job["model"]),
                         ("metacodes/" + slug, "datasets/wb-bench-code-v1.0/tasks", slug))
        self.assertEqual(job["task_selection"], {"mode": "name", "names": ["bug_fix-easy-alpha", "data_quality-hard-beta"]})
        self.assertEqual(job["jobs_dir"], str(job_root / "workbuddy"))
        self.assertEqual(job["orchestrator_override"], {"n_concurrent_trials": 2})
        self.assertEqual(run["features"], ["verification_final_gate", "requirement_ledger", "test_integrity",
                                           "delivery_cadence", "stall_gate"])
        self.assertEqual(job["harness_params_override"], {
            "METACODES_REASONING_EFFORT": "max", "METACODES_VERIFICATION_FINAL_GATE": True,
            "METACODES_REQUIREMENT_LEDGER": True, "METACODES_TEST_INTEGRITY": True,
            "METACODES_DELIVERY_CADENCE": True, "METACODES_STALL_GATE": True})
        self.assertNotIn("llm_judge_override", job)
        self.assertIsNone(observed["judge"])
        self.assertEqual(observed["model"]["model"]["name"], "session-model")
        self.assertEqual(observed["base_url"], f"http://127.0.0.1:{upstream.server_port}/v1/messages")
        self.assertTrue(observed["key_matches"])
        self.assertEqual((observed["judge_key"], observed["metask_key"]), (None, False))
        self.assertEqual((observed["shard_concurrency"], observed["platform"]), ("2", "linux/amd64"))
        # Transient configs are removed; the checkout stays clean.
        self.assertFalse((repo / "configs/jobs" / (slug + ".yaml")).exists())
        self.assertFalse((repo / "configs/models" / (slug + ".yaml")).exists())
        view = self.client.request("api/job?name=" + run["name"])
        self.assertEqual((view["suite"], view["category_name"], view["running"]), ("workbuddy-code", "办公 Agent", False))
        self.assertEqual(view["summary"]["counts"]["pass"], 1)
        self.assertEqual(view["summary"]["counts"]["fail"], 1)
        self.assertEqual(view["dataset"], "workbuddy/wb-bench-code-v1.0")
        trial = self.client.request(f"api/trial?job={run['name']}&trial=bug_fix-easy-alpha__wb1")
        self.assertEqual(trial["row"]["status"], "pass")
        public = json.dumps(catalog) + "".join(p.read_text() for p in self.manager.records.iterdir())
        self.assertNotIn("session-access", public)

    def test_every_harness_runs_a_workbuddy_suite_with_its_own_workbuddy_agent(self):
        state, upstream, _ = session_fixture(self.root)
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        repo = workbuddy_checkout(self.root)
        cfg = json.loads(self.manager.config_path.read_text())
        cfg.update(auth_mode="metask", account_state_dir=str(state), workbuddy_checkout=str(repo))
        atomic_json(self.manager.config_path, cfg)
        request = {"suite": "workbuddy-code", "model": "metask/session-model", "tasks": ["bug_fix-easy-alpha"],
                   "attempts": 1, "concurrency": 1}
        gateway = f"http://127.0.0.1:{upstream.server_port}"
        expected = {
            "claude-code": ({"params": {"CLAUDE_CODE_VERSION": "2.1.333", "CLAUDE_CODE_MAX_TURNS": 256},
                             "settings_file": "configs/harnesses/claude-code/presets/settings/{slug}.json",
                             "env": {**cmd.CLAUDE_CODE_ENV, "CLAUDE_CODE_EFFORT_LEVEL": "max"}},
                            ["anthropic"], gateway + "/v1/messages"),
            "codex": ({"params": {"CODEX_VERSION": "2.1.333", "reasoning_effort": "max"}},
                      ["openai"], gateway + "/v1"),
            "pi": ({"params": {"PI_VERSION": "2.1.333", "PI_THINKING": "max"}}, ["openai"], gateway + "/v1"),
        }
        self.assertEqual(set(wb.WORKBUDDY_HARNESSES), set(cmd.HARNESSES))
        self.assertEqual(set(expected), set(cmd.HARNESSES))
        host = {"METASK_SITE_URL": gateway, "FAKE_EXPECT_ACCOUNT_KEY": "session-access",
                "CODEX_AUTH_JSON_PATH": "/host/auth.json", "ANTHROPIC_API_KEY": "host-key"}
        for name in cmd.HARNESSES:
            version_file, protocols, base_url = expected[name]
            with self.subTest(harness=name), patch.dict(os.environ, host):
                run = self.manager.launch(request, harness={"name": name, "version": "2.1.333"})
                final = wait_run(self.manager, run["name"])
                self.assertEqual(final["status"], "finished", final)
                self.assertEqual(final["harness"], {"name": name, "version": "2.1.333"})
                self.assertNotIn("metacodes", final)
                job_root = self.manager.jobs_dir / run["name"]
                observed = json.loads((job_root / "observed.json").read_text())
                slug = "metacodes-" + run["name"]
                job = observed["job"]
                self.assertEqual((job["harness"], job["model"]), (name + "/" + slug, slug))
                self.assertNotIn("harness_params_override", job)
                version_file = json.loads(json.dumps(version_file).replace("{slug}", slug))
                self.assertEqual(json.loads(observed["harness_version"]),
                                 {"harness": {**version_file, "mount": {"image_prefix": "wbh/"}}})
                if name == "claude-code":
                    self.assertEqual(observed["claude_settings"]["permissions"]["deny"], ["WebSearch", "AskUserQuestion"])
                    self.assertEqual((job["context_window"], job["context_compact_pct"]), (200000, 92))
                    self.assertFalse((repo / version_file["settings_file"]).exists())
                self.assertEqual((observed["model"]["model"]["protocols"], observed["base_url"]), (protocols, base_url))
                self.assertTrue(observed["key_matches"])
                self.assertEqual(observed["host_credentials"], [])
                self.assertEqual(json.loads((job_root / "config.json").read_text())["agents"][0]["name"], name)
                self.assertFalse((repo / wb.harness_versions(name) / (slug + ".yaml")).exists())
                self.assertFalse((repo / "configs/jobs" / (slug + ".yaml")).exists())
                self.assertEqual(self.client.request("api/job?name=" + run["name"])["summary"]["counts"]["pass"], 1)

    def test_an_unregistered_workbuddy_harness_is_refused_before_side_effects(self):
        for name in ("unknown-harness", "opencode"):
            with self.subTest(harness=name), patch.dict(cmd.HARNESSES, {"opencode": {"protocol": "openai_chat"}}):
                spec = {"harness": {"name": name, "version": "1.0.0"}}
                self.assertEqual(set(cmd.HARNESSES) - set(wb.WORKBUDDY_HARNESSES), {"opencode"})
                for entry in (wb.harness_settings, wb.harness_version_file, wb.job_documents):
                    with self.subTest(entry=entry.__name__), self.assertRaisesRegex(ValueError, name):
                        entry(spec)
                with patch.object(wb, "refresh_overlay") as refresh:
                    with self.assertRaisesRegex(ValueError, name):
                        wb.launch(spec, {})
                    refresh.assert_not_called()

    def test_workbuddy_model_protocol_follows_the_command_registry(self):
        spec = {"harness": {"name": "pi", "version": "1.0.0"}, "model": "metask/m", "name": "run",
                "concurrency": 1, "attempts": 1, "jobs_dir": "/jobs", "tasks": ["t"],
                "workbuddy": {"subset": "code"}}
        for protocol, expected, url_env in (("openai_responses", "openai", wb.JUDGE_BASE_URL_ENV),
                                             ("anthropic_messages", "anthropic", wb.BASE_URL_ENV)):
            with self.subTest(protocol=protocol), patch.dict(cmd.HARNESSES["pi"], protocol=protocol):
                model, _ = wb.job_documents(spec)
                self.assertEqual(model["model"]["protocols"], [expected])
                self.assertEqual(model["model"]["backend_url_env"], url_env)

    def test_a_harness_version_file_maps_the_runs_reasoning_effort(self):
        for name, effort, field, value in (("claude-code", None, "CLAUDE_CODE_EFFORT_LEVEL", "max"),
                                           ("claude-code", "minimal", "CLAUDE_CODE_EFFORT_LEVEL", "low"),
                                           ("claude-code", "high", "CLAUDE_CODE_EFFORT_LEVEL", "high"),
                                           ("pi", "none", "PI_THINKING", "off"),
                                           ("codex", "low", "reasoning_effort", "low")):
            with self.subTest(harness=name, effort=effort):
                document = wb.harness_version_file({"harness": {"name": name, "version": "1.0.0"}, "name": "run",
                                                    "model": "metask/m", "reasoning_effort": effort})
                section = document["harness"]["env" if name == "claude-code" else "params"]
                self.assertEqual(section[field], value)
        for name in ("codex", "pi"):
            document = wb.harness_version_file({"harness": {"name": name, "version": "1.0.0"}, "name": "run",
                                                "model": "metask/m"})
            self.assertNotIn("reasoning_effort", document["harness"]["params"])
            self.assertNotIn("PI_THINKING", document["harness"]["params"])

    def test_a_profiles_agent_settings_replace_the_account_effort_in_workbuddys_configs(self):
        claude = cmd.checked_harness({"name": "claude-code", "version": "2.1.333", "settings": {
            "max_turns": 64, "reasoning_effort": "high", "disallowed_tools": "WebSearch",
            "auto_compact_window": 150000, "auto_compact_pct": 80}}, with_defaults=True)
        spec = {"harness": claude, "name": "run", "model": "metask/m", "reasoning_effort": "low", "concurrency": 1,
                "attempts": 1, "jobs_dir": "/jobs", "tasks": ["t"], "workbuddy": {"subset": "code"}}
        document = wb.harness_version_file(spec)["harness"]
        self.assertEqual(document["params"]["CLAUDE_CODE_MAX_TURNS"], 64)
        self.assertEqual(document["env"]["CLAUDE_CODE_EFFORT_LEVEL"], "high")
        self.assertEqual(cmd.claude_code_settings_document(claude["settings"])["permissions"]["deny"], ["WebSearch"])
        model, job = wb.job_documents(spec)
        self.assertEqual((job["context_window"], job["context_compact_pct"], model["model"]["context_window"]),
                         (150000, 80, 150000))
        codex = cmd.checked_harness({"name": "codex", "version": "1.0.0", "settings": {
            "reasoning_summary": "concise", "web_search": "disabled"}}, with_defaults=True)
        params = wb.harness_version_file({**spec, "harness": codex})["harness"]["params"]
        self.assertEqual(params, {"CODEX_VERSION": "1.0.0", "reasoning_effort": "low", "reasoning_summary": "concise",
                                  "web_search": "disabled"})
        pi = cmd.checked_harness({"name": "pi", "version": "1.0.0", "settings": {"max_turns": 10}})
        self.assertEqual(wb.unsupported_settings(pi), ["max_turns"])

    def test_a_profile_without_its_own_effort_takes_the_accounts_on_both_paths(self):
        from bench.harbor.bench.worker import command
        for name, account, field, value in (("codex", "max", "reasoning_effort", "max"),
                                            ("pi", "none", "PI_THINKING", "off"),
                                            ("pi", "high", "PI_THINKING", "high")):
            harness = cmd.checked_harness({"name": name, "version": "1.0.0"}, with_defaults=True)
            self.assertEqual(harness["settings"], {})
            spec = {"harness": harness, "name": "run", "model": "metask/m", "reasoning_effort": account}
            with self.subTest(harness=name, account=account):
                params = wb.harness_version_file(spec)["harness"]["params"]
                self.assertEqual(params[field], value)
                argv = command({**spec, "harbor": "harbor", "dataset": "d", "key_env": "K", "attempts": 1,
                                "concurrency": 1, "jobs_dir": "/j", "tasks": ["t"]})
                self.assertEqual([a for a in argv if a.startswith("reasoning_effort=")], ["reasoning_effort=" + account])
            own = {**spec, "harness": {**harness, "settings": {"reasoning_effort": "low"}}}
            with self.subTest(harness=name, own="low"):
                self.assertEqual(wb.harness_version_file(own)["harness"]["params"][field], "low")
                argv = command({**own, "harbor": "harbor", "dataset": "d", "key_env": "K", "attempts": 1,
                                "concurrency": 1, "jobs_dir": "/j", "tasks": ["t"]})
                self.assertEqual([a for a in argv if a.startswith("reasoning_effort=")], ["reasoning_effort=low"])

    def test_a_judged_workbuddy_subset_runs_its_judge_on_the_account_route(self):
        state, upstream, _ = session_fixture(self.root)
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        repo = workbuddy_checkout(self.root, subset="web")
        cfg = json.loads(self.manager.config_path.read_text())
        cfg.update(auth_mode="metask", account_state_dir=str(state), workbuddy_checkout=str(repo),
                   judges={"workbuddy-web": {"model": "metask/judge-model"}},
                   bundle=str(workbuddy_bundle(self.root / "wb-bundle")))
        atomic_json(self.manager.config_path, cfg)
        with patch.dict(os.environ, {"METASK_SITE_URL": f"http://127.0.0.1:{upstream.server_port}",
                                     "FAKE_EXPECT_ACCOUNT_KEY": "session-access"}):
            by_id = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}
            self.assertTrue(by_id["workbuddy-web"]["ready"], by_id["workbuddy-web"]["reasons"])
            run = self.client.request("api/runs", {"suite": "workbuddy-web", "model": "metask/session-model",
                                                   "tasks": ["bug_fix-easy-alpha"], "attempts": 1, "concurrency": 16})
            final = wait_run(self.manager, run["name"])
        self.assertEqual(final["status"], "finished", final)
        observed = json.loads((self.manager.jobs_dir / run["name"] / "observed.json").read_text())
        slug = "metacodes-" + run["name"]
        self.assertEqual(observed["job"]["llm_judge_override"],
                         {"enabled": True, "mode": "in_container", "model": slug + "-judge"})
        judge = observed["judge"]["model"]
        self.assertEqual((judge["name"], judge["protocols"], judge["backend_key_env"]),
                         ("judge-model", ["openai"], observed["model"]["model"]["backend_key_env"]))
        self.assertEqual(observed["judge_base_url"], f"http://127.0.0.1:{upstream.server_port}/v1")
        self.assertEqual(observed["job"]["orchestrator_override"], {"n_concurrent_trials": 16})
        self.assertFalse((repo / "configs/models" / (slug + "-judge.yaml")).exists())

    def test_a_judged_workbuddy_run_reaches_the_ssh_node_with_its_judge_and_is_refused_without_one(self):
        from bench.harbor.bench import executors
        spec = {"runner": "workbuddy", "name": "bench-x", "suite": "workbuddy-web", "model": "metask/m",
                "tasks": ["t"], "attempts": 1, "concurrency": 16, "workbuddy_judge": "kimi-k3.1-pro",
                "executor": {"name": "relay-4090", "kind": "ssh", "host": "h", "user": "u"}}
        remote = executors.RemoteRun(spec).remote_spec()
        self.assertEqual(remote["workbuddy_judge"], "kimi-k3.1-pro")
        self.assertIsNone(remote["max_tokens"])
        self.assertIsNone(remote["harness"])
        claude = {"name": "claude-code", "version": "2.1.333"}
        self.assertEqual(executors.RemoteRun({**spec, "harness": claude}).remote_spec()["harness"], claude)
        capped = executors.RemoteRun({**spec, "max_tokens": 32000}).remote_spec()
        self.assertEqual(capped["max_tokens"], 32000)
        model, job = wb.job_documents({**capped, "jobs_dir": "/j", "workbuddy": {"subset": "web"}})
        self.assertEqual(model["model"]["params"]["max_output_tokens"], 32000)
        self.assertNotIn("verifier_user", job)
        judge = wb.model_document("judge", capped, "openai", wb.JUDGE_BASE_URL_ENV)
        self.assertEqual(judge["model"]["params"]["max_output_tokens"], 32768)
        repo = workbuddy_checkout(self.root, subset="web")
        unjudged = {**spec, "workbuddy_judge": None, "jobs_dir": str(self.root / "jobs"),
                    "workbuddy": {"checkout": str(repo), "subset": "web", "uv": "uv", "bash": "bash"}}
        with self.assertRaisesRegex(ValueError, "LLM judge"):
            wb.launch(unjudged, {"METASK_API_KEY": "k"})
        self.assertFalse((repo / "configs/jobs/metacodes-bench-x.yaml").exists())

    def test_a_run_mount_image_reference_fits_dockers_image_mount_directory_name(self):
        name = "bench-20261122-201744-334243" + "-x" * 40
        tag = wb.run_image_tag(name)
        self.assertNotEqual(tag, wb.run_image_tag(name + "y"))
        key = "0" * 64 + ",src=" + tag + ",dst=/opt/metacodes"
        self.assertLessEqual(len(key.encode().hex()), 255)

    def test_workbuddy_judge_model_defaults_and_rejects_other_settings(self):
        self.assertIsNone(wb.judge_model(suites.get("workbuddy-code"), {}))
        self.assertEqual(wb.judge_model(suites.get("workbuddy-office"), {}), wb.DEFAULT_JUDGE_MODEL)
        with self.assertRaises(ValueError):
            wb.judge_model(suites.get("workbuddy-web"), {"judges": {"workbuddy-web": {"model": "x y"}}})
        with self.assertRaises(ValueError):
            wb.judge_model(suites.get("workbuddy-web"), {"judges": {"workbuddy-web": {"key": "k"}}})

    def test_the_mount_image_is_staged_from_the_runs_bundle(self):
        """The build context holds the bundle's own executables; a bundle
        stage_artifacts refuses never reaches Docker."""
        import threading
        repo = workbuddy_checkout(self.root)
        bundle = workbuddy_bundle(self.root / "bundle")
        seen = self.root / "seen"
        docker = self.root / "docker"
        docker.write_text(f"#!/bin/sh\ncp -R \"$8\" {seen}\n")
        docker.chmod(0o755)
        self.assertTrue(wb.build_harness_image(repo, bundle, "t:x", threading.Event(), docker=str(docker)))
        self.assertEqual((seen / "artifacts/bin/metacodes").read_bytes(), (bundle / "bin/metacodes").read_bytes())
        self.assertEqual((seen / "artifacts/bin/tinykg").read_bytes(), (bundle / "vendor/tinykg/tinykg").read_bytes())
        self.assertEqual((seen / "Dockerfile").read_bytes(), (repo / wb.HARNESS_CONTEXT / "Dockerfile").read_bytes())
        arm = workbuddy_bundle(self.root / "arm", machine=183)
        with self.assertRaisesRegex(ValueError, "arm.*不能用于 WorkBuddy"):
            wb.build_harness_image(repo, arm, "t:x", threading.Event(), docker=str(self.root / "no-docker"))

    def test_workbuddy_readiness_reports_an_unpinned_checkout(self):
        repo = workbuddy_checkout(self.root, head="0" * 40)
        ctx = suites.Context({"workbuddy_checkout": str(repo)}, self.root)
        reasons = suites.readiness(suites.get("workbuddy-code"), ctx)
        self.assertTrue(any("固定提交" in r for r in reasons), reasons)
        ctx = suites.Context({"workbuddy_checkout": str(repo), "provider_config": "/x"}, self.root)
        self.assertTrue(any("Metask" in r for r in suites.readiness(suites.get("workbuddy-sec"), ctx)))

    def test_a_workbuddy_launch_reinstalls_an_outdated_overlay(self):
        repo = workbuddy_checkout(self.root)
        self.assertTrue(wb.overlay_current(repo))
        codex_agent = repo / "src/workbuddy_bench/agents/codex_agent.py"
        codex_agent.unlink()
        self.assertFalse(wb.overlay_current(repo))
        shutil.copy(wb.OVERLAY_SOURCE / codex_agent.relative_to(repo), codex_agent)
        (repo / wb.AGENT).write_text("# an older overlay\n")
        spec = {"name": "bench-x", "model": "metask/m", "tasks": ["t"], "attempts": 1, "concurrency": 1,
                "features": ["stall_gate"], "jobs_dir": str(self.root / "jobs"), "account_gateway": "http://g",
                "workbuddy": {"checkout": str(repo), "subset": "code", "uv": "uv", "bash": "bash"}}
        with self.assertRaisesRegex(ValueError, "自动重装失败.*install_overlay"):
            wb.launch(spec, {"METASK_API_KEY": "k"})
        self.assertFalse((repo / "configs/jobs/metacodes-bench-x.yaml").exists())

        def install(target):
            shutil.copy(wb.OVERLAY_SOURCE / wb.AGENT, target / wb.AGENT)
        with patch("bench.workbuddy.install_overlay.install", side_effect=install) as installer:
            wb.launch(spec, {"METASK_API_KEY": "k"})
            wb.launch({**spec, "name": "bench-y"}, {"METASK_API_KEY": "k"})
        installer.assert_called_once_with(repo)
        self.assertTrue(wb.overlay_current(repo))
        self.assertTrue((repo / "configs/jobs/metacodes-bench-x.yaml").exists())

    def test_overlay_refreshes_started_together_install_once(self):
        repo = workbuddy_checkout(self.root)
        (repo / wb.AGENT).write_text("# an older overlay\n")

        def install(target):
            time.sleep(.3)
            shutil.copy(wb.OVERLAY_SOURCE / wb.AGENT, target / wb.AGENT)
        with patch("bench.workbuddy.install_overlay.install", side_effect=install) as installer:
            threads = [threading.Thread(target=wb.refresh_overlay, args=(repo,)) for _ in range(2)]
            for thread in threads:
                thread.start()
            for thread in threads:
                thread.join()
        installer.assert_called_once_with(repo)
        self.assertTrue(wb.overlay_current(repo))

    def test_each_workbuddy_launch_gets_a_proxy_port_no_one_holds(self):
        repo = workbuddy_checkout(self.root)
        spec = {"name": "bench-x", "model": "metask/m", "tasks": ["t"], "attempts": 1, "concurrency": 1,
                "jobs_dir": str(self.root / "jobs"), "account_gateway": "http://g",
                "workbuddy": {"checkout": str(repo), "subset": "code", "uv": "uv", "bash": "bash"}}
        with socket.socket() as held:
            held.bind(("", 0))
            held.listen()
            first = int(wb.launch(spec, {"METASK_API_KEY": "k", "PROXY_PORT": str(held.getsockname()[1])})[2]["PROXY_PORT"])
            with socket.socket() as proxy:
                proxy.bind(("", first))
                proxy.listen()
                second = int(wb.launch({**spec, "name": "bench-y"}, {"METASK_API_KEY": "k"})[2]["PROXY_PORT"])
            self.assertNotIn(held.getsockname()[1], (first, second))
        self.assertNotEqual(first, second)
        with socket.socket() as proxy:
            proxy.bind(("", second))


if __name__ == "__main__":
    unittest.main()
