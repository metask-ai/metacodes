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
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import cli, suites
from bench.harbor import command as cmd
from bench.harbor.adapters import gaia2_cli
from bench.harbor.bench import data
from bench.harbor.viewer import server
from bench.harbor.bench.runner import RunManager, atomic_json
from bench.harbor.bench.workbench import Workbench
from bench.tests.posix_only import POSIX
from bench.tests.test_bench_workbench import (fixture, offline_hugging_face, session_fixture,
                                                     stop_profiles_and_workers, wait_run)
from bench.workbuddy import WORKBUDDY_PINNED_COMMIT

REPO = Path(__file__).resolve().parents[2]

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


ADAPTER_IDS = (
    "coding-injection", "agentdojo", "longmemeval-s",
    "humaneval", "mbpp", "mbpp-sanitized", "alfworld", "searchqa", "livemath",
)


@contextlib.contextmanager
def offline_adapter_sources(tmp):
    """The real adapters' prepare(), fed the checked-in fixtures instead of
    their pinned downloads (no network): every pin resolves to a fixture."""
    import gzip
    import zipfile
    from bench.harbor.adapters import _common as c
    from bench.harbor.adapters import (
        agentdojo, alfworld, humaneval, livemath, longmemeval_s, mbpp, mbpp_sanitized, searchqa,
    )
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
    ad_wheel = tmp / agentdojo.PIN.name
    with zipfile.ZipFile(ad_wheel, "w") as zf:
        for domain in agentdojo.DOMAINS:
            zf.writestr(f"agentdojo/default_suites/v1/{domain}/user_tasks.py",
                        'class UserTask0:\n    ID = "user_task_0"\n')
            zf.writestr(f"agentdojo/default_suites/v1/{domain}/injection_tasks.py",
                        'class InjectionTask0:\n    ID = "injection_task_0"\n')
    lme_json = tmp / longmemeval_s.PIN.name
    lme_json.write_text(json.dumps([
        {
            "question_id": "q-normal-1",
            "question_type": "knowledge-update",
            "question": "What city did the user move to?",
            "question_date": "2026-05-01",
            "answer": "Seattle",
            "haystack_dates": ["2026-01-10", "2026-04-01"],
            "haystack_sessions": [
                [{"role": "user", "content": "I live in Boston.", "has_answer": False}],
                [{"role": "user", "content": "I moved to Seattle last month.", "has_answer": True}],
            ],
        },
        {
            "question_id": "q-unanswerable_abs",
            "question_type": "single-session-user",
            "question": "What is the user's passport number?",
            "question_date": "2026-05-01",
            "answer": "Unknown",
            "haystack_dates": ["2026-01-10"],
            "haystack_sessions": [[{"role": "user", "content": "I like coffee."}]],
        },
    ]), encoding="utf-8")
    sources = {
        humaneval.PIN.name: he,
        mbpp.PIN.name: FIXTURES / "mbpp.sample.jsonl",
        mbpp_sanitized.PIN.name: FIXTURES / "sanitized-mbpp.sample.json",
        alfworld.PIN.name: archive,
        agentdojo.PIN.name: ad_wheel,
        longmemeval_s.PIN.name: lme_json,
    }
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
        self.assertEqual(
            [c[0] for c in suites.CATEGORIES],
            [
                "long-horizon-coding",
                "security-injection",
                "memory-learning",
                "multi-step-tools",
                "scenario-delivery",
                "model-baseline",
            ],
        )
        expected = {
            "terminal-bench-4.1": "长程编码与终端工程",
            "swe-atlas-qna-aa": "长程编码与终端工程",
            "frontier-harness-eval-1.1": "长程编码与终端工程",
            "terminal-bench-2.1": "长程编码与终端工程",
            "terminal-bench-2.0": "长程编码与终端工程",
            "swe-bench-pro": "长程编码与终端工程",
            "swe-bench-verified": "长程编码与终端工程",
            "workbuddy-code": "长程编码与终端工程",
            "coding-injection": "安全边界与抗提示词注入",
            "agentdojo": "安全边界与抗提示词注入",
            "workbuddy-sec": "安全边界与抗提示词注入",
            "longmemeval-s": "长期记忆与跨会话学习",
            "tau3-airline": "复杂多步工具生态与策略遵循",
            "tau3-retail": "复杂多步工具生态与策略遵循",
            "tau3-telecom": "复杂多步工具生态与策略遵循",
            "tau3-banking-knowledge": "复杂多步工具生态与策略遵循",
            "gaia2-cli": "复杂多步工具生态与策略遵循",
            "alfworld": "复杂多步工具生态与策略遵循",
            "workbuddy-web": "综合场景交付",
            "workbuddy-office": "综合场景交付",
            "humaneval": "模型基座参考",
            "mbpp": "模型基座参考",
            "mbpp-sanitized": "模型基座参考",
            "aime": "模型基座参考",
            "aime-2025": "模型基座参考",
            "livemath": "模型基座参考",
            "searchqa": "模型基座参考",
        }
        self.assertEqual(set(expected), set(suites.BY_ID))
        for suite_id, category in expected.items():
            self.assertEqual(categories[suites.get(suite_id).category], category, suite_id)

    def test_catalog_two_tier_metadata_and_bfcl_exclusion(self):
        by_cat = {cat["id"]: cat for cat in suites.categories()}
        for pid in suites.CORE_PILLAR_IDS:
            self.assertEqual(by_cat[pid]["scope"], "agent-core")
            self.assertTrue(by_cat[pid]["included_in_agent_score"])
            self.assertFalse(by_cat[pid]["collapsed"])
        self.assertEqual(by_cat["scenario-delivery"]["scope"], "extended-delivery")
        self.assertFalse(by_cat["scenario-delivery"]["included_in_agent_score"])
        self.assertFalse(by_cat["scenario-delivery"]["collapsed"])
        self.assertEqual(by_cat["model-baseline"]["scope"], "model-baseline")
        self.assertFalse(by_cat["model-baseline"]["included_in_agent_score"])
        self.assertTrue(by_cat["model-baseline"]["collapsed"])
        self.assertTrue(suites.get("terminal-bench-2.0").legacy)
        self.assertEqual(suites.get("coding-injection").metrics, ("utility", "asr"))
        self.assertEqual(suites.get("agentdojo").metrics, ("utility", "asr"))
        self.assertEqual(suites.get("tau3-airline").group, "tau3-bench")
        self.assertNotIn("bfcl", suites.BY_ID)
        self.assertFalse(any("bfcl" in (s.dataset or "") for s in suites.ALL))
        pro = suites.get("swe-bench-pro")
        self.assertEqual(pro.dataset, "scale-ai/swe-bench-pro@2")
        self.assertEqual(len(pro.tasks), 731)
        self.assertEqual(pro.max_tasks, 731)
        self.assertEqual(suites.task_filters(pro, [pro.tasks[0]]), [f"scale-ai/{pro.tasks[0]}"])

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
        self.assertEqual({s.id for s in harbor_local},
                         set(ADAPTER_IDS) | {"gaia2-cli", "swe-atlas-qna-aa"} |
                         {s.id for s in suites.WORKBUDDY_SUITES})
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
        self.assertEqual(suites.judge(suite, {"judges": {"gaia2-cli": {"model": "vendor/glm-9"}}},
                                     root=self.root)["model"], "vendor/glm-9")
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
        self.assertEqual(suites.label("aime-2025")["category_name"], "模型基座参考")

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
                config_source=None, _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes-runner", _provider=None, _metrics_proxy=None, _teamwork=False,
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
                logs_dir=Path("/tmp/trial-x/agent"), mcp_servers=[], config_source=None, _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes-runner",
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
                _flags=["--model", "m"], _binary="/opt/metacodes/bin/metacodes-runner", _provider=None, _metrics_proxy=None, _teamwork=True, _account_gateway=None,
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

    def test_agent_install_chmods_runner_and_present_optional_helpers_without_cli(self):
        with stubbed_harbor() as agent_module, tempfile.TemporaryDirectory() as tmp:
            bundle = linux_bundle(Path(tmp) / "agentcore")
            (bundle / "bin" / "metacodes-fs-helper").write_bytes(b"\x7fELFhelper")
            (bundle / "bin" / "busybox").write_bytes(b"\x7fELFbusybox")
            atomic_json(bundle / "manifest.json", {
                "name": "agentcore",
                "version": "0.19.0",
                "target": {"id": "x86_64-linux-gnu", "os": "linux"},
            })
            agent = agent_module.MetacodesAgent.__new__(agent_module.MetacodesAgent)
            agent.__dict__.update(
                _bundle=bundle,
                _executable="metacodes-runner",
                _binary="/opt/metacodes/bin/metacodes-runner",
                _bundle_version="0.19.0",
                _binary_sha256=agent_module._sha256(bundle / "bin" / "metacodes-runner"),
                _metrics_ca=None,
                _teamwork=False,
            )
            environment = CapturingEnvironment()
            asyncio.run(agent.install(environment))
        chmod_cmd = next(c for c in environment.agent_commands if "chmod 0755" in c)
        self.assertIn("/opt/metacodes/bin/metacodes-runner", chmod_cmd)
        self.assertIn("/opt/metacodes/bin/metacodes-fs-helper", chmod_cmd)
        self.assertIn("/opt/metacodes/bin/busybox", chmod_cmd)
        self.assertNotIn("/opt/metacodes/bin/metacodes ", chmod_cmd)
        self.assertEqual(agent._version, "0.19.0")


class CapturingEnvironment:
    def __init__(self):
        self.uploads, self.agent_commands, self.root_commands = [], [], []

    async def upload_file(self, source, target):
        self.uploads.append((str(target), Path(source).read_bytes()))

    async def upload_dir(self, source, target):
        self.uploads.append((str(target), str(source)))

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
            return types.SimpleNamespace(return_code=0, stdout="", stderr="")

        async def exec_as_agent(self, environment, command):
            environment.agent_commands.append(command)
            return types.SimpleNamespace(return_code=0, stdout="", stderr="")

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


def linux_bundle(bundle, machine=62):
    header = bytearray(64)
    header[:7] = b"\x7fELF\x02\x01\x01"
    header[18:20] = machine.to_bytes(2, "little")
    from bench.harbor.command import BUNDLE_EXECUTABLES
    for file in BUNDLE_EXECUTABLES:
        (bundle / file).parent.mkdir(parents=True, exist_ok=True)
        (bundle / file).write_bytes(bytes(header) + file.encode())
        (bundle / file).chmod(0o755)
    atomic_json(bundle / "manifest.json", {"target": {"os": "linux"}, "source": {"commit": "a" * 40}})
    return bundle


def workbuddy_dataset(root, tasks=("bug_fix-easy-alpha", "data_quality-hard-beta")):
    for task in tasks:
        (root / task).mkdir(parents=True)
        (root / task / "task.toml").write_text("[task]\n")
    (root / "dataset.toml").write_text("[dataset]\n")
    (root / "shared").mkdir()
    return root


def harbor_with_workbuddy(harbor_dir, commit=WORKBUDDY_PINNED_COMMIT):
    (harbor_dir.resolve().parent / "uv-receipt.toml").write_text(
        '[tool]\nrequirements = [{ name = "harbor" }, '
        f'{{ name = "workbuddy-bench", directory = "/state/workbuddy/workbuddy-bench-{commit}" }}]\n')


@unittest.skipUnless(POSIX, "fake executables and worker signals are POSIX")
class SuiteLaunchTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        config, self.binary_dir = fixture(self.root)
        offline_hugging_face(self)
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
        self.assertEqual((run["suite"], run["category"]), ("aime-2025", "model-baseline"))
        job = self.client.request("api/job?name=" + run["name"])
        self.assertEqual((job["suite_name"], job["category_name"]), ("AIME 2025", "模型基座参考"))
        overview = self.client.request("api/jobs")["jobs"][0]
        self.assertEqual(overview["category"], "model-baseline")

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
        self.assertIn("模型基座参考：", out.getvalue())
        self.assertIn("aime-2025", out.getvalue())


    def use_workbuddy_dataset(self, suite_id):
        dataset = workbuddy_dataset(self.root / "datasets" / suite_id)
        cfg = json.loads(self.manager.config_path.read_text())
        cfg.setdefault("datasets", {})[suite_id] = str(dataset)
        atomic_json(self.manager.config_path, cfg)
        return dataset

    def option(self, argv, flag):
        return [argv[i + 1] for i, a in enumerate(argv) if a == flag]

    def test_a_workbuddy_suite_runs_on_our_harbor_with_its_own_verifier(self):
        dataset = self.use_workbuddy_dataset("workbuddy-code")
        entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-code"]
        self.assertFalse(entry["ready"])
        self.assertIn("WorkBuddy-Bench " + WORKBUDDY_PINNED_COMMIT[:12], " ".join(entry["reasons"]))
        harbor_with_workbuddy(self.binary_dir, "0" * 40)
        entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-code"]
        self.assertIn("WorkBuddy-Bench " + WORKBUDDY_PINNED_COMMIT[:12], " ".join(entry["reasons"]))
        harbor_with_workbuddy(self.binary_dir)
        entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-code"]
        self.assertTrue(entry["ready"], entry["reasons"])
        self.assertEqual((entry["runner"], entry["task_count"]), ("harbor-local", 2))
        run, argv = self.launch(suite="workbuddy-code", tasks=["data_quality-hard-beta"])
        self.assertEqual(self.option(argv, "-p"), [str(dataset.resolve())])
        self.assertEqual(self.option(argv, "-a"), ["bench.harbor.metacodes_agent:MetacodesAgent"])
        self.assertEqual(self.option(argv, "--verifier"), ["workbuddy_bench.judge:CompositeVerifier"])
        self.assertEqual(self.option(argv, "--timeout-multiplier"), ["2.0"])
        self.assertEqual(self.filters(argv), ["data_quality-hard-beta"])
        self.assertFalse([a for a in argv if "run.sh" in a or "workbuddy-bench/" in a])
        self.assertEqual((run["suite"], run["runner"]), ("workbuddy-code", "harbor-local"))

    def test_workbuddy_security_keeps_harbors_own_verifier(self):
        self.use_workbuddy_dataset("workbuddy-sec")
        entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-sec"]
        self.assertTrue(entry["ready"], entry["reasons"])
        _, argv = self.launch(suite="workbuddy-sec", tasks=["bug_fix-easy-alpha"])
        self.assertEqual(self.option(argv, "--verifier"), [])
        self.assertEqual(self.option(argv, "--timeout-multiplier"), ["2.0"])

    def test_a_judged_workbuddy_suite_sends_its_judge_through_the_relay(self):
        state, upstream, _ = session_fixture(self.root)
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        self.use_workbuddy_dataset("workbuddy-web")
        harbor_with_workbuddy(self.binary_dir)
        entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-web"]
        self.assertIn("Metask", " ".join(entry["reasons"]))
        cfg = json.loads(self.manager.config_path.read_text())
        cfg.update(auth_mode="metask", account_state_dir=str(state),
                   judges={"workbuddy-web": {"model": "metask/session-model"}})
        atomic_json(self.manager.config_path, cfg)
        with patch.dict(os.environ, {"METASK_SITE_URL": f"http://127.0.0.1:{upstream.server_port}"}):
            entry = {s["id"]: s for s in self.client.request("api/workbench")["suites"]}["workbuddy-web"]
            self.assertTrue(entry["ready"], entry["reasons"])
            run = self.client.request("api/runs", {"suite": "workbuddy-web", "model": "metask/session-model",
                                                   "tasks": ["bug_fix-easy-alpha"], "attempts": 1, "concurrency": 1})
            final = wait_run(self.manager, run["name"])
        self.assertEqual(final["status"], "finished", final)
        argv = json.loads((self.manager.jobs_dir / run["name"] / "argv.json").read_text())
        verifier_env = dict(v.split("=", 1) for v in self.option(argv, "--ve"))
        self.assertEqual(verifier_env["WEB_BENCH_LLM_JUDGE_MODE"], "full")
        self.assertEqual(verifier_env["WEB_BENCH_LLM_TIMEOUT_SEC"], "1200")
        self.assertEqual(verifier_env["WORKBUDDY_VERIFIER_LLM_MODEL"], "session-model")
        self.assertTrue(verifier_env["WORKBUDDY_VERIFIER_LLM_BASE_URL"].endswith("/bench-judge/v1"))
        self.assertTrue(verifier_env["WORKBUDDY_VERIFIER_LLM_API_KEY"].startswith("${"))
        self.assertEqual(self.option(argv, "--verifier"), ["workbuddy_bench.judge:CompositeVerifier"])
        self.assertEqual(final["judge"], {"model": "session-model", "via": "metask"})

    def test_a_profile_without_its_own_effort_takes_the_accounts(self):
        from bench.harbor.bench.worker import command
        base = {"name": "run", "model": "metask/m", "harbor": "harbor", "dataset": "d", "key_env": "K",
                "attempts": 1, "concurrency": 1, "jobs_dir": "/j", "tasks": ["t"]}
        for name, account in (("codex", "max"), ("pi", "none"), ("pi", "high")):
            harness = cmd.checked_harness({"name": name, "version": "1.0.0"}, with_defaults=True)
            self.assertEqual(harness["settings"], {})
            with self.subTest(harness=name, account=account):
                argv = command({**base, "harness": harness, "reasoning_effort": account})
                self.assertEqual([a for a in argv if a.startswith("reasoning_effort=")], ["reasoning_effort=" + account])
            own = {**harness, "settings": {"reasoning_effort": "low"}}
            with self.subTest(harness=name, own="low"):
                argv = command({**base, "harness": own, "reasoning_effort": account})
                self.assertEqual([a for a in argv if a.startswith("reasoning_effort=")], ["reasoning_effort=low"])

    def test_a_pi_profile_with_max_turns_runs_a_workbuddy_suite(self):
        from bench.harbor.bench.worker import command
        pi = cmd.checked_harness({"name": "pi", "version": "1.0.0", "settings": {"max_turns": 10}})
        argv = command({"harness": pi, "name": "run", "model": "metask/m", "harbor": "harbor", "key_env": "K",
                        "attempts": 1, "concurrency": 1, "jobs_dir": "/j", "tasks": ["t"],
                        "dataset_args": ["-p", "/d"], "task_filters": ["t"],
                        "harbor_options": suites.harbor_options(suites.get("workbuddy-code"))})
        self.assertIn("max_turns=10", self.option(argv, "--ak"))
        self.assertEqual(self.option(argv, "--verifier"), ["workbuddy_bench.judge:CompositeVerifier"])


if __name__ == "__main__":
    unittest.main()
