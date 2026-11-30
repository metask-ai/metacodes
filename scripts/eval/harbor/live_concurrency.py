from __future__ import annotations

import collections
import json
import math
import os
import sys
import time
from pathlib import Path

from scripts.eval.harbor import trial_lifecycle
from scripts.eval.harbor.bench import monitor_probe

FILE_ENV = "METACODES_BENCH_CONCURRENCY_FILE"
POLL_SECONDS = 1.0
SAMPLE_SECONDS = 30.0
TARGET_LOAD = 0.8
TOLERANCE = 0.1
GROWTH = 0.25

Setting = collections.namedtuple("Setting", "limit auto")
Usage = collections.namedtuple("Usage", "cpu memory")


def parse(text):
    words = text.split()
    auto = words[:1] == ["auto"]
    if auto:
        words = words[1:]
    try:
        limit = int(words[0]) if len(words) == 1 else 0
    except ValueError:
        return None
    return Setting(limit, auto) if limit >= 1 else None


def read_setting(path, fallback):
    try:
        found = parse(Path(path).read_text(encoding="utf-8"))
    except OSError:
        return fallback
    return found or fallback


def read(path, fallback):
    return read_setting(path, Setting(fallback, False)).limit


def replace(path, text):
    path = Path(path)
    staging = path.with_name(path.name + ".tmp")
    staging.write_text(text, encoding="utf-8")
    os.replace(staging, path)


def write(path, value, auto=False):
    replace(path, ("auto " if auto else "") + str(value))


def live_path(path):
    return Path(str(path) + ".live")


def read_live(path):
    try:
        value = json.loads(live_path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return value if isinstance(value, dict) else None


def report(text):
    print("[并发] " + text, file=sys.stderr, flush=True)


class HostLoad:
    def __init__(self, proc="/proc"):
        self.proc = proc
        self.before = self.cpu()

    def cpu(self):
        return monitor_probe.cpu_times(monitor_probe.read_text(os.path.join(self.proc, "stat")))

    @property
    def measurable(self):
        return self.before is not None

    def sample(self):
        after = self.cpu()
        busy = monitor_probe.cpu_busy(self.before, after)
        self.before = after
        memory = monitor_probe.memory(monitor_probe.read_text(os.path.join(self.proc, "meminfo"))) or {}
        if busy is None or not memory.get("total") or memory.get("available") is None:
            return None
        return Usage(busy / 100.0, 1.0 - memory["available"] / memory["total"])


def next_limit(limit, ceiling, running, usage):
    pressure = max(usage) / TARGET_LOAD
    if pressure > 1 + TOLERANCE:
        wanted = min(limit, math.floor(running / pressure))
    elif pressure < 1 - TOLERANCE and running >= limit:
        grown = limit + max(1, math.floor(limit * GROWTH))
        wanted = grown if pressure == 0 else min(grown, math.floor(running / pressure))
    else:
        wanted = limit
    return max(1, min(ceiling, wanted))


def percent(value):
    return None if value is None else round(100.0 * value, 1)


class LiveLimit:
    def __init__(self, path, fallback, running=lambda: 0, load=HostLoad, log=report):
        self.path = path
        self.fallback = Setting(fallback, False)
        self.setting = read_setting(path, self.fallback)
        self.read_at = time.monotonic()
        self.running = running
        self.load_source = load
        self.log = log
        self.load = None
        self.auto_limit = None
        self.sampled_at = 0.0
        self.usage = None
        self.published = None

    def current(self):
        now = time.monotonic()
        if now - self.read_at >= POLL_SECONDS:
            self.setting = read_setting(self.path, self.fallback)
            self.read_at = now
        if not self.setting.auto:
            self.auto_limit = None
            return self.setting.limit
        return self.adjusted(now)

    def adjusted(self, now):
        ceiling = self.setting.limit
        if self.auto_limit is None:
            self.load = self.load_source()
            self.usage = None
            self.sampled_at = now
            self.auto_limit = max(1, min(ceiling, self.running()))
            if not self.load.measurable:
                self.auto_limit = ceiling
                self.log(f"读不到执行机器的 CPU 和内存负载，自动并发按上限 {ceiling} 运行")
        elif self.load.measurable and now - self.sampled_at >= SAMPLE_SECONDS:
            self.sampled_at = now
            self.usage = self.load.sample()
            if self.usage is not None:
                before = self.auto_limit
                self.auto_limit = next_limit(before, ceiling, self.running(), self.usage)
                if self.auto_limit != before:
                    self.log(f"自动并发 {before} → {self.auto_limit}（CPU {percent(self.usage.cpu)}%，"
                             f"内存 {percent(self.usage.memory)}%，上限 {ceiling}）")
        if not self.load.measurable:
            self.auto_limit = ceiling
        self.auto_limit = min(self.auto_limit, ceiling)
        self.publish(ceiling)
        return self.auto_limit

    def publish(self, ceiling):
        usage = self.usage or Usage(None, None)
        value = {"limit": self.auto_limit, "ceiling": ceiling,
                 "cpu_percent": percent(usage.cpu), "memory_percent": percent(usage.memory)}
        if value == self.published:
            return
        try:
            replace(live_path(self.path), json.dumps(value))
            self.published = value
        except OSError:
            pass


def install(queue_class, environ=os.environ):
    path = environ.get(FILE_ENV)
    if not path:
        return

    async def run_trial(queue, trial_config):
        if not hasattr(queue, "lifecycle"):
            limit = LiveLimit(path, queue._n_concurrent, running=lambda: queue.lifecycle.running)
            queue.lifecycle = trial_lifecycle.Scheduler(limit.current, lambda: POLL_SECONDS)
        return await queue.lifecycle.run(trial_config, queue._execute_trial_with_retries)

    queue_class._run_trial = run_trial
