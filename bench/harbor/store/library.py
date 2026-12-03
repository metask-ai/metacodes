"""The viewer's read path: job views, trial details and run records from the
store, kept current with the jobs directories the service watches.

Views are assembled by bench/harbor/bench/data.py from stored trial
rows; only elapsed times of still-running trials and jobs are refreshed at
read time, exactly as a file read at that moment would compute them.
"""
from __future__ import annotations

import datetime as dt
import json
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, FrozenSet, Iterable, List, Optional, Set, Tuple

from bench.harbor.store import ingest
from bench.harbor.store.backend import Store, Tx
from bench.harbor.bench import data
from bench.harbor.bench.profiles import forget_profile_run

HIDDEN_WORKER_JOBS = ".hidden-worker-jobs"


def _refresh(row: Dict[str, Any], moment: dt.datetime) -> Dict[str, Any]:
    return data.refresh_running(row, moment)


class Cached:
    def __init__(self, load: Callable[[Tx, Optional[List[str]]], Dict[str, Any]]):
        self.load = load
        self.live = False
        self._lock = threading.Lock()
        self._loading = threading.Lock()
        self._values: Dict[str, Any] = {}
        self._complete = False
        self._dirty: Set[str] = set()
        self._epoch = 0

    def reset(self, live: bool) -> None:
        with self._lock:
            self.live = live
            self._epoch += 1
            self._values, self._complete, self._dirty = {}, False, set()

    def changed(self, keys: Iterable[str]) -> None:
        with self._lock:
            self._dirty.update(keys)

    def get(self, store: Store, keys: Optional[List[str]] = None) -> Dict[str, Any]:
        if not self.live:
            with store.read() as tx:
                return self.load(tx, keys)
        with self._loading:
            with self._lock:
                live, complete, dirty, epoch = self.live, self._complete, self._dirty, self._epoch
                self._dirty = set()
            if live and complete and not dirty:
                return self._pick(keys)
            if live:
                with store.read() as tx:
                    fresh = self.load(tx, sorted(dirty) if complete else None)
                if self._store(fresh, complete, dirty, epoch):
                    return self._pick(keys)
        with store.read() as tx:
            return self.load(tx, keys)

    def _store(self, fresh: Dict[str, Any], complete: bool, dirty: Set[str], epoch: int) -> bool:
        with self._lock:
            if epoch != self._epoch:
                return False
            if not complete:
                self._values, self._complete = fresh, True
                return True
            for key in dirty:
                if key in fresh:
                    self._values[key] = fresh[key]
                else:
                    self._values.pop(key, None)
            return True

    def _pick(self, keys: Optional[List[str]]) -> Dict[str, Any]:
        with self._lock:
            if keys is None:
                return dict(self._values)
            return {key: self._values[key] for key in keys if key in self._values}


def _in(column: str, keys: Optional[List[str]]) -> Tuple[str, List[str]]:
    if keys is None:
        return "", []
    return f" WHERE {column} IN ({', '.join('?' * len(keys))})", list(keys)


def _load_jobs(tx: Tx, names: Optional[List[str]]) -> Dict[str, Any]:
    if names is not None and not names:
        return {}
    where, args = _in("name", names)
    headers = tx.query("SELECT name, source_dir, header_json FROM jobs" + where, args)
    where, args = _in("job", names)
    trials: Dict[str, List[Tuple[str, str]]] = {}
    for job, key, row_json in tx.query("SELECT job, name, row_json FROM trials" + where, args):
        trials.setdefault(job, []).append((key, row_json))
    return {name: (source, header_json, tuple(trials.get(name, ()))) for name, source, header_json in headers}


def _load_runs(tx: Tx, names: Optional[List[str]]) -> Dict[str, Any]:
    if names is not None and not names:
        return {}
    where, args = _in("name", names)
    return {row[0]: row[1:] for row in tx.query(f"SELECT name, {ingest.RUN_STATE} FROM runs" + where, args)}


def _load_profiles(tx: Tx, ids: Optional[List[str]]) -> Dict[str, Any]:
    if ids is not None and not ids:
        return {}
    where, args = _in("id", ids)
    return dict(tx.query("SELECT id, record_json FROM profiles" + where, args))


TOPIC_TABLES = {"jobs": "jobs", "trials": "jobs", "worker_jobs": "jobs", "runs": "runs", "profiles": "profiles"}


class StoreLibrary:
    """Jobs, trials and runs addressed by validated names, read from a store."""

    def __init__(self, store: Store, roots: Iterable[Path] = (), *, owns_store: bool = False,
                 min_sync_interval: float = 2.0, log: Callable[[str], None] = ingest.stderr_log):
        self.store = store
        self.roots = [Path(root).expanduser().resolve() for root in roots]
        self.owns_store = owns_store
        self.min_sync_interval = min_sync_interval
        self.log = log
        self._sync_lock = threading.Lock()
        self._last_sync: Optional[float] = None
        self._stop = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._watcher: Optional[threading.Thread] = None
        self._watch_lock = threading.Lock()
        self._watching = threading.Event()
        self.caches = {"jobs": Cached(_load_jobs), "runs": Cached(_load_runs), "profiles": Cached(_load_profiles)}
        self._version = 0
        self._changes = threading.Condition()

    # ------------------------------------------------------------------- sync

    def sync(self, *, verify: bool = False) -> List[ingest.RootResult]:
        """Ingest every watched jobs directory, then refresh stale projections."""
        with self._sync_lock:
            return self._sync(verify)

    def _sync(self, verify: bool) -> List[ingest.RootResult]:
        results = []
        for root in self.roots:
            try:
                results.append(ingest.ingest_root(self.store, root, verify=verify, wait=False, log=self.log,
                                                  stored_runs=lambda: self.caches["runs"].get(self.store),
                                                  stored_profiles=lambda: self.caches["profiles"].get(self.store),
                                                  written=self._written))
            except ValueError as exc:
                self.log("bench store: " + str(exc))
        for job in ingest.refresh_projections(self.store, self.log):
            if job.changed_rows():
                self._written("jobs", job.name)
        self._last_sync = time.monotonic()
        return results

    def maybe_sync(self) -> None:
        """Before a read: sync unless one ran moments ago or is running now."""
        if self._last_sync is not None and time.monotonic() - self._last_sync < self.min_sync_interval:
            return
        if not self._sync_lock.acquire(blocking=False):
            return
        try:
            self._sync(False)
        except Exception as exc:
            self.log(f"bench store: sync failed: {type(exc).__name__}: {exc}")
        finally:
            self._sync_lock.release()

    def start_background(self, interval: float = 10.0) -> None:
        """Sync now and every `interval` seconds on a daemon thread."""

        def loop() -> None:
            while True:
                try:
                    self.sync()
                except Exception as exc:
                    self.log(f"bench store: sync failed: {type(exc).__name__}: {exc}")
                if self._stop.wait(interval):
                    return

        self._thread = threading.Thread(target=loop, name="bench-store-sync", daemon=True)
        self._thread.start()

    def watch(self, retry: float = 5.0) -> None:
        def loop() -> None:
            while not self._stop.is_set():
                with self._watch_lock:
                    store, until = self.store, threading.Event()
                    self._watching = until
                    if self._stop.is_set():
                        return
                try:
                    for topics in store.watch(until):
                        self._changed(topics)
                except Exception as exc:
                    self.log(f"bench store: change feed lost: {type(exc).__name__}: {exc}")
                self._reset(False)
                if not until.is_set():
                    self._stop.wait(retry)

        self._watcher = threading.Thread(target=loop, name="bench-store-changes", daemon=True)
        self._watcher.start()

    def _written(self, table: str, key: str) -> None:
        self.caches[table].changed([key])

    def _written_jobs(self, jobs: Iterable[str]) -> None:
        for job in jobs:
            self._written("jobs", job)
            self._written("runs", job)

    def _reset(self, live: bool) -> None:
        for cache in self.caches.values():
            cache.reset(live)
        self._announce()

    def _changed(self, topics: Optional[FrozenSet[str]]) -> None:
        if topics is None:
            self._reset(True)
            return
        for topic in topics:
            table, _, key = topic.partition(":")
            if table in TOPIC_TABLES:
                self.caches[TOPIC_TABLES[table]].changed([key])
        self._announce()

    def _announce(self) -> None:
        with self._changes:
            self._version += 1
            self._changes.notify_all()

    def change_version(self) -> int:
        with self._changes:
            return self._version

    def wait_change(self, seen: int, timeout: float) -> int:
        with self._changes:
            self._changes.wait_for(lambda: self._version != seen or self._stop.is_set(), timeout)
            return self._version

    def _rewatch(self) -> None:
        with self._watch_lock:
            self._watching.set()

    def close(self) -> None:
        self._stop.set()
        self._rewatch()
        self._announce()
        if self.owns_store:
            # A sync in flight finishes first; it owns pooled connections.
            with self._sync_lock:
                self.store.close()

    # ------------------------------------------------------------------- read

    def job_names(self) -> List[str]:
        if self.caches["jobs"].live:
            return sorted(self.caches["jobs"].get(self.store))
        with self.store.read() as tx:
            return sorted(row[0] for row in tx.query("SELECT name FROM jobs"))

    def _views(self, names: Optional[List[str]], with_rows: bool) -> Dict[str, Dict[str, Any]]:
        return {name: view for name, (_, view) in self.stored_views(names, with_rows).items()}

    def stored_views(self, names: Optional[List[str]], with_rows: bool = True) -> Dict[str, Tuple[str, Dict[str, Any]]]:
        if names is not None and not names:
            return {}
        moment = dt.datetime.now(dt.timezone.utc)
        jobs = self.caches["jobs"].get(self.store, None if names is None else sorted(set(names)))
        views = {}
        for name, (source, header_json, trials) in jobs.items():
            rows = [(key, _refresh(json.loads(row_json), moment)) for key, row_json in trials]
            # data.trial_dirs' order: by name, then by path (the key).
            job_rows = [row for _, row in sorted(rows, key=lambda item: (item[1]["trial"], item[0]))]
            views[name] = (source, data.assemble_view(json.loads(header_json), job_rows, with_rows))
        return views

    def job_view(self, name: Any, with_rows: bool = True) -> Optional[Dict[str, Any]]:
        if not isinstance(name, str) or not data.NAME.match(name):
            return None
        return self._views([name], with_rows).get(name)

    def overview(self) -> List[Dict[str, Any]]:
        views = list(self._views(None, False).values())
        return sorted(views, key=lambda view: view["started_at"] or "", reverse=True)

    def task_names(self, exclude_jobs: Iterable[str] = ()) -> List[str]:
        excluded = set(exclude_jobs)
        with self.store.read() as tx:
            rows = tx.query("SELECT DISTINCT job, task FROM trials")
        return sorted({task for job, task in rows if job not in excluded})

    def task_trials(self, task: Any) -> Dict[str, Tuple[Dict[str, Any], List[Tuple[str, Dict[str, Any], Dict[str, Any]]]]]:
        if not isinstance(task, str) or not 1 <= len(task) <= 255 or "\x00" in task or ".." in task:
            return {}
        moment = dt.datetime.now(dt.timezone.utc)
        with self.store.read() as tx:
            found = tx.query(
                "SELECT t.job, t.name, t.row_json, t.detail_json, j.header_json "
                "FROM trials t JOIN jobs j ON j.name = t.job WHERE t.task = ?",
                (task,),
            )
        grouped: Dict[str, Tuple[Dict[str, Any], List[Tuple[str, Dict[str, Any], Dict[str, Any]]]]] = {}
        for job, key, row_json, detail_json, header_json in found:
            row = _refresh(json.loads(row_json), moment)
            detail = json.loads(detail_json)
            if job not in grouped:
                grouped[job] = (json.loads(header_json), [])
            grouped[job][1].append((key, row, detail))
        for job, (header, items) in grouped.items():
            items.sort(key=lambda item: (item[1]["trial"], item[0]))
            ordered = sorted(items, key=lambda item: data.trial_order(item[1]))
            for attempt, (_, row, _) in enumerate(ordered, 1):
                row["attempt_number"] = attempt
                row["first_attempt"] = attempt == 1
            grouped[job] = (header, ordered)
        return grouped

    def trial_record(self, job: Any, trial: Any) -> Optional[Tuple[str, str, str]]:
        if not all(isinstance(v, str) and data.NAME.match(v) for v in (job, trial)):
            return None
        with self.store.read() as tx:
            found = tx.query("SELECT name, projection, detail_json FROM trials WHERE job = ? AND (name = ? OR "
                             "substr(name, length(name) - length(?)) = ?)", (job, trial, trial, "/" + trial))
        return min(found) if found else None

    def trial_detail(self, job: Any, trial: Any) -> Optional[Dict[str, Any]]:
        found = self.trial_record(job, trial)
        if not found:
            return None
        detail = json.loads(found[2])
        _refresh(detail["row"], dt.datetime.now(dt.timezone.utc))
        return detail

    def trial_view(self, name, trial):
        detail = self.trial_detail(name, trial)
        if detail:
            view = self.job_view(name)
            for row in view["rows"] if view else ():
                if row["trial"] == trial:
                    detail["row"] = row
                    break
        return detail

    def worker_only(self, name=None):
        query = ("SELECT w.job, j.source_dir FROM worker_jobs w JOIN jobs j ON j.name = w.job "
                 "WHERE NOT EXISTS (SELECT 1 FROM runs WHERE name = w.job)")
        args = []
        if name is not None:
            query += " AND w.job = ?"
            args.append(name)
        with self.store.read() as tx:
            rows = tx.query(query, args)
        hidden = set()
        for job, source in rows:
            path = Path(source)
            if (path.name != job or path.parent not in self.roots or not ingest.is_job_dir(path)
                    or (path.parent / ".bench-runs" / HIDDEN_WORKER_JOBS / job).exists()):
                hidden.add(job)
        return hidden

    def _protected_jobs(self, jobs, receipts):
        with self.store.read() as tx:
            return set(receipts).union(job for job in jobs if tx.one("SELECT 1 FROM worker_jobs WHERE job = ?", (job,)))

    def run_record(self, name: Any) -> Optional[Dict[str, Any]]:
        if not isinstance(name, str) or not data.NAME.match(name):
            return None
        row = self.caches["runs"].get(self.store, [name]).get(name)
        return json.loads(row[0]) if row else None

    def profile_records(self) -> List[Dict[str, Any]]:
        return [json.loads(record_json) for record_json in self.caches["profiles"].get(self.store).values()]

    def run_records(self) -> List[Dict[str, Any]]:
        return [json.loads(row[0]) for row in self.caches["runs"].get(self.store).values()]

    def delete_profile(self, profile: str, jobs: List[str], jobs_dir: Path, manifest: Path,
                       remove_files: Callable[[set], None], worker_jobs=()) -> None:
        """Delete a profile this jobs directory owns: its job files, then its
        rows, then its manifest, so a failure at any step leaves a profile
        that a retry finds and finishes."""
        jobs_dir = Path(jobs_dir).resolve()
        with self._sync_lock, ingest.root_lock(jobs_dir, wait=False):
            worker_jobs = self._protected_jobs(jobs, worker_jobs)
            owners = [("profiles", "id", profile, jobs_dir / ingest.PROFILES_DIR)] + _job_owners(jobs, jobs_dir, worker_jobs)
            sources = self._owned_sources(owners, f"评测配置 {profile}")
            if sources[("profiles", profile)] is None and not manifest.exists():
                raise ValueError("评测配置不存在")
            remove_files(worker_jobs)
            with self.store.transaction() as tx:
                _delete_job_rows(tx, jobs, worker_jobs)
                tx.execute("DELETE FROM profiles WHERE id = ?", (profile,))
            self._written_jobs(jobs)
            self._written("profiles", profile)
            try:
                manifest.unlink(missing_ok=True)
            except OSError as exc:
                raise ValueError(f"删除评测配置清单失败（{exc}），可以重试") from None

    def delete_job(self, job: str, jobs_dir: Path, remove_files: Callable[[set], None], worker_jobs=()) -> None:
        """Delete one job this jobs directory owns: its files (`remove_files`
        also unlinks it from the profile manifests), then in one transaction
        its rows and its links from this directory's profile rows, so a
        failure leaves a job that a retry finds and finishes."""
        jobs_dir = Path(jobs_dir).resolve()
        with self._sync_lock, ingest.root_lock(jobs_dir, wait=False):
            worker_jobs = self._protected_jobs([job], worker_jobs)
            sources = self._owned_sources(_job_owners([job], jobs_dir, worker_jobs), f"作业 {job}")
            owner = "runs" if job in worker_jobs else "jobs"
            if sources[(owner, job)] is None:
                raise ValueError("作业不存在")
            remove_files(worker_jobs)
            with self.store.transaction() as tx:
                _delete_job_rows(tx, [job], worker_jobs)
                profiles = tx.query("SELECT id, record_json FROM profiles WHERE source_dir = ?",
                                    (str(jobs_dir / ingest.PROFILES_DIR),))
                forgotten = []
                for profile, record_json in profiles:
                    record = json.loads(record_json)
                    if forget_profile_run(record, job):
                        tx.execute("UPDATE profiles SET record_json = ? WHERE id = ?", (ingest._json(record), profile))
                        forgotten.append(profile)
            self._written_jobs([job])
            for profile in forgotten:
                self._written("profiles", profile)

    def _owned_sources(self, owners, label: str):
        with self.store.read() as tx:
            sources = {(table, value): tx.one(f"SELECT source_dir FROM {table} WHERE {key} = ?", (value,))
                       for table, key, value, _ in owners}
        for table, _, value, source in owners:
            row = sources[(table, value)]
            if row and row[0] != str(source):
                raise ValueError(f"{label} 的数据来自 {Path(row[0]).parent}，请在那个 jobs 目录的工作台删除")
        return sources

    def replace_store(self, store: Store) -> Store:
        """Serve from `store` from now on; returns the previous store, which
        the caller closes. A sync in flight finishes on the old one first."""
        with self._sync_lock:
            with self._watch_lock:
                previous, self.store = self.store, store
                self._watching.set()
            self._last_sync = None
            self._reset(False)
        return previous

    def storage(self) -> Dict[str, Any]:
        return {"jobs_dirs": [str(root) for root in self.roots], "database": self.store.describe()}


def _job_owners(jobs: List[str], jobs_dir: Path, worker_jobs):
    owners = []
    for job in jobs:
        owners.append(("runs", "name", job, jobs_dir / ".bench-runs"))
        if job not in worker_jobs:
            owners.append(("jobs", "name", job, jobs_dir / job))
    return owners


def _delete_job_rows(tx, jobs: List[str], worker_jobs=()) -> None:
    digests: List[str] = []
    for job in jobs:
        digests += [d for row in tx.query("SELECT spec_sha256, log_sha256 FROM runs WHERE name = ?", (job,)) for d in row]
        tx.execute("DELETE FROM runs WHERE name = ?", (job,))
        if job not in worker_jobs:
            digests += [d for row in tx.query("SELECT sha256, tail_sha256 FROM files WHERE job = ?", (job,)) for d in row]
            tx.execute("DELETE FROM jobs WHERE name = ? AND NOT EXISTS (SELECT 1 FROM worker_jobs WHERE job = ?)", (job, job))
    ingest.collect_garbage(tx, digests)
