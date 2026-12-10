from __future__ import annotations

import json
import os
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone, tzinfo
from pathlib import Path
from unittest.mock import patch
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from bench.harbor import cli
from bench.harbor.bench import data, profiles, schedule
from bench.harbor.bench.runner import RunManager
from bench.harbor.bench.workbench import Workbench
from bench.harbor.viewer import server
from bench.tests.posix_only import POSIX
from bench.tests.test_bench_workbench import fixture, offline_hugging_face, stop_profiles_and_workers

try:
    ZoneInfo("America/New_York")
    _HAS_NY_ZONEINFO = True
except ZoneInfoNotFoundError:
    _HAS_NY_ZONEINFO = False


class _UsEastern2026(tzinfo):
    _STD = timedelta(hours=-5)
    _DST = timedelta(hours=-4)

    def utcoffset(self, dt: datetime | None) -> timedelta:
        if dt is None:
            return self._STD
        t = dt.replace(tzinfo=None)
        if t < datetime(2026, 3, 8, 2, 0):
            return self._STD
        if t < datetime(2026, 3, 8, 3, 0):
            return self._DST if dt.fold else self._STD
        if t < datetime(2026, 11, 1, 1, 0):
            return self._DST
        if t < datetime(2026, 11, 1, 2, 0):
            return self._STD if dt.fold else self._DST
        return self._STD

    def dst(self, dt: datetime | None) -> timedelta:
        return timedelta(hours=1) if self.utcoffset(dt) == self._DST else timedelta(0)

    def tzname(self, dt: datetime | None) -> str:
        return "EDT" if self.utcoffset(dt) == self._DST else "EST"

    def fromutc(self, dt: datetime) -> datetime:
        utc_naive = dt.replace(tzinfo=None)
        if datetime(2026, 3, 8, 7, 0) <= utc_naive < datetime(2026, 11, 1, 6, 0):
            return (utc_naive + self._DST).replace(tzinfo=self, fold=0)
        fold = 1 if datetime(2026, 11, 1, 6, 0) <= utc_naive < datetime(2026, 11, 1, 7, 0) else 0
        return (utc_naive + self._STD).replace(tzinfo=self, fold=fold)


def _utc(year: int, month: int, day: int, hour: int, minute: int = 0, second: int = 0) -> datetime:
    return datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc)


def _write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload), encoding="utf-8")


def _write_trial(job_dir: Path, task: str, suffix: str, *, reward: float | None = 1.0,
                 exception: str | None = None, finished: bool = True) -> None:
    trial = job_dir / f"{task}__{suffix}"
    _write_json(trial / "config.json", {})
    if not finished:
        return
    _write_json(trial / "result.json", {
        "task_name": f"terminal-bench/{task}",
        "trial_name": f"{task}__{suffix}",
        "started_at": "2026-11-16T08:00:00Z",
        "finished_at": "2026-11-16T08:01:00Z",
        "verifier_result": {"rewards": {"reward": reward}} if reward is not None else None,
        "exception_info": {"exception_type": exception, "exception_message": "err"} if exception else None,
    })


class _FakeClock:
    def __init__(self, initial: datetime):
        self.current = initial

    def __call__(self) -> datetime:
        return self.current

    def set(self, dt: datetime) -> None:
        self.current = dt


class _FakeRuns:
    def __init__(self, jobs_dir: Path):
        self.jobs_dir = jobs_dir
        self.jobs_dir.mkdir(parents=True, exist_ok=True)
        self.records = self.jobs_dir / ".bench-runs"
        self.records.mkdir(parents=True, exist_ok=True)
        self.config = type("Cfg", (), {"default_executor": "local"})()
        self._records: dict[str, dict] = {}
        self.launched: list[tuple[str, dict]] = []
        self.cancelled: list[str] = []
        self._seq = 0

    def setup_running(self) -> bool:
        return False

    def set_concurrency(self, name: str, limit: int, auto: bool) -> None:
        return

    def _next_name(self, suite: str) -> str:
        self._seq += 1
        return f"run-{self._seq:03d}-{suite}"

    def _persist(self, record: dict) -> None:
        _write_json(self.records / (record["name"] + ".json"), record)

    def launch(self, req: dict, *, profile: str | None = None,
               metacodes: dict | None = None, frozen: dict | None = None,
               harness: str | None = None, concurrency: int | None = None,
               auto_concurrency: bool | None = None, dry_run: bool = False,
               **kwargs) -> dict:
        name = self._next_name(req.get("suite", "suite"))
        job_dir = self.jobs_dir / name
        job_dir.mkdir(parents=True, exist_ok=True)
        _write_json(job_dir / "config.json", {
            "agents": [{"name": "bench.harbor.metacodes_agent:MetacodesAgent", "model_name": req.get("model", "m")}],
            "datasets": [{"name": req.get("suite", "terminal-bench-2.1")}],
            "n_attempts": int(req.get("attempts", 1)),
            "n_concurrent_trials": int(concurrency or req.get("concurrency", 2)),
        })
        _write_json(job_dir / "result.json", {
            "started_at": "2026-11-16T08:00:00Z",
            "finished_at": None,
            "n_total_trials": len(req.get("tasks") or []) * int(req.get("attempts", 1)),
        })
        record = {
            "name": name,
            "status": "running",
            "executor": req.get("executor") or "local",
            "profile": profile,
            "metacodes": frozen or metacodes,
            "request": dict(req),
            "created_at": f"2026-11-16T08:00:{self._seq:02d}Z",
            "error": None,
        }
        self._records[name] = record
        self._persist(record)
        self.launched.append((name, dict(req)))
        return dict(record)

    def get(self, name: str) -> dict | None:
        rec = self._records.get(name)
        return dict(rec) if rec else None

    def runs(self) -> list[dict]:
        return [dict(r) for r in self._records.values()]

    def cancel(self, name: str) -> dict:
        self.cancelled.append(name)
        rec = self._records[name]
        if rec["status"] in ("queued", "running"):
            rec["status"] = "cancelling"
        self._persist(rec)
        return dict(rec)

    def finish_run(self, name: str, status: str = "finished", error: str | None = None) -> None:
        rec = self._records[name]
        rec["status"] = status
        rec["error"] = error
        self._persist(rec)
        res_path = self.jobs_dir / name / "result.json"
        if res_path.exists():
            res = json.loads(res_path.read_text(encoding="utf-8"))
            res["finished_at"] = "2026-11-16T08:10:00Z"
            _write_json(res_path, res)

    def set_worker_summary(self, name: str, tasks: dict[str, dict], *, executor: str = "remote-box") -> None:
        rec = self._records[name]
        rec["executor"] = executor
        rec["result_owner"] = executor
        rec["worker_summary"] = {"tasks": tasks}
        self._persist(rec)


class ScheduleMathTest(unittest.TestCase):
    def test_default_state_allows_running(self):
        now = _utc(2026, 6, 15, 10, 0)
        status = schedule.evaluate(schedule.default_state(), at=now)
        self.assertFalse(status["paused"])
        self.assertTrue(status["running_allowed"])
        self.assertEqual(status["mode"], "running")
        self.assertIsNone(status["next_resume_at"])
        self.assertIsNone(status["next_pause_at"])

    def test_manual_pause_blocks_running(self):
        state = {**schedule.default_state(), "paused": True}
        status = schedule.evaluate(state, at=_utc(2026, 6, 15, 10, 0))
        self.assertTrue(status["paused"])
        self.assertFalse(status["running_allowed"])
        self.assertEqual(status["mode"], "paused")

    def test_daytime_window_boundaries_and_transitions(self):
        state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "UTC",
                "windows": [{"days": [0], "start": "09:00", "end": "17:00"}],
            },
        }
        before = schedule.evaluate(state, at=_utc(2026, 6, 15, 8, 59))
        self.assertFalse(before["running_allowed"])
        self.assertEqual(before["mode"], "window_paused")
        self.assertEqual(before["next_resume_at"], "2026-06-15T09:00:00Z")
        self.assertIsNone(before["next_pause_at"])

        inside = schedule.evaluate(state, at=_utc(2026, 6, 15, 9, 0))
        self.assertTrue(inside["running_allowed"])
        self.assertEqual(inside["mode"], "window_open")
        self.assertEqual(inside["next_pause_at"], "2026-06-15T17:00:00Z")

        at_end = schedule.evaluate(state, at=_utc(2026, 6, 15, 17, 0))
        self.assertFalse(at_end["running_allowed"])
        self.assertEqual(at_end["mode"], "window_paused")
        self.assertEqual(at_end["next_resume_at"], "2026-06-22T09:00:00Z")

    def test_overnight_window_wraps_across_midnight(self):
        state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "UTC",
                "windows": [{"days": [0], "start": "22:00", "end": "08:00"}],
            },
        }
        self.assertEqual(schedule.evaluate(state, at=_utc(2026, 6, 15, 21, 59))["mode"], "window_paused")
        mon_night = schedule.evaluate(state, at=_utc(2026, 6, 15, 22, 0))
        self.assertEqual(mon_night["mode"], "window_open")
        self.assertEqual(mon_night["next_pause_at"], "2026-06-16T08:00:00Z")

        tue_early = schedule.evaluate(state, at=_utc(2026, 6, 16, 2, 30))
        self.assertEqual(tue_early["mode"], "window_open")
        self.assertEqual(tue_early["next_pause_at"], "2026-06-16T08:00:00Z")

        tue_morning = schedule.evaluate(state, at=_utc(2026, 6, 16, 8, 0))
        self.assertEqual(tue_morning["mode"], "window_paused")
        self.assertEqual(tue_morning["next_resume_at"], "2026-06-22T22:00:00Z")

        tue_night = schedule.evaluate(state, at=_utc(2026, 6, 16, 22, 0))
        self.assertEqual(tue_night["mode"], "window_paused")

    def test_full_day_window_00_00_to_24_00(self):
        state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "UTC",
                "windows": [{"days": [5, 6], "start": "00:00", "end": "24:00"}],
            },
        }
        sat = schedule.evaluate(state, at=_utc(2026, 6, 20, 12, 0))
        self.assertTrue(sat["running_allowed"])
        self.assertEqual(sat["next_pause_at"], "2026-06-22T00:00:00Z")

        mon = schedule.evaluate(state, at=_utc(2026, 6, 22, 0, 0))
        self.assertFalse(mon["running_allowed"])
        self.assertEqual(mon["next_resume_at"], "2026-06-27T00:00:00Z")

    def test_timezone_evaluation_asia_shanghai(self):
        state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "Asia/Shanghai",
                "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
            },
        }
        shanghai_22_00_in_utc = _utc(2026, 6, 15, 14, 0)
        res = schedule.evaluate(state, at=shanghai_22_00_in_utc)
        self.assertTrue(res["running_allowed"])
        self.assertEqual(res["resolved_timezone"], "Asia/Shanghai")
        self.assertEqual(res["next_pause_at"], "2026-06-16T00:00:00Z")

        shanghai_12_00_in_utc = _utc(2026, 6, 15, 4, 0)
        busy = schedule.evaluate(state, at=shanghai_12_00_in_utc)
        self.assertFalse(busy["running_allowed"])
        self.assertEqual(busy["next_resume_at"], "2026-06-15T14:00:00Z")

    def test_override_window_expires_at_next_window_start(self):
        state = {
            "paused": False,
            "override_until": "2026-06-15T22:00:00Z",
            "schedule": {
                "enabled": True,
                "timezone": "UTC",
                "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
            },
        }
        overridden = schedule.evaluate(state, at=_utc(2026, 6, 15, 14, 0))
        self.assertTrue(overridden["running_allowed"])
        self.assertEqual(overridden["mode"], "window_override")
        self.assertEqual(overridden["override_until"], "2026-06-15T22:00:00Z")

        in_win = schedule.evaluate(state, at=_utc(2026, 6, 15, 22, 0))
        self.assertTrue(in_win["running_allowed"])
        self.assertEqual(in_win["mode"], "window_open")
        self.assertIsNone(in_win["override_until"])

        next_busy = schedule.evaluate(state, at=_utc(2026, 6, 16, 10, 0))
        self.assertFalse(next_busy["running_allowed"])
        self.assertEqual(next_busy["mode"], "window_paused")

    def test_validation_rejects_invalid_inputs(self):
        with self.assertRaises(ValueError):
            schedule.validate_schedule({"enabled": True, "timezone": "UTC", "windows": []})
        with self.assertRaises(ValueError):
            schedule.validate_schedule({"enabled": False, "timezone": "Not/A_Zone", "windows": []})
        with self.assertRaises(ValueError):
            schedule.validate_schedule({"enabled": True, "timezone": "UTC",
                                        "windows": [{"days": [7], "start": "09:00", "end": "10:00"}]})
        with self.assertRaises(ValueError):
            schedule.validate_schedule({"enabled": True, "timezone": "UTC",
                                        "windows": [{"days": [0], "start": "10:00", "end": "10:00"}]})
        with self.assertRaises(ValueError):
            schedule.validate_schedule({"enabled": True, "timezone": "UTC",
                                        "windows": [{"days": [0], "start": "24:00", "end": "08:00"}]})
        with self.assertRaises(ValueError):
            schedule.parse_start_at("2026-06-15T10:00:00")
        with self.assertRaises(ValueError):
            schedule.parse_start_at("not-a-timestamp")

    def test_parse_start_at_and_is_item_due(self):
        iso = schedule.parse_start_at("2026-06-15T18:00:00+08:00")
        self.assertEqual(iso, "2026-06-15T10:00:00Z")
        self.assertIsNone(schedule.parse_start_at(""))
        self.assertIsNone(schedule.parse_start_at(None))
        self.assertTrue(schedule.is_item_due({}, _utc(2026, 6, 15, 9, 0)))
        self.assertFalse(schedule.is_item_due({"start_at": iso}, _utc(2026, 6, 15, 9, 59)))
        self.assertTrue(schedule.is_item_due({"start_at": iso}, _utc(2026, 6, 15, 10, 0)))

    def test_fixed_iana_timezone_fallback_without_tzdata(self):
        with patch.object(schedule, "ZoneInfo", side_effect=ZoneInfoNotFoundError("no tzdata")):
            tz, name = schedule.parse_timezone("Asia/Shanghai")
            self.assertEqual(name, "Asia/Shanghai")
            self.assertEqual(tz.utcoffset(_utc(2026, 6, 15, 0, 0)), timedelta(hours=8))
            with self.assertRaises(ValueError):
                schedule.parse_timezone("America/New_York")

    def _assert_eastern_dst_transitions(self):
        fallback_state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "America/New_York",
                "windows": [{"days": [6], "start": "01:30", "end": "04:00"}],
            },
        }
        before_first = schedule.evaluate(fallback_state, at=_utc(2026, 11, 1, 5, 0))
        self.assertFalse(before_first["running_allowed"])
        self.assertEqual(before_first["next_resume_at"], "2026-11-01T05:30:00Z")

        second_1am = schedule.evaluate(fallback_state, at=_utc(2026, 11, 1, 6, 0))
        self.assertFalse(second_1am["running_allowed"])
        self.assertEqual(second_1am["next_resume_at"], "2026-11-01T06:30:00Z")

        in_second = schedule.evaluate(fallback_state, at=_utc(2026, 11, 1, 6, 30))
        self.assertTrue(in_second["running_allowed"])
        self.assertEqual(in_second["next_pause_at"], "2026-11-01T09:00:00Z")

        spring_state = {
            "paused": False,
            "override_until": None,
            "schedule": {
                "enabled": True,
                "timezone": "America/New_York",
                "windows": [{"days": [6], "start": "02:30", "end": "04:00"}],
            },
        }
        before_gap = schedule.evaluate(spring_state, at=_utc(2026, 3, 8, 6, 30))
        self.assertFalse(before_gap["running_allowed"])
        self.assertEqual(before_gap["next_resume_at"], "2026-03-08T07:00:00Z")
        self.assertFalse(schedule.evaluate(spring_state, at=_utc(2026, 3, 8, 6, 59, 59))["running_allowed"])
        at_gap = schedule.evaluate(spring_state, at=_utc(2026, 3, 8, 7, 0))
        self.assertTrue(at_gap["running_allowed"])
        self.assertEqual(at_gap["next_pause_at"], "2026-03-08T08:00:00Z")

    def test_dst_fallback_and_spring_forward_with_custom_tzinfo(self):
        eastern = _UsEastern2026()
        with patch.object(schedule, "parse_timezone", return_value=(eastern, "America/New_York")):
            self._assert_eastern_dst_transitions()

    @unittest.skipUnless(_HAS_NY_ZONEINFO, "system tzdata required for America/New_York")
    def test_dst_fallback_and_spring_forward_next_transition(self):
        self._assert_eastern_dst_transitions()


class ProfileScheduleStateMachineTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.bundle = self.root / "frozen-bundle"
        (self.bundle / "bin").mkdir(parents=True, exist_ok=True)
        (self.bundle / "bin" / "metacodes").write_bytes(b"fake-bin")
        self.bundle_digest = profiles.frozen_digest(self.bundle)
        self.clock = _FakeClock(_utc(2026, 6, 15, 10, 0))
        self.changes = 0
        self._profile_seq = 0
        self.runs = _FakeRuns(self.root / "jobs")
        self.pm = profiles.ProfileManager(self.runs, clock=self.clock, on_change=self._bump)

    def _bump(self) -> None:
        self.changes += 1

    def _seed_profile(self, tasks: list[str] | None = None, *, attempts: int = 1,
                      start_at: str | None = None, items: list[dict] | None = None) -> str:
        self._profile_seq += 1
        pid = f"prof-{self._profile_seq}"
        if items is None:
            items = [{
                "suite": "terminal-bench-2.1",
                "tasks": list(tasks or ["t1", "t2", "t3"]),
                "attempts": attempts,
                "status": "pending",
                "queued_at": "2026-06-15T09:00:00Z",
                "run": None,
                "error": None,
                "submission": "sub-1",
                "request": {
                    "suite": "terminal-bench-2.1",
                    "tasks": list(tasks or ["t1", "t2", "t3"]),
                    "attempts": attempts,
                    "model": "tokenjoy/test-model",
                },
                **({"start_at": start_at} if start_at else {}),
            }]
        record = {
            "id": pid,
            "name": pid,
            "status": "queued",
            "created_at": "2026-06-15T09:00:00Z",
            "started_at": None,
            "finished_at": None,
            "model": "tokenjoy/test-model",
            "metacodes": {"label": "0.1.0", "digest": self.bundle_digest, "bundle": str(self.bundle)},
            "auto_rerun": False,
            "items": items,
        }
        self.pm.save(record)
        return pid

    def test_pause_and_resume_preserves_valid_trials_local(self):
        pid = self._seed_profile(["t1", "t2", "t3"])
        self.pm.advance()
        rec = self.pm.get(pid)
        self.assertEqual(rec["status"], "running")
        first_run = rec["items"][0]["run"]
        self.assertEqual(self.runs.launched[0][1]["tasks"], ["t1", "t2", "t3"])

        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / first_run, "t2", "a1", reward=None, exception="EnvironmentStartError")

        st = self.pm.pause()
        self.assertTrue(st["paused"])
        self.assertEqual(self.runs.cancelled, [first_run])
        mid = self.pm.get(pid)
        self.assertTrue(mid["items"][0]["pause_requested"])

        self.runs.finish_run(first_run, status="cancelled")
        self.pm.advance()
        paused_rec = self.pm.get(pid)
        item = paused_rec["items"][0]
        self.assertEqual(paused_rec["status"], "queued")
        self.assertEqual(item["status"], "pending")
        self.assertIsNone(item["run"])
        self.assertEqual(item["resumed_runs"], [first_run])
        self.assertEqual(item["request"]["tasks"], ["t2", "t3"])
        self.assertEqual(item["queued_at"], "2026-06-15T09:00:00Z")
        self.assertNotIn("pause_requested", item)
        self.assertEqual(len(self.runs.launched), 1)

        self.pm.resume()
        self.pm.advance()
        resumed_rec = self.pm.get(pid)
        self.assertEqual(resumed_rec["status"], "running")
        self.assertEqual(len(self.runs.launched), 2)
        second_run, second_req = self.runs.launched[1]
        self.assertEqual(second_req["tasks"], ["t2", "t3"])

        _write_trial(self.runs.jobs_dir / second_run, "t2", "a2", reward=1.0)
        _write_trial(self.runs.jobs_dir / second_run, "t3", "a2", reward=0.0)
        self.runs.finish_run(second_run, status="finished")
        self.pm.advance()
        done = self.pm.get(pid)
        self.assertEqual(done["status"], "finished")
        self.assertEqual(profiles.current_runs(done["items"][0]), [first_run, second_run])

    def test_pause_and_resume_preserves_valid_trials_ssh_worker_summary(self):
        pid = self._seed_profile(["t1", "t2"], attempts=2)
        self.pm.advance()
        first_run = self.pm.get(pid)["items"][0]["run"]
        self.runs.set_worker_summary(first_run, {
            "t1": {"valid": 2, "counts": {"pass": 1, "fail": 1, "invalid": 0, "running": 0}},
            "t2": {"valid": 1, "counts": {"pass": 1, "fail": 0, "invalid": 1, "running": 0}},
        })
        self.pm.pause()
        self.runs.finish_run(first_run, status="interrupted")
        self.pm.advance()
        item = self.pm.get(pid)["items"][0]
        self.assertEqual(item["status"], "pending")
        self.assertEqual(item["resumed_runs"], [first_run])
        self.assertEqual(item["request"]["tasks"], ["t2"])
        self.assertEqual(item["request"]["attempts"], 1)

        self.pm.resume()
        self.pm.advance()
        second_run, second_req = self.runs.launched[1]
        self.assertEqual(second_req["tasks"], ["t2"])
        self.assertEqual(second_req["attempts"], 1)
        self.runs.set_worker_summary(second_run, {
            "t2": {
                "trials": 1, "valid": 1, "counts": {"pass": 0, "fail": 1, "invalid": 0, "running": 0},
                "reward_sum": 0.0, "reward_count": 1, "first_valid": 1, "first_passed": 0,
                "first_invalid": 0, "first_pending": 0, "cost_trials": 0, "token_trials": 0,
            },
        })
        self.runs.finish_run(second_run, status="finished")
        self.pm.advance()
        self.assertEqual(self.pm.get(pid)["status"], "finished")

        from bench.harbor.bench import results as res_mod, workbench as wb_mod
        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / first_run, "t1", "a2", reward=0.0)
        _write_trial(self.runs.jobs_dir / first_run, "t2", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / first_run, "t2", "a2", reward=None, exception="EnvironmentStartError")
        _write_trial(self.runs.jobs_dir / second_run, "t2", "b1", reward=0.0)
        r1_rows = data.job_view(self.runs.jobs_dir / first_run)["rows"]
        r2_rows = data.job_view(self.runs.jobs_dir / second_run)["rows"]
        views = {
            first_run: {
                "name": first_run,
                "execution_status": "interrupted",
                "task_summaries": {
                    "t1": res_mod.aggregate([r for r in r1_rows if r["task"] == "t1"]),
                    "t2": res_mod.aggregate([r for r in r1_rows if r["task"] == "t2"]),
                },
            },
            second_run: {
                "name": second_run,
                "execution_status": "finished",
                "task_summaries": {
                    "t2": res_mod.aggregate([r for r in r2_rows if r["task"] == "t2"]),
                },
            },
        }
        latest = {}
        done_item = self.pm.get(pid)["items"][0]
        wb_mod._merge_item_runs(done_item, profiles.current_runs(done_item), views, latest)
        t2_summary = latest[("terminal-bench-2.1", None, "t2")][2]
        self.assertEqual(t2_summary["valid"], 2)
        self.assertEqual(t2_summary["counts"]["pass"], 1)
        self.assertEqual(t2_summary["counts"]["fail"], 1)
        self.assertAlmostEqual(t2_summary["mean_reward"], 0.5)

    def test_pause_zero_progress_moves_run_to_previous_runs(self):
        pid = self._seed_profile(["t1", "t2"])
        self.pm.advance()
        first_run = self.pm.get(pid)["items"][0]["run"]
        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=None, exception="EnvironmentStartError")
        self.pm.pause()
        self.runs.finish_run(first_run, status="cancelled")
        self.pm.advance()
        item = self.pm.get(pid)["items"][0]
        self.assertEqual(item["status"], "pending")
        self.assertEqual(item.get("resumed_runs") or [], [])
        self.assertIn(first_run, item["previous_runs"])
        self.assertEqual(item["request"]["tasks"], ["t1", "t2"])

    def test_pause_all_tasks_completed_during_stop_marks_finished(self):
        pid = self._seed_profile(["t1", "t2"])
        self.pm.advance()
        first_run = self.pm.get(pid)["items"][0]["run"]
        self.pm.pause()
        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / first_run, "t2", "a1", reward=0.0)
        self.runs.finish_run(first_run, status="cancelled")
        self.pm.advance()
        rec = self.pm.get(pid)
        self.assertEqual(rec["status"], "finished")
        self.assertEqual(rec["items"][0]["status"], "finished")
        self.assertIsNone(rec["items"][0]["error"])
        self.assertEqual(profiles.current_runs(rec["items"][0]), [first_run])

    def test_resume_while_pause_still_stopping_requeues_and_relaunches_in_same_advance(self):
        pid = self._seed_profile(["t1", "t2"])
        self.pm.advance()
        first_run = self.pm.get(pid)["items"][0]["run"]
        self.pm.pause()
        self.assertTrue(self.pm.get(pid)["items"][0]["pause_requested"])

        self.pm.resume()
        self.assertTrue(self.pm.get(pid)["items"][0]["pause_requested"])
        self.assertEqual(len(self.runs.launched), 1)

        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=1.0)
        self.runs.finish_run(first_run, status="cancelled")
        self.pm.advance()
        rec = self.pm.get(pid)
        self.assertEqual(rec["status"], "running")
        self.assertEqual(len(self.runs.launched), 2)
        self.assertEqual(self.runs.launched[1][1]["tasks"], ["t2"])

    def test_explicit_cancel_and_stop_win_over_pause(self):
        pid1 = self._seed_profile(["t1"])
        pid2 = self._seed_profile(["t2"])
        self.pm.advance()
        run1 = self.pm.get(pid1)["items"][0]["run"]
        run2 = self.pm.get(pid2)["items"][0]["run"]
        self.pm.pause()
        self.assertTrue(self.pm.get(pid1)["items"][0]["pause_requested"])
        self.assertTrue(self.pm.get(pid2)["items"][0]["pause_requested"])

        self.pm.stop_item(pid1, 0)
        self.pm.cancel(pid2)
        self.runs.finish_run(run1, status="cancelled")
        self.runs.finish_run(run2, status="cancelled")
        self.pm.advance()
        self.assertEqual(self.pm.get(pid1)["items"][0]["status"], "cancelled")
        self.assertEqual(self.pm.get(pid2)["items"][0]["status"], "cancelled")

        pid3 = self._seed_profile(["t3"])
        self.pm.resume()
        self.pm.advance()
        run3 = self.pm.get(pid3)["items"][0]["run"]
        self.pm.pause()
        self.pm.submission_action(pid3, "sub-1", "cancel")
        self.runs.finish_run(run3, status="cancelled")
        self.pm.advance()
        self.assertEqual(self.pm.get(pid3)["items"][0]["status"], "cancelled")

    def test_pause_state_persists_across_manager_restart(self):
        self.pm.pause()
        reloaded = profiles.ProfileManager(self.runs, clock=self.clock)
        self.assertTrue(reloaded.schedule_status()["paused"])
        pid = self._seed_profile(["t1"])
        reloaded.advance()
        self.assertEqual(reloaded.get(pid)["status"], "queued")
        self.assertEqual(self.runs.launched, [])

        reloaded.resume()
        reloaded.advance()
        self.assertEqual(reloaded.get(pid)["status"], "running")
        self.assertEqual(len(self.runs.launched), 1)

    def test_recurring_idle_window_auto_pauses_and_auto_resumes(self):
        self.clock.set(_utc(2026, 6, 15, 22, 30))
        self.pm.set_schedule({
            "enabled": True,
            "timezone": "UTC",
            "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
        })
        pid = self._seed_profile(["t1", "t2"])
        self.pm.advance()
        first_run = self.pm.get(pid)["items"][0]["run"]
        self.assertEqual(self.pm.get(pid)["status"], "running")

        _write_trial(self.runs.jobs_dir / first_run, "t1", "a1", reward=1.0)
        before_changes = self.changes
        self.clock.set(_utc(2026, 6, 16, 8, 5))
        self.pm.advance()
        self.assertGreater(self.changes, before_changes)
        self.assertEqual(self.runs.cancelled, [first_run])
        self.runs.finish_run(first_run, status="cancelled")
        self.pm.advance()
        paused_rec = self.pm.get(pid)
        self.assertEqual(paused_rec["status"], "queued")
        self.assertEqual(paused_rec["items"][0]["request"]["tasks"], ["t2"])

        self.clock.set(_utc(2026, 6, 16, 22, 0))
        self.pm.advance()
        resumed = self.pm.get(pid)
        self.assertEqual(resumed["status"], "running")
        self.assertEqual(len(self.runs.launched), 2)
        self.assertEqual(self.runs.launched[1][1]["tasks"], ["t2"])

    def test_busy_window_override_runs_until_next_idle_window_then_reverts(self):
        self.clock.set(_utc(2026, 6, 15, 14, 0))
        self.pm.set_schedule({
            "enabled": True,
            "timezone": "UTC",
            "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
        })
        self._seed_profile(["t1", "t2"])
        self.pm.advance()
        self.assertEqual(self.runs.launched, [])

        st = self.pm.resume(override_window=True)
        self.pm.advance()
        self.assertEqual(st["mode"], "window_override")
        self.assertEqual(st["override_until"], "2026-06-15T22:00:00Z")
        self.assertEqual(len(self.runs.launched), 1)
        run1 = self.runs.launched[0][0]

        self.clock.set(_utc(2026, 6, 16, 8, 1))
        self.pm.advance()
        self.assertEqual(self.runs.cancelled, [run1])
        self.assertEqual(self.pm.schedule_status()["mode"], "window_paused")

    def test_scheduled_start_at_delays_without_head_of_line_blocking(self):
        pid = self._seed_profile(items=[
            {
                "suite": "terminal-bench-2.1",
                "tasks": ["future-task"],
                "attempts": 1,
                "status": "pending",
                "queued_at": "2026-06-15T09:00:00Z",
                "start_at": "2026-06-15T12:00:00Z",
                "run": None,
                "error": None,
                "submission": "sub-future",
                "request": {"suite": "terminal-bench-2.1", "tasks": ["future-task"], "attempts": 1, "model": "m"},
            },
            {
                "suite": "terminal-bench-2.0",
                "tasks": ["now-task"],
                "attempts": 1,
                "status": "pending",
                "queued_at": "2026-06-15T09:01:00Z",
                "run": None,
                "error": None,
                "submission": "sub-now",
                "request": {"suite": "terminal-bench-2.0", "tasks": ["now-task"], "attempts": 1, "model": "m"},
            },
        ])
        self.pm.advance()
        self.assertEqual([req["tasks"] for _, req in self.runs.launched], [["now-task"]])
        self.assertEqual(self.pm.get(pid)["items"][0]["status"], "pending")
        self.assertEqual(self.pm.get(pid)["items"][0]["start_at"], "2026-06-15T12:00:00Z")

        self.clock.set(_utc(2026, 6, 15, 12, 0))
        self.pm.advance()
        self.assertEqual([req["tasks"] for _, req in self.runs.launched], [["now-task"], ["future-task"]])
        self.assertNotIn("start_at", self.pm.get(pid)["items"][0])

    def test_start_item_now_and_submission_start_now(self):
        pid = self._seed_profile(items=[
            {
                "suite": "terminal-bench-2.1",
                "tasks": ["t1"],
                "attempts": 1,
                "status": "pending",
                "queued_at": "2026-06-15T09:00:00Z",
                "start_at": "2026-06-15T18:00:00Z",
                "run": None,
                "error": None,
                "submission": "sub-a",
                "request": {"suite": "terminal-bench-2.1", "tasks": ["t1"], "attempts": 1, "model": "m"},
            },
            {
                "suite": "terminal-bench-2.0",
                "tasks": ["t2"],
                "attempts": 1,
                "status": "pending",
                "queued_at": "2026-06-15T09:00:00Z",
                "start_at": "2026-06-15T18:00:00Z",
                "run": None,
                "error": None,
                "submission": "sub-b",
                "request": {"suite": "terminal-bench-2.0", "tasks": ["t2"], "attempts": 1, "model": "m"},
            },
        ])
        self.pm.advance()
        self.assertEqual(self.runs.launched, [])

        self.pm.start_item_now(pid, 0)
        self.pm.advance()
        self.assertEqual([req["tasks"] for _, req in self.runs.launched], [["t1"]])
        self.assertEqual(self.pm.get(pid)["items"][1]["start_at"], "2026-06-15T18:00:00Z")

        self.pm.submission_action(pid, "sub-b", "start_now")
        self.pm.advance()
        self.assertEqual([req["tasks"] for _, req in self.runs.launched], [["t1"], ["t2"]])

    def test_scheduled_start_at_respects_pause(self):
        self.pm.pause()
        pid = self._seed_profile(["t1"], start_at="2026-06-15T11:00:00Z")
        self.clock.set(_utc(2026, 6, 15, 11, 5))
        self.pm.advance()
        self.assertEqual(self.runs.launched, [])
        self.assertEqual(self.pm.get(pid)["items"][0]["status"], "pending")

        self.pm.resume()
        self.pm.advance()
        self.assertEqual(len(self.runs.launched), 1)

    def test_multi_attempt_pause_resume_runs_only_deficit_and_combines_trials(self):
        pid = self._seed_profile(["t1", "t2", "t3"], attempts=3)
        self.pm.advance()
        run1 = self.pm.get(pid)["items"][0]["run"]
        _write_trial(self.runs.jobs_dir / run1, "t1", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / run1, "t1", "a2", reward=0.0)
        _write_trial(self.runs.jobs_dir / run1, "t2", "a1", reward=1.0)
        _write_trial(self.runs.jobs_dir / run1, "t2", "a2", reward=None, exception="EnvironmentStartError")

        self.pm.pause()
        self.runs.finish_run(run1, status="cancelled")
        self.pm.advance()
        paused_item = self.pm.get(pid)["items"][0]
        self.assertEqual(paused_item["request"]["tasks"], ["t3"])
        self.assertEqual(paused_item["request"]["attempts"], 3)
        self.assertEqual(paused_item["resume_stages"], [
            {"tasks": ["t2"], "attempts": 2},
            {"tasks": ["t1"], "attempts": 1},
        ])
        self.assertEqual(profiles.public(self.pm.get(pid))["items"][0]["resume_tasks_count"], 3)

        self.pm.resume()
        self.pm.advance()
        run2, req2 = self.runs.launched[1]
        self.assertEqual(req2["tasks"], ["t3"])
        self.assertEqual(req2["attempts"], 3)
        _write_trial(self.runs.jobs_dir / run2, "t3", "a1", reward=1.0)

        self.pm.pause()
        self.runs.finish_run(run2, status="cancelled")
        self.pm.advance()
        paused_item2 = self.pm.get(pid)["items"][0]
        self.assertEqual(paused_item2["request"]["tasks"], ["t2", "t3"])
        self.assertEqual(paused_item2["request"]["attempts"], 2)
        self.assertEqual(paused_item2["resume_stages"], [{"tasks": ["t1"], "attempts": 1}])

        self.pm.resume()
        self.pm.advance()
        run3, req3 = self.runs.launched[2]
        self.assertEqual(req3["tasks"], ["t2", "t3"])
        self.assertEqual(req3["attempts"], 2)
        _write_trial(self.runs.jobs_dir / run3, "t2", "b1", reward=0.0)
        _write_trial(self.runs.jobs_dir / run3, "t2", "b2", reward=1.0)
        _write_trial(self.runs.jobs_dir / run3, "t3", "b1", reward=1.0)
        _write_trial(self.runs.jobs_dir / run3, "t3", "b2", reward=1.0)
        self.runs.finish_run(run3, status="finished")
        self.pm.advance()

        run4, req4 = self.runs.launched[3]
        self.assertEqual(req4["tasks"], ["t1"])
        self.assertEqual(req4["attempts"], 1)
        _write_trial(self.runs.jobs_dir / run4, "t1", "c1", reward=1.0)
        self.runs.finish_run(run4, status="finished")
        self.pm.advance()

        done = self.pm.get(pid)
        self.assertEqual(done["status"], "finished")
        self.assertEqual(profiles.current_runs(done["items"][0]), [run1, run2, run3, run4])

        wb = Workbench(data.Library([self.runs.jobs_dir]), None)
        wb.profiles = self.pm
        view = wb.profile(pid)
        by_task = {g["task"]: g for g in view["tasks"]}
        self.assertEqual(len(by_task["t1"]["attempts"]), 3)
        self.assertEqual(by_task["t1"]["passed"], 2)
        self.assertEqual([a["job"] for a in by_task["t1"]["attempts"]], [run1, run1, run4])
        self.assertEqual([a["attempt_number"] for a in by_task["t1"]["attempts"]], [1, 2, 3])
        self.assertEqual(len(by_task["t2"]["attempts"]), 3)
        self.assertEqual(by_task["t2"]["passed"], 2)
        self.assertEqual([a["job"] for a in by_task["t2"]["attempts"]], [run1, run3, run3])
        self.assertEqual(len(by_task["t3"]["attempts"]), 3)
        self.assertEqual(by_task["t3"]["passed"], 3)
        self.assertEqual([a["job"] for a in by_task["t3"]["attempts"]], [run2, run3, run3])

    def test_workbench_cancel_run_overrides_pause_and_stays_cancelled(self):
        pid = self._seed_profile(["t1", "t2"])
        self.pm.advance()
        run1 = self.pm.get(pid)["items"][0]["run"]
        self.pm.pause()
        self.assertTrue(self.pm.get(pid)["items"][0]["pause_requested"])

        self.pm.cancel_run(run1)
        mid = self.pm.get(pid)["items"][0]
        self.assertNotIn("pause_requested", mid)
        self.assertTrue(mid["cancel_requested"])

        self.runs.finish_run(run1, status="cancelled")
        self.pm.advance()
        self.assertEqual(self.pm.get(pid)["items"][0]["status"], "cancelled")
        self.pm.resume()
        self.pm.advance()
        self.assertEqual(len(self.runs.launched), 1)
        self.assertEqual(self.pm.get(pid)["items"][0]["status"], "cancelled")

    def test_launch_now_respects_pause_busy_window_and_future_only_queue(self):
        future_pid = self._seed_profile(["future-t1"], start_at="2026-06-15T18:00:00Z")
        self.assertEqual(self.pm.active_id(), future_pid)
        self.assertIsNone(self.pm.occupying_id())

        target = {
            "id": "prof-cli",
            "metacodes": {"label": "0.1.0", "digest": self.bundle_digest, "bundle": str(self.bundle)},
            "features": [],
            "harness": None,
            "executable": "metacodes",
        }
        planned_item = {
            "suite": "terminal-bench-2.1",
            "suite_name": "Terminal-Bench 2.1",
            "model": "tokenjoy/test-model",
            "tasks": ["cli-t1"],
            "attempts": 1,
            "executor": "local",
            "route": None,
            "request": {
                "suite": "terminal-bench-2.1",
                "tasks": ["cli-t1"],
                "attempts": 1,
                "model": "tokenjoy/test-model",
            },
        }
        with patch.object(self.pm, "target", return_value=target), \
                patch.object(self.pm, "planned", return_value=planned_item):
            self.pm.pause()
            with self.assertRaisesRegex(ValueError, "暂停"):
                self.pm.launch_now({
                    "suite": "terminal-bench-2.1",
                    "tasks": ["cli-t1"],
                    "attempts": 1,
                    "model": "tokenjoy/test-model",
                })

            self.pm.resume()
            self.pm.set_schedule({
                "enabled": True,
                "timezone": "UTC",
                "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
            })
            with self.assertRaisesRegex(ValueError, "忙时"):
                self.pm.launch_now({
                    "suite": "terminal-bench-2.1",
                    "tasks": ["cli-t1"],
                    "attempts": 1,
                    "model": "tokenjoy/test-model",
                })

            self.pm.resume(override_window=True)
            launched = self.pm.launch_now({
                "suite": "terminal-bench-2.1",
                "tasks": ["cli-t1"],
                "attempts": 1,
                "model": "tokenjoy/test-model",
            })
        self.assertEqual(launched["status"], "running")
        self.assertEqual([req["tasks"] for _, req in self.runs.launched], [["cli-t1"]])
        self.assertEqual(self.pm.get(future_pid)["items"][0]["status"], "pending")

    def test_empty_queue_schedule_transition_triggers_on_change(self):
        self.clock.set(_utc(2026, 6, 15, 21, 59))
        self.pm.set_schedule({
            "enabled": True,
            "timezone": "UTC",
            "windows": [{"days": [0, 1, 2, 3, 4, 5, 6], "start": "22:00", "end": "08:00"}],
        })
        self.pm.advance()
        baseline = self.changes
        self.pm.advance()
        self.assertEqual(self.changes, baseline)

        self.clock.set(_utc(2026, 6, 15, 22, 0))
        self.pm.advance()
        self.assertEqual(self.changes, baseline + 1)

        self.clock.set(_utc(2026, 6, 15, 22, 1))
        self.pm.advance()
        self.assertEqual(self.changes, baseline + 1)

        self.clock.set(_utc(2026, 6, 16, 8, 0))
        self.pm.advance()
        self.assertEqual(self.changes, baseline + 2)


class BenchScheduleHttpIntegrationTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.config, binary_dir = fixture(self.root)
        offline_hugging_face(self)
        self.env = patch.dict(os.environ, {
            "PATH": str(binary_dir) + os.pathsep + os.environ.get("PATH", ""),
            "TOKENJOY_API_KEY": "private-test-value",
        })
        self.env.start()
        self.addCleanup(self.env.stop)
        self.manager = RunManager(self.root / "jobs", self.config)
        self.workbench = Workbench(data.Library([self.manager.jobs_dir]), self.manager)
        self.http = server.make_server(self.workbench, "127.0.0.1", 0)
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.addCleanup(self.http.server_close)
        self.addCleanup(self.http.shutdown)
        self.addCleanup(stop_profiles_and_workers, self.manager)
        self.base_url = f"http://127.0.0.1:{self.http.server_address[1]}/"
        self.client = cli.Client(self.base_url)

    def _wait_profile(self, profile_id: str, statuses=("finished", "cancelled"), timeout: float = 30.0) -> dict:
        deadline = time.monotonic() + timeout
        record = {}
        while time.monotonic() < deadline:
            self.manager.profiles.advance()
            record = self.manager.profiles.get(profile_id)
            if record["status"] in statuses:
                return record
            time.sleep(0.1)
        raise AssertionError(f"profile did not reach {statuses}: {json.dumps(record)}")

    def test_http_schedule_pause_resume_and_validation_without_harbor(self):
        wb = self.client.request("api/workbench")
        self.assertEqual(wb["schedule_status"]["mode"], "running")
        self.assertEqual(self.client.request("api/schedule")["mode"], "running")

        paused = self.client.request("api/pause", {})
        self.assertTrue(paused["paused"])
        self.assertEqual(paused["mode"], "paused")
        self.assertTrue((self.manager.jobs_dir / profiles.SCHEDULE_FILE).exists())

        resumed = self.client.request("api/resume", {})
        self.assertFalse(resumed["paused"])
        self.assertEqual(resumed["mode"], "running")

        saved = self.client.request("api/schedule", {
            "enabled": True,
            "timezone": "Asia/Shanghai",
            "windows": [{"days": [0, 1, 2, 3, 4], "start": "22:00", "end": "08:00"}],
        })
        self.assertTrue(saved["schedule"]["enabled"])
        self.assertEqual(saved["schedule"]["timezone"], "Asia/Shanghai")
        self.assertEqual(saved["resolved_timezone"], "Asia/Shanghai")

        jobs = self.client.request("api/jobs")
        self.assertEqual(jobs["schedule_status"]["schedule"]["timezone"], "Asia/Shanghai")

        req = urllib.request.Request(
            self.base_url + "api/schedule",
            data=json.dumps({"enabled": True, "timezone": "UTC", "windows": []}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(req)
        self.assertEqual(ctx.exception.code, 400)

    @unittest.skipUnless(POSIX, "fake executable and worker signal test are POSIX")
    def test_http_pause_resume_schedule_and_scheduled_run_endpoints(self):
        wb = self.client.request("api/workbench")
        self.assertEqual(wb["schedule_status"]["mode"], "running")
        self.assertEqual(self.client.request("api/schedule")["mode"], "running")

        paused = self.client.request("api/pause", {})
        self.assertTrue(paused["paused"])
        self.assertEqual(paused["mode"], "paused")
        self.assertTrue((self.manager.jobs_dir / profiles.SCHEDULE_FILE).exists())

        future_iso = "2099-01-01T00:00:00Z"
        created = self.client.request("api/profiles/run", {
            "model": "tokenjoy/test-model",
            "attempts": 1,
            "name": "schedule-e2e",
            "start_at": future_iso,
            "items": [{"suite": "terminal-bench-2.1", "tasks": ["fix-git"]}],
        })
        pid = created["id"]
        self.assertEqual(created["status"], "queued")
        self.assertEqual(created["items"][0]["start_at"], future_iso)
        raw_record = self.manager.profiles.get(pid)
        self.assertNotIn("start_at", raw_record["items"][0]["request"])

        self.manager.profiles.advance()
        self.assertEqual(self.manager.runs(), [])

        started_now = self.client.request("api/profile/item", {
            "id": pid,
            "index": 0,
            "action": "start_now",
        })
        self.assertNotIn("start_at", started_now["items"][0])
        self.assertEqual(self.manager.runs(), [])

        resumed = self.client.request("api/resume", {})
        self.assertFalse(resumed["paused"])
        self.assertEqual(resumed["mode"], "running")

        done = self._wait_profile(pid)
        self.assertEqual(done["status"], "finished")
        self.assertEqual(done["items"][0]["status"], "finished")

        view = self.client.request(f"api/profile?id={pid}")
        self.assertEqual(view["schedule_status"]["mode"], "running")
        jobs = self.client.request("api/jobs")
        self.assertEqual(jobs["schedule_status"]["mode"], "running")

        saved = self.client.request("api/schedule", {
            "enabled": True,
            "timezone": "Asia/Shanghai",
            "windows": [{"days": [0, 1, 2, 3, 4], "start": "22:00", "end": "08:00"}],
        })
        self.assertTrue(saved["schedule"]["enabled"])
        self.assertEqual(saved["schedule"]["timezone"], "Asia/Shanghai")

        for path, body in (
            ("api/schedule", {"enabled": True, "timezone": "UTC", "windows": []}),
            ("api/profiles/run", {
                "model": "tokenjoy/test-model",
                "attempts": 1,
                "start_at": "invalid-date",
                "items": [{"suite": "terminal-bench-2.1", "tasks": ["fix-git"]}],
            }),
        ):
            req = urllib.request.Request(
                self.base_url + path,
                data=json.dumps(body).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req)
            self.assertEqual(ctx.exception.code, 400)

    @unittest.skipUnless(POSIX, "fake executable and worker signal test are POSIX")
    def test_http_standalone_launch_respects_pause_and_ignores_future_only_queue(self):
        self.client.request("api/profiles/run", {
            "model": "tokenjoy/test-model",
            "attempts": 1,
            "name": "future-only",
            "start_at": "2099-01-01T00:00:00Z",
            "items": [{"suite": "terminal-bench-2.1", "tasks": ["fix-git"]}],
        })
        self.client.request("api/pause", {})
        req = urllib.request.Request(
            self.base_url + "api/runs",
            data=json.dumps({
                "suite": "terminal-bench-2.1",
                "model": "tokenjoy/test-model",
                "tasks": ["fix-git"],
                "attempts": 1,
            }).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(req)
        self.assertEqual(ctx.exception.code, 400)

        self.client.request("api/resume", {})
        launched = self.client.request("api/runs", {
            "suite": "terminal-bench-2.1",
            "model": "tokenjoy/test-model",
            "tasks": ["fix-git"],
            "attempts": 1,
        })
        self.assertIn(launched["status"], ("queued", "running"))

    def test_read_only_server_rejects_schedule_and_pause_writes(self):
        ro_workbench = Workbench(data.Library([self.manager.jobs_dir]), None)
        ro_http = server.make_server(ro_workbench, "127.0.0.1", 0)
        threading.Thread(target=ro_http.serve_forever, daemon=True).start()
        self.addCleanup(ro_http.server_close)
        self.addCleanup(ro_http.shutdown)
        ro_base = f"http://127.0.0.1:{ro_http.server_address[1]}"

        with urllib.request.urlopen(ro_base + "/api/schedule") as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(json.loads(resp.read().decode("utf-8"))["mode"], "running")

        for path, body in (
            ("/api/pause", {}),
            ("/api/resume", {}),
            ("/api/schedule", {"enabled": False, "timezone": "UTC", "windows": []}),
        ):
            req = urllib.request.Request(
                ro_base + path,
                data=json.dumps(body).encode("utf-8"),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req)
            self.assertEqual(ctx.exception.code, 403)


if __name__ == "__main__":
    unittest.main()
