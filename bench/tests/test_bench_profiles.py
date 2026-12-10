"""Profiles, per-request context composition, trial timing and the database page.

A profile freezes a metacodes bundle and runs several datasets through the real
HTTP -> RunManager -> worker -> fake Harbor path of test_bench_workbench; the
store and the page API are read back over HTTP. No provider or Docker calls.
"""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

from bench.harbor import cli, live_concurrency, profiling, suites
from bench.harbor import command as cmd
from bench.harbor.store.backend import Store
from bench.harbor.store import config as store_config
from bench.harbor.store import ingest
from bench.harbor.bench import builds, data, executors, profiles
from bench.harbor.viewer import server
from bench.harbor.bench.runner import ACTIVE, ExecutorUnreachable, RunManager, atomic_json
from bench.harbor.bench.setup import LoginManager
from bench.harbor.bench import workbench as workbench_module
from bench.harbor.bench.workbench import Workbench
from bench.tests.posix_only import POSIX
from bench.tests.test_bench_setup import release_fixture
from bench.tests.test_bench_workbench import fixture, offline_hugging_face, stop_profiles_and_workers, wait_run


def _write(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value if isinstance(value, str) else "\n".join(json.dumps(v) for v in value) + "\n"
                    if isinstance(value, list) else json.dumps(value), encoding="utf-8")


class HarnessSettingsTest(unittest.TestCase):
    def test_every_harness_defines_valid_settings(self):
        for name, entry in cmd.HARNESSES.items():
            with self.subTest(harness=name, setting='settings'):
                self.assertIn('settings', entry)
                self.assertIsInstance(entry['settings'], dict)
            for key, spec in entry.get('settings', {}).items():
                with self.subTest(harness=name, setting=key):
                    self.assertIsInstance(spec, dict)
                    self.assertIsInstance(spec['label'], str)
                    self.assertIn(spec['kind'], ('integer', 'choice', 'tools'))
                    if 'optional' in spec:
                        self.assertIsInstance(spec['optional'], bool)
                    if spec['kind'] == 'integer':
                        self.assertIs(type(spec['min']), int)
                        self.assertIs(type(spec['max']), int)
                        self.assertLessEqual(spec['min'], spec['max'])
                    if spec['kind'] == 'choice':
                        self.assertIsInstance(spec['choices'], (tuple, list))
                        self.assertTrue(spec['choices'])
                        self.assertTrue(all(isinstance(choice, str) for choice in spec['choices']))
                        self.assertEqual(len(spec['choices']), len(set(spec['choices'])))
                    if 'default' in spec:
                        self.assertEqual(cmd.checked_setting(entry['label'], spec, spec['default']), spec['default'])


class CompositionTest(unittest.TestCase):
    def test_anthropic_messages_split_by_part(self):
        body = json.dumps({"system": "S" * 100, "tools": [{"name": "Bash", "input_schema": {}}],
                           "messages": [{"role": "user", "content": "task text"},
                                        {"role": "assistant", "content": [{"type": "tool_use", "id": "1", "name": "Bash", "input": {}}]},
                                        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "1", "content": "R" * 50}]}]}).encode()
        shape = profiling.request_composition(body)
        self.assertEqual(shape["system"], 100)
        self.assertEqual(shape["user"], len("task text"))
        self.assertGreater(shape["tools"], 0)
        self.assertGreater(shape["assistant"], 0)
        self.assertGreater(shape["tool_results"], 50)
        self.assertEqual((shape["messages"], shape["tool_count"]), (3, 1))
        # Sizes only: no request text survives in the record.
        self.assertNotIn("task text", json.dumps(shape))

    def test_openai_chat_and_responses(self):
        chat = profiling.request_composition(json.dumps({"messages": [
            {"role": "system", "content": "sys"}, {"role": "user", "content": "hello"},
            {"role": "assistant", "content": None, "tool_calls": [{"id": "a"}]}, {"role": "tool", "content": "out"}]}).encode())
        self.assertEqual((chat["system"], chat["user"], chat["tool_results"]), (3, 5, 3))
        self.assertGreater(chat["assistant"], 0)
        responses = profiling.request_composition(json.dumps({"instructions": "abcd", "input": [
            {"type": "message", "role": "user", "content": "hi"}, {"type": "function_call", "name": "x", "arguments": "{}"},
            {"type": "function_call_output", "call_id": "c", "output": "12345"}]}).encode())
        self.assertEqual((responses["system"], responses["user"], responses["tool_results"]), (4, 2, 5))
        self.assertIsNone(profiling.request_composition(b"not json"))
        self.assertIsNone(profiling.request_composition(b"{}"))

    def test_input_tokens_are_apportioned_by_byte_share(self):
        tokens = data.composition_tokens({"system": 300, "tools": 100, "user": 0, "assistant": 0, "tool_results": 0}, 1000)
        self.assertEqual((tokens["system"], tokens["tools"], tokens["user"]), (750, 250, 0))
        self.assertIsNone(data.composition_tokens({"system": 0}, 1000))
        self.assertIsNone(data.composition_tokens({"system": 10}, None))


class TaskGroupTest(unittest.TestCase):
    def test_mean_reward_averages_valid_attempts_only(self):
        rows = [{"trial": "t1", "status": "partial", "reward": 0.5, "attempt_number": 1},
                {"trial": "t2", "status": "pass", "reward": 1.0, "attempt_number": 2},
                {"trial": "t3", "status": "invalid", "reward": 0.0, "attempt_number": 3}]
        group = workbench_module.task_group("fix-git", rows, {"suite": "s"}, "job")
        self.assertEqual(group["mean_reward"], 0.75)
        unscored = workbench_module.task_group("fix-git", [{**rows[0], "reward": None}], {"suite": "s"}, "job")
        self.assertIsNone(unscored["mean_reward"])


class TrialTimingTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        job = Path(self.tmp.name) / "job"
        self.trial = job / "fix-git__abc"
        _write(self.trial / "config.json", {})
        _write(self.trial / "result.json", {
            "task_name": "terminal-bench/fix-git", "started_at": "2026-11-16T08:00:00Z", "finished_at": "2026-11-16T08:02:00Z",
            "agent_execution": {"started_at": "2026-11-16T08:00:10Z", "finished_at": "2026-11-16T08:01:50Z"},
            "verifier_result": {"rewards": {"reward": 1.0}}})
        _write(self.trial / "agent" / "metacodes-output.jsonl", [
            {"type": "tool_start", "id": "c1", "name": "Bash"},
            {"type": "tool_result", "id": "c1", "name": "Bash", "is_error": False, "elapsed_ms": 4000},
            {"type": "tool_start", "id": "c2", "name": "Read"},
            {"type": "tool_result", "id": "c2", "name": "Read", "is_error": True, "elapsed_ms": 1000},
            {"type": "result", "stop_reason": "end_turn", "turns": 2, "tool_calls": 2, "text": "ok"}])
        _write(self.trial / "agent" / "trajectory.json", {"steps": [{"step_id": 1, "source": "agent", "message": "",
            "tool_calls": [{"tool_call_id": "c1", "function_name": "Bash", "arguments": {"command": "ls"}}],
            "observation": {"results": [{"source_call_id": "c1", "content": "x"}]}}]})
        composition = {"system": 600, "tools": 400, "user": 0, "assistant": 0, "tool_results": 0, "messages": 1, "tool_count": 3}
        _write(job / ".bench-metrics" / "fix-git__abc.jsonl", [
            {"request": 2, "started_at": "2026-11-16T08:00:12+00:00", "complete": True, "http_status": 200, "duration_ms": 20000,
             "ttft_ms": 900, "generation_ms": 1000, "input_tokens": 2000, "output_tokens": 50, "cache_tokens": 0,
             "composition": composition},
            {"request": 3, "started_at": "2026-11-16T08:00:40+00:00", "complete": True, "http_status": 200, "duration_ms": 30000,
             "ttft_ms": 1100, "generation_ms": 2000, "input_tokens": 3000, "output_tokens": 80, "cache_tokens": 1800}])

    def test_row_and_detail_carry_composition_requests_and_time_split(self):
        row = data.trial_row(self.trial)
        self.assertEqual(row["initial_input_tokens"], 2000)
        self.assertEqual(row["initial_composition"]["system"], 1200)
        self.assertEqual(row["initial_composition"]["tools"], 800)
        detail = data.trial_detail(self.trial)
        self.assertEqual([r["seq"] for r in detail["requests"]], [1, 2])
        self.assertEqual(detail["requests"][1]["offset_s"], 28)
        self.assertIsNone(detail["requests"][1]["composition"])
        self.assertEqual(detail["requests"][0]["tool_count"], 3)
        split = detail["time_split"]
        self.assertEqual((split["agent_s"], split["model_s"], split["tool_s"], split["other_s"]), (100, 50, 5, 45))
        timing = {t["name"]: t for t in detail["tool_timing"]}
        self.assertEqual((timing["Bash"]["total_ms"], timing["Read"]["errors"]), (4000, 1))
        self.assertEqual(detail["steps"][0]["tool_calls"][0]["elapsed_ms"], 4000)
        summary = data.summarize([row, data.trial_row(self.trial)])
        self.assertEqual(summary["initial_composition_trials"], 2)
        self.assertEqual(summary["initial_composition_mean"]["system"], 1200)
        merged = data.merge_summaries([summary, data.summarize([])])
        self.assertEqual(merged["initial_composition_mean"]["tools"], 800)


class LoginStatusTest(unittest.TestCase):
    def test_device_code_from_an_earlier_service_is_not_shown(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "workbench.json"
            atomic_json(config, {})
            (Path(tmp) / "login.log").write_text("METASK_VERIFICATION_URI=https://example.invalid/device\nMETASK_USER_CODE=ABCD-1234\n")
            status = LoginManager(config).status()
            self.assertIsNone(status["verification_uri"])
            self.assertIsNone(status["user_code"])
            self.assertFalse(status["running"])

    def fake_metacodes(self, root, body):
        binary = root / "metacodes"
        binary.write_text(f"#!{sys.executable}\n" + body)
        binary.chmod(0o755)
        return binary

    @unittest.skipUnless(POSIX, 'fake executable is POSIX')
    def test_a_metacodes_before_0_16_is_refused_before_login_runs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            marker = root / "ran"
            binary = self.fake_metacodes(root, f"open({str(marker)!r}, 'w').close()\n")
            config = root / "workbench.json"
            for version in ("0.15.0", "0.15.3-dev"):
                atomic_json(config, {"metacodes": {"binary": str(binary), "version": version}})
                with self.assertRaisesRegex(ValueError, f"{version}.*0\\.16\\.0"):
                    LoginManager(config).start(dict(os.environ))
                self.assertFalse(marker.exists())

    @unittest.skipUnless(POSIX, 'fake executable is POSIX')
    def test_a_failed_login_reports_its_exit_code_and_the_end_of_its_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            lines = [f"line {n}" for n in range(40)] + ["error: unknown login/logout argument '--reauth'"]
            binary = self.fake_metacodes(root, f"import sys\nprint({chr(10).join(lines)!r}, file=sys.stderr)\nsys.exit(2)\n")
            config = root / "workbench.json"
            atomic_json(config, {"metacodes": {"binary": str(binary), "version": "0.18.0"}})
            manager = LoginManager(config)
            manager.start(dict(os.environ))
            manager.process.wait(timeout=30)
            status = manager.status()
            self.assertEqual(status["exit_code"], 2)
            self.assertFalse(status["signed_in"])
            self.assertEqual(status["log_tail"].splitlines(), lines[-20:])


HARNESS = {'name': 'claude-code', 'version': '2.1.187'}
CLAUDE_DEFAULTS = {'auto_compact_pct': 92, 'auto_compact_window': 200000, 'disallowed_tools': 'WebSearch,AskUserQuestion',
                   'max_turns': 256, 'reasoning_effort': 'max'}


@unittest.skipUnless(POSIX, 'fake executable and worker signal test are POSIX')
class ProfileTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.config, binary_dir = fixture(self.root)
        offline_hugging_face(self)
        self.env = patch.dict(os.environ, {'PATH': str(binary_dir) + os.pathsep + os.environ.get('PATH', ''),
                                          'TOKENJOY_API_KEY': 'private-test-value'})
        self.env.start()
        self.addCleanup(self.env.stop)
        self.manager = RunManager(self.root / 'jobs', self.config)
        self.workbench = Workbench(data.Library([self.manager.jobs_dir]), self.manager)
        self.http = server.make_server(self.workbench, '127.0.0.1', 0)
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.addCleanup(self.http.server_close)
        self.addCleanup(self.http.shutdown)
        self.addCleanup(stop_profiles_and_workers, self.manager)
        self.client = cli.Client(f'http://127.0.0.1:{self.http.server_address[1]}/')

    def watch_changes(self):
        self.workbench.watch_changes()
        caches = self.workbench.library.caches.values()
        deadline = time.monotonic() + 10
        while not all(cache.live for cache in caches) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertTrue(all(cache.live for cache in caches))

    def request(self, **override):
        return {'model': 'tokenjoy/test-model', 'attempts': 1, 'name': '回归',
                'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']},
                          {'suite': 'terminal-bench-2.0', 'tasks': ['fix-git']}], **override}

    def wait_profile(self, profile, statuses=('finished', 'cancelled'), timeout=30):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.manager.profiles.advance()
            record = self.manager.profiles.get(profile)
            if record['status'] in statuses:
                return record
            time.sleep(.1)
        raise AssertionError('profile did not reach ' + str(statuses) + ': ' + json.dumps(record))

    def test_profile_freezes_the_bundle_and_runs_each_dataset_in_order(self):
        created = self.client.request('api/profiles/run', self.request())
        self.assertNotIn('request', json.dumps(created['items']))
        frozen = Path(created['metacodes']['bundle'])
        original = self.root / 'bundle'
        self.assertNotEqual(frozen, original)
        self.assertEqual(frozen.parent, self.root / 'bundles' / 'frozen')
        self.assertEqual(profiles.frozen_digest(frozen), created['metacodes']['digest'])
        # Frozen files are read-only, and rebuilding the configured bundle
        # in place does not reach the profile.
        self.assertFalse(os.access(frozen / 'bin' / 'metacodes-runner', os.W_OK))
        built = (original / 'bin' / 'metacodes-runner').read_bytes()
        (original / 'bin' / 'metacodes-runner').write_bytes(b'rebuilt')
        record = self.wait_profile(created['id'])
        self.assertEqual(record['status'], 'finished')
        self.assertEqual([i['status'] for i in record['items']], ['finished', 'finished'])
        runs = {r['name']: r for r in self.manager.runs()}
        first, second = (runs[i['run']] for i in record['items'])
        self.assertLess(first['created_at'], second['created_at'])
        for item in record['items']:
            run = runs[item['run']]
            self.assertEqual(run['profile'], created['id'])
            self.assertEqual(run['metacodes']['digest'], created['metacodes']['digest'])
            spec = json.loads((self.manager.records / (run['name'] + '.spec')).read_text())
            self.assertEqual(spec['bundle'], str(frozen))
            self.assertEqual(json.loads((self.manager.jobs_dir / run['name'] / 'argv.json').read_text())
                             .count('bundle=' + str(frozen)), 1)
        # The page: profile view with per-task groups, scoped dashboard.
        view = self.client.request('api/profile?id=' + created['id'])
        self.assertEqual(view['summary']['trials'], 2)
        self.assertIsNone(view['progress'])
        self.assertEqual([(t['suite'], t['task'], t['first_status']) for t in view['tasks']],
                         [('terminal-bench-2.0', 'fix-git', 'pass'), ('terminal-bench-2.1', 'fix-git', 'pass')])
        self.assertEqual(view['tasks'][0]['attempts'][0]['trial'], 'fix-git__fake')
        scoped = self.client.request('api/jobs?profile=' + created['id'])
        self.assertEqual(sorted(j['name'] for j in scoped['jobs']), sorted(i['run'] for i in record['items']))
        self.assertEqual(scoped['summary']['trials'], 2)
        self.assertEqual(scoped['profiles'][0]['id'], created['id'])
        label = 'v' + created['metacodes']['label']
        self.assertEqual(view['profile_version_label'], label)
        self.assertEqual(scoped['profiles'][0]['profile_version_label'], label)
        self.assertEqual(self.client.request('api/job?name=' + first['name'])['profile_version_label'], label)
        # The store holds the profile record.
        store = self.client.request('api/store')
        self.assertEqual(store['counts']['profiles'], 1)
        # The same bundle and features run again on the same profile, and
        # the rerun replaces the task's earlier result.
        (original / 'bin' / 'metacodes-runner').write_bytes(built)
        again = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.assertEqual((again['id'], again['metacodes']['bundle']), (created['id'], str(frozen)))
        record = self.wait_profile(again['id'])
        self.assertEqual(len(record['items']), 3)
        rerun = record['items'][2]['run']
        view = self.client.request('api/profile?id=' + created['id'])
        self.assertEqual(view['summary']['trials'], 2)
        latest = {t['suite']: t for t in view['tasks']}
        self.assertEqual((latest['terminal-bench-2.1']['job'], latest['terminal-bench-2.1']['history']),
                         (rerun, [record['items'][0]['run']]))
        self.assertEqual(latest['terminal-bench-2.0']['history'], [])
        # By its id, a profile runs again even after the configured bundle changed.
        (original / 'bin' / 'metacodes-runner').write_bytes(b'rebuilt')
        third = self.client.request('api/profiles/run', {'profile': created['id'], 'model': 'tokenjoy/test-model',
                                                         'items': [{'suite': 'terminal-bench-2.0', 'tasks': ['fix-git']}]})
        self.assertEqual(len(self.wait_profile(third['id'])['items']), 4)
        with self.assertRaisesRegex(ValueError, '不能更改'):
            self.client.request('api/profiles/run', {'profile': created['id'], 'features': ['execute_code'],
                                                     'model': 'tokenjoy/test-model',
                                                     'items': [{'suite': 'terminal-bench-2.0', 'tasks': ['fix-git']}]})

    def test_chosen_features_reach_every_trial_and_name_their_own_profile(self):
        listed = [f['id'] for f in self.client.request('api/workbench')['features']]
        self.assertIn('verification_final_gate', listed)
        self.assertIn('execute_code', listed)
        created = self.client.request('api/profiles/run', self.request(features=['execute_code', 'verification_final_gate']))
        self.assertEqual(created['features'], ['verification_final_gate', 'execute_code'])
        self.assertEqual(created['default_name'], 'profile-bundle-100001000')
        record = self.wait_profile(created['id'])
        self.assertEqual([i['status'] for i in record['items']], ['finished', 'finished'])
        runs = {r['name']: r for r in self.manager.runs()}
        for item in record['items']:
            self.assertEqual(runs[item['run']]['features'], ['verification_final_gate', 'execute_code'])
            argv = json.loads((self.manager.jobs_dir / item['run'] / 'argv.json').read_text())
            self.assertIn('features=verification_final_gate,execute_code', argv)
        plain = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.assertEqual(plain['features'], [])
        self.assertEqual(plain['default_name'], 'profile-bundle-000000000')
        self.assertNotEqual(plain['id'], created['id'])
        self.assertEqual(plain['metacodes']['digest'], created['metacodes']['digest'])
        run = self.wait_profile(plain['id'])['items'][0]['run']
        self.assertNotIn('features', next(r for r in self.manager.runs() if r['name'] == run))
        argv = json.loads((self.manager.jobs_dir / run / 'argv.json').read_text())
        self.assertFalse([a for a in argv if a.startswith('features=')])

    def test_an_unnamed_profile_is_named_by_its_version_and_feature_bits(self):
        def name(**metacodes):
            return profiles.default_name({'metacodes': metacodes, 'features': ['verification_final_gate']})
        self.assertEqual(name(label='v0.12.0', release='v0.12.0', commit='0123456789ab'), 'profile-v0.12.0-100000000')
        self.assertEqual(name(label='dev 0123456789ab（基于 v0.12.0）', release='v0.12.0', commit='0123456789ab'),
                         'profile-01234567-100000000')
        self.assertEqual(name(label='0.0.0-dev+0123456789ab', release='0.0.0-dev+0123456789ab', commit='0123456789ab'),
                         'profile-01234567-100000000')
        self.assertEqual(name(label='0.0.0-dev+0123456789ab', release='0.0.0-dev+0123456789ab'),
                         'profile-01234567-100000000')

    def test_a_dev_bundle_in_a_plain_directory_is_named_by_its_commit(self):
        atomic_json(self.root / 'bundle' / 'manifest.json',
                    {'target': {'os': 'linux'}, 'release': {'version': '0.0.0-dev+0123456789ab', 'channel': 'pre'},
                     'source': {'commit': '0123456789ab'}})
        self.assertEqual([b['kind'] for b in self.client.request('api/workbench')['bundles']], ['build'])
        created = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.assertEqual(created['default_name'], 'profile-01234567-000000000')
        self.wait_profile(created['id'])

    def test_a_profile_can_be_renamed_while_running_and_after_it_ends(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.client.request('api/profiles/run', one)
        self.assertEqual(self.client.request('api/profile/rename', {'id': created['id'], 'name': '  回归  '}),
                         {'id': created['id'], 'name': '回归'})
        record = self.wait_profile(created['id'])
        self.assertEqual((record['name'], record['status']), ('回归', 'finished'))
        self.client.request('api/profile/rename', {'id': created['id'], 'name': ''})
        self.assertIsNone(self.client.request('api/profile?id=' + created['id'])['name'])
        with self.assertRaisesRegex(ValueError, '最多'):
            self.client.request('api/profile/rename', {'id': created['id'], 'name': 'x' * 81})
        with self.assertRaisesRegex(ValueError, '不存在'):
            self.client.request('api/profile/rename', {'id': 'profile-missing', 'name': 'x'})
        foreign = {'id': 'profile-elsewhere', 'status': 'finished', 'items': [], 'created_at': '2026-01-01T00:00:00Z'}
        with patch.object(self.workbench.library, 'profile_records', return_value=[foreign]), \
                self.assertRaisesRegex(ValueError, '其他 jobs 目录'):
            self.client.request('api/profile/rename', {'id': 'profile-elsewhere', 'name': 'x'})
        self.assertTrue(self.client.request('api/jobs?profile=all')['can_run'])

    def test_a_single_run_takes_the_page_default_features(self):
        run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git']})
        self.assertEqual(run['features'], self.client.request('api/workbench')['default_features'])
        self.assertEqual(self.manager.profiles.get(run['profile'])['features'], run['features'])
        wait_run(self.manager, run['name'])
        plain = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'features': []})
        self.assertNotIn('features', plain)
        self.assertEqual(self.manager.profiles.get(plain['profile'])['features'], [])
        wait_run(self.manager, plain['name'])

    def test_a_stopped_rerun_keeps_the_earlier_result_of_tasks_it_left_invalid(self):
        def view(name, status):
            return {'name': name, 'rows': [{'task': 'fix-git', 'status': status}]}
        item = {'suite': 'terminal-bench-2.1', 'model': 'm'}
        record = {'items': [{**item, 'status': 'finished', 'run': 'a'}, {**item, 'status': 'cancelled', 'run': 'b'}]}
        latest, history = workbench_module.latest_results(record, {'a': view('a', 'pass'), 'b': view('b', 'invalid')})
        self.assertEqual(latest[('terminal-bench-2.1', 'm', 'fix-git')][1], 'a')
        self.assertEqual(history, {})
        latest, _ = workbench_module.latest_results(record, {'a': view('a', 'pass'), 'b': view('b', 'fail')})
        self.assertEqual(latest[('terminal-bench-2.1', 'm', 'fix-git')][1], 'b')

    def test_authoritative_evaluation_overrides_profile_stats_tasks_and_clears_on_delete(self):
        first = self.wait_profile(self.client.request('api/profiles/run', self.request())['id'])
        pid = first['id']
        run1_tb21 = first['items'][0]['run']
        run1_tb20 = first['items'][1]['run']
        sub1 = first['items'][0]['submission']

        extra_trial = self.manager.jobs_dir / run1_tb21 / 'extra-task__fake'
        _write(extra_trial / 'config.json', {})
        _write(extra_trial / 'result.json', {
            'task_name': 'terminal-bench/extra-task', 'started_at': '2026-11-16T08:00:00Z',
            'finished_at': '2026-11-16T08:01:00Z', 'verifier_result': {'rewards': {'reward': 1.0}}})

        second = self.wait_profile(self.client.request('api/profiles/run', {
            'profile': pid, 'model': 'tokenjoy/test-model', 'attempts': 1,
            'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}],
        })['id'])
        run2_tb21 = second['items'][2]['run']
        trial2 = self.manager.jobs_dir / run2_tb21 / 'fix-git__fake' / 'result.json'
        result2 = json.loads(trial2.read_text(encoding='utf-8'))
        result2['verifier_result'] = {'rewards': {'reward': 0.0}}
        trial2.write_text(json.dumps(result2), encoding='utf-8')
        self.workbench.library.sync(verify=True)

        default_view = self.client.request('api/profile?id=' + pid)
        self.assertEqual(default_view['authoritative'], {})
        default_tasks = {(t['suite'], t['task']): t for t in default_view['tasks']}
        self.assertEqual(default_tasks[('terminal-bench-2.1', 'fix-git')]['job'], run2_tb21)
        self.assertEqual(default_tasks[('terminal-bench-2.1', 'fix-git')]['first_status'], 'fail')
        self.assertEqual(default_tasks[('terminal-bench-2.1', 'fix-git')]['history'], [run1_tb21])
        self.assertEqual(default_tasks[('terminal-bench-2.1', 'extra-task')]['job'], run1_tb21)
        self.assertEqual(default_view['summary']['counts']['pass'], 2)
        self.assertEqual(default_view['summary']['counts']['fail'], 1)

        pinned1 = self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run1_tb21,
        })
        self.assertEqual(pinned1['authoritative'], {'terminal-bench-2.1': {'tokenjoy/test-model': run1_tb21}})
        self.assertTrue(pinned1['items'][0]['authoritative'])
        self.assertFalse(pinned1['items'][2]['authoritative'])
        view1 = self.client.request('api/profile?id=' + pid)
        tasks1 = {(t['suite'], t['task']): t for t in view1['tasks']}
        self.assertEqual(tasks1[('terminal-bench-2.1', 'fix-git')]['job'], run1_tb21)
        self.assertEqual(tasks1[('terminal-bench-2.1', 'fix-git')]['first_status'], 'pass')
        self.assertTrue(tasks1[('terminal-bench-2.1', 'fix-git')]['authoritative'])
        self.assertEqual(tasks1[('terminal-bench-2.1', 'fix-git')]['submission_label'], '作业 1')
        self.assertEqual(tasks1[('terminal-bench-2.1', 'fix-git')]['history'], [run2_tb21])
        self.assertEqual(view1['summary']['counts']['pass'], 3)
        self.assertEqual(view1['summary']['counts']['fail'], 0)
        overview1 = next(p for p in self.client.request('api/jobs')['profiles'] if p['id'] == pid)
        self.assertEqual((overview1['summary']['counts']['pass'], overview1['summary']['counts']['fail']), (3, 0))
        job1 = self.client.request('api/job?name=' + run1_tb21)
        self.assertEqual((job1['authoritative'], job1['submission_label']), (True, '作业 1'))

        self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run2_tb21,
        })
        view2 = self.client.request('api/profile?id=' + pid)
        tasks2 = {(t['suite'], t['task']): t for t in view2['tasks']}
        self.assertEqual(sorted(tasks2), [('terminal-bench-2.0', 'fix-git'), ('terminal-bench-2.1', 'fix-git')])
        self.assertEqual(tasks2[('terminal-bench-2.1', 'fix-git')]['job'], run2_tb21)
        self.assertEqual(tasks2[('terminal-bench-2.1', 'fix-git')]['first_status'], 'fail')
        self.assertEqual(tasks2[('terminal-bench-2.1', 'fix-git')]['history'], [run1_tb21])
        self.assertEqual(tasks2[('terminal-bench-2.0', 'fix-git')]['job'], run1_tb20)
        self.assertEqual((view2['summary']['counts']['pass'], view2['summary']['counts']['fail']), (1, 1))
        overview2 = next(p for p in self.client.request('api/jobs')['profiles'] if p['id'] == pid)
        self.assertEqual((overview2['summary']['counts']['pass'], overview2['summary']['counts']['fail']), (1, 1))

        cleared = self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': None,
        })
        self.assertEqual(cleared['authoritative'], {})
        reverted = self.client.request('api/profile?id=' + pid)
        self.assertEqual((reverted['summary']['counts']['pass'], reverted['summary']['counts']['fail']), (2, 1))

        self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run2_tb21,
        })
        self.client.request('api/job/delete', {'name': run2_tb21})
        after_job_delete = self.client.request('api/profile?id=' + pid)
        self.assertEqual(after_job_delete['authoritative'], {})
        stored_record = next(r for r in self.workbench.library.profile_records() if r['id'] == pid)
        self.assertNotIn('authoritative', stored_record)

        self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run1_tb21,
        })
        self.client.request('api/profile/submission', {'id': pid, 'submission': sub1, 'action': 'delete'})
        after_sub_delete = self.client.request('api/profile?id=' + pid)
        self.assertEqual(after_sub_delete['authoritative'], {})

        with self.assertRaisesRegex(ValueError, '不属于'):
            self.client.request('api/profile/authoritative', {
                'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run1_tb20,
            })
        with self.assertRaisesRegex(ValueError, '不存在'):
            self.client.request('api/profile/authoritative', {
                'id': 'profile-missing', 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run1_tb21,
            })
        foreign = {'id': 'profile-elsewhere', 'status': 'finished', 'items': [], 'created_at': '2026-01-01T00:00:00Z'}
        with patch.object(self.workbench.library, 'profile_records', return_value=[foreign]), \
                self.assertRaisesRegex(ValueError, '其他 jobs 目录'):
            self.client.request('api/profile/authoritative', {
                'id': 'profile-elsewhere', 'suite': 'terminal-bench-2.1', 'model': 'm', 'run': None,
            })

    def test_authoritative_rejects_running_item_and_hides_pending_tasks_for_pinned_suite(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        first = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        pid = first['id']
        self.wait_profile(pid)
        run1 = self.manager.profiles.get(pid)['items'][0]['run']
        self.client.request('api/profile/authoritative', {
            'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run1,
        })
        self.client.request('api/profiles/run', {
            'profile': pid, 'model': 'tokenjoy/test-model', 'attempts': 1,
            'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git', 'cancel-async-tasks']}],
        })
        view = self.client.request('api/profile?id=' + pid)
        self.assertEqual([t['task'] for t in view['tasks']], ['fix-git'])
        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold-auth')}):
            self.manager.profiles.advance()
            run2 = self.manager.profiles.get(pid)['items'][1]['run']
            with self.assertRaisesRegex(ValueError, '结束后再设为权威'):
                self.client.request('api/profile/authoritative', {
                    'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run2,
                })
            self.client.request('api/profile/cancel', {'id': pid})
        self.wait_profile(pid)

    def unreachable_launches(self, down):
        """RunManager.launch refusing real launches while `down` is set, as
        an SSH executor that does not answer would."""
        launch = self.manager.launch

        def flaky(request, **kwargs):
            if not kwargs.get('dry_run') and down.is_set():
                raise ExecutorUnreachable('无法通过 SSH 登录 relay-4090：ssh: connect to host 10.0.0.1 port 22: '
                                          'No route to host')
            return launch(request, **kwargs)
        return patch.object(self.manager, 'launch', flaky)

    def test_a_dataset_waits_while_its_executor_does_not_answer(self):
        down = threading.Event()
        down.set()
        with self.unreachable_launches(down):
            created = self.client.request('api/profiles/run', self.request())
            for _ in range(3):
                self.manager.profiles.advance()
            waiting = self.manager.profiles.get(created['id'])['items'][0]
            self.assertEqual((waiting['status'], waiting['run']), ('pending', None))
            self.assertIn('No route to host', waiting['waiting']['reason'])
            down.clear()
            record = self.wait_profile(created['id'])
        self.assertEqual([i['status'] for i in record['items']], ['finished', 'finished'])
        self.assertNotIn('waiting', record['items'][0])

    def test_a_dataset_fails_once_its_executor_stayed_unreachable(self):
        down = threading.Event()
        down.set()
        with self.unreachable_launches(down), patch.object(profiles.ProfileManager, 'UNREACHABLE_WAIT', -1):
            created = self.client.request('api/profiles/run', self.request())
            record = self.wait_profile(created['id'])
        self.assertEqual([i['status'] for i in record['items']], ['failed', 'failed'])
        self.assertIn('分钟内一直连不上：无法通过 SSH 登录 relay-4090', record['items'][0]['error'])

    def test_single_launch_waits_and_cancel_skips_remaining_datasets(self):
        with patch.dict(os.environ, {'FAKE_BENCH_DELAY': '10'}), patch.object(profiles, 'DEFAULT_CONCURRENCY', 1):
            created = self.client.request('api/profiles/run', self.request())
            deadline = time.monotonic() + 10
            while not (self.manager.profiles.get(created['id'])['items'][0]['run']) and time.monotonic() < deadline:
                self.manager.profiles.advance()
                time.sleep(.05)
            with self.assertRaisesRegex(ValueError, '评测配置|已有评测'):
                self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'attempts': 1, 'concurrency': 1})
            with self.assertRaisesRegex(ValueError, '先停止'):
                self.client.request('api/profile/delete', {'id': created['id']})
            self.client.request('api/profile/cancel', {'id': created['id']})
            record = self.wait_profile(created['id'])
        self.assertEqual(record['status'], 'cancelled')
        self.assertEqual([i['status'] for i in record['items']], ['cancelled', 'skipped'])
        self.assertIsNone(record['items'][1]['run'])

    def test_one_dataset_is_cancelled_stopped_resumed_or_run_again_while_the_queue_goes_on(self):
        with patch.dict(os.environ, {'FAKE_BENCH_DELAY': '10'}), patch.object(profiles, 'DEFAULT_CONCURRENCY', 1):
            created = self.client.request('api/profiles/run', self.request())
            deadline = time.monotonic() + 10
            while not (self.manager.profiles.get(created['id'])['items'][0]['run']) and time.monotonic() < deadline:
                self.manager.profiles.advance()
                time.sleep(.05)
            with self.assertRaisesRegex(ValueError, '还在等待或运行'):
                self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'run'})
            with self.assertRaisesRegex(ValueError, '不在等待'):
                self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'cancel'})
            self.assertEqual(self.manager.profiles.get(created['id'])['items'][0]['status'], 'running')
            with self.assertRaisesRegex(ValueError, '没有在运行'):
                self.client.request('api/profile/item', {'id': created['id'], 'index': 1, 'action': 'stop'})
            self.client.request('api/profile/item', {'id': created['id'], 'index': 1, 'action': 'cancel'})
            self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'stop'})
            record = self.wait_profile(created['id'])
        self.assertEqual(record['status'], 'finished')
        self.assertEqual([i['status'] for i in record['items']], ['cancelled', 'skipped'])
        with self.assertRaisesRegex(ValueError, '不在等待'):
            self.client.request('api/profile/item', {'id': created['id'], 'index': 1, 'action': 'cancel'})
        with patch.object(self.workbench, 'job_view', return_value=None):
            resumed = self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'resume'})
        self.assertEqual(len(resumed['items']), 2)
        self.assertEqual(resumed['items'][0]['resumed_runs'], [record['items'][0]['run']])
        self.assertEqual(resumed['items'][0]['status'], 'pending')
        with self.assertRaisesRegex(ValueError, '还在等待或运行'):
            self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'resume'})
        rerun = self.client.request('api/profile/item', {'id': created['id'], 'index': 1, 'action': 'run'})
        self.assertEqual(len(rerun['items']), 2)
        self.assertEqual(rerun['items'][1]['status'], 'pending')
        record = self.wait_profile(created['id'])
        self.assertEqual(len(record['items']), 2)
        self.assertEqual([(i['suite'], i['status']) for i in record['items']],
                         [('terminal-bench-2.1', 'finished'), ('terminal-bench-2.0', 'finished')])
        self.assertEqual(record['items'][0]['tasks'], ['fix-git'])
        with self.assertRaisesRegex(ValueError, '没有要运行的题'):
            self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'resume'})

    def test_auto_rerun_queues_invalid_tasks_of_a_finished_dataset_at_most_twice(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        created = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        with self.assertRaisesRegex(ValueError, 'true 或 false'):
            self.client.request('api/auto-rerun', {'enabled': 1})
        changed = self.client.request('api/auto-rerun', {'enabled': True})
        self.assertEqual(changed, {'global_auto_rerun': True})
        before_launch = []
        launch = self.manager.profiles.launch_item

        def check_queued(record, item, concurrency, auto):
            persisted = self.manager.profiles.get(record['id'])['items'][0]
            before_launch.append((persisted['status'], persisted.get('auto_rerun', 0)))
            return launch(record, item, concurrency, auto)

        with patch.object(self.manager.profiles, 'invalid_tasks', return_value=['fix-git']) as invalid:
            with patch.object(self.manager.profiles, 'launch_item', side_effect=check_queued):
                record = self.wait_profile(created['id'])
        self.assertEqual(before_launch, [('pending', 0), ('pending', 1), ('pending', 2)])
        self.assertEqual(len(record['items']), 1)
        item = record['items'][0]
        self.assertEqual((item['status'], item['auto_rerun'], item['submission']),
                         ('finished', 2, created['items'][0]['submission']))
        self.assertEqual(len(item['resumed_runs']), 2)
        self.assertEqual(invalid.call_count, 2)
        history = [*item['resumed_runs'], item['run']]
        self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'run'})
        self.client.request('api/auto-rerun', {'enabled': False})
        with patch.object(self.manager.profiles, 'invalid_tasks', return_value=['fix-git']) as invalid:
            record = self.wait_profile(created['id'])
        self.assertEqual(len(record['items']), 1)
        self.assertNotIn('auto_rerun', record['items'][0])
        self.assertEqual(record['items'][0]['previous_runs'], history)
        invalid.assert_not_called()

    def test_manual_invalid_retry_reuses_only_the_finished_row_with_invalid_attempts(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        record = self.wait_profile(self.client.request('api/profiles/run', self.request())['id'])
        left, right = record['items']
        trial = self.manager.jobs_dir / left['run'] / 'fix-git__fake' / 'result.json'
        result = json.loads(trial.read_text())
        del result['verifier_result']
        _write(trial, result)
        self.workbench.library.sync(verify=True)
        request = {'id': record['id'], 'model': left['model']}
        replay = self.client.request('api/profile/rerun-invalid', request)
        self.assertEqual([(i['index'], i['submission'], i['status']) for i in replay['items']],
                         [(0, left['submission'], 'pending'), (1, right['submission'], 'finished')])
        self.assertEqual(replay['items'][0]['resumed_runs'], [left['run']])
        with self.assertRaisesRegex(ValueError, '没有可重跑'):
            self.client.request('api/profile/rerun-invalid', request)
        finished = self.wait_profile(record['id'])
        self.assertEqual(finished['items'][1]['run'], right['run'])
        self.assertNotEqual(finished['items'][0]['run'], left['run'])

    def test_an_unreadable_result_skips_the_auto_rerun_and_the_queue_goes_on(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        first = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.client.request('api/auto-rerun', {'enabled': True})
        self.assertTrue(self.client.request('api/jobs')['global_auto_rerun'])
        second = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}],
                                                                       features=['execute_code']))
        self.assertTrue(self.client.request('api/profile?id=' + second['id'])['global_auto_rerun'])
        self.assertNotEqual(first['id'], second['id'])
        errors = {first['id']: PermissionError('denied'), second['id']: AttributeError('malformed result')}

        def unreadable(run):
            # Both profiles run at once and either may finish first: pick the
            # error by the profile that owns the run, not by call order.
            owner = next(p for p in errors if self.manager.profiles.get(p)['items'][0]['run'] == run)
            raise errors[owner]

        with patch.object(self.manager.profiles, 'invalid_tasks', side_effect=unreadable):
            for created, reason in ((first, 'denied'), (second, 'malformed result')):
                record = self.wait_profile(created['id'])
                self.assertEqual([i['status'] for i in record['items']], ['finished'])
                self.assertIn(reason, record['items'][0]['auto_rerun_error'])

    def test_invalid_tasks_are_read_from_the_job_directory(self):
        job = self.manager.jobs_dir / 'job-a'
        for task, rewards in (('fix-git', None), ('hello', {'reward': 1.0})):
            _write(job / (task + '__x') / 'config.json', {})
            _write(job / (task + '__x') / 'result.json', {
                'task_name': 'terminal-bench/' + task, 'started_at': '2026-11-16T00:00:00Z',
                'finished_at': '2026-11-16T00:01:00Z', **({'verifier_result': {'rewards': rewards}} if rewards else {})})
        _write(job / 'result.json', {'started_at': '2026-11-16T00:00:00Z', 'finished_at': '2026-11-16T00:01:00Z'})
        self.assertEqual(self.manager.profiles.invalid_tasks('job-a'), ['fix-git'])
        self.assertEqual(self.manager.profiles.invalid_tasks('missing'), [])

    def test_datasets_share_the_workbench_concurrency_in_turn(self):
        with patch.dict(os.environ, {'FAKE_BENCH_DELAY': '10'}):
            created = self.client.request('api/profiles/run', self.request(attempts=5))
            deadline = time.monotonic() + 10
            while not all(i['run'] for i in self.manager.profiles.get(created['id'])['items']) and time.monotonic() < deadline:
                self.manager.profiles.advance()
                time.sleep(.05)
            items = self.manager.profiles.get(created['id'])['items']
            self.assertEqual([(i['status'], i['concurrency']) for i in items], [('running', 5), ('running', 5)])
            files = [self.manager.records / (i['run'] + '.concurrency') for i in items]
            with self.assertRaisesRegex(ValueError, '正整数'):
                self.client.request('api/concurrency', {'concurrency': 0})

            self.client.request('api/concurrency', {'concurrency': 7})
            record = self.client.request('api/profile?id=' + created['id'])
            self.assertEqual([i['concurrency'] for i in record['items']], [4, 3])
            self.assertEqual([f.read_text() for f in files], ['4', '3'])

            with patch.object(self.manager, 'set_concurrency', side_effect=OSError('写入失败')):
                failed = self.client.request('api/concurrency', {'concurrency': 4})
                record = self.client.request('api/profile?id=' + created['id'])
                self.assertEqual((record['concurrency_setting']['concurrency'], [i['concurrency'] for i in record['items']]),
                                 (4, [4, 3]))
            self.assertIn('写入失败', failed['warning'])
            self.manager.profiles.advance()
            self.assertEqual([f.read_text() for f in files], ['2', '2'])

            changed = self.client.request('api/concurrency', {'concurrency': 3})
            self.assertEqual(changed, {'concurrency': 3, 'auto_concurrency': False})
            self.assertEqual([f.read_text() for f in files], ['2', '1'])
            record = self.client.request('api/profile?id=' + created['id'])
            self.assertEqual([i['concurrency'] for i in record['items']], [2, 1])
            with self.assertRaisesRegex(ValueError, 'true 或 false'):
                self.client.request('api/concurrency', {'concurrency': 4, 'auto': 'yes'})
            self.client.request('api/concurrency', {'concurrency': 4, 'auto': True})
            self.assertEqual([f.read_text() for f in files], ['auto 2', 'auto 2'])
            run = items[0]['run']
            live_concurrency.live_path(files[0]).write_text(json.dumps({'limit': 1, 'ceiling': 2}))
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not next(r for r in self.manager.runs()
                                                           if r['name'] == run).get('live_concurrency'):
                time.sleep(.1)
            shown = next(r for r in self.manager.runs() if r['name'] == run)
            self.assertEqual((shown['concurrency'], shown['auto_concurrency'], shown['live_concurrency']),
                             (2, True, {'limit': 1, 'ceiling': 2}))
            self.assertTrue(self.client.request('api/profile?id=' + created['id'])['concurrency_setting']['auto_concurrency'])
            self.client.request('api/concurrency', {'concurrency': 2})
            self.assertEqual([f.read_text() for f in files], ['1', '1'])
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not (self.manager.jobs_dir / run / 'harbor-env.json').exists():
                time.sleep(.05)
            harbor_env = json.loads((self.manager.jobs_dir / run / 'harbor-env.json').read_text())
            self.assertEqual(harbor_env['METACODES_BENCH_CONCURRENCY_FILE'], str(files[0]))
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and next(r for r in self.manager.runs() if r['name'] == run)['concurrency'] != 1:
                time.sleep(.1)
            self.assertEqual(next(r for r in self.manager.runs() if r['name'] == run)['concurrency'], 1)
            self.client.request('api/profile/cancel', {'id': created['id']})
            record = self.wait_profile(created['id'])
        self.assertEqual([i['status'] for i in record['items']], ['cancelled', 'cancelled'])

    def test_profiles_run_together_within_the_workbench_concurrency(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        one = [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]
        self.client.request('api/concurrency', {'concurrency': 4})
        first = self.client.request('api/profiles/run', self.request(attempts=5, items=one))['id']
        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold')}):
            self.manager.profiles.advance()
            self.assertEqual(self.manager.profiles.get(first)['items'][0]['concurrency'], 4)
            second = self.client.request('api/profiles/run', self.request(attempts=5, items=one, name='另一个',
                                                                          features=['execute_code']))['id']
            self.assertNotEqual(first, second)
            self.manager.profiles.advance()
        items = [self.manager.profiles.get(pid)['items'][0] for pid in (first, second)]
        self.assertEqual([(i['status'], i['concurrency']) for i in items], [('running', 2), ('running', 2)])
        self.assertEqual((self.manager.records / (items[0]['run'] + '.concurrency')).read_text(), '2')
        with self.assertRaisesRegex(ValueError, '队列正在运行|已有评测正在运行'):
            self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'attempts': 1,
                                             'concurrency': 1, 'features': []})
        (self.root / 'hold').touch()
        self.assertEqual([self.wait_profile(pid)['items'][0]['status'] for pid in (first, second)],
                         ['finished', 'finished'])

    def test_a_profile_whose_executor_does_not_answer_leaves_its_share_to_the_running_ones(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        self.client.request('api/concurrency', {'concurrency': 4})
        first = self.client.request('api/profiles/run', self.request(
            attempts=5, items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))['id']
        launch = self.manager.launch

        def unreachable(request, **kwargs):
            if kwargs.get('profile') == second:
                raise ExecutorUnreachable('ssh: connect to host 10.0.0.1 port 22: Connection timed out')
            return launch(request, **kwargs)

        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold')}):
            self.manager.profiles.advance()
            running = self.manager.profiles.get(first)['items'][0]
            limit_file = self.manager.records / (running['run'] + '.concurrency')
            second = self.client.request('api/profiles/run', self.request(attempts=5, name='另一个',
                                                                          features=['execute_code']))['id']
            with patch.object(self.manager, 'launch', side_effect=unreachable):
                for _ in range(3):
                    self.manager.profiles.advance()
                    self.assertEqual((self.manager.profiles.get(first)['items'][0]['concurrency'],
                                      limit_file.read_text()), (4, '4'))
                self.client.request('api/concurrency', {'concurrency': 4})
                self.assertEqual(limit_file.read_text(), '4')
            waiting = self.manager.profiles.get(second)['items']
            self.assertEqual([i['status'] for i in waiting], ['pending', 'pending'])
            self.assertIn('Connection timed out', waiting[0]['waiting']['reason'])
            self.manager.profiles.advance()
            self.assertEqual([i['status'] for i in self.manager.profiles.get(second)['items']], ['running', 'running'])
            self.assertEqual(limit_file.read_text(), '2')
        (self.root / 'hold').touch()
        for pid in (first, second):
            self.wait_profile(pid)

    def test_lowering_concurrency_first_leaves_runs_that_cannot_change_what_they_hold(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        profile = self.client.request('api/profiles/run', self.request(attempts=5))['id']
        record = self.manager.profiles.get(profile)
        receipts = {}
        for index, (name, extra) in enumerate((('bench-first', {}), ('bench-stopping', {'stop_pending': True}))):
            record['items'][index].update(status='running', run=name, concurrency=5,
                                          started_at=f'2026-11-30T00:00:0{index}+00:00')
            receipts[name] = {'name': name, 'runner': 'harbor-registry', 'status': 'running', 'concurrency': 5, **extra}
            atomic_json(self.manager.records / (name + '.json'), receipts[name])
        self.manager.profiles.save(record)
        live_concurrency.write(self.manager.records / 'bench-first.concurrency', 5)
        try:
            self.client.request('api/concurrency', {'concurrency': 7})
            items = self.manager.profiles.get(profile)['items']
            self.assertEqual([i['concurrency'] for i in items], [2, 5])
            self.assertEqual((self.manager.records / 'bench-first.concurrency').read_text(), '2')

            self.client.request('api/concurrency', {'concurrency': 6})
            self.assertEqual([i['concurrency'] for i in self.manager.profiles.get(profile)['items']], [1, 5])
            self.assertEqual((self.manager.records / 'bench-first.concurrency').read_text(), '1')
        finally:
            for name, receipt in receipts.items():
                atomic_json(self.manager.records / (name + '.json'), {**receipt, 'status': 'finished',
                                                                      'stop_pending': False})
        self.wait_profile(profile)

    def test_a_dataset_of_an_unknown_suite_fails_alone_and_the_queue_goes_on(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        profile = self.client.request('api/profiles/run', self.request(attempts=5))['id']
        record = self.manager.profiles.get(profile)
        record['items'][0]['suite'] = 'removed-suite'
        self.manager.profiles.save(record)
        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold')}):
            self.manager.profiles.advance()
        items = self.manager.profiles.get(profile)['items']
        self.assertEqual([i['status'] for i in items], ['failed', 'running'])
        self.assertIn('未知的评测集', items[0]['error'])
        record = self.manager.profiles.get(profile)
        record['items'][1]['suite'] = 'removed-suite'
        self.manager.profiles.save(record)
        changed = self.client.request('api/concurrency', {'concurrency': 3})
        self.assertEqual(changed, {'concurrency': 3, 'auto_concurrency': False})
        self.manager.profiles.advance()
        (self.root / 'hold').touch()
        self.assertEqual([i['status'] for i in self.wait_profile(profile)['items']], ['failed', 'finished'])

    def test_a_single_launch_keeps_its_own_concurrency_until_the_workbench_value_is_set(self):
        with patch.dict(os.environ, {'FAKE_BENCH_DELAY': '10'}):
            run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'attempts': 5,
                                                   'concurrency': 1, 'features': []})
            limit_file = self.manager.records / (run['name'] + '.concurrency')
            for _ in range(3):
                self.manager.profiles.advance()
            self.assertEqual(limit_file.read_text(), '1')
            self.client.request('api/concurrency', {'concurrency': 3})
            self.assertEqual(limit_file.read_text(), '3')
            self.manager.profiles.advance()
            self.assertEqual(limit_file.read_text(), '3')
            self.client.request('api/profile/cancel', {'id': run['profile']})
            self.wait_profile(run['profile'])

    def test_a_dataset_waits_until_the_running_ones_leave_room_and_then_takes_what_is_free(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        created = self.client.request('api/profiles/run', self.request(attempts=5))
        self.client.request('api/profiles/run', self.request(attempts=5, profile=created['id'], name=None,
                                                             items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.client.request('api/concurrency', {'concurrency': 2})
        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold-first')}):
            self.manager.profiles.advance()
        items = self.manager.profiles.get(created['id'])['items']
        self.assertEqual([(i['status'], i.get('concurrency')) for i in items],
                         [('running', 1), ('running', 1), ('pending', None)])
        (self.root / 'hold-first').touch()
        started = {i['run'] for i in items if i['run']}
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and any(r['name'] in started and r['status'] in ACTIVE for r in self.manager.runs()):
            time.sleep(.05)
        record = self.wait_profile(created['id'])
        runs = {r['name']: r for r in self.manager.runs()}
        self.assertEqual([i['status'] for i in record['items']], ['finished'] * 3)
        self.assertLess(runs[record['items'][1]['run']]['created_at'], runs[record['items'][2]['run']]['created_at'])
        self.assertEqual(record['items'][2]['concurrency'], 2)

    def test_concurrency_is_one_workbench_setting(self):
        with self.assertRaisesRegex(ValueError, '并发数是工作台的全局设置'):
            self.client.request('api/profiles/run', self.request(concurrency=4))
        one = self.request(attempts=5, items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        self.assertEqual(created['items'][0]['concurrency'], 5)
        self.assertEqual(self.client.request('api/jobs')['concurrency_setting'],
                         {'concurrency': profiles.DEFAULT_CONCURRENCY, 'auto_concurrency': False})
        self.assertEqual(self.client.request('api/concurrency', {'concurrency': 3}),
                         {'concurrency': 3, 'auto_concurrency': False})
        self.assertEqual(self.client.request('api/profile?id=' + created['id'])['concurrency_setting']['concurrency'], 3)
        self.assertEqual(profiles.ProfileManager(self.manager).concurrency(), live_concurrency.Setting(3, False))
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        self.client.request('api/profiles/run', {**one, 'profile': created['id'], 'name': None})
        self.client.request('api/profile/item', {'id': created['id'], 'index': 0, 'action': 'run'})
        with patch.object(self.manager, 'launch', wraps=self.manager.launch) as launch:
            self.manager.profiles.advance()
        self.assertEqual([call.args[0]['concurrency'] for call in launch.call_args_list], [2, 1])
        self.wait_profile(created['id'])
        self.assertNotIn('concurrency', self.client.request('api/profile?id=' + created['id']))

    def test_queueing_from_the_new_run_page_uses_the_saved_concurrency(self):
        one = self.request(attempts=5, items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        self.client.request('api/concurrency', {'concurrency': 3})
        self.assertEqual(self.client.request('api/profiles/run', one)['id'], created['id'])
        record = self.wait_profile(created['id'])
        runs = {r['name']: r for r in self.manager.runs()}
        self.assertEqual([runs[i['run']]['concurrency'] for i in record['items']], [5, 3])

    def test_a_dataset_launched_with_auto_concurrency_starts_harbor_in_auto_mode(self):
        one = self.request(attempts=5, items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        self.client.request('api/concurrency', {'concurrency': 4, 'auto': True})
        self.client.request('api/profiles/run', one)
        record = self.wait_profile(created['id'])
        runs = {r['name']: r for r in self.manager.runs()}
        last = record['items'][-1]['run']
        self.assertNotIn('auto_concurrency', record['items'][-1]['request'])
        self.assertEqual((runs[last]['concurrency'], runs[last]['auto_concurrency']), (4, True))
        self.assertEqual((self.manager.records / (last + '.concurrency')).read_text(), 'auto 4')
        self.assertFalse(runs[record['items'][0]['run']]['auto_concurrency'])

    def test_queued_dataset_uses_current_capped_value_despite_legacy_request(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        suite = replace(suites.get('terminal-bench-2.1'), max_concurrency=3)
        with patch.dict(suites.BY_ID, {suite.id: suite}):
            one = self.request(attempts=5, items=[{'suite': suite.id, 'tasks': ['fix-git']}])
            profile = self.client.request('api/profiles/run', one)['id']
            record = self.manager.profiles.get(profile)
            item = record['items'][0]
            self.assertNotIn('concurrency', item)
            self.assertNotIn('concurrency', item['request'])
            item['concurrency'] = item['request']['concurrency'] = 2
            self.manager.profiles.save(record)
            self.client.request('api/concurrency', {'concurrency': 8})
            view = self.client.request('api/profile?id=' + profile)
            self.assertNotIn('concurrency', view['items'][0])
            with patch.object(self.manager, 'launch', wraps=self.manager.launch) as launch:
                self.manager.profiles.advance()
            self.assertEqual(launch.call_args.args[0]['concurrency'], 3)
            record = self.wait_profile(profile)
            self.assertEqual(record['items'][0]['concurrency'], 3)

    def test_a_cli_run_appends_to_its_profile_at_its_own_concurrency(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'attempts': 1,
                                               'concurrency': 1, 'features': created['features']})
        self.assertEqual((run['profile'], run['concurrency']), (created['id'], 1))
        record = self.wait_profile(created['id'])
        self.assertEqual(record['items'][-1]['concurrency'], 1)

    def test_deleting_a_profile_removes_its_runs_results_and_rows(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        doomed = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        kept = self.wait_profile(self.client.request('api/profiles/run', {**one, 'features': ['execute_code']})['id'])
        run = doomed['items'][0]['run']
        atomic_json(self.manager.records / 'launch-failed.json', {'name': 'launch-failed', 'status': 'failed',
                                                                  'profile': doomed['id'], 'error': 'OSError'})
        self.watch_changes()
        self.client.request('api/profile?id=' + doomed['id'])
        self.client.request('api/jobs?profile=all')
        before = self.client.request('api/store')['counts']
        self.assertEqual((before['profiles'], before['jobs'], before['runs']), (2, 2, 3))

        deleted = self.client.request('api/profile/delete', {'id': doomed['id']})

        self.assertEqual(deleted['runs'], sorted([run, 'launch-failed']))
        self.assertFalse(self.manager.profiles.path(doomed['id']).exists())
        self.assertEqual(list(self.manager.records.glob(run + '.*')), [])
        self.assertFalse((self.manager.records / 'launch-failed.json').exists())
        self.assertFalse((self.manager.jobs_dir / run).exists())
        with self.assertRaises(ValueError):
            self.client.request('api/profile?id=' + doomed['id'])
        counts = self.client.request('api/store')['counts']
        self.assertEqual((counts['profiles'], counts['jobs'], counts['runs']), (1, 1, 1))
        listing = self.client.request('api/jobs?profile=all')
        self.assertEqual([b['id'] for b in listing['profiles']], [kept['id']])
        self.assertEqual([j['name'] for j in listing['jobs']], [kept['items'][0]['run']])
        with self.assertRaisesRegex(ValueError, '不存在'):
            self.client.request('api/profile/delete', {'id': doomed['id']})
        with self.workbench.library.store.read() as tx:
            orphans = tx.query("SELECT sha256 FROM blobs WHERE sha256 NOT IN (SELECT sha256 FROM files WHERE sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT tail_sha256 FROM files WHERE tail_sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT spec_sha256 FROM runs WHERE spec_sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT log_sha256 FROM runs WHERE log_sha256 IS NOT NULL)")
            spec = tx.one("SELECT b.encoding, b.content FROM runs r JOIN blobs b ON b.sha256 = r.spec_sha256 WHERE r.name = ?",
                         (kept['items'][0]['run'],))
        self.assertEqual(orphans, [])
        self.assertEqual(json.loads(ingest.decode(*spec))['name'], kept['items'][0]['run'])

    def test_profile_deletion_protects_worker_rows_even_after_receipt_loss(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        name = profile['items'][0]['run']
        self.workbench.library.sync()
        (self.manager.records / (name + '.json')).unlink()
        with self.workbench.library.store.transaction() as tx:
            tx.execute("INSERT INTO worker_jobs (job, log_tail, ingested_at) VALUES (?, '', ?)", (name, profile['created_at']))
            tx.execute("DELETE FROM runs WHERE name = ?", (name,))
        self.client.request('api/profile/delete', {'id': profile['id']})
        self.assertTrue((self.manager.jobs_dir / name / 'result.json').is_file())
        self.assertEqual(self.client.request('api/store')['counts']['trials'], 1)
        self.assertEqual(self.client.request('api/jobs')['jobs'], [])
        with contextlib.closing(workbench_module.open_local(self.workbench.library.store.config, self.manager.jobs_dir)) as reopened:
            self.assertEqual(reopened.overview(), [])
            self.assertIsNone(reopened.job(name))

    def test_deleting_a_job_removes_its_run_files_and_rows_and_keeps_its_profile(self):
        record = self.wait_profile(self.client.request('api/profiles/run', self.request())['id'])
        doomed, kept = [item['run'] for item in record['items']]
        self.watch_changes()
        self.client.request('api/profile?id=' + record['id'])
        self.client.request('api/jobs?profile=all')

        deleted = self.client.request('api/job/delete', {'name': doomed})

        self.assertEqual(deleted, {'name': doomed, 'deleted': True})
        self.assertFalse((self.manager.jobs_dir / doomed).exists())
        self.assertEqual(list(self.manager.records.glob(doomed + '.*')), [])
        self.assertTrue((self.manager.jobs_dir / kept).is_dir())
        listing = self.client.request('api/jobs?profile=all')
        self.assertEqual([j['name'] for j in listing['jobs']], [kept])
        self.assertEqual([b['id'] for b in listing['profiles']], [record['id']])
        self.assertEqual({t['job'] for t in self.client.request('api/profile?id=' + record['id'])['tasks']}, {kept})
        counts = self.client.request('api/store')['counts']
        self.assertEqual((counts['profiles'], counts['jobs'], counts['runs']), (1, 1, 1))
        with self.workbench.library.store.read() as tx:
            orphans = tx.query("SELECT sha256 FROM blobs WHERE sha256 NOT IN (SELECT sha256 FROM files WHERE sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT tail_sha256 FROM files WHERE tail_sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT spec_sha256 FROM runs WHERE spec_sha256 IS NOT NULL) "
                               "AND sha256 NOT IN (SELECT log_sha256 FROM runs WHERE log_sha256 IS NOT NULL)")
        self.assertEqual(orphans, [])
        for name in (doomed, '../' + kept, '.bench-runs'):
            with self.assertRaisesRegex(ValueError, '不存在'):
                self.client.request('api/job/delete', {'name': name})
        self.assertEqual([i['run'] for i in self.manager.profiles.get(record['id'])['items']], [None, kept])
        with self.workbench.library.store.read() as tx:
            stored = json.loads(tx.one("SELECT record_json FROM profiles WHERE id = ?", (record['id'],))[0])
        self.assertEqual([i['run'] for i in stored['items']], [None, kept])

        _write(self.manager.jobs_dir / doomed / 'config.json', {'datasets': [{'name': 'terminal-bench/terminal-bench-2-1'}]})
        _write(self.manager.jobs_dir / doomed / 'result.json', {'started_at': '2026-11-16T08:00:00Z',
                                                                'finished_at': '2026-11-16T08:30:00Z', 'n_total_trials': 0})
        self.workbench.library.sync()
        self.assertIn(doomed, [j['name'] for j in self.client.request('api/jobs?profile=all')['jobs']])
        self.client.request('api/profile/delete', {'id': record['id']})
        self.assertEqual(self.client.request('api/store')['counts']['profiles'], 0)
        self.assertTrue((self.manager.jobs_dir / doomed).is_dir())
        self.workbench.library.sync()
        self.assertIn(doomed, [j['name'] for j in self.client.request('api/jobs?profile=all')['jobs']])

    def test_a_profile_left_only_in_the_database_drops_a_deleted_job(self):
        record = self.wait_profile(self.client.request('api/profiles/run', self.request())['id'])
        doomed, kept = [item['run'] for item in record['items']]
        self.client.request('api/profile?id=' + record['id'])
        self.manager.profiles.path(record['id']).unlink()

        self.client.request('api/job/delete', {'name': doomed})

        with self.workbench.library.store.read() as tx:
            stored = json.loads(tx.one("SELECT record_json FROM profiles WHERE id = ?", (record['id'],))[0])
        self.assertEqual([i['run'] for i in stored['items']], [None, kept])
        _write(self.manager.jobs_dir / doomed / 'config.json', {'datasets': [{'name': 'terminal-bench/terminal-bench-2-1'}]})
        _write(self.manager.jobs_dir / doomed / 'result.json', {'started_at': '2026-11-16T08:00:00Z',
                                                                'finished_at': '2026-11-16T08:30:00Z', 'n_total_trials': 0})
        self.workbench.library.sync()
        self.client.request('api/profile/delete', {'id': record['id']})
        self.assertTrue((self.manager.jobs_dir / doomed).is_dir())
        self.assertFalse((self.manager.jobs_dir / kept).exists())

    def test_a_harbor_job_still_running_without_a_receipt_is_not_deleted(self):
        job = self.manager.jobs_dir / 'harbor-by-hand'
        _write(job / 'config.json', {'datasets': [{'name': 'terminal-bench/terminal-bench-2-1'}]})
        _write(job / 'result.json', {'started_at': '2026-11-16T08:00:00Z', 'finished_at': None, 'n_total_trials': 1})
        listed = {j['name']: j for j in self.client.request('api/jobs?profile=all')['jobs']}
        self.assertTrue(listed['harbor-by-hand']['running'])
        with self.assertRaisesRegex(ValueError, '先停止'):
            self.client.request('api/job/delete', {'name': 'harbor-by-hand'})
        self.assertTrue(job.is_dir())
        self.assertEqual(self.client.request('api/store')['counts']['jobs'], 1)

    def test_a_running_job_or_one_from_another_jobs_directory_is_not_deleted(self):
        with patch.dict(os.environ, {'FAKE_BENCH_DELAY': '10'}):
            created = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
            deadline = time.monotonic() + 10
            while not (self.manager.profiles.get(created['id'])['items'][0]['run']) and time.monotonic() < deadline:
                self.manager.profiles.advance()
                time.sleep(.05)
            run = self.manager.profiles.get(created['id'])['items'][0]['run']
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and not (self.manager.jobs_dir / run / 'result.json').exists():
                time.sleep(.05)
            with self.assertRaisesRegex(ValueError, '先停止'):
                self.client.request('api/job/delete', {'name': run})
            self.client.request('api/profile/cancel', {'id': created['id']})
            self.wait_profile(created['id'])
        self.client.request('api/profile?id=' + created['id'])
        other = RunManager(self.root / 'jobs-b', self.config)
        shutil.copytree(self.manager.jobs_dir / run, other.jobs_dir / run)
        bench = Workbench(data.Library([other.jobs_dir]), other)
        self.addCleanup(bench.close)
        with self.assertRaisesRegex(ValueError, '请在那个 jobs 目录'):
            bench.delete_job(run)
        self.assertTrue((other.jobs_dir / run).is_dir())
        self.assertTrue((self.manager.jobs_dir / run).is_dir())

    def test_a_profile_whose_files_cannot_be_removed_stays_for_a_retry(self):
        if os.geteuid() == 0:
            self.skipTest('root ignores directory permissions')
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        job = self.manager.jobs_dir / profile['items'][0]['run']
        job.chmod(0o500)
        try:
            with self.assertRaisesRegex(ValueError, '可以重试'):
                self.client.request('api/profile/delete', {'id': profile['id']})
            self.assertTrue(self.manager.profiles.path(profile['id']).exists())
            self.assertEqual(self.client.request('api/profile?id=' + profile['id'])['id'], profile['id'])
        finally:
            job.chmod(0o700)
        self.client.request('api/profile/delete', {'id': profile['id']})
        self.assertFalse(job.exists())
        self.assertEqual(self.client.request('api/store')['counts']['profiles'], 0)

    def test_a_profile_whose_receipts_cannot_be_listed_stays_for_a_retry(self):
        if os.geteuid() == 0:
            self.skipTest('root ignores directory permissions')
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        run = profile['items'][0]['run']
        self.manager.records.chmod(0o300)
        try:
            with self.assertRaisesRegex(ValueError, '可以重试'):
                self.client.request('api/profile/delete', {'id': profile['id']})
        finally:
            self.manager.records.chmod(0o700)
        self.assertTrue((self.manager.jobs_dir / run).is_dir())
        self.assertTrue((self.manager.records / (run + '.json')).exists())
        self.client.request('api/profile/delete', {'id': profile['id']})
        self.assertEqual(list(self.manager.records.glob(run + '.*')), [])
        self.assertEqual(self.client.request('api/store')['counts']['runs'], 0)

    def test_a_failed_database_delete_keeps_the_ended_manifest_for_a_retry(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        self.client.request('api/profile?id=' + profile['id'])
        stale = json.dumps({**profile, 'status': 'queued'})
        with self.workbench.library.store.transaction() as tx:
            tx.execute("UPDATE profiles SET status = 'queued', record_json = ? WHERE id = ?", (stale, profile['id']))
        with patch.object(ingest, 'collect_garbage', side_effect=RuntimeError('database is locked')):
            with self.assertRaisesRegex(RuntimeError, 'locked'):
                self.workbench.delete_profile(profile['id'])
        self.assertTrue(self.manager.profiles.path(profile['id']).exists())
        self.client.request('api/profile/delete', {'id': profile['id']})
        self.assertFalse(self.manager.profiles.path(profile['id']).exists())
        self.assertEqual(self.client.request('api/store')['counts']['profiles'], 0)

    def test_a_profile_deleted_by_its_owner_meanwhile_is_not_deleted_again(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        run = profile['items'][0]['run']
        self.client.request('api/profile?id=' + profile['id'])
        other = RunManager(self.root / 'jobs-b', self.config)
        shutil.copytree(self.manager.jobs_dir / run, other.jobs_dir / run)
        bench = Workbench(data.Library([other.jobs_dir]), other)
        self.addCleanup(bench.close)
        seen = bench.profile_records()
        self.client.request('api/profile/delete', {'id': profile['id']})
        with patch.object(bench, 'profile_records', return_value=seen):
            with self.assertRaisesRegex(ValueError, '不存在'):
                bench.delete_profile(profile['id'])
        self.assertTrue((other.jobs_dir / run).is_dir())

    def test_imports_syncs_and_deletions_of_a_jobs_directory_exclude_each_other(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        library = self.workbench.library
        lock = self.manager.jobs_dir / ingest.ROOT_LOCK
        with ingest.root_lock(self.manager.jobs_dir):
            lock.chmod(0o400)
            importer = threading.Thread(target=ingest.ingest_root, args=(library.store, self.manager.jobs_dir))
            outcome = {}

            def sync_back():
                try:
                    executors.sync_run(self.manager.jobs_dir, 'missing-run', log=lambda text: None)
                except ValueError as exc:
                    outcome['error'] = str(exc)

            syncer = threading.Thread(target=sync_back)
            importer.start()
            syncer.start()
            with self.assertRaisesRegex(ValueError, '稍后重试'):
                self.workbench.delete_profile(profile['id'])
            time.sleep(.3)
            self.assertTrue(importer.is_alive())
            self.assertTrue(syncer.is_alive())
        importer.join(10)
        syncer.join(10)
        self.assertIn('运行不存在', outcome['error'])
        self.assertTrue(self.manager.profiles.path(profile['id']).exists())
        self.client.request('api/profile/delete', {'id': profile['id']})
        self.assertEqual(self.client.request('api/store')['counts']['profiles'], 0)

    def test_a_partly_removed_launch_failure_keeps_its_receipt_for_a_retry(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        atomic_json(self.manager.records / 'launch-failed.json', {'name': 'launch-failed', 'status': 'failed',
                                                                  'profile': profile['id'], 'error': 'OSError'})
        for suffix in ('.log', '.spec'):
            (self.manager.records / ('launch-failed' + suffix)).write_text('x')
        unlink = Path.unlink

        def failing_unlink(path, missing_ok=False):
            if path.name == 'launch-failed.log':
                raise PermissionError('denied')
            unlink(path, missing_ok=missing_ok)

        with patch.object(Path, 'unlink', failing_unlink):
            with self.assertRaisesRegex(ValueError, '可以重试'):
                self.workbench.delete_profile(profile['id'])
        self.assertTrue((self.manager.records / 'launch-failed.json').exists())
        deleted = self.workbench.delete_profile(profile['id'])
        self.assertIn('launch-failed', deleted['runs'])
        self.assertEqual(list(self.manager.records.glob('launch-failed.*')), [])

    def test_a_profile_from_another_jobs_directory_is_refused(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        profile = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        run = profile['items'][0]['run']
        self.client.request('api/profile?id=' + profile['id'])
        other = RunManager(self.root / 'jobs-b', self.config)
        shutil.copytree(self.manager.jobs_dir / run, other.jobs_dir / run)
        bench = Workbench(data.Library([other.jobs_dir]), other)
        self.addCleanup(bench.close)
        with self.assertRaisesRegex(ValueError, '请在那个 jobs 目录'):
            bench.delete_profile(profile['id'])
        self.assertTrue((other.jobs_dir / run).is_dir())
        self.assertTrue((self.manager.jobs_dir / run).is_dir())
        self.assertTrue(self.manager.profiles.path(profile['id']).exists())
        self.assertEqual(self.client.request('api/store')['counts']['profiles'], 1)

    def test_a_modified_frozen_bundle_is_refused(self):
        # The server's scheduler would race the tampering below (create()
        # wakes it); advance by hand instead (wait_profile does).
        self.manager.profiles.stop()
        self.manager.profiles._thread.join(5)
        created = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        target = Path(created['metacodes']['bundle']) / 'bin' / 'metacodes-runner'
        target.chmod(0o755)
        target.write_bytes(b'tampered')
        record = self.wait_profile(created['id'])
        self.assertEqual(record['items'][0]['status'], 'failed')
        self.assertIn('已被修改', record['items'][0]['error'])
        self.assertEqual(self.manager.runs(), [])

    def git_unit(self, commit, repo):
        unit = builds.unit_path(self.root, commit)
        shutil.copytree(self.root / 'bundle', unit)
        atomic_json(unit / 'manifest.json', {'target': {'os': 'linux'}, 'source': {'commit': commit, 'dirty': False}})
        atomic_json(unit.parent / (unit.name + '.json'),
                    {'ref': 'main', 'commit': commit, 'version': '0.0.0-dev', 'built_at': 'now',
                     'source_id': builds.source_id(repo), 'trust_policy': builds.TRUST_POLICY})
        return unit.name

    def test_published_releases_are_listed_and_downloaded_when_used(self):
        release, _ = release_fixture(self.root / 'release')
        self.addCleanup(release.server_close)
        self.addCleanup(release.shutdown)
        base = f'http://127.0.0.1:{release.server_port}'
        asset = {'name': 'metacodes-9.9.9-x86_64-linux-gnu.tar.gz'}
        (self.root / 'release' / 'site' / 'releases.json').write_text(json.dumps([
            {'tag_name': '9.9.9', 'assets': [asset]},
            {'tag_name': '9.9.8', 'assets': [{'name': 'metacodes-9.9.8-x86_64-macos.tar.gz'}]},
            {'tag_name': '10.0.0', 'draft': True, 'assets': [asset]}]))
        env = patch.dict(os.environ, {'METACODES_RELEASES_API': base + '/releases.json',
                                      'METACODES_RELEASE_BASE': base})
        env.start()
        self.addCleanup(env.stop)
        name = 'metacodes-9.9.9-x86_64-linux-gnu'

        def listed():
            return [(b['id'], b['kind'], b['downloaded'], b['current'])
                    for b in self.client.request('api/workbench')['bundles']]

        self.assertEqual(listed(), [('bundle', 'build', True, True), (name, 'release', False, False)])
        created = self.client.request('api/profiles/run', self.request(bundle=name))
        self.assertEqual(created['metacodes']['source_bundle'], str(self.root / 'bundles' / name))
        self.assertEqual(created['metacodes']['commit'], 'feedfacecafe')
        self.assertEqual(listed(), [('bundle', 'build', True, True), (name, 'release', True, False)])

    def test_published_agentcore_releases_are_listed_downloaded_and_frozen(self):
        release, _ = release_fixture(self.root / 'agentcore-release', version='agentcore-v9.9.9')
        self.addCleanup(release.server_close)
        self.addCleanup(release.shutdown)
        base = f'http://127.0.0.1:{release.server_port}'
        asset = {'name': 'metask-agentcore-9.9.9-x86_64-linux-gnu.tar.gz'}
        (self.root / 'agentcore-release' / 'site' / 'releases.json').write_text(json.dumps([
            {'tag_name': 'agentcore-v9.9.9', 'assets': [asset]},
            {'tag_name': 'agentcore-v0.21.1', 'assets': [{'name': 'metask-agentcore-0.21.1-x86_64-linux-gnu.tar.gz'}]},
            {'tag_name': 'agentcore-v9.9.8', 'assets': [{'name': 'metask-agentcore-9.9.8-aarch64-macos.tar.gz'}]}]))
        env = patch.dict(os.environ, {'METACODES_RELEASES_API': base + '/releases.json',
                                      'METACODES_RELEASE_BASE': base})
        env.start()
        self.addCleanup(env.stop)
        name = 'metask-agentcore-9.9.9-x86_64-linux-gnu'

        def listed():
            return [(b['id'], b['label'], b['kind'], b['version'], b['downloaded'])
                    for b in self.client.request('api/workbench')['bundles']]

        self.assertIn((name, 'agentcore-v9.9.9', 'release', 'agentcore-v9.9.9', False), listed())
        self.assertNotIn('metask-agentcore-0.21.1-x86_64-linux-gnu', [entry[0] for entry in listed()])
        created = self.client.request('api/profiles/run', self.request(bundle=name))
        frozen = Path(created['metacodes']['bundle'])
        self.assertEqual(created['metacodes']['source_bundle'], str(self.root / 'bundles' / name))
        self.assertEqual(created['metacodes']['release'], '9.9.9')
        self.assertEqual(created['metacodes']['executable'], 'metacodes-runner')
        self.assertEqual(created['metacodes']['binary_sha256'],
                         hashlib.sha256((frozen / 'bin' / 'metacodes-runner').read_bytes()).hexdigest())
        self.assertFalse((frozen / 'bin' / 'metacodes').exists())
        self.assertIn((name, 'agentcore-v9.9.9', 'release', 'agentcore-v9.9.9', True), listed())
        self.assertEqual(sum(1 for entry in listed() if entry[0] == name), 1)

    def test_profile_executable_pinning_matches_frozen_digest_and_harbor_argv(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join(5)
        dual = self.root / 'bundles' / 'metacodes-0.18.1-x86_64-linux-gnu'
        shutil.copytree(self.root / 'bundle', dual)
        (dual / 'bin' / 'metacodes-runner').write_bytes(b'#!/bin/sh\necho runner-binary\n')
        (dual / 'bin' / 'metacodes-runner').chmod(0o755)
        (dual / 'bin' / 'metacodes').write_bytes(b'#!/bin/sh\necho cli-binary\n')
        (dual / 'bin' / 'metacodes').chmod(0o755)
        runner_profile = self.client.request('api/profiles/run', self.request(bundle=dual.name))
        self.assertEqual(runner_profile['metacodes']['executable'], 'metacodes-runner')
        self.assertEqual(runner_profile['metacodes']['binary_sha256'],
                         hashlib.sha256((dual / 'bin' / 'metacodes-runner').read_bytes()).hexdigest())
        with patch.dict(os.environ, {'METACODES_HARBOR_EXECUTABLE': 'metacodes'}):
            cli_profile = self.client.request('api/profiles/run', self.request(bundle=dual.name))
            self.assertNotEqual(cli_profile['id'], runner_profile['id'])
            self.assertEqual(cli_profile['metacodes']['executable'], 'metacodes')
            self.assertEqual(cli_profile['metacodes']['binary_sha256'],
                             hashlib.sha256((dual / 'bin' / 'metacodes').read_bytes()).hexdigest())
            self.manager.profiles.advance()
        runner_done = self.wait_profile(runner_profile['id'])
        cli_done = self.wait_profile(cli_profile['id'])
        for item in runner_done['items']:
            argv = json.loads((self.manager.jobs_dir / item['run'] / 'argv.json').read_text())
            self.assertIn('executable=metacodes-runner', argv)
        for item in cli_done['items']:
            argv = json.loads((self.manager.jobs_dir / item['run'] / 'argv.json').read_text())
            self.assertIn('executable=metacodes', argv)

        cli_only = self.root / 'bundles' / 'metacodes-0.15.0-x86_64-linux-gnu'
        shutil.copytree(dual, cli_only)
        (cli_only / 'bin' / 'metacodes-runner').unlink()
        self.assertNotIn(cli_only.name, [b['id'] for b in self.client.request('api/workbench')['bundles']])
        with patch.dict(os.environ, {'METACODES_HARBOR_EXECUTABLE': 'metacodes'}):
            self.assertIn(cli_only.name, [b['id'] for b in self.client.request('api/workbench')['bundles']])
            created = self.client.request('api/profiles/run', self.request(bundle=cli_only.name))
        self.assertEqual(created['metacodes']['executable'], 'metacodes')
        self.assertEqual(created['metacodes']['binary_sha256'],
                         hashlib.sha256((cli_only / 'bin' / 'metacodes').read_bytes()).hexdigest())
        done = self.wait_profile(created['id'])
        self.assertEqual(done['status'], 'finished', done)
        for item in done['items']:
            argv = json.loads((self.manager.jobs_dir / item['run'] / 'argv.json').read_text())
            self.assertIn('executable=metacodes', argv)

    def test_git_bundle_is_offered_only_while_its_repository_is_configured(self):
        unit = self.git_unit('a' * 40, 'https://example.com/fork.git')
        cfg = json.loads(self.config.read_text())

        def listed():
            return [b['id'] for b in self.client.request('api/workbench')['bundles']]

        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/fork.git'})
        self.assertIn(unit, listed())
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/official.git'})
        self.assertNotIn(unit, listed())
        with self.assertRaisesRegex(ValueError, '版本'):
            self.client.request('api/profiles/run', self.request(bundle=unit))
        self.assertFalse((self.root / 'bundles' / 'frozen').exists())
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/fork.git'})
        created = self.client.request('api/profiles/run', self.request(bundle=unit))
        self.assertEqual(Path(created['metacodes']['bundle']).parent, self.root / 'bundles' / 'frozen')

    def test_default_git_bundle_is_checked_before_a_single_run_is_recorded(self):
        unit = self.git_unit('b' * 40, 'https://example.com/fork.git')
        cfg = json.loads(self.config.read_text())
        atomic_json(self.config, {**cfg, 'bundle': str(self.root / 'bundles' / unit),
                                  'source_repo': 'https://example.com/official.git'})
        run = {'model': 'tokenjoy/test-model', 'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}
        with self.assertRaisesRegex(ValueError, 'source_repo 没有验证'):
            self.client.request('api/runs', run)
        self.assertEqual(self.manager.runs(), [])

    def test_a_verified_git_bundle_alone_runs_a_profile(self):
        unit = self.git_unit('c' * 40, 'https://example.com/fork.git')
        cfg = {k: v for k, v in json.loads(self.config.read_text()).items() if k != 'bundle'}
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/fork.git'})
        catalog = self.client.request('api/workbench')
        self.assertEqual(catalog['harbor_reasons'], [])
        self.assertEqual([b['id'] for b in catalog['bundles']], [unit])
        created = self.client.request('api/profiles/run', self.request(bundle=unit))
        final = self.wait_profile(created['id'])
        self.assertEqual(final['status'], 'finished', final)
        frozen = created['metacodes']['bundle']
        for item in final['items']:
            spec = json.loads((self.manager.jobs_dir / '.bench-runs' / (item['run'] + '.spec')).read_text())
            self.assertEqual(spec['bundle'], frozen)

    def test_frozen_git_bundle_runs_after_the_original_is_archived(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        unit = self.git_unit('d' * 40, 'https://example.com/fork.git')
        cfg = {k: v for k, v in json.loads(self.config.read_text()).items() if k != 'bundle'}
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/fork.git'})
        created = self.client.request('api/profiles/run', self.request(bundle=unit))
        archive = self.root / 'archive'
        archive.mkdir()
        original = self.root / 'bundles' / unit
        build_info = builds.build_info

        def archive_after_read(path, *args, **kwargs):
            info = build_info(path, *args, **kwargs)
            if path == original and info:
                original.rename(archive / unit)
                record = original.with_suffix('.json')
                record.rename(archive / record.name)
            return info

        with patch.object(builds, 'build_info', side_effect=archive_after_read):
            self.manager.profiles.advance()
        self.assertTrue((archive / unit).is_dir())
        self.assertTrue((archive / (unit + '.json')).is_file())
        final = self.wait_profile(created['id'])
        self.assertEqual(final['status'], 'finished', final)
        self.assertEqual([i['status'] for i in final['items']], ['finished', 'finished'], final['items'])
        for item in final['items']:
            argv = json.loads((self.manager.jobs_dir / item['run'] / 'argv.json').read_text())
            self.assertIn('bundle=' + created['metacodes']['bundle'], argv)

    def test_frozen_git_bundle_is_refused_after_a_repository_switch(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join(5)
        unit = self.git_unit('e' * 40, 'https://example.com/fork.git')
        cfg = json.loads(self.config.read_text())
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/fork.git'})
        created = self.client.request('api/profiles/run', self.request(bundle=unit))
        atomic_json(self.config, {**cfg, 'source_repo': 'https://example.com/official.git'})
        final = self.wait_profile(created['id'], statuses=('finished', 'failed', 'cancelled'))
        self.assertTrue(all('source_repo 没有验证' in (i['error'] or '') for i in final['items']), final)
        self.assertEqual(self.manager.runs(), [])

    def test_default_bundle_is_judged_by_its_resolved_path(self):
        unit = self.git_unit('f' * 40, 'https://example.com/fork.git')
        link = self.root / 'current-bundle'
        link.symlink_to(self.root / 'bundles' / unit)
        cfg = json.loads(self.config.read_text())
        atomic_json(self.config, {**cfg, 'bundle': str(link), 'source_repo': 'https://example.com/official.git'})
        run = {'model': 'tokenjoy/test-model', 'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}
        with self.assertRaisesRegex(ValueError, 'source_repo 没有验证'):
            self.client.request('api/runs', run)
        self.assertEqual(self.manager.runs(), [])

    def test_default_git_bundle_is_named_by_its_own_manifest(self):
        new = '1' * 40
        unit = self.git_unit(new, 'https://example.com/fork.git')
        cfg = json.loads(self.config.read_text())
        atomic_json(self.config, {**cfg, 'bundle': str(self.root / 'bundles' / unit),
                                  'source_repo': 'https://example.com/fork.git',
                                  'bundle_source': {'kind': 'checkout-overlay', 'commit': '0' * 12,
                                                    'base_release': '0.12.0'}})
        listed = self.client.request('api/workbench')['bundles']
        self.assertEqual([(b['id'], b['commit'], b['current']) for b in listed], [(unit, new, True)])
        run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'suite': 'terminal-bench-2.1',
                                               'tasks': ['fix-git']})
        self.assertEqual(run['metacodes']['commit'], new)
        wait_run(self.manager, run['name'])
        created = self.client.request('api/profiles/run', self.request())
        self.assertEqual((created['metacodes']['commit'], created['metacodes']['git']['commit']), (new, new))

    def test_run_record_names_the_bundle_the_worker_uses(self):
        new = '2' * 40
        unit = self.root / 'bundles' / self.git_unit(new, 'https://example.com/fork.git')
        link = self.root / ('metacodes-dev-' + '0' * 12 + '-overlay')
        link.symlink_to(unit)
        cfg = json.loads(self.config.read_text())
        run = {'model': 'tokenjoy/test-model', 'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}
        with patch.dict(os.environ, {'HOME': str(self.root)}):
            for default in (str(link), '~/bundles/' + unit.name):
                with self.subTest(default=default):
                    atomic_json(self.config, {**cfg, 'bundle': default, 'source_repo': 'https://example.com/fork.git'})
                    record = self.client.request('api/runs', run)
                    profile = self.manager.profiles.get(record['profile'])
                    self.assertEqual((record['metacodes']['commit'], profile['metacodes']['source_bundle']),
                                     (new, str(unit)))
                    spec = json.loads((self.manager.jobs_dir / '.bench-runs' / (record['name'] + '.spec')).read_text())
                    self.assertEqual(spec['bundle'], profile['metacodes']['bundle'])
                    wait_run(self.manager, record['name'])

    def test_bundle_flag_drops_the_previous_bundle_source(self):
        state = self.root / 'cli-state'
        (state / 'bench').mkdir(parents=True)
        atomic_json(state / 'bench' / 'workbench.json',
                    {'bundle_source': {'kind': 'checkout-overlay', 'commit': '0' * 12}})
        with patch('sys.stdout', io.StringIO()):
            cli.main(['info', '--state-dir', str(state), '--bundle', str(self.root / 'bundle'), '--json'])
        saved = json.loads((state / 'bench' / 'workbench.json').read_text())
        self.assertEqual(saved['bundle'], str((self.root / 'bundle').resolve()))
        self.assertNotIn('bundle_source', saved)
        source = {'kind': 'checkout-overlay', 'commit': 'worktree', 'base_release': '0.12.0'}
        atomic_json(state / 'bench' / 'workbench.json', {**saved, 'bundle_source': source})
        with patch('sys.stdout', io.StringIO()):
            cli.main(['info', '--state-dir', str(state), '--bundle', str(self.root / 'bundle'), '--json'])
        self.assertEqual(json.loads((state / 'bench' / 'workbench.json').read_text())['bundle_source'], source)

    def test_one_queue_runs_every_dataset_with_each_model(self):
        native = self.root / 'provider.json'
        config = json.loads(native.read_text())
        config['custom_providers']['tokenjoy']['models'].append({'request_model_id': 'other-model'})
        atomic_json(native, config)
        models = ['tokenjoy/test-model', 'tokenjoy/other-model']
        request = {k: v for k, v in self.request(models=models).items() if k != 'model'}
        created = self.client.request('api/profiles/run', request)
        self.assertEqual([(i['suite'], i['model']) for i in created['items']],
                         [('terminal-bench-2.1', models[0]), ('terminal-bench-2.1', models[1]),
                          ('terminal-bench-2.0', models[0]), ('terminal-bench-2.0', models[1])])
        self.wait_profile(created['id'])
        view = self.client.request('api/profile?id=' + created['id'])
        self.assertEqual(sorted(m['model'] for m in view['by_model']), sorted(models))
        self.assertEqual([m['summary']['trials'] for m in view['by_model']], [2, 2])
        self.assertEqual(len(view['tasks']), 4)
        self.assertEqual(view['summary']['tasks_attempted'], 4)
        self.assertEqual([m['summary']['first_tasks'] for m in view['by_model']], [2, 2])
        for override in ({'models': []}, {'models': models, 'model': models[0]}, {'models': [models[0]] * 2},
                         {'models': 'tokenjoy/test-model'}, {'models': ['tokenjoy/missing']}):
            with self.subTest(override=override), self.assertRaises(ValueError):
                request = {k: v for k, v in self.request(**override).items() if k != 'model' or 'model' in override}
                self.client.request('api/profiles/run', request)

    def test_submission_controls_affect_only_the_selected_submission(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        first = self.client.request('api/profiles/run', self.request())
        pid = first['id']
        group = first['items'][0]['submission']
        self.assertEqual([i['submission'] for i in first['items']], [group, group])
        self.client.request('api/concurrency', {'concurrency': 1})
        self.client.request('api/profiles/run', self.request(profile=pid))
        with patch.dict(os.environ, {'FAKE_BENCH_RELEASE_FILE': str(self.root / 'hold-first')}):
            self.manager.profiles.advance()
            command = {'id': pid, 'submission': group}
            self.client.request('api/profile/submission', {**command, 'action': 'cancel'})
        ended = self.wait_profile(pid)
        self.assertEqual(ended['items'][0]['status'], 'cancelled')
        self.assertEqual([i['status'] for i in ended['items'][1:]], ['skipped', 'finished', 'finished'])
        self.assertNotEqual(group, ended['items'][2]['submission'])
        again = self.client.request('api/profile/item', {'id': pid, 'index': 1, 'action': 'run'})
        self.assertEqual(len(again['items']), 4)
        self.assertEqual((again['items'][1]['submission'], again['items'][1]['status']), (group, 'pending'))
        self.wait_profile(pid)
        replay = self.client.request('api/profile/submission', {**command, 'action': 'run'})
        self.assertEqual([(i['index'], i['submission'], i['status']) for i in replay['items']],
                         [(0, group, 'pending'), (1, group, 'pending'),
                          (2, ended['items'][2]['submission'], 'finished'), (3, ended['items'][3]['submission'], 'finished')])
        self.assertEqual(replay['items'][0]['previous_runs'], [ended['items'][0]['run']])

    def test_requeuing_the_first_row_leaves_the_waiting_dataset_first(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        created = self.client.request('api/profiles/run', self.request())
        self.client.request('api/concurrency', {'concurrency': 1})
        args = {'id': created['id'], 'index': 0}
        self.client.request('api/profile/item', {**args, 'action': 'cancel'})
        self.client.request('api/profile/item', {**args, 'action': 'run'})
        self.manager.profiles.advance()
        items = self.manager.profiles.get(created['id'])['items']
        self.assertEqual([item['status'] for item in items], ['pending', 'running'])
        self.wait_profile(created['id'])

    def test_resume_and_run_update_item_in_place_and_preserve_prior_results(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        created = self.client.request('api/profiles/run', self.request(
            items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git', 'cancel-async-tasks']}]))
        pid = created['id']
        run_a = 'bench-resumed-a'
        job_a = self.manager.jobs_dir / run_a
        _write(job_a / 'config.json', {'agents': [{'model_name': 'tokenjoy/test-model'}], 'n_attempts': 1})
        _write(job_a / 'result.json', {'started_at': '2026-11-16T00:00:00Z', 'finished_at': None,
                                       'n_total_trials': 2})
        _write(job_a / 'fix-git__a' / 'config.json', {})
        _write(job_a / 'fix-git__a' / 'result.json', {
            'task_name': 'terminal-bench/fix-git', 'started_at': '2026-11-16T00:00:00Z',
            'finished_at': '2026-11-16T00:00:30Z', 'verifier_result': {'rewards': {'reward': 1.0}}})
        _write(job_a / 'cancel-async-tasks__a' / 'config.json', {})
        _write(job_a / 'cancel-async-tasks__a' / 'result.json', {
            'task_name': 'terminal-bench/cancel-async-tasks', 'started_at': '2026-11-16T00:00:30Z',
            'finished_at': None})
        atomic_json(self.manager.records / (run_a + '.json'), {
            'name': run_a, 'status': 'interrupted', 'profile': pid, 'suite': 'terminal-bench-2.1',
            'model': 'tokenjoy/test-model', 'finished_at': '2026-11-16T00:01:00Z'})
        record = self.manager.profiles.get(pid)
        record['status'] = 'finished'
        record['items'][0].update(status='interrupted', run=run_a, error='执行进程已停止更新，请检查运行日志',
                                  queued_at='2026-01-01T00:00:00Z', concurrency=7,
                                  started_at='2026-11-16T00:00:00Z', finished_at='2026-11-16T00:01:00Z')
        self.manager.profiles.save(record)

        resumed = self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'resume'})
        self.assertEqual(len(resumed['items']), 1)
        item = resumed['items'][0]
        self.assertGreater(item['queued_at'], record['items'][0]['queued_at'])
        self.assertEqual((item['status'], item['run'], item['resumed_runs'], item['resume_tasks_count']),
                         ('pending', None, [run_a], 1))
        self.assertEqual(item['tasks'], ['fix-git', 'cancel-async-tasks'])
        self.assertEqual(self.manager.profiles.get(pid)['items'][0]['request']['tasks'], ['cancel-async-tasks'])

        pending_view = self.client.request('api/profile?id=' + pid)
        self.assertEqual(pending_view['items'][0]['job']['planned'], 2)
        self.assertEqual(pending_view['items'][0]['job']['summary']['counts']['pass'], 1)
        self.assertEqual(pending_view['progress'], {'done': 1, 'planned': 2})

        self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'cancel'})
        cancelled = self.manager.profiles.get(pid)['items'][0]
        self.assertEqual((cancelled['status'], cancelled['resumed_runs']), ('skipped', [run_a]))
        again_resumed = self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'resume'})
        self.assertEqual(len(again_resumed['items']), 1)
        self.assertEqual(again_resumed['items'][0]['resumed_runs'], [run_a])
        self.assertEqual(self.manager.profiles.get(pid)['items'][0]['request']['tasks'], ['cancel-async-tasks'])

        ended = self.wait_profile(pid)
        self.assertEqual(len(ended['items']), 1)
        run_b = ended['items'][0]['run']
        argv_b = json.loads((self.manager.jobs_dir / run_b / 'argv.json').read_text())
        self.assertIn('terminal-bench/cancel-async-tasks', argv_b)
        self.assertNotIn('terminal-bench/fix-git', argv_b)
        _write(self.manager.jobs_dir / run_b / 'cancel-async-tasks__b' / 'config.json', {})
        _write(self.manager.jobs_dir / run_b / 'cancel-async-tasks__b' / 'result.json', {
            'task_name': 'terminal-bench/cancel-async-tasks', 'started_at': '2026-11-16T00:02:00Z',
            'finished_at': '2026-11-16T00:02:30Z', 'verifier_result': {'rewards': {'reward': 1.0}}})
        shutil.rmtree(self.manager.jobs_dir / run_b / 'fix-git__fake')
        self.workbench.library.sync()

        view = self.client.request('api/profile?id=' + pid)
        self.assertEqual(len(view['items']), 1)
        self.assertEqual(view['items'][0]['job']['planned'], 2)
        self.assertEqual(view['items'][0]['job']['summary']['counts']['pass'], 2)
        self.assertEqual({t['task']: t['job'] for t in view['tasks']},
                         {'fix-git': run_a, 'cancel-async-tasks': run_b})
        with self.assertRaisesRegex(ValueError, '没有要运行的题'):
            self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'resume'})

        pin = {'id': pid, 'suite': 'terminal-bench-2.1', 'model': 'tokenjoy/test-model', 'run': run_a}
        self.client.request('api/profile/authoritative', pin)
        selected = self.client.request('api/profile?id=' + pid)
        self.assertEqual({t['job'] for t in selected['tasks']}, {run_a})
        self.assertEqual({j['name'] for j in selected['items'][0]['result_jobs']}, {run_a, run_b})
        self.assertTrue(self.client.request('api/job?name=' + run_a)['authoritative'])
        full = self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'run'})
        self.assertEqual(full['authoritative'], {pin['suite']: {pin['model']: run_a}})
        self.assertEqual(len(full['items']), 1)
        self.assertEqual(full['items'][0]['previous_runs'], [run_a, run_b])
        self.assertNotIn('resumed_runs', full['items'][0])
        self.assertEqual(self.manager.profiles.get(pid)['items'][0]['request']['tasks'],
                         ['fix-git', 'cancel-async-tasks'])
        final = self.wait_profile(pid)
        run_c = final['items'][0]['run']
        argv_c = json.loads((self.manager.jobs_dir / run_c / 'argv.json').read_text())
        self.assertIn('terminal-bench/fix-git', argv_c)
        self.assertIn('terminal-bench/cancel-async-tasks', argv_c)

        self.workbench.library.sync()
        self.assertEqual({t['job'] for t in self.client.request('api/profile?id=' + pid)['tasks']}, {run_a})
        self.client.request('api/job/delete', {'name': run_a})
        after_delete = self.manager.profiles.get(pid)
        self.assertNotIn('authoritative', after_delete)
        self.assertEqual(after_delete['items'][0]['previous_runs'], [run_b])
        stored = next(r for r in self.workbench.library.profile_records() if r['id'] == pid)
        self.assertNotIn('authoritative', stored)
        self.assertEqual(stored['items'][0]['previous_runs'], [run_b])

        deleted = self.client.request('api/profile/delete', {'id': pid})
        self.assertEqual(sorted(deleted['runs']), sorted([run_b, run_c]))

    def test_resume_uses_worker_summary_and_refuses_cancelling_profile(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        created = self.client.request('api/profiles/run', self.request(
            attempts=2,
            items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git', 'cancel-async-tasks']}]))
        pid = created['id']
        run_w = 'bench-worker-a'
        from bench.harbor.bench import results
        base = {'phases': {}, 'cause': None, 'elapsed_s': 1.0, 'total_tokens': 10, 'input_tokens': 5,
                'output_tokens': 5, 'cache_tokens': 0, 'cache_creation_tokens': 0, 'cost_usd': None,
                'turns': 1, 'tool_calls': 0}
        done_rows = [{**base, 'trial': 'fix-git__1', 'task': 'fix-git', 'status': 'pass', 'reward': 1.0},
                     {**base, 'trial': 'fix-git__2', 'task': 'fix-git', 'status': 'fail', 'reward': 0.0}]
        partial_rows = [{**base, 'trial': 'cancel-async-tasks__1', 'task': 'cancel-async-tasks', 'status': 'pass', 'reward': 1.0},
                        {**base, 'trial': 'cancel-async-tasks__2', 'task': 'cancel-async-tasks', 'status': 'running', 'reward': None}]
        snapshot = {
            'store_id': '0' * 32, 'source': '/remote/jobs/' + run_w,
            'view': {'name': run_w, 'agent': 'MetacodesAgent', 'model': 'tokenjoy/test-model',
                     'dataset': 'terminal-bench-2-1', 'attempts': 2, 'concurrency': 1, 'planned': 4,
                     'started_at': '2026-11-16T00:00:00Z', 'finished_at': None, 'running': True,
                     'wall_s': 30.0, 'summary': results.aggregate(done_rows + partial_rows)},
            'tasks': {'fix-git': results.aggregate(done_rows),
                      'cancel-async-tasks': results.aggregate(partial_rows)},
        }
        atomic_json(self.manager.records / (run_w + '.json'), {
            'name': run_w, 'status': 'interrupted', 'profile': pid, 'suite': 'terminal-bench-2.1',
            'model': 'tokenjoy/test-model', 'result_owner': 'gpu', 'finished_at': '2026-11-16T00:01:00Z',
            'worker_summary': snapshot})
        record = self.manager.profiles.get(pid)
        record['status'] = 'cancelling'
        record['items'][0].update(status='interrupted', run=run_w)
        self.manager.profiles.save(record)
        with self.assertRaisesRegex(ValueError, '正在停止'):
            self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'resume'})
        record['status'] = 'finished'
        self.manager.profiles.save(record)
        resumed = self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'resume'})
        self.assertEqual(len(resumed['items']), 1)
        self.assertEqual(resumed['items'][0]['resume_tasks_count'], 1)
        self.assertEqual(self.manager.profiles.get(pid)['items'][0]['request']['tasks'], ['cancel-async-tasks'])

    def test_rerunning_an_earlier_item_makes_its_new_run_latest_over_later_items(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        first = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        pid = first['id']
        run_a = first['items'][0]['run']
        second = self.wait_profile(self.client.request('api/profiles/run', {**one, 'profile': pid, 'name': None})['id'])
        run_b = second['items'][1]['run']
        _write(self.manager.jobs_dir / run_b / 'fix-git__fake' / 'result.json', {
            'task_name': 'terminal-bench/fix-git', 'started_at': '2026-11-16T00:00:00Z',
            'finished_at': '2026-11-16T00:01:00Z', 'verifier_result': {'rewards': {'reward': 0.0}}})
        self.workbench.library.sync()
        before = self.client.request('api/profile?id=' + pid)
        self.assertEqual(before['tasks'][0]['job'], run_b)
        self.assertEqual(before['summary']['counts']['fail'], 1)

        self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'run'})
        after_record = self.wait_profile(pid)
        self.assertEqual(len(after_record['items']), 2)
        run_c = after_record['items'][0]['run']
        self.assertEqual(after_record['items'][1]['run'], run_b)
        self.workbench.library.sync()

        view = self.client.request('api/profile?id=' + pid)
        self.assertEqual(view['tasks'][0]['job'], run_c)
        self.assertEqual(view['tasks'][0]['history'], [run_a, run_b])
        self.assertEqual((view['summary']['counts']['pass'], view['summary']['counts']['fail']), (1, 0))
        scoped = self.client.request('api/jobs?profile=' + pid)
        card = next(p for p in scoped['profiles'] if p['id'] == pid)
        self.assertEqual((card['summary']['counts']['pass'], card['summary']['counts']['fail']), (1, 0))

    def test_archived_failed_run_with_finished_harbor_view_still_preserves_earlier_pass(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.client.request('api/profiles/run', one)
        pid = created['id']
        run_a, run_b = 'bench-pass-a', 'bench-fail-b'
        for name, reward in ((run_a, {'reward': 1.0}), (run_b, None)):
            job = self.manager.jobs_dir / name
            _write(job / 'config.json', {'agents': [{'model_name': 'tokenjoy/test-model'}], 'n_attempts': 1})
            _write(job / 'result.json', {'started_at': '2026-11-16T00:00:00Z', 'finished_at': '2026-11-16T00:01:00Z',
                                         'n_total_trials': 1})
            _write(job / 'fix-git__x' / 'config.json', {})
            _write(job / 'fix-git__x' / 'result.json', {
                'task_name': 'terminal-bench/fix-git', 'started_at': '2026-11-16T00:00:00Z',
                'finished_at': '2026-11-16T00:01:00Z',
                **({'verifier_result': {'rewards': reward}} if reward else {})})
        atomic_json(self.manager.records / (run_a + '.json'), {
            'name': run_a, 'status': 'finished', 'profile': pid, 'suite': 'terminal-bench-2.1',
            'model': 'tokenjoy/test-model', 'finished_at': '2026-11-16T00:01:00Z'})
        atomic_json(self.manager.records / (run_b + '.json'), {
            'name': run_b, 'status': 'failed', 'profile': pid, 'suite': 'terminal-bench-2.1',
            'model': 'tokenjoy/test-model', 'finished_at': '2026-11-16T00:02:00Z', 'error': 'harbor exited 1'})
        record = self.manager.profiles.get(pid)
        record['status'] = 'finished'
        record['next_run_seq'] = 2
        record['items'][0].update(status='failed', run=run_b, previous_runs=[run_a],
                                  run_seqs={run_a: 0, run_b: 1}, run_statuses={run_a: 'finished'},
                                  error='harbor exited 1', finished_at='2026-11-16T00:02:00Z')
        self.manager.profiles.save(record)
        self.workbench.library.sync()

        before = self.client.request('api/profile?id=' + pid)
        self.assertEqual((before['summary']['counts']['pass'], before['summary']['counts']['invalid']), (1, 0))
        self.assertEqual(before['tasks'][0]['job'], run_a)
        self.assertEqual(self.client.request('api/job?name=' + run_b)['execution_status'], 'failed')

        self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'run'})
        queued = self.client.request('api/profile?id=' + pid)
        self.assertEqual((queued['summary']['counts']['pass'], queued['summary']['counts']['invalid']), (1, 0))
        self.assertEqual(queued['tasks'][0]['job'], run_a)
        self.assertEqual(self.manager.profiles.get(pid)['items'][0]['run_statuses'][run_b], 'failed')

        with patch.object(self.manager, 'launch', side_effect=ValueError('launch blocked')):
            self.manager.profiles.advance()
        failed_launch = self.client.request('api/profile?id=' + pid)
        self.assertEqual(failed_launch['items'][0]['status'], 'failed')
        self.assertIsNone(failed_launch['items'][0]['run'])
        self.assertEqual((failed_launch['summary']['counts']['pass'], failed_launch['summary']['counts']['invalid']), (1, 0))
        self.assertEqual(failed_launch['tasks'][0]['job'], run_a)
        scoped = self.client.request('api/jobs?profile=' + pid)
        card = next(p for p in scoped['profiles'] if p['id'] == pid)
        self.assertEqual((card['summary']['counts']['pass'], card['summary']['counts']['invalid']), (1, 0))

    def test_delete_submission_preserves_other_item_handles(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        first = self.client.request('api/profiles/run', self.request())
        pid = first['id']
        command = {'id': pid, 'submission': first['items'][0]['submission']}
        def action(name):
            return self.client.request('api/profile/submission', {**command, 'action': name})
        self.client.request('api/profiles/run', self.request(profile=pid))
        with self.assertRaisesRegex(ValueError, '请先取消'):
            action('delete')
        action('cancel')
        remaining = action('delete')['items']
        self.assertEqual([item['index'] for item in remaining], [2, 3])
        with self.assertRaisesRegex(ValueError, '评测集不存在'):
            self.client.request('api/profile/item', {'id': pid, 'index': 0, 'action': 'cancel'})
        self.client.request('api/profile/item', {'id': pid, 'index': 2, 'action': 'cancel'})
        self.assertEqual([i['status'] for i in self.manager.profiles.get(pid)['items']], ['skipped', 'pending'])

    def test_old_queued_auto_retry_is_cancelled_and_its_original_replayed_once(self):
        self.manager.profiles.stop()
        self.manager.profiles._thread.join()
        manager = self.manager.profiles
        record = manager.queue(self.request())
        first, waiting = record['items']
        for item in record['items']:
            del item['submission']
        first.update(status='finished', finished_at='2026-01-01T10:05:00Z')
        first['queued_at'] = waiting['queued_at'] = '2026-01-01T10:00:00Z'
        separate = {**first, 'status': 'pending', 'finished_at': None, 'queued_at': '2026-01-01T10:03:00Z'}
        retry = {**separate, 'auto_rerun': 1, 'queued_at': '2026-01-01T10:05:01Z'}
        record['items'].extend([separate, retry])
        manager.save(record)
        visible = self.workbench.profile(record['id'])['items']
        group = visible[0]['submission']
        self.assertEqual(visible[-1]['submission'], group)
        self.assertTrue(visible[-1]['retry'])
        command = {'id': record['id'], 'submission': group}
        stopped = self.client.request('api/profile/submission', {**command, 'action': 'cancel'})
        self.assertEqual([i['status'] for i in stopped['items']], ['finished', 'skipped', 'pending', 'skipped'])
        replay = self.client.request('api/profile/submission', {**command, 'action': 'run'})
        self.assertEqual([i['status'] for i in replay['items']], ['pending', 'pending', 'pending', 'skipped'])
        self.assertNotIn('previous_runs', replay['items'][1])
        retry_only = manager.get(record['id'])
        retry_only['items'] = [{**retry_only['items'][-1], 'submission': 'retry-only', 'status': 'skipped'}]
        manager.save(retry_only)
        with self.assertRaisesRegex(ValueError, '没有可重跑'):
            self.client.request('api/profile/submission', {'id': record['id'], 'submission': 'retry-only', 'action': 'run'})

    def test_models_that_ran_different_tasks_are_also_compared_on_the_common_ones(self):
        def entry(status):
            return (None, 'job', [{'task': 't', 'status': status}])
        def summarize(rows):
            return {'trials': len(rows), 'counts': {'pass': sum(r['status'] == 'pass' for r in rows)}}
        summarized = patch.object(workbench_module.data, 'summarize', side_effect=summarize)
        summarized.start()
        self.addCleanup(summarized.stop)
        latest = {('s', 'a', 'x'): entry('pass'), ('s', 'a', 'y'): entry('fail'), ('s', 'b', 'x'): entry('fail')}
        by_model, common = workbench_module.model_comparison(latest)
        self.assertEqual(common, 1)
        self.assertEqual([(m['model'], m['tasks'], m['summary']['trials']) for m in by_model], [('a', 2, 2), ('b', 1, 1)])
        self.assertEqual([m['common_summary']['counts']['pass'] for m in by_model], [1, 0])
        same = {('s', 'a', 'x'): entry('pass'), ('s', 'b', 'x'): entry('fail')}
        by_model, common = workbench_module.model_comparison(same)
        self.assertIsNone(common)
        self.assertNotIn('common_summary', by_model[0])

    def test_teamwork_runs_alone_and_only_on_an_ssh_executor(self):
        listed = {f['id']: f for f in self.client.request('api/workbench')['features']}
        self.assertEqual(listed['teamwork']['group'], 'preview')
        self.assertNotIn('teamwork', self.client.request('api/workbench')['default_features'])
        with self.assertRaisesRegex(ValueError, '只能单独开启'):
            self.client.request('api/profiles/run', self.request(features=['teamwork', 'execute_code']))
        with self.assertRaisesRegex(ValueError, 'teamwork_privileged'):
            self.client.request('api/profiles/run', self.request(features=['teamwork']))
        self.assertEqual(self.manager.profiles.records(), [])

    def test_a_run_records_its_models_openrouter_price_and_passes_it_to_harbor(self):
        from bench.harbor.bench import prices
        atomic_json(self.config, {**json.loads(self.config.read_text()), 'model_prices': 'openrouter'})
        catalog = {'vendor/test-model': {'prompt': '0.00000015', 'completion': '0.0000006'}}
        with patch.object(prices, 'fetch', return_value=catalog):
            run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git']})
        self.assertEqual(run['model_price'], {'openrouter_id': 'vendor/test-model', 'input': 0.15, 'output': 0.6})
        wait_run(self.manager, run['name'])
        argv = json.loads((self.manager.jobs_dir / run['name'] / 'argv.json').read_text())
        self.assertIn('model_price={"input":0.15,"output":0.6}', argv)

    def test_batches_of_an_earlier_version_merge_into_their_profiles(self):
        one = self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}])
        created = self.wait_profile(self.client.request('api/profiles/run', one)['id'])
        old_run = created['items'][0]['run']
        legacy = self.manager.jobs_dir / '.bench-batches'
        item = {k: v for k, v in created['items'][0].items() if k not in ('model', 'attempts', 'executor', 'queued_at')}
        for batch_id, at, features, concurrency in (
                ('batch-1', '2026-01-01T00:00:00Z', [], 10), ('batch-2', '2026-01-02T00:00:00Z', [], 10),
                ('batch-3', '2026-01-03T00:00:00Z', ['execute_code'], 20),
                ('batch-4', '2026-01-04T00:00:00Z', ['execute_code'], 2)):
            atomic_json(legacy / (batch_id + '.json'), {
                'id': batch_id, 'name': batch_id + ' 名称', 'status': 'finished', 'created_at': at,
                'started_at': at, 'finished_at': at, 'model': 'tokenjoy/test-model', 'executor': 'local',
                'attempts': 1, 'concurrency': 1, 'features': features, 'metacodes': created['metacodes'],
                'items': [{**item, 'concurrency': concurrency}], 'cancel_requested': False})
        atomic_json(self.manager.records / 'launch-failed.json', {'name': 'launch-failed', 'status': 'failed',
                                                                  'batch': 'batch-2', 'error': 'OSError'})
        manager = profiles.ProfileManager(self.manager)
        self.assertFalse(legacy.exists())
        merged = manager.get(created['id'])
        self.assertEqual(merged['batches'], ['batch-1', 'batch-2'])
        self.assertEqual([i['run'] for i in merged['items']], [old_run] * 3)
        self.assertEqual(merged['items'][1]['model'], 'tokenjoy/test-model')
        other = manager.get(profiles.profile_id(created['metacodes']['digest'], ['execute_code']))
        self.assertEqual((other['name'], other['batches']), ('batch-3 名称', ['batch-3', 'batch-4']))
        self.assertEqual(profiles.runs_of(merged, self.manager.runs()), sorted([old_run, 'launch-failed']))
        again = profiles.ProfileManager(self.manager)
        self.assertEqual(len(again.get(created['id'])['items']), 3)

    def test_invalid_runs_are_refused_before_anything_is_written(self):
        for override in ({'items': []}, {'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}] * 2},
                         {'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git;rm -rf /']}]},
                         {'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git'], 'bundle': '/tmp/x'}]},
                         {'bundle': '../elsewhere'}, {'model': 'unknown'}, {'attempts': 9}, {'extra': 1},
                         {'name': 'x' * 81}, {'features': ['bogus']}, {'features': 'execute_code'},
                         {'profile': 'profile-missing'}):
            with self.subTest(override=override), self.assertRaises(ValueError):
                self.client.request('api/profiles/run', self.request(**override))
        self.assertEqual(self.manager.profiles.records(), [])
        self.assertFalse((self.root / 'bundles' / 'frozen').exists())

    def test_database_page_tests_switches_and_migrates(self):
        run = self.client.request('api/runs', {'model': 'tokenjoy/test-model', 'tasks': ['fix-git'], 'attempts': 1, 'concurrency': 1})
        wait_run(self.manager, run['name'])
        before = self.client.request('api/jobs')
        self.assertEqual(len(before['jobs']), 1)
        status = self.client.request('api/store')
        self.assertEqual(status['database']['backend'], 'sqlite')
        self.assertTrue(status['can_edit'])
        target = self.root / 'other' / 'bench.sqlite3'
        probe = self.client.request('api/store', {'action': 'test', 'store': {'backend': 'sqlite', 'path': str(target)}})
        self.assertEqual((probe['ok'], probe['exists']), (True, False))
        self.assertFalse(target.exists())
        with self.assertRaisesRegex(ValueError, 'password'):
            self.client.request('api/store', {'action': 'test', 'store': {'backend': 'postgres', 'dsn': 'postgresql://u:secret@db/x'}})
        switched = self.client.request('api/store', {'action': 'apply', 'migrate': True,
                                                      'store': {'backend': 'sqlite', 'path': str(target)}})
        self.assertTrue(switched['switched'])
        self.assertEqual(switched['migrated']['tables']['jobs']['verified'], 1)
        self.assertEqual(json.loads(self.config.read_text())['store'], {'backend': 'sqlite', 'path': str(target)})
        self.assertEqual(self.client.request('api/store')['database']['location'], str(target))
        after = self.client.request('api/jobs')
        self.assertEqual([j['name'] for j in after['jobs']], [run['name']])
        # The new file is what the page reads from now on.
        store = Store(store_config.SqliteConfig(target))
        try:
            self.assertEqual(store.counts()['jobs'], 1)
        finally:
            store.close()
        same = self.client.request('api/store', {'action': 'apply', 'store': {'backend': 'sqlite', 'path': str(target)}})
        self.assertTrue(same['unchanged'])

    def offer_anthropic_messages(self):
        native = json.loads((self.root / 'provider.json').read_text())
        native['custom_providers']['tokenjoy']['channels'].append(
            {'id': 'anthropic', 'protocol': 'anthropic_messages', 'base_url': 'https://tokenjoy.invalid'})
        atomic_json(self.root / 'provider.json', native)

    def harness_request(self, **override):
        return self.request(**{'harness': HARNESS, 'items': [{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}], **override})

    def test_another_harness_profile_runs_harbors_agent_through_the_relay_without_a_bundle(self):
        self.offer_anthropic_messages()
        host = {'CLAUDE_CODE_OAUTH_TOKEN': 'host-oauth', 'ANTHROPIC_API_KEY': 'host-key', 'CODEX_FORCE_AUTH_JSON': '1',
                'OPENAI_BASE_URL': 'https://host.example', 'AWS_SECRET_ACCESS_KEY': 'host-aws', 'GEMINI_API_KEY': 'host-gemini'}
        with patch.dict(os.environ, host):
            created = self.client.request('api/profiles/run', self.harness_request())
            record = self.wait_profile(created['id'])
        frozen = {**HARNESS, 'settings': CLAUDE_DEFAULTS}
        self.assertEqual(created['id'], profiles.harness_profile_id(frozen))
        self.assertNotEqual(created['id'], profiles.harness_profile_id(HARNESS))
        self.assertEqual({k: created['harness'][k] for k in ('name', 'version', 'settings', 'label')},
                         {**frozen, 'label': 'Claude Code 2.1.187'})
        self.assertEqual(created['default_name'], 'profile-claude-code-2.1.187')
        self.assertEqual(created['profile_version_label'], 'Claude Code 2.1.187')
        self.assertNotIn('metacodes', created)
        self.assertFalse((self.root / 'bundles' / 'frozen').exists())
        self.assertEqual([i['status'] for i in record['items']], ['finished'])
        run = next(r for r in self.manager.runs() if r['name'] == record['items'][0]['run'])
        self.assertEqual(run['harness'], frozen)
        self.assertNotIn('metacodes', run)
        argv = json.loads((self.manager.jobs_dir / run['name'] / 'argv.json').read_text())
        self.assertEqual(argv[argv.index('-a') + 1], 'bench.harbor.harnesses:ClaudeCodeHarness')
        self.assertEqual(argv[argv.index('-m') + 1], 'test-model')
        self.assertIn('version=2.1.187', argv)
        self.assertEqual(argv[argv.index('--api-key-name') + 1], 'TOKENJOY_API_KEY')
        self.assertFalse([a for a in argv if a.startswith(('bundle=', 'features=', 'max_tokens='))])
        for value in ('max_turns=256', 'reasoning_effort=max', 'auto_compact_window=200000', 'auto_compact_pct=92'):
            self.assertIn(value, argv)
        self.assertEqual(len([a for a in argv if a.startswith('reasoning_effort=')]), 1)
        config = json.loads(next(a for a in argv if a.startswith('config='))[len('config='):])
        self.assertEqual(config['permissions']['deny'], ['WebSearch', 'AskUserQuestion'])
        self.assertEqual(config['env']['DISABLE_TELEMETRY'], '1')
        self.assertTrue(any(a.startswith('metrics_proxy=https://127.0.0.1:') for a in argv))
        harbor_env = json.loads((self.manager.jobs_dir / run['name'] / 'harbor-env.json').read_text())
        self.assertFalse(set(host) & set(harbor_env))
        self.assertTrue(harbor_env['TOKENJOY_API_KEY'].startswith('mcb-'))
        job = self.client.request('api/job?name=' + run['name'])
        self.assertEqual((job['profile_version'], job['profile_harness']), ('Claude Code 2.1.187', 'claude-code'))
        self.assertEqual(job['profile_version_label'], 'Claude Code 2.1.187')
        self.assertEqual(job['harness']['label'], 'Claude Code 2.1.187')
        again = self.client.request('api/profiles/run', {'profile': created['id'], 'model': 'tokenjoy/test-model',
                                                         'items': [{'suite': 'terminal-bench-2.0', 'tasks': ['fix-git']}]})
        self.assertEqual(again['id'], created['id'])
        record = self.wait_profile(created['id'])
        second = json.loads((self.manager.jobs_dir / record['items'][1]['run'] / 'argv.json').read_text())
        self.assertIn('version=2.1.187', second)

    def test_one_request_queues_the_same_datasets_on_every_chosen_harness(self):
        self.offer_anthropic_messages()
        bundle = next(b['id'] for b in self.client.request('api/workbench')['bundles'] if b['current'])
        pi = {'name': 'pi', 'version': '0.70.2'}
        targets = [{'bundle': bundle}, {'harness': HARNESS}, {'harness': pi}]
        request = {k: v for k, v in self.request(targets=targets, features=[]).items() if k != 'name'}
        created = self.client.request('api/profiles/run', request)
        ids = [p['id'] for p in created['profiles']]
        self.assertEqual(len(set(ids)), 3)
        self.assertEqual(ids[1:], [profiles.harness_profile_id({**HARNESS, 'settings': CLAUDE_DEFAULTS}),
                                   profiles.harness_profile_id({**pi, 'settings': {}})])
        self.assertEqual(created['url'], '/#/batch/' + created['submission'])
        planned = [[(i['suite'], i['model'], i['tasks'], i['attempts']) for i in p['items']] for p in created['profiles']]
        self.assertEqual(planned, [[('terminal-bench-2.1', 'tokenjoy/test-model', ['fix-git'], 1),
                                    ('terminal-bench-2.0', 'tokenjoy/test-model', ['fix-git'], 1)]] * 3)
        self.assertTrue(all(i['submission'] == created['submission'] for p in created['profiles'] for i in p['items']))
        records = [self.wait_profile(profile) for profile in ids]
        runs = [[i['run'] for i in r['items']] for r in records]
        self.assertEqual(len({run for pair in runs for run in pair}), 6)
        self.assertEqual([[i['status'] for i in r['items']] for r in records], [['finished', 'finished']] * 3)
        batch = self.client.request('api/batch?id=' + created['submission'])
        self.assertTrue(batch['finished'])
        self.assertEqual([p['id'] for p in batch['profiles']], ids)
        self.assertEqual([(g['suite'], g['model']) for g in batch['groups']],
                         [('terminal-bench-2.1', 'tokenjoy/test-model'), ('terminal-bench-2.0', 'tokenjoy/test-model')])
        self.assertEqual([[r['run'] for r in g['runs']] for g in batch['groups']], [list(column) for column in zip(*runs)])
        self.assertEqual(self.client.request('api/profile?id=' + ids[0])['batches'], [created['submission']])
        for override, message in (({'targets': [{'harness': HARNESS}, {'harness': HARNESS}]}, '重复'),
                                  ({'targets': [{'harness': HARNESS}]}, '2–8'),
                                  ({'name': 'x'}, '只接受'),
                                  ({'profile': ids[0]}, '只接受'),
                                  ({'targets': [{'bundle': bundle, 'harness': HARNESS}, {'harness': pi}]}, '每一项')):
            with self.subTest(override=override), self.assertRaisesRegex(ValueError, message):
                self.client.request('api/profiles/run', {**request, **override})
        self.assertEqual(self.client.request('api/batch?id=' + created['submission'])['profiles'], batch['profiles'])

    def test_a_batch_column_keeps_the_first_run_of_tasks_an_auto_rerun_did_not_repeat(self):
        bundle = next(b['id'] for b in self.client.request('api/workbench')['bundles'] if b['current'])
        pi = {'name': 'pi', 'version': '0.70.2'}
        tasks = ['fix-git', 'cancel-async-tasks']
        request = {'model': 'tokenjoy/test-model', 'attempts': 1, 'features': [],
                   'targets': [{'bundle': bundle}, {'harness': pi}],
                   'items': [{'suite': 'terminal-bench-2.1', 'tasks': tasks}]}
        self.manager.profiles.stop()
        created = self.client.request('api/profiles/run', request)
        metacodes, harness = (p['id'] for p in created['profiles'])
        self.client.request('api/profile/auto-rerun', {'id': metacodes, 'enabled': True})
        reruns = iter([['cancel-async-tasks']])
        with patch.object(self.manager.profiles, 'invalid_tasks', side_effect=lambda _run: next(reruns, [])):
            records = {profile: self.wait_profile(profile) for profile in (metacodes, harness)}
        item, = records[metacodes]['items']
        first, retry = *item['resumed_runs'], item['run']
        self.assertEqual(item['request']['tasks'], ['cancel-async-tasks'])

        def trials(run, rewards):
            job = self.manager.jobs_dir / run
            shutil.rmtree(job / 'fix-git__fake')
            for task, reward in rewards.items():
                trial = job / (task + '__x')
                trial.mkdir()
                (trial / 'config.json').write_text('{}')
                (trial / 'result.json').write_text(json.dumps({
                    'task_name': 'terminal-bench/' + task, 'started_at': '2026-11-16T00:00:00Z',
                    'finished_at': '2026-11-16T00:01:00Z', 'verifier_result': {'rewards': {'reward': reward}}}))
        trials(first, {'fix-git': 1.0, 'cancel-async-tasks': 0.0})
        trials(retry, {'cancel-async-tasks': 0.0})
        trials(records[harness]['items'][0]['run'], {'fix-git': 1.0, 'cancel-async-tasks': 1.0})
        self.workbench.library.sync()
        batch = self.client.request('api/batch?id=' + created['submission'])
        columns = {r['profile']: r for r in batch['groups'][0]['runs']}
        self.assertEqual(columns[metacodes]['runs'], [first, retry])
        self.assertEqual(columns[metacodes]['run'], first + '~' + retry)
        joined = self.client.request('api/job?name=' + columns[metacodes]['run'])
        self.assertEqual(sorted((r['task'], r['job'], r['status']) for r in joined['rows']),
                         [('cancel-async-tasks', retry, 'fail'), ('fix-git', first, 'pass')])
        self.assertEqual(joined['summary']['first_passed'], 1)
        self.assertEqual(joined['runs'], [first, retry])

        self.client.request('api/profile/auto-rerun', {'id': metacodes, 'enabled': False})
        self.client.request('api/profile/item', {'id': metacodes, 'index': 0, 'action': 'run'})
        latest = self.wait_profile(metacodes)['items'][0]['run']
        self.assertNotIn(latest, (first, retry))
        trials(latest, {'fix-git': 1.0, 'cancel-async-tasks': 1.0})
        self.workbench.library.sync()
        column = next(r for r in self.client.request('api/batch?id=' + created['submission'])['groups'][0]['runs']
                      if r['profile'] == metacodes)
        self.assertEqual(column['runs'], [first, retry, latest])
        joined = self.client.request('api/job?name=' + column['run'])
        self.assertEqual(sorted((r['task'], r['job'], r['status']) for r in joined['rows']),
                         [('cancel-async-tasks', latest, 'pass'), ('fix-git', latest, 'pass')])
        view = self.client.request('api/profile?id=' + metacodes)
        self.assertEqual(sorted((t['task'], t['job']) for t in view['tasks']),
                         [('cancel-async-tasks', latest), ('fix-git', latest)])

    def test_another_harness_is_refused_what_it_cannot_honour(self):
        with self.assertRaisesRegex(ValueError, 'anthropic_messages'):
            self.client.request('api/profiles/run', self.harness_request())
        self.offer_anthropic_messages()
        for override, message in (({'features': ['execute_code']}, '高级功能'), ({'bundle': 'x'}, '高级功能'),
                                  ({'max_tokens': 4096}, 'max_tokens'),
                                  ({'harness': {'name': 'claude-code', 'version': 'latest'}}, '固定版本'),
                                  ({'harness': {'name': 'aider', 'version': '1.0'}}, '未知的 harness')):
            with self.subTest(override=override), self.assertRaisesRegex(ValueError, message):
                self.client.request('api/profiles/run', self.harness_request(**override))
        self.assertEqual(self.manager.profiles.records(), [])
        native = json.loads((self.root / 'provider.json').read_text())
        native['custom_providers']['tokenjoy']['auth'] = {'kind': 'api_key_header', 'header': 'x-api-key'}
        self.assertIn('Bearer', profiling.harness_problem('claude-code', native, 'tokenjoy'))
        self.assertIsNone(profiling.harness_problem('codex', {'custom_providers': {'p': {
            'channels': [{'protocol': 'openai_responses', 'base_url': 'https://h.example/v1'}]}}}, 'p'))

    def test_a_metacodes_run_keeps_the_service_environment(self):
        with patch.dict(os.environ, {'OPENAI_BASE_URL': 'https://host.example'}):
            created = self.client.request('api/profiles/run', self.request(items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
            record = self.wait_profile(created['id'])
        harbor_env = json.loads((self.manager.jobs_dir / record['items'][0]['run'] / 'harbor-env.json').read_text())
        self.assertEqual(harbor_env['OPENAI_BASE_URL'], 'https://host.example')

    def test_agent_settings_freeze_a_profile_of_their_own_and_reach_the_harbor_command(self):
        self.offer_anthropic_messages()
        custom = {**HARNESS, 'settings': {'max_turns': 64, 'reasoning_effort': 'high', 'disallowed_tools': '',
                                          'auto_compact_window': 150000}}
        targets = [{'harness': HARNESS}, {'harness': custom}]
        request = {k: v for k, v in self.request(targets=targets).items() if k != 'name'}
        created = self.client.request('api/profiles/run', request)
        default, tuned = created['profiles']
        self.assertNotEqual(default['id'], tuned['id'])
        self.assertEqual(tuned['harness']['settings'], {**CLAUDE_DEFAULTS, 'max_turns': 64, 'reasoning_effort': 'high',
                                                        'disallowed_tools': '', 'auto_compact_window': 150000})
        self.assertRegex(tuned['default_name'], r'^profile-claude-code-2\.1\.187-[0-9a-f]{6}$')
        self.assertIn({'key': 'max_turns', 'label': '最多轮数', 'value': 64}, tuned['harness']['settings_view'])
        record = self.wait_profile(tuned['id'])
        argv = json.loads((self.manager.jobs_dir / record['items'][0]['run'] / 'argv.json').read_text())
        for value in ('max_turns=64', 'reasoning_effort=high', 'auto_compact_window=150000'):
            self.assertIn(value, argv)
        self.assertFalse([a for a in argv if a.startswith('disallowed_tools=')])
        config = json.loads(next(a for a in argv if a.startswith('config='))[len('config='):])
        self.assertEqual(config['permissions']['deny'], [])
        listed = {x['id']: x for x in self.client.request('api/workbench')['harnesses']}
        self.assertEqual({f['key']: f.get('default') for f in listed['claude-code']['settings']}, CLAUDE_DEFAULTS)
        self.assertEqual([f['key'] for f in listed['pi']['settings']], ['reasoning_effort', 'max_turns', 'max_tokens'])

    def test_harness_with_no_settings_needs_only_one_registry_entry(self):
        harness = {'name': 'opencode', 'version': '1.0.0'}
        entry = {**cmd.HARNESSES['codex'], 'label': 'OpenCode', 'settings': {}}
        with patch.dict(cmd.HARNESSES, opencode=entry):
            self.assertEqual(cmd.checked_harness(harness, with_defaults=True), {**harness, 'settings': {}})
            self.assertEqual(cmd.checked_harness(harness), harness)
            self.assertEqual(cmd.harness_view({**harness, 'settings': {}})['settings_view'], [])
            listed = self.client.request('api/workbench')['harnesses']
            self.assertEqual(listed[-1], {'id': 'opencode', 'label': 'OpenCode',
                                         'protocol': entry['protocol'], 'settings': []})

    def test_agent_settings_are_refused_when_they_are_not_the_harness_own(self):
        self.offer_anthropic_messages()
        for settings, message in (({'max_turns': 0}, '1–10000'), ({'max_turns': True}, '整数'),
                                  ({'reasoning_effort': 'none'}, '只接受'), ({'temperature': 1}, '没有这些'),
                                  ({'disallowed_tools': 'Web Search'}, '工具名'), ({'max_turns': None}, '不能为空'),
                                  ({'disallowed_tools': 'Bash,Bash'}, '重复'), ([], '对象')):
            with self.subTest(settings=settings), self.assertRaisesRegex(ValueError, message):
                self.client.request('api/profiles/run', self.harness_request(harness={**HARNESS, 'settings': settings}))
        self.assertEqual(self.manager.profiles.records(), [])

    def test_a_pi_profile_speaks_openai_chat_through_the_relay(self):
        pi = {'name': 'pi', 'version': '0.85.1'}
        created = self.client.request('api/profiles/run', self.request(harness=pi, items=[{'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']}]))
        self.assertEqual(created['harness']['label'], 'Pi 0.85.1')
        record = self.wait_profile(created['id'])
        argv = json.loads((self.manager.jobs_dir / record['items'][0]['run'] / 'argv.json').read_text())
        self.assertEqual(argv[argv.index('-a') + 1], 'bench.harbor.harnesses:PiHarness')
        self.assertIn('version=0.85.1', argv)

    def test_turns_and_tool_calls_of_another_harness_come_from_its_trajectory(self):
        trial = self.root / 'job' / 'fix-git__cc'
        _write(trial / 'result.json', {'task_name': 'fix-git', 'verifier_result': {'rewards': {'reward': 1.0}}})
        _write(trial / 'agent' / 'trajectory.json', {'steps': [
            {'step_id': 1, 'source': 'user', 'message': 'task'},
            {'step_id': 2, 'source': 'agent', 'message': '', 'tool_calls': [
                {'tool_call_id': 'a', 'function_name': 'Bash', 'arguments': {}},
                {'tool_call_id': 'b', 'function_name': 'Read', 'arguments': {}}]},
            {'step_id': 3, 'source': 'agent', 'message': 'done'}]})
        row = data.trial_row(trial)
        self.assertEqual((row['turns'], row['tool_calls']), (2, 2))

    def test_launch_item_persists_profile_record_before_next_launch(self):
        self.manager.profiles.stop()
        self.manager.profiles.set_concurrency(2, False)
        created = self.client.request('api/profiles/run', self.request())
        pid = created['id']
        real_launch = self.manager.launch
        snapshots = []

        def tracked_launch(request, **kwargs):
            if len(snapshots) == 1:
                disk = self.manager.profiles.get(pid)
                snapshots.append([(i['status'], i.get('run')) for i in disk['items']])
                raise RuntimeError('simulated crash before second launch')
            launched = real_launch(request, **kwargs)
            snapshots.append(launched)
            return launched

        with patch.object(self.manager, 'launch', side_effect=tracked_launch):
            with self.assertRaisesRegex(RuntimeError, 'simulated crash'):
                self.manager.profiles.advance()

        first = snapshots[0]
        self.assertEqual(first['profile'], pid)
        self.assertEqual(first['profile_item'], 0)
        self.assertEqual(snapshots[1], [('running', first['name']), ('pending', None)])
        disk = self.manager.profiles.get(pid)
        self.assertEqual([(i['status'], i.get('run')) for i in disk['items']],
                         [('running', first['name']), ('pending', None)])
        wait_run(self.manager, first['name'])

    def test_advance_adopts_orphaned_profile_runs_and_unblocks_queue(self):
        self.manager.profiles.stop()
        self.manager.profiles.set_concurrency(4, False)
        created = self.client.request('api/profiles/run', self.request(items=[
            {'suite': 'terminal-bench-2.1', 'tasks': ['fix-git']},
            {'suite': 'terminal-bench-2.0', 'tasks': ['fix-git']},
        ]))
        pid = created['id']
        self.client.request('api/profiles/run', self.request(profile=pid, items=[
            {'suite': 'terminal-bench-2.1', 'tasks': ['cancel-async-tasks']},
            {'suite': 'terminal-bench-2.0', 'tasks': ['cancel-async-tasks']},
        ]))
        record = self.manager.profiles.get(pid)
        queued_at = '2026-12-07T00:00:10Z'
        for item in record['items']:
            item['queued_at'] = queued_at
        self.manager.profiles.save(record)

        def write_run(name, *, status, created_at, suite, tasks, profile_item=None):
            entry = {
                'name': name, 'status': status, 'created_at': created_at,
                'model': 'tokenjoy/test-model', 'suite': suite, 'executor': 'local',
                'tasks': tasks, 'attempts': 1, 'concurrency': 1, 'auto_concurrency': False,
                'profile': pid, 'url': '/#/run/' + name, 'exit_code': 0 if status == 'finished' else None,
                'error': None,
            }
            if status == 'finished':
                entry['finished_at'] = created_at
            if profile_item is not None:
                entry['profile_item'] = profile_item
            atomic_json(self.manager.records / (name + '.json'), entry)

        write_run('bench-orphan-active', status='running', created_at='2026-12-07T00:00:11Z',
                  suite='terminal-bench-2.1', tasks=['fix-git'], profile_item=0)
        write_run('bench-orphan-done', status='finished', created_at='2026-12-07T00:00:11Z',
                  suite='terminal-bench-2.0', tasks=['fix-git'], profile_item=1)
        write_run('bench-stale-old', status='running', created_at='2026-12-07T00:00:05Z',
                  suite='terminal-bench-2.1', tasks=['cancel-async-tasks'], profile_item=2)
        write_run('bench-legacy-done', status='finished', created_at='2026-12-07T00:00:12Z',
                  suite='terminal-bench-2.1', tasks=['cancel-async-tasks'])
        write_run('bench-legacy-active', status='running', created_at='2026-12-07T00:00:13Z',
                  suite='terminal-bench-2.0', tasks=['cancel-async-tasks'])

        launched_suites = []
        real_launch = self.manager.launch

        def record_launch(request, **kwargs):
            launched_suites.append((request['suite'], request['tasks'], kwargs.get('profile_item')))
            return real_launch(request, **kwargs)

        with patch.object(self.manager, 'launch', side_effect=record_launch):
            self.manager.profiles.advance()

        after = self.manager.profiles.get(pid)
        self.assertEqual([(i['status'], i.get('run')) for i in after['items'][:2]],
                         [('running', 'bench-orphan-active'), ('finished', 'bench-orphan-done')])
        self.assertEqual((after['items'][3]['status'], after['items'][3].get('run')),
                         ('running', 'bench-legacy-active'))
        self.assertEqual(after['items'][2]['status'], 'pending')
        self.assertEqual(launched_suites, [])

        atomic_json(self.manager.records / 'bench-stale-old.json', {
            **json.loads((self.manager.records / 'bench-stale-old.json').read_text()),
            'status': 'finished', 'finished_at': '2026-12-07T00:00:09Z',
        })
        with patch.object(self.manager, 'launch', side_effect=record_launch):
            self.manager.profiles.advance()

        after = self.manager.profiles.get(pid)
        self.assertEqual(launched_suites, [('terminal-bench-2.1', ['cancel-async-tasks'], 2)])
        self.assertEqual(after['items'][2]['status'], 'running')
        wait_run(self.manager, after['items'][2]['run'])
        for synthetic in ('bench-orphan-active', 'bench-legacy-active'):
            path = self.manager.records / (synthetic + '.json')
            atomic_json(path, {**json.loads(path.read_text()), 'status': 'finished',
                               'finished_at': '2026-12-07T00:00:20Z'})

    def test_cancel_controls_adopt_orphaned_profile_runs(self):
        self.manager.profiles.stop()
        created = self.client.request('api/profiles/run', self.request())
        pid = created['id']
        record = self.manager.profiles.get(pid)
        sub = record['items'][0]['submission']
        for item in record['items']:
            item['queued_at'] = '2026-12-07T00:00:10Z'
        self.manager.profiles.save(record)

        def write_active_orphan(name, suite, profile_item):
            atomic_json(self.manager.records / (name + '.json'), {
                'name': name, 'status': 'running', 'created_at': '2026-12-07T00:00:11Z',
                'model': 'tokenjoy/test-model', 'suite': suite, 'executor': 'local',
                'tasks': ['fix-git'], 'attempts': 1, 'concurrency': 1, 'auto_concurrency': False,
                'profile': pid, 'profile_item': profile_item, 'url': '/#/run/' + name,
                'exit_code': None, 'error': None,
            })

        write_active_orphan('bench-orphan-item', 'terminal-bench-2.1', 0)
        cancelled_runs = []
        with patch.object(self.manager, 'cancel', side_effect=lambda name: cancelled_runs.append(name)):
            with self.assertRaisesRegex(ValueError, '不在等待'):
                self.manager.profiles.cancel_item(pid, 0)
            self.manager.profiles.stop_item(pid, 0)
        self.assertEqual(cancelled_runs, ['bench-orphan-item'])

        record = self.manager.profiles.get(pid)
        record['items'][0].update(status='pending', run=None)
        record['items'][0].pop('run_seqs', None)
        self.manager.profiles.save(record)
        write_active_orphan('bench-orphan-sub', 'terminal-bench-2.0', 1)
        cancelled_runs.clear()
        with patch.object(self.manager, 'cancel', side_effect=lambda name: cancelled_runs.append(name)):
            self.manager.profiles.submission_action(pid, sub, 'cancel')
        self.assertEqual(sorted(cancelled_runs), ['bench-orphan-item', 'bench-orphan-sub'])

        record = self.manager.profiles.get(pid)
        record['status'] = 'queued'
        record['cancel_requested'] = False
        for item in record['items']:
            item.update(status='pending', run=None)
            item.pop('run_seqs', None)
            item.pop('cancel_requested', None)
        self.manager.profiles.save(record)
        cancelled_runs.clear()
        with patch.object(self.manager, 'cancel', side_effect=lambda name: cancelled_runs.append(name)):
            self.manager.profiles.cancel(pid)
        self.assertEqual(sorted(cancelled_runs), ['bench-orphan-item', 'bench-orphan-sub'])
        for synthetic in ('bench-orphan-item', 'bench-orphan-sub'):
            path = self.manager.records / (synthetic + '.json')
            atomic_json(path, {**json.loads(path.read_text()), 'status': 'cancelled',
                               'finished_at': '2026-12-07T00:00:20Z'})

    def test_stop_halts_fill_loop_and_closes_workbench_before_socket(self):
        self.manager.profiles.stop()
        self.manager.profiles.set_concurrency(2, False)
        created = self.client.request('api/profiles/run', self.request())
        pid = created['id']
        entered = threading.Event()
        release = threading.Event()
        real_launch = self.manager.launch
        calls = []

        def slow_launch(request, **kwargs):
            calls.append(kwargs.get('profile_item'))
            entered.set()
            release.wait(5.0)
            return real_launch(request, **kwargs)

        with patch.object(self.manager, 'launch', side_effect=slow_launch):
            self.manager.profiles.start(interval=0.05)
            self.assertTrue(entered.wait(5.0))
            stopper = threading.Thread(target=self.manager.profiles.stop)
            stopper.start()
            time.sleep(0.05)
            self.assertTrue(stopper.is_alive())
            release.set()
            stopper.join(5.0)
            self.assertFalse(stopper.is_alive())

        self.assertFalse(self.manager.profiles._thread.is_alive())
        self.assertEqual(calls, [0])
        disk = self.manager.profiles.get(pid)
        self.assertEqual([i['status'] for i in disk['items']], ['running', 'pending'])
        wait_run(self.manager, disk['items'][0]['run'])

        socket_open_during_close = []
        real_close = self.workbench.close

        def spy_close():
            socket_open_during_close.append(self.http.socket.fileno() != -1)
            real_close()

        self.http.shutdown()
        with patch.object(self.workbench, 'close', side_effect=spy_close):
            self.http.server_close()

        self.assertEqual(socket_open_during_close, [True])
        self.assertEqual(self.http.socket.fileno(), -1)


HARNESS_RUN_PROBE = r'''
import asyncio, json, os, sys, tempfile
from pathlib import Path
from bench.harbor.command import without_host_credentials
from bench.harbor.harnesses import ClaudeCodeHarness, CodexHarness, PiHarness
from harbor.models.agent.context import AgentContext
home = Path(tempfile.mkdtemp())
(home / ".codex").mkdir()
(home / ".codex/auth.json").write_text('{"token": "host-auth-json"}')
host = {**os.environ, **json.loads(sys.argv[1]), "HOME": str(home)}
os.environ.clear()
os.environ.update(without_host_credentials(host, ["RELAY_KEY"]))

class Done:
    return_code, stderr = 0, ""
    def __init__(self, command):
        self.stdout = "\nCODEX_RUNTIME_ID 0 0\n" if "CODEX_RUNTIME_ID" in command else ""

class Container:
    default_user = None
    def __init__(self):
        self.seen = []
    async def exec(self, command, user=None, env=None, cwd=None, timeout_sec=None):
        self.seen.append(json.dumps({"command": command, "env": env}))
        return Done(command)
    async def upload_file(self, source, target):
        self.seen.append(Path(source).read_text(errors="ignore"))
    async def upload_dir(self, source, target):
        pass

result = {}
for agent_class in (ClaudeCodeHarness, CodexHarness, PiHarness):
    logs = Path(tempfile.mkdtemp()) / "fix-git__abc" / "agent"
    logs.mkdir(parents=True)
    (logs.parent / "ca.pem").write_text("ca")
    agent_class.preflight(kwargs={"version": "1.0.0", "reasoning_effort": "none", "model_price": '{"input":1,"output":2}',
                                  "metrics_proxy": "https://172.17.0.1:9", "metrics_ca": str(logs.parent / "ca.pem")},
                          env={})
    agent = agent_class(logs_dir=logs, model_name="anthropic/claude-sonnet-4", model_api_key_name="RELAY_KEY",
                        extra_env={"RELAY_KEY": "relay-placeholder"}, version="1.0.0", reasoning_effort="none",
                        metrics_proxy="https://172.17.0.1:9", metrics_ca=str(logs.parent / "ca.pem"))
    container = Container()
    asyncio.run(agent.run("fix it", container, AgentContext()))
    result[agent_class.harness] = "\n".join(container.seen)
print(json.dumps(result))
'''

CLAUDE_SETTINGS_PROBE = r'''
import asyncio, json, os, sys, tempfile
from pathlib import Path
from bench.harbor import command as cmd
from bench.harbor.harnesses import ClaudeCodeHarness
from harbor.models.agent.context import AgentContext
os.environ.clear()
os.environ["RELAY_KEY"] = "relay-placeholder"

class Done:
    return_code, stderr, stdout = 0, "", ""

class Container:
    default_user = None
    def __init__(self):
        self.seen = []
    async def exec(self, command, user=None, env=None, cwd=None, timeout_sec=None):
        self.seen.append({"command": command, "env": env or {}})
        return Done()
    async def upload_file(self, source, target):
        self.seen.append({"upload": target, "text": Path(source).read_text(errors="ignore")})
    async def upload_dir(self, source, target):
        pass

harness = cmd.checked_harness(json.loads(sys.argv[1]), with_defaults=True)
kwargs = cmd.harness_agent_kwargs(harness)
logs = Path(tempfile.mkdtemp()) / "fix-git__abc" / "agent"
logs.mkdir(parents=True)
(logs.parent / "ca.pem").write_text("ca")
relay = {"metrics_proxy": "https://172.17.0.1:9", "metrics_ca": str(logs.parent / "ca.pem")}
ClaudeCodeHarness.preflight(kwargs={"version": "1.0.0", **relay, **kwargs}, env={})
agent = ClaudeCodeHarness(logs_dir=logs, model_name="anthropic/claude-sonnet-4", model_api_key_name="RELAY_KEY",
                          extra_env={"RELAY_KEY": "relay-placeholder"}, version="1.0.0", **relay, **kwargs)
container = Container()
asyncio.run(agent.run("fix it", container, AgentContext()))
print(json.dumps({"seen": container.seen, "extra_env": agent.extra_env}))
'''

PI_SETTINGS_PROBE = r'''
import asyncio, json, os, sys, tempfile
from pathlib import Path
from bench.harbor import command as cmd
from bench.harbor.harnesses import PiHarness
from harbor.models.agent.context import AgentContext
os.environ.clear()
os.environ["RELAY_KEY"] = "relay-placeholder"

class Done:
    return_code, stderr, stdout = 0, "", ""

class Container:
    default_user = None
    def __init__(self):
        self.seen = []
    async def exec(self, command, user=None, env=None, cwd=None, timeout_sec=None):
        return Done()
    async def upload_file(self, source, target):
        self.seen.append({"upload": target, "text": Path(source).read_text(errors="ignore")})
    async def upload_dir(self, source, target):
        pass

harness = cmd.checked_harness(json.loads(sys.argv[1]), with_defaults=True)
kwargs = cmd.harness_agent_kwargs(harness)
logs = Path(tempfile.mkdtemp()) / "fix-git__abc" / "agent"
logs.mkdir(parents=True)
(logs.parent / "ca.pem").write_text("ca")
relay = {"metrics_proxy": "https://172.17.0.1:9", "metrics_ca": str(logs.parent / "ca.pem")}
PiHarness.preflight(kwargs={"version": "1.0.0", **relay, **kwargs}, env={})
agent = PiHarness(logs_dir=logs, model_name="h200/glm", model_api_key_name="RELAY_KEY",
                  extra_env={"RELAY_KEY": "relay-placeholder"}, version="1.0.0", **relay, **kwargs)
container = Container()
asyncio.run(agent.run("fix it", container, AgentContext()))
print(json.dumps([json.loads(x["text"]) for x in container.seen if x["upload"].endswith("models.json")]))
'''


def harbor_python():
    harbor = shutil.which('harbor')
    if not harbor:
        return None
    first = Path(harbor).read_bytes().split(b'\n', 1)[0]
    return first[2:].decode().strip() if first.startswith(b'#!') else None


class HarborHarnessTest(unittest.TestCase):
    def test_each_harness_container_sees_only_the_relay_placeholder_and_the_chosen_model(self):
        python = harbor_python()
        if not python or subprocess.run([python, '-c', 'import harbor.agents.installed.pi'], capture_output=True).returncode:
            self.skipTest('Harbor is not installed')
        host = {'CLAUDE_CODE_OAUTH_TOKEN': 'host-oauth', 'ANTHROPIC_API_KEY': 'host-anthropic',
                'ANTHROPIC_OAUTH_TOKEN': 'host-anthropic-oauth', 'OPENAI_API_KEY': 'host-openai',
                'CODEX_FORCE_AUTH_JSON': '1', 'OPENAI_BASE_URL': 'https://host-url.example'}
        done = subprocess.run([python, '-c', HARNESS_RUN_PROBE, json.dumps(host)], capture_output=True, text=True,
                              cwd=str(Path(__file__).resolve().parents[2]),
                              env={**os.environ, 'PYTHONPATH': str(Path(__file__).resolve().parents[2])})
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        for harness, seen in json.loads(done.stdout.splitlines()[-1]).items():
            with self.subTest(harness=harness):
                self.assertIn('relay-placeholder', seen)
                self.assertIn('anthropic/claude-sonnet-4', seen)
                self.assertIn('https://172.17.0.1:9/fix-git__abc', seen)
                for secret in [*host.values(), 'host-auth-json']:
                    if secret != '1':
                        self.assertNotIn(secret, seen)


    def test_claude_code_runs_with_the_profiles_agent_settings(self):
        python = harbor_python()
        if not python or subprocess.run([python, '-c', 'import harbor.agents.installed.claude_code'],
                                        capture_output=True).returncode:
            self.skipTest('Harbor is not installed')
        root = str(Path(__file__).resolve().parents[2])
        custom = {'name': 'claude-code', 'version': '1.0.0', 'settings': {'max_turns': 64, 'reasoning_effort': 'high',
                                                                          'auto_compact_window': 150000}}
        done = subprocess.run([python, '-c', CLAUDE_SETTINGS_PROBE, json.dumps(custom)], capture_output=True, text=True,
                              cwd=root, env={**os.environ, 'PYTHONPATH': root})
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        probe = json.loads(done.stdout.splitlines()[-1])
        run = next(x for x in probe['seen'] if 'command' in x and 'claude ' in x['command'] and '--print' in x['command'])
        self.assertRegex(run['command'], r'--max-turns[ =]64\b')
        self.assertRegex(run['command'], r'--effort[ =]high\b')
        self.assertEqual((probe['extra_env']['CLAUDE_CODE_AUTO_COMPACT_WINDOW'],
                          probe['extra_env']['CLAUDE_AUTOCOMPACT_PCT_OVERRIDE']), ('150000', '92'))
        settings = json.loads(next(x['text'] for x in probe['seen'] if x.get('upload', '').endswith('settings.json')))
        self.assertEqual(settings['permissions']['deny'], ['WebSearch', 'AskUserQuestion'])
        self.assertEqual(settings['env']['DISABLE_TELEMETRY'], '1')

    def test_pi_takes_the_profiles_output_limit(self):
        python = harbor_python()
        if not python or subprocess.run([python, '-c', 'import harbor.agents.installed.pi'], capture_output=True).returncode:
            self.skipTest('Harbor is not installed')
        root = str(Path(__file__).resolve().parents[2])

        def models(settings):
            done = subprocess.run([python, '-c', PI_SETTINGS_PROBE, json.dumps({'name': 'pi', 'version': '1.0.0', 'settings': settings})],
                                  capture_output=True, text=True, cwd=root, env={**os.environ, 'PYTHONPATH': root})
            self.assertEqual(done.returncode, 0, done.stderr[-2000:])
            uploaded = json.loads(done.stdout.splitlines()[-1])
            self.assertEqual(len(uploaded), 1)
            return [model for provider in uploaded[0]['providers'].values() for model in provider['models']]

        self.assertEqual([m.get('maxTokens') for m in models({'max_tokens': 32000})], [32000])
        self.assertEqual([m.get('maxTokens') for m in models({})], [None])


class TeamworkRunTest(unittest.TestCase):
    def test_a_harness_command_names_harbors_agent_and_keeps_the_relay_and_price(self):
        from bench.harbor.bench.worker import command
        spec = {"harbor": "harbor", "dataset": "d", "model": "metask/glm-5", "key_env": "METASK_API_KEY", "attempts": 1,
                "concurrency": 1, "jobs_dir": "/j", "name": "run", "tasks": ["t"], "auth_mode": "metask",
                "account_gateway": "https://gw.example", "harness": {"name": "codex", "version": "0.130.0"},
                "metrics_proxy": "https://172.17.0.1:9", "metrics_ca": "/ca.pem", "reasoning_effort": "high",
                "model_price": {"input": 1, "output": 2}}
        argv = command(spec)
        self.assertEqual(argv[argv.index("-a") + 1], "bench.harbor.harnesses:CodexHarness")
        self.assertEqual(argv[argv.index("-m") + 1], "glm-5")
        self.assertEqual(argv[argv.index("--api-key-name") + 1], "METASK_API_KEY")
        self.assertFalse([a for a in argv if a.startswith("model_api_key_name=")])
        for value in ("version=0.130.0", "metrics_proxy=https://172.17.0.1:9",
                      "metrics_ca=/ca.pem", "reasoning_effort=high", 'model_price={"input":1,"output":2}'):
            self.assertIn(value, argv)
        self.assertFalse([a for a in argv if a.startswith(("bundle=", "account_gateway="))])
        self.assertFalse([a for a in argv if a.startswith(("web_search=", "reasoning_summary="))])
        tuned = command({**spec, "harness": {**spec["harness"], "settings": {"reasoning_effort": "low",
                                                                             "web_search": "disabled"}}})
        self.assertEqual([a for a in tuned if a.startswith(("reasoning_effort=", "web_search="))],
                         ["reasoning_effort=low", "web_search=disabled"])
        self.assertEqual(cmd.relay_base_url("https://172.17.0.1:9/", "fix-git__a", "codex"), "https://172.17.0.1:9/fix-git__a/v1")
        self.assertEqual(cmd.relay_base_url("https://172.17.0.1:9", "fix-git__a", "claude-code"), "https://172.17.0.1:9/fix-git__a")

    def test_the_harbor_command_gives_teamwork_its_longer_agent_timeout(self):
        from bench.harbor.bench.worker import command
        spec = {"harbor": "harbor", "dataset": "d", "model": "m", "bundle": "/b", "key_env": "K", "attempts": 1, "concurrency": 1,
                "jobs_dir": "/j", "name": "run", "tasks": ["t"], "features": ["teamwork"]}
        self.assertNotIn("--agent-timeout-multiplier", command(spec))
        argv = command({**spec, "agent_timeout_multiplier": 3})
        self.assertEqual(argv[argv.index("--agent-timeout-multiplier") + 1], "3")

    def test_a_teamwork_trial_is_named_by_its_run_state_and_budget_exhaustion_is_counted(self):
        with tempfile.TemporaryDirectory() as tmp:
            trial = Path(tmp) / "prove-plus-comm__abc"
            _write(trial / "result.json", {"task_name": "prove-plus-comm", "started_at": "2026-11-23T02:02:00Z",
                                           "finished_at": "2026-11-23T02:10:00Z",
                                           "verifier_result": {"rewards": {"reward": 0.0}}})
            _write(trial / "agent" / "teamwork-status.json", {"state": "budget_exhausted", "seats": []})
            row = data.trial_row(trial)
            self.assertEqual((row["stop_reason"], row["status"]), ("teamwork_budget_exhausted", "fail"))
            summary = data.summarize([row])
            self.assertEqual(summary["budget_exhausted"], 1)
            self.assertEqual(data.merge_summaries([summary, data.summarize([])])["budget_exhausted"], 1)
            self.assertEqual(data.summarize([])["budget_exhausted"], 0)

    def test_the_compose_overlay_opens_bubblewrap_only_for_teamwork_on_an_opted_in_executor(self):
        opted = executors.parse({"name": "gpu", "kind": "ssh", "host": "gpu.example", "teamwork_privileged": True})
        plain = executors.parse({"name": "cpu", "kind": "ssh", "host": "cpu.example"})
        self.assertEqual((opted.teamwork_privileged, plain.teamwork_privileged), (True, False))
        self.assertTrue(opted.spec()["teamwork_privileged"])
        with self.assertRaisesRegex(ValueError, "布尔值"):
            executors.parse({"name": "gpu", "kind": "ssh", "host": "gpu.example", "teamwork_privileged": "yes"})
        mirrors = {"services": {"main": {"environment": {"GOPROXY": "x"}, "cap_add": ["SYS_ADMIN"]}}}
        self.assertIs(executors.with_teamwork(mirrors, ["execute_code"], plain), mirrors)
        self.assertIsNone(executors.with_teamwork(None, [], plain))
        with self.assertRaisesRegex(ValueError, "teamwork_privileged"):
            executors.with_teamwork(mirrors, ["teamwork"], plain)
        merged = executors.with_teamwork(mirrors, ["teamwork"], opted)["services"]["main"]
        self.assertEqual(merged["environment"], {"GOPROXY": "x"})
        self.assertEqual(merged["cap_add"], ["SYS_ADMIN", "NET_ADMIN"])
        self.assertIn("systempaths=unconfined", merged["security_opt"])
        self.assertEqual(mirrors["services"]["main"]["cap_add"], ["SYS_ADMIN"])
        alone = executors.with_teamwork(None, ["teamwork"], opted)
        self.assertEqual(alone["services"]["main"]["cap_add"], ["SYS_ADMIN", "NET_ADMIN"])



class ModelPriceTest(unittest.TestCase):
    MODELS = {"deepseek/deepseek-v4.1-flash-1017": {"prompt": "0.00000015", "completion": "0.0000006",
                                                     "input_cache_read": "0.000000003"},
              "deepseek/deepseek-v4.1-flash-1017:batch": {"prompt": "0.000000035", "completion": "0.000000149"},
              "a/twin": {"prompt": "1", "completion": "1"}, "b/twin": {"prompt": "2", "completion": "2"},
              "x/unpriced": {"prompt": None, "completion": "1"}}

    def test_a_run_model_matches_one_openrouter_model_by_its_request_id(self):
        from bench.harbor.bench import prices
        price = prices.price_for("metask/DeepSeek-V4.1-Flash-1017", self.MODELS)
        self.assertEqual(price, {"openrouter_id": "deepseek/deepseek-v4.1-flash-1017", "input": 0.15, "output": 0.6,
                                 "cached_input": 0.003})
        self.assertIsNone(prices.price_for("metask/twin", self.MODELS))
        self.assertIsNone(prices.price_for("x/unpriced", self.MODELS))
        self.assertIsNone(prices.price_for("nobody/else", self.MODELS))
        self.assertIsNone(prices.price_for("gateway/acme/model", {"other/model": {"prompt": "1", "completion": "1"}}))
        self.assertEqual(prices.price_for("gateway/acme/model", {"acme/model": {"prompt": "0.000001", "completion": "0.000002"},
                                                                 "other/model": {"prompt": "1", "completion": "1"}}),
                         {"openrouter_id": "acme/model", "input": 1.0, "output": 2.0})

    def test_price_for_matches_hyphenated_versions_and_dated_snapshots_without_breaking_exact_or_ambiguous(self):
        from bench.harbor.bench import prices
        catalog = {
            "anthropic/claude-opus-4.6": {"prompt": "0.000005", "completion": "0.000025",
                                          "input_cache_read": "0.0000005", "input_cache_write": "0.00000625"},
            "anthropic/claude-sonnet-4.6": {"prompt": "0.000003", "completion": "0.000015"},
            "anthropic/claude-haiku-4.5": {"prompt": "0.000001", "completion": "0.000005"},
            "anthropic/claude-opus-5.5": {"prompt": "0.000004", "completion": "0.00002"},
            "deepseek/deepseek-v4.1-flash-1017": {"prompt": "0.0000003", "completion": "0.0000012"},
            "deepseek/deepseek-v4.1-flash": {"prompt": "0.00000014", "completion": "0.0000006"},
            "openai/gpt-4o": {"prompt": "0.0000025", "completion": "0.00001"},
            "openai/gpt-4o-2024-05-13": {"prompt": "0.000005", "completion": "0.000015"},
            "openai/gpt-5.2": {"prompt": "0.00000175", "completion": "0.000014"},
            "qwen/qwen3.5-plus-20260420": {"prompt": "0.0000004", "completion": "0.0000012"},
            "qwen/qwen3.5-35b-a3b": {"prompt": "0.0000002", "completion": "0.0000008"},
            "a/dup-4.6": {"prompt": "0.000001", "completion": "0.000002"},
            "b/dup-4.6": {"prompt": "0.000003", "completion": "0.000004"},
        }
        self.assertEqual(
            prices.price_for("metask/claude-opus-4-6", catalog),
            {"openrouter_id": "anthropic/claude-opus-4.6", "input": 5.0, "output": 25.0,
             "cached_input": 0.5, "cache_write": 6.25},
        )
        self.assertEqual(prices.price_for("metask/claude-sonnet-4-6", catalog)["openrouter_id"], "anthropic/claude-sonnet-4.6")
        self.assertEqual(prices.price_for("metask/claude-opus-5-5", catalog)["openrouter_id"], "anthropic/claude-opus-5.5")
        self.assertEqual(prices.price_for("openrouter/anthropic/claude-opus-4-6", catalog)["openrouter_id"], "anthropic/claude-opus-4.6")
        self.assertIsNone(prices.price_for("gateway/other/claude-opus-4-6", catalog))
        self.assertEqual(prices.price_for("metask/claude-haiku-4-5-20251001", catalog)["openrouter_id"], "anthropic/claude-haiku-4.5")
        self.assertEqual(prices.price_for("metask/claude-haiku-4-5@20251001", catalog)["openrouter_id"], "anthropic/claude-haiku-4.5")
        self.assertEqual(prices.price_for("metask/gpt-5.2-2025-12-11", catalog)["openrouter_id"], "openai/gpt-5.2")
        self.assertEqual(prices.price_for("metask/gpt-5-2-2025-12-11", catalog)["openrouter_id"], "openai/gpt-5.2")
        self.assertEqual(prices.price_for("metask/gpt-4o-2024-05-13", catalog)["openrouter_id"], "openai/gpt-4o-2024-05-13")
        self.assertEqual(prices.price_for("metask/gpt-4o-2025-01-01", catalog)["openrouter_id"], "openai/gpt-4o")
        self.assertEqual(prices.price_for("metask/qwen3-5-plus-20260420", catalog)["openrouter_id"], "qwen/qwen3.5-plus-20260420")
        self.assertEqual(prices.price_for("metask/qwen3-5-35b-a3b", catalog)["openrouter_id"], "qwen/qwen3.5-35b-a3b")
        self.assertEqual(prices.price_for("metask/deepseek-v4-1-flash-1017", catalog)["openrouter_id"], "deepseek/deepseek-v4.1-flash-1017")
        self.assertIsNone(prices.price_for("metask/deepseek-v4.1-flash-9999", catalog))
        self.assertIsNone(prices.price_for("metask/dup-4-6", catalog))
        self.assertEqual(
            prices.price_for("metask/exact-4-6", {
                "a/exact-4.6": {"prompt": "0.000001", "completion": "0.000002"},
                "b/exact-4-6": {"prompt": "0.000003", "completion": "0.000004"},
            })["openrouter_id"],
            "b/exact-4-6",
        )

    def test_the_catalog_is_cached_for_a_day_and_a_failed_fetch_keeps_the_cached_copy(self):
        from bench.harbor.bench import prices
        calls = []

        def fetcher():
            calls.append(1)
            return {"v/m": {"prompt": "1", "completion": "2"}}

        def failing():
            raise OSError("offline")

        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(prices.catalog(Path(tmp), fetcher, now=lambda: 1000.0), {"v/m": {"prompt": "1", "completion": "2"}})
            prices.catalog(Path(tmp), fetcher, now=lambda: 1000.0 + 3600)
            self.assertEqual(len(calls), 1)
            later = 1000.0 + prices.MAX_AGE_S + 1
            self.assertEqual(prices.catalog(Path(tmp), failing, now=lambda: later), {"v/m": {"prompt": "1", "completion": "2"}})
        def truncated():
            import http.client
            raise http.client.IncompleteRead(b"{\"data\": [", 1000)

        with tempfile.TemporaryDirectory() as tmp:
            prices.catalog(Path(tmp), fetcher, now=lambda: 1000.0)
            stale = 1000.0 + prices.MAX_AGE_S + 1
            self.assertEqual(prices.catalog(Path(tmp), truncated, now=lambda: stale), {"v/m": {"prompt": "1", "completion": "2"}})
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(prices.catalog(Path(tmp), failing), {})

    def test_the_harbor_command_carries_the_price_numbers_only(self):
        from bench.harbor.bench.worker import command
        spec = {"harbor": "harbor", "dataset": "d", "model": "m", "bundle": "/b", "key_env": "K", "attempts": 1,
                "concurrency": 1, "jobs_dir": "/j", "name": "run", "tasks": ["t"],
                "model_price": {"openrouter_id": "v/m", "input": 0.15, "output": 0.6}}
        self.assertEqual([a for a in command(spec) if a.startswith("model_price=")],
                         ['model_price={"input":0.15,"output":0.6}'])
        self.assertFalse([a for a in command({**spec, "model_price": None}) if a.startswith("model_price=")])

    def test_baseten_catalog_and_compute_cost_cover_frontier_harness_models(self):
        from bench.harbor.bench import prices
        for model, expected_id in (
            ("metask/DeepSeek-V4.1-Flash-1017", "deepseek-ai/deepseek-v4.1-flash-1017"),
            ("metask/GLM-5.3", "zai-org/glm-5.3"),
            ("metask/glm-5-3-flash", "zai-org/glm-5.3-flash"),
            ("metask/Kimi-K3", "moonshotai/kimi-k3"),
            ("metask/muse-spark-open", "meta-models/muse-spark-open"),
        ):
            found = prices.baseten_price_for(model)
            self.assertIsNotNone(found, model)
            self.assertEqual(found["baseten_id"], expected_id)
        self.assertIsNone(prices.baseten_price_for("metask/claude-opus-4-6"))
        baseten_rate = prices.rate_for("metask/DeepSeek-V4.1-Flash-1017", prices.BASETEN)
        cost = prices.compute_cost(baseten_rate, input_tokens=14_500_000, output_tokens=50_000,
                                   cache_tokens=7_500_000, cache_creation_tokens=0)
        self.assertAlmostEqual(cost, 7.0 * 0.30 + 0.05 * 1.20 + 7.5 * 0.007, places=6)
        self.assertIsNone(prices.compute_cost(baseten_rate, 0, 0, 0, 0))

    def test_workbench_reprices_views_and_aligns_leaderboard_default_to_baseten(self):
        from bench.harbor.bench import prices
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            jobs_dir = root / "jobs"
            cfg = root / "workbench.json"
            atomic_json(cfg, {"model_prices": "off"})
            atomic_json(root / prices.CACHE_NAME, {
                "fetched_at": time.time(),
                "models": {
                    "deepseek/deepseek-v4.1-flash-1017": {
                        "prompt": "0.0000003",
                        "completion": "0.0000012",
                        "input_cache_read": "0.000000006",
                    },
                },
            })
            job = jobs_dir / "fh-job"
            _write(job / "config.json", {
                "agents": [{"name": "metacodes", "model_name": "metask/DeepSeek-V4.1-Flash-1017"}],
                "datasets": [{"name": "frontier-harness-eval/frontier-harness-eval@v1.1.0"}],
                "n_attempts": 1, "n_concurrent_trials": 1,
            })
            _write(job / "result.json", {
                "started_at": "2026-11-26T00:00:00Z", "finished_at": "2026-11-26T00:10:00Z", "n_total_trials": 1,
            })
            _write(jobs_dir / ".bench-runs" / "fh-job.json", {
                "name": "fh-job", "status": "finished", "suite": "frontier-harness-eval-1.1",
                "model": "metask/DeepSeek-V4.1-Flash-1017",
            })
            trial = job / "fix-git__a"
            _write(trial / "config.json", {})
            _write(trial / "result.json", {
                "task_name": "terminal-bench/fix-git",
                "started_at": "2026-11-26T00:00:00Z", "finished_at": "2026-11-26T00:05:00Z",
                "agent_result": {
                    "n_input_tokens": 14_500_000,
                    "n_cache_tokens": 7_500_000,
                    "n_output_tokens": 50_000,
                    "cost_usd": 24.0,
                },
                "verifier_result": {"rewards": {"reward": 1.0}},
            })
            _write(trial / "agent" / "metacodes-output.jsonl", [
                {"type": "result", "stop_reason": "end_turn", "turns": 2, "tool_calls": 1,
                 "input_tokens": 7_000_000, "output_tokens": 50_000,
                 "cache_read_input_tokens": 7_500_000, "cache_creation_input_tokens": 0,
                 "cost_usd": 24.0, "text": "ok"},
            ])
            tb_job = jobs_dir / "tb-job"
            _write(tb_job / "config.json", {
                "agents": [{"name": "metacodes", "model_name": "metask/DeepSeek-V4.1-Flash-1017"}],
                "datasets": [{"name": "terminal-bench/terminal-bench-2-1"}],
                "n_attempts": 1, "n_concurrent_trials": 1,
            })
            _write(tb_job / "result.json", {
                "started_at": "2026-11-26T00:00:00Z", "finished_at": "2026-11-26T00:10:00Z", "n_total_trials": 1,
            })
            tb_trial = tb_job / "fix-git__b"
            _write(tb_trial / "config.json", {})
            _write(tb_trial / "result.json", {
                "task_name": "terminal-bench/fix-git",
                "started_at": "2026-11-26T00:00:00Z", "finished_at": "2026-11-26T00:05:00Z",
                "agent_result": {
                    "n_input_tokens": 14_500_000,
                    "n_cache_tokens": 7_500_000,
                    "n_output_tokens": 50_000,
                    "cost_usd": 24.0,
                },
                "verifier_result": {"rewards": {"reward": 1.0}},
            })
            manager = RunManager(jobs_dir, cfg)
            wb = Workbench(data.Library([jobs_dir]), manager)
            try:
                wb.library.sync()
                openrouter_cost = 7.0 * 0.30 + 0.05 * 1.20 + 7.5 * 0.006
                baseten_cost = 7.0 * 0.30 + 0.05 * 1.20 + 7.5 * 0.007

                default_job = wb.job("fh-job")
                self.assertEqual(default_job["pricing"]["schedule"], "openrouter")
                self.assertAlmostEqual(default_job["summary"]["cost_per_task"], openrouter_cost, places=6)
                self.assertAlmostEqual(default_job["costs_by_schedule"]["openrouter"]["cost_per_task"], openrouter_cost, places=6)
                self.assertAlmostEqual(default_job["costs_by_schedule"]["baseten"]["cost_per_task"], baseten_cost, places=6)
                self.assertAlmostEqual(default_job["costs_by_schedule"]["recorded"]["cost_per_task"], 24.0, places=6)

                baseten_job = wb.job("fh-job", price="baseten")
                self.assertEqual(baseten_job["pricing"]["schedule"], "baseten")
                self.assertAlmostEqual(baseten_job["summary"]["cost_per_task"], baseten_cost, places=6)

                recorded_trial = wb.trial("fh-job", "fix-git__a", price="recorded")
                self.assertAlmostEqual(recorded_trial["row"]["cost_usd"], 24.0, places=6)
                self.assertAlmostEqual(recorded_trial["costs_by_schedule"]["baseten"]["cost_usd"], baseten_cost, places=6)

                fh_board = wb.leaderboard("frontier-harness-eval-1.1")
                self.assertEqual(fh_board["pricing"]["schedule"], "auto")
                board_meta = fh_board["boards"][0]["pricing"]
                self.assertEqual((board_meta["effective_schedule"], board_meta["aligned"]), ("baseten", True))
                fh_entry = fh_board["boards"][0]["jobs"][0]
                self.assertAlmostEqual(fh_entry["cost_per_task"], baseten_cost, places=6)
                self.assertAlmostEqual(fh_entry["costs_by_schedule"]["openrouter"], openrouter_cost, places=6)
                self.assertAlmostEqual(fh_entry["costs_by_schedule"]["recorded"], 24.0, places=6)

                fh_override = wb.leaderboard("frontier-harness-eval-1.1", price="openrouter")
                self.assertEqual(fh_override["boards"][0]["pricing"]["effective_schedule"], "openrouter")
                self.assertFalse(fh_override["boards"][0]["pricing"]["aligned"])
                self.assertAlmostEqual(fh_override["boards"][0]["jobs"][0]["cost_per_task"], openrouter_cost, places=6)

                tb_board = wb.leaderboard("terminal-bench-2.1")
                self.assertEqual(tb_board["boards"][0]["pricing"]["effective_schedule"], "openrouter")
                self.assertTrue(tb_board["boards"][0]["pricing"]["aligned"])
                self.assertAlmostEqual(tb_board["boards"][0]["jobs"][0]["cost_per_task"], openrouter_cost, places=6)
            finally:
                wb.close()

    def test_remote_worker_summary_repricing_matches_row_repricing_for_cache_write_and_mixed_statuses(self):
        from bench.harbor.bench import prices, results
        from bench.harbor.bench.workbench import _reprice_view, board_job

        def make_row(task, trial, status, *, input_tokens, output_tokens=0, cache_tokens=0,
                     cache_creation_tokens=0, reward=None, cost_usd=99.0):
            return {
                "trial": trial,
                "task": task,
                "status": status,
                "cause": "provider: err" if status == "invalid" else None,
                "reward": reward,
                "exception": None,
                "stop_reason": "end_turn",
                "empty_final": False,
                "turns": 1,
                "tool_calls": 1,
                "input_tokens": float(input_tokens),
                "initial_input_tokens": None,
                "initial_composition": None,
                "total_tokens": float(input_tokens + output_tokens),
                "tokens_partial": False,
                "cache_tokens": float(cache_tokens),
                "cache_creation_tokens": float(cache_creation_tokens),
                "output_tokens": float(output_tokens),
                "cache_ratio": None,
                "cost_usd": cost_usd,
                "cost_source": "metacodes_catalog_estimate" if cost_usd is not None else "unavailable",
                "requests": 1,
                "profiled_requests": 0,
                "ttft_samples_ms": [],
                "tps_output_tokens": 0,
                "tps_generation_ms": 0,
                "ttft_ms": None,
                "ttft_p50_ms": None,
                "ttft_p95_ms": None,
                "tps": None,
                "started_at": "2026-11-26T00:00:00Z",
                "finished_at": None if status == "running" else "2026-11-26T00:01:00Z",
                "elapsed_s": 60.0,
                "lifecycle": None,
                "phases": {"environment": None, "setup": None, "agent": 10.0, "verifier": None},
                "tests": None,
            }

        def build_pair(name, model, rows):
            header = {
                "name": name, "agent": "metacodes", "model": model, "dataset": "d",
                "attempts": 2, "concurrency": 1, "planned": len(rows),
                "started_at": "2026-11-26T00:00:00Z", "finished_at": "2026-11-26T00:10:00Z",
                "running": any(r["status"] == "running" for r in rows), "wall_s": 600.0,
            }
            local = {**header, "rows": [dict(r) for r in rows], "summary": data.summarize(rows)}
            snapshot = {
                "store_id": "0" * 32,
                "source": "/remote/jobs/" + name,
                "view": {**header, "summary": results.aggregate(rows)},
                "tasks": results.task_summaries(rows),
            }
            results.check_snapshot(snapshot, name)
            remote = {**snapshot["view"], "task_summaries": snapshot["tasks"]}
            return local, remote, snapshot

        sonnet_catalog = {
            "anthropic/claude-sonnet-4.6": {
                "prompt": "0.000003",
                "completion": "0.000015",
                "input_cache_read": "0.0000003",
                "input_cache_write": "0.00000375",
            },
        }
        cw_rows = [
            make_row("task-cw", "task-cw__1", "pass", input_tokens=1_000_000, cache_creation_tokens=1_000_000, reward=1.0),
        ]
        local_cw, remote_cw, _ = build_pair("job-cw", "metask/claude-sonnet-4-6", cw_rows)
        l_cw = _reprice_view(local_cw, None, prices.OPENROUTER, sonnet_catalog)
        r_cw = _reprice_view(remote_cw, None, prices.OPENROUTER, sonnet_catalog)
        self.assertAlmostEqual(l_cw["summary"]["cost_usd"], 3.75, places=6)
        self.assertAlmostEqual(r_cw["summary"]["cost_usd"], 3.75, places=6)
        self.assertAlmostEqual(r_cw["summary"]["cost_per_task"], 3.75, places=6)
        self.assertAlmostEqual(board_job(r_cw, None)["cost_per_task"], 3.75, places=6)

        mixed_rows = [
            make_row("task-inv", "task-inv__1", "pass", input_tokens=1_000_000, reward=1.0),
            make_row("task-inv", "task-inv__2", "invalid", input_tokens=9_000_000, reward=None),
            make_row("task-len", "task-len__1", "pass", input_tokens=1_000_000, reward=1.0),
            make_row("task-len", "task-len__2", "fail", input_tokens=9_000_000, reward=0.0),
        ]
        local_mix, remote_mix, snapshot_mix = build_pair("job-mix", "metask/DeepSeek-V4.1-Flash-1017", mixed_rows)
        for schedule in (prices.BASETEN, prices.OPENROUTER):
            or_catalog = {
                "deepseek/deepseek-v4.1-flash-1017": {
                    "prompt": "0.0000003",
                    "completion": "0.0000012",
                    "input_cache_read": "0.000000006",
                },
            }
            l_view = _reprice_view(local_mix, None, schedule, or_catalog)
            r_view = _reprice_view(remote_mix, None, schedule, or_catalog)
            for key in ("cost_usd", "cost_trials", "cost_per_task", "cost_per_pass", "non_pass_cost_share",
                        "task_cost_sum", "task_pass_sum", "task_cost_tasks"):
                self.assertAlmostEqual(r_view["summary"][key], l_view["summary"][key], places=6, msg=(schedule, key))
            self.assertEqual(r_view["summary"]["cost_by_status"], l_view["summary"]["cost_by_status"])
            self.assertAlmostEqual(board_job(r_view, None)["cost_per_task"], board_job(l_view, None)["cost_per_task"], places=6)

        inv_only_l, inv_only_r, _ = build_pair("job-inv", "metask/DeepSeek-V4.1-Flash-1017", mixed_rows[:2])
        inv_r = _reprice_view(inv_only_r, None, prices.BASETEN, {})
        self.assertAlmostEqual(inv_r["summary"]["cost_per_task"], 0.30, places=6)
        self.assertAlmostEqual(inv_r["summary"]["cost_per_pass"], 0.30, places=6)
        self.assertAlmostEqual(inv_r["summary"]["cost_usd"], 3.00, places=6)
        self.assertAlmostEqual(inv_r["summary"]["non_pass_cost_share"], 0.0, places=6)
        self.assertAlmostEqual(board_job(inv_r, None)["cost_per_task"], 1.50, places=6)

        len_only_l, len_only_r, _ = build_pair("job-len", "metask/DeepSeek-V4.1-Flash-1017", mixed_rows[2:])
        len_r = _reprice_view(len_only_r, None, prices.BASETEN, {})
        self.assertAlmostEqual(len_r["summary"]["cost_per_task"], 1.50, places=6)
        self.assertAlmostEqual(len_r["summary"]["cost_per_pass"], 3.00, places=6)
        self.assertAlmostEqual(len_r["summary"]["non_pass_cost_share"], 0.90, places=6)

        running_rows = [
            make_row("task-run", "task-run__1", "pass", input_tokens=1_000_000, reward=1.0),
            make_row("task-run", "task-run__2", "running", input_tokens=9_000_000, reward=None),
        ]
        local_run, remote_run, _ = build_pair("job-run", "metask/DeepSeek-V4.1-Flash-1017", running_rows)
        for row in local_run["rows"]:
            if row["status"] == "running":
                row.update(status="invalid", cause="execution: cancelled")
        local_run["summary"] = data.summarize(local_run["rows"])
        remote_run["summary"] = results.stopped_summary(remote_run["summary"])
        remote_run["task_summaries"] = {t: results.stopped_summary(g) for t, g in remote_run["task_summaries"].items()}
        l_stopped = _reprice_view(local_run, None, prices.BASETEN, {})
        r_stopped = _reprice_view(remote_run, None, prices.BASETEN, {})
        self.assertAlmostEqual(r_stopped["summary"]["cost_per_task"], l_stopped["summary"]["cost_per_task"], places=6)
        self.assertAlmostEqual(board_job(r_stopped, None)["cost_per_task"], board_job(l_stopped, None)["cost_per_task"], places=6)

        legacy_snapshot = {
            **snapshot_mix,
            "view": {**snapshot_mix["view"], "summary": {k: v for k, v in snapshot_mix["view"]["summary"].items() if k != "tokens_by_status"}},
            "tasks": {t: {k: v for k, v in g.items() if k != "tokens_by_status"} for t, g in snapshot_mix["tasks"].items()},
        }
        results.check_snapshot(legacy_snapshot, "job-mix")
        legacy_remote = {**legacy_snapshot["view"], "task_summaries": legacy_snapshot["tasks"]}
        legacy_baseten = _reprice_view(legacy_remote, None, prices.BASETEN, {})
        self.assertIsNone(legacy_baseten["summary"]["cost_usd"])
        self.assertIsNone(legacy_baseten["summary"]["cost_per_task"])
        legacy_or = _reprice_view(legacy_remote, None, prices.OPENROUTER, {})
        self.assertAlmostEqual(legacy_or["summary"]["cost_usd"], legacy_remote["summary"]["cost_usd"], places=6)

if __name__ == '__main__':
    unittest.main()
