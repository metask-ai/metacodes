"""Profiles: one frozen metacodes version with fixed advanced features.

A profile is what an evaluation tests: the Linux bundle frozen when the
profile was created (copied, once per content digest, to
`<state>/bundles/frozen/<digest>/` and made read-only) and the advanced
features every run of it enables. The profile id is derived from both, so the
same bundle with the same features is always the same profile. Rebuilding the
configured bundle (`bench setup` overlays a checkout in place) or switching
`workbench.json` to another version never changes a profile already created;
before each launch the copy is checked against its digest.

Runs are queued on a profile as often as wanted; each queued dataset becomes
an ordinary workbench run (a Harbor job) whose record names the profile.
Every active profile runs at once: the workbench's one concurrency setting
(`<jobs>/.bench-concurrency`) is shared by the running datasets of all of
them. A rerun of a task replaces its earlier result in the profile's view. The durable state is
`<jobs>/.bench-profiles/<id>.json`, rewritten atomically; the scheduler
thread only advances what that file says, so a restarted service resumes the
queue where it stopped. The store ingests the records (`profiles` table).
Batch records of earlier versions (`<jobs>/.bench-batches/`) are merged into
the profiles of their bundle and features once, when the manager starts.
"""
from __future__ import annotations

import hashlib
import itertools
import json
import re
import shutil
import threading
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional

from bench.harbor import live_concurrency, suites
from bench.harbor.command import (ADVANCED_FEATURES, DEFAULT_EXECUTABLE, bundle_version, check_bundle, checked_executable,
                                    checked_harness, default_settings, harness_view, resolve_executable)
from bench.harbor.store.ingest import PROFILES_DIR
from bench.harbor.bench import builds, data, executors, schedule, setup
from bench.harbor.bench.runner import (ACTIVE, DEFAULT_CONCURRENCY, DEFAULT_FEATURES, ExecutorUnreachable, atomic_json,
                                              chosen_features, now, settings)

MAX_ITEMS = 16
MAX_MODELS = 8
MAX_TARGETS = 8
MAX_AUTO_RERUNS = 2
NAME_LIMIT = 80
PROFILE_ACTIVE = ("queued", "running", "cancelling")
LEGACY_BATCHES_DIR = ".bench-batches"
ITEM_DONE = ("finished", "failed", "cancelled", "interrupted", "skipped")
SEMVER_RELEASE = re.compile(r"^v?\d+\.\d+\.\d+$")
FINAL_RELEASE = re.compile(r"^(?:agentcore-)?v?\d+\.\d+\.\d+$")
DEV_NAME = re.compile(r"^(?:metask-agentcore|metacodes)-dev-([0-9a-f]{7,40}|worktree)-")
CONCURRENCY_FILE = ".bench-concurrency"
SCHEDULE_FILE = ".bench-schedule.json"


# ------------------------------------------------------------------ versions


def _agentcore_release_tag(manifest: Dict[str, Any], version: Optional[str]) -> Optional[str]:
    if manifest.get("name") == "agentcore" and version and SEMVER_RELEASE.match(version):
        return f"agentcore-v{version.removeprefix('v')}"
    return version


def bundle_label(path: Path, manifest: Dict[str, Any], source: Optional[Dict[str, Any]] = None) -> str:
    """How the page names a metacodes bundle: a release version, or the
    checkout commit a development overlay was built from."""
    release = bundle_version(manifest)
    info = builds.build_info(Path(path)) if builds.is_git_unit(path) else None
    if info and info.get("commit"):
        at = (info.get("committed_at") or "")[:16].replace("T", " ")
        return f"git {info['commit'][:8]}" + (f" · {at}" if at else "") + (f"（{release}）" if release else "")
    if isinstance(source, dict) and source.get("kind") == "checkout-overlay":
        base = source.get("base_release") or release
        return f"dev {source.get('commit')}" + (f"（基于 {base}）" if base else "")
    match = DEV_NAME.match(Path(path).name)
    if match:
        return f"dev {match.group(1)}" + (f"（基于 {release}）" if release else "")
    if isinstance(source, dict) and source.get("kind") == "release" and source.get("version"):
        return str(source["version"])
    return str(_agentcore_release_tag(manifest, release) or Path(path).name)


def bundle_commit(path: Path, manifest: Dict[str, Any], source: Optional[Dict[str, Any]] = None) -> Optional[str]:
    if isinstance(source, dict) and source.get("commit"):
        return str(source["commit"])
    match = DEV_NAME.match(Path(path).name)
    if match and match.group(1) != "worktree":
        return match.group(1)
    commit = (manifest.get("source") or {}).get("commit") if isinstance(manifest.get("source"), dict) else None
    return str(commit) if commit else None


def bundle_release(path: Path, manifest: Dict[str, Any], source: Optional[Dict[str, Any]]) -> Optional[str]:
    if builds.is_git_unit(path) or DEV_NAME.match(Path(path).name):
        return None
    if isinstance(source, dict) and source.get("kind") == "checkout-overlay":
        return None
    if isinstance(source, dict) and source.get("kind") == "release" and source.get("version"):
        version = str(source["version"])
    else:
        version = _agentcore_release_tag(manifest, bundle_version(manifest)) or ""
    return version if FINAL_RELEASE.match(version) else None


def bundle_choices(cfg: Dict[str, Any], config_path: Path, executable: Optional[str] = None) -> List[Dict[str, Any]]:
    """The bundles a profile can freeze: the configured one first, then the
    releases published on GitHub and found under `<state>/bundles/`, newest
    first, each marked downloaded or not, then the bundles built here (never
    the frozen copies). A release not yet downloaded is fetched when used."""
    selected = resolve_executable(executable)
    choices: List[Dict[str, Any]] = []
    seen = set()

    def add(path: Any, source: Optional[Dict[str, Any]], current: bool) -> None:
        try:
            resolved = Path(path).expanduser().resolve()
        except (OSError, RuntimeError, TypeError):
            return
        if resolved in seen or any(c["id"] == resolved.name for c in choices):
            return
        try:
            manifest = check_bundle(resolved, selected)
        except ValueError:
            return
        if not builds.selectable(resolved, cfg.get("source_repo"), executable=selected):
            return
        if builds.is_git_unit(resolved):
            source = None
        seen.add(resolved)
        release = bundle_release(resolved, manifest, source)
        choices.append({"id": resolved.name, "path": str(resolved), "current": current,
                        "label": bundle_label(resolved, manifest, source),
                        "commit": bundle_commit(resolved, manifest, source),
                        "source": source if isinstance(source, dict) else None,
                        "kind": "release" if release else "build", "version": release,
                        "executable": selected, "downloaded": True})

    if cfg.get("bundle"):
        add(cfg["bundle"], cfg.get("bundle_source"), True)
    root = Path(config_path).parent / "bundles"
    try:
        children = sorted(root.iterdir())
    except OSError:
        children = []
    for child in children:
        if child.is_dir() and not child.is_symlink() and child.name != "frozen" and ".staging" not in child.name \
                and ".tmp-" not in child.name:
            add(child, None, False)
    local = {c["version"] for c in choices if c["kind"] == "release"}
    for version in setup.published_releases():
        name = setup.release_name(version)
        if version not in local and all(c["id"] != name for c in choices):
            choices.append({"id": name, "path": str(root / name), "current": False, "label": version,
                            "commit": None, "source": None, "kind": "release", "version": version,
                            "executable": selected, "downloaded": False})
    return sorted(choices, key=lambda c: (not c["current"], c["kind"] != "release",
                                          [-n for n in setup.version_key(c["version"] or "")],
                                          not setup.AGENTCORE_RELEASE.fullmatch(c["version"] or "")))


def current_metacodes(cfg: Dict[str, Any], used: Optional[str] = None,
                      executable: Optional[str] = None) -> Optional[Dict[str, Any]]:
    """The bundle a run uses, unfrozen, as its record names it."""
    path = used or cfg.get("bundle")
    if not path:
        return None
    selected = resolve_executable(executable)
    resolved = Path(path).expanduser().resolve()
    try:
        manifest = check_bundle(resolved, selected)
    except ValueError:
        return None
    source = None if builds.is_git_unit(resolved) else cfg.get("bundle_source")
    return {"label": bundle_label(resolved, manifest, source), "commit": bundle_commit(resolved, manifest, source),
            "bundle": str(resolved), "executable": selected, "frozen": False}


def bundle_files(root: Path) -> List[str]:
    return executors.tree_files(root)


def frozen_digest(root: Path) -> str:
    return executors.tree_digest(root, bundle_files(root))


def freeze(choice: Dict[str, Any], config_path: Path, executable: Optional[str] = None) -> Dict[str, Any]:
    """Copy a bundle, once per content digest, to an immutable location and
    describe it. The copy is verified before it is published."""
    selected = resolve_executable(executable or choice.get("executable"))
    source_path = Path(choice["path"])
    digest = frozen_digest(source_path)
    root = Path(config_path).parent / "bundles" / "frozen"
    target = root / digest
    marker = root / (digest + ".json")
    if not (marker.is_file() and target.is_dir() and frozen_digest(target) == digest):
        root.mkdir(parents=True, exist_ok=True)
        staging = root / (digest + ".tmp-" + uuid.uuid4().hex[:8])
        try:
            shutil.copytree(source_path, staging, symlinks=True)
            if frozen_digest(staging) != digest:
                raise ValueError("冻结 metacodes 版本时发行包发生了变化，请稍后重试")
            for name in bundle_files(staging):
                path = staging / name
                path.chmod(path.stat().st_mode & ~0o222)
            if target.exists():
                shutil.rmtree(target, ignore_errors=True)
            staging.replace(target)
        finally:
            if staging.exists():
                shutil.rmtree(staging, ignore_errors=True)
    manifest = check_bundle(target, selected)
    binary = target / "bin" / selected
    info = {"label": choice["label"], "commit": choice.get("commit"), "digest": digest, "bundle": str(target),
            "source_bundle": str(source_path), "release": bundle_version(manifest), "executable": selected,
            "binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest() if binary.is_file() else None,
            "frozen": True}
    if not marker.is_file():
        atomic_json(marker, {**info, "frozen_at": now()})
    return info


# ------------------------------------------------------------------ profiles


def checked_name(value: Any) -> Optional[str]:
    name = value or ""
    if not isinstance(name, str) or len(name) > NAME_LIMIT or any(ord(c) < 32 for c in name):
        raise ValueError(f"评测配置名称最多 {NAME_LIMIT} 个字符")
    return name.strip() or None


def checked_models(request: Dict[str, Any]) -> List[Any]:
    """The models one queue request runs every dataset with, in order."""
    if "models" not in request:
        return [request.get("model")]
    models = request["models"]
    if "model" in request or not isinstance(models, list) or not 1 <= len(models) <= MAX_MODELS:
        raise ValueError(f"models 需要 1–{MAX_MODELS} 个模型，并且不能和 model 同时使用")
    if len(set(map(str, models))) != len(models):
        raise ValueError("models 里有重复的模型")
    return models


def checked_targets(request: Dict[str, Any]) -> List[Dict[str, Any]]:
    targets = request.get("targets")
    if not isinstance(targets, list) or not 2 <= len(targets) <= MAX_TARGETS:
        raise ValueError(f"targets 需要 2–{MAX_TARGETS} 个 harness")
    choices = []
    for target in targets:
        if not isinstance(target, dict) or len(target) != 1 or not set(target) <= {"bundle", "harness"}:
            raise ValueError('targets 的每一项是 {"bundle": <metacodes 版本>} 或 {"harness": {"name", "version"}}')
        if "harness" in target:
            choices.append({"harness": target["harness"]})
        elif isinstance(target["bundle"], str) and target["bundle"]:
            choices.append({"bundle": target["bundle"], "features": request.get("features")})
        else:
            raise ValueError("bundle 必须是工作台列出的 metacodes 版本")
    return choices


def checked_items(request: Dict[str, Any]) -> List[Any]:
    items = request.get("items")
    if not isinstance(items, list) or not 1 <= len(items) <= MAX_ITEMS:
        raise ValueError(f"每次需要 1–{MAX_ITEMS} 个评测集")
    return items


def profile_id(digest: str, features: List[str], executable: str = DEFAULT_EXECUTABLE) -> str:
    selected = checked_executable(executable)
    key = digest + "|" + ",".join(features)
    if selected != DEFAULT_EXECUTABLE:
        key += "|" + selected
    return "profile-" + hashlib.sha256(key.encode()).hexdigest()[:12]


def harness_profile_id(harness: Dict[str, Any]) -> str:
    key = "harness:" + harness["name"] + "@" + harness["version"]
    if "settings" in harness:
        key += "|" + json.dumps(harness["settings"], sort_keys=True, separators=(",", ":"))
    return profile_id(key, [])


def default_name(record: Dict[str, Any]) -> str:
    """How the page names a profile nobody named: `profile-<version>-<bits>`,
    one bit per advanced feature in the order the page lists them."""
    harness = record.get("harness")
    if harness:
        name = f"profile-{harness['name']}-{harness['version']}"
        settings = harness.get("settings")
        if settings is not None and settings != default_settings(harness["name"]):
            name += "-" + hashlib.sha256(json.dumps(settings, sort_keys=True).encode()).hexdigest()[:6]
        return name
    metacodes = record.get("metacodes") or {}
    release, label = str(metacodes.get("release") or ""), str(metacodes.get("label") or "")
    commit = metacodes.get("commit") or (release.split("+", 1)[1] if "+" in release else None)
    development = not FINAL_RELEASE.match(release) or label.startswith(("dev ", "git "))
    if development and commit:
        version = str(commit)[:8]
    else:
        version = release or label or str(metacodes.get("digest") or "")[:8]
    features = record.get("features") or []
    bits = "".join("1" if name in features else "0" for name in ADVANCED_FEATURES)
    return f"profile-{version}-{bits}"


class ProfileManager:
    """Durable profiles over a RunManager; every active profile's datasets
    run together within the workbench's concurrency."""

    # How long a dataset waits for an SSH executor that does not answer.
    UNREACHABLE_WAIT = 1800

    def __init__(self, runs, clock=None, on_change=None):
        self.runs = runs
        self.dir = runs.jobs_dir / PROFILES_DIR
        self.concurrency_path = runs.jobs_dir / CONCURRENCY_FILE
        self.schedule_path = runs.jobs_dir / SCHEDULE_FILE
        self.clock = clock or schedule.utc_now
        self.on_change = on_change
        self.lock = threading.Lock()
        self._stop = threading.Event()
        self._wake = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._last_schedule_key = None
        runs.profile_guard = self.occupying_id
        runs.schedule_guard = self.schedule_block_reason
        self.merge_batches()

    def _notify(self) -> None:
        if self.on_change is not None:
            self.on_change()

    # ---------------------------------------------------------------- records

    def path(self, profile: str) -> Path:
        return self.dir / (profile + ".json")

    def save(self, record: Dict[str, Any]) -> None:
        next_index = record.get("next_item_index", 0)
        for item in record["items"]:
            if "index" not in item:
                item["index"] = next_index
            next_index = max(next_index, item["index"] + 1)
        record["next_item_index"] = next_index
        atomic_json(self.path(record["id"]), record)

    def records(self) -> List[Dict[str, Any]]:
        found = []
        try:
            paths = sorted(self.dir.glob("*.json"))
        except OSError:
            return []
        for path in paths:
            value = data.read_json(path)
            if isinstance(value, dict) and value.get("id") == path.stem and data.NAME.fullmatch(path.stem):
                found.append(restore_submissions(value))
        return sorted(found, key=lambda r: r.get("created_at", ""), reverse=True)

    def get(self, profile: Any) -> Optional[Dict[str, Any]]:
        if not isinstance(profile, str) or not data.NAME.fullmatch(profile):
            return None
        value = data.read_json(self.path(profile))
        return restore_submissions(value) if isinstance(value, dict) and value.get("id") == profile else None

    def active_id(self) -> Optional[str]:
        active = [r for r in self.records() if r.get("status") in PROFILE_ACTIVE]
        return min(active, key=queued_since)["id"] if active else None

    def occupying_id(self, at=None) -> Optional[str]:
        now_dt = at or self.clock()
        active = []
        for record in self.records():
            if record.get("status") not in PROFILE_ACTIVE:
                continue
            items = record.get("items") or []
            if record.get("status") in ("running", "cancelling") or any(
                item.get("status") == "running"
                or (item.get("status") == "pending" and schedule.is_item_due(item, now_dt))
                for item in items
            ):
                active.append(record)
        return min(active, key=queued_since)["id"] if active else None

    def schedule_block_reason(self, at=None) -> Optional[str]:
        status = schedule.evaluate(self.schedule_state(), at or self.clock())
        if status["running_allowed"]:
            return None
        if status["paused"]:
            return "评测队列已暂停，请先在工作台点击继续后再启动评测"
        return "当前处于忙时（闲时窗口未开启），请等待闲时窗口或在工作台临时继续后再启动评测"

    # ------------------------------------------------------------------ queue

    def queue(self, request: Any) -> Dict[str, Any]:
        allowed = {"profile", "name", "model", "models", "executor", "attempts", "bundle", "items",
                   "features", "max_tokens", "harness", "start_at"}
        if not isinstance(request, dict) or set(request) - allowed:
            raise ValueError("只接受 profile、name、model、models、executor、attempts、bundle、items、features、"
                             "max_tokens、harness、start_at（并发数是工作台的全局设置）")
        models = checked_models(request)
        items = checked_items(request)
        name = checked_name(request.get("name"))
        start_at = schedule.parse_start_at(request.get("start_at"))
        target = self.target(request)
        return self.append(target, name, self.plan(target, request, items, models), start_at=start_at)

    def queue_targets(self, request: Any) -> Dict[str, Any]:
        allowed = {"targets", "features", "model", "models", "executor", "attempts", "items", "max_tokens", "start_at"}
        if not isinstance(request, dict) or set(request) - allowed:
            raise ValueError("多个 harness 一起评测时只接受 targets、features、model、models、executor、attempts、"
                             "items、max_tokens、start_at")
        models = checked_models(request)
        items = checked_items(request)
        start_at = schedule.parse_start_at(request.get("start_at"))
        targets = [self.identified(self.target(choice)) for choice in checked_targets(request)]
        if len({target["id"] for target in targets}) != len(targets):
            raise ValueError("targets 里有重复的 harness 或 metacodes 版本")
        plans = [(target, self.plan(target, request, items, models)) for target in targets]
        submission = uuid.uuid4().hex
        with self.lock:
            if any((self.get(target["id"]) or {}).get("status") == "cancelling" for target in targets):
                raise ValueError("有评测配置正在停止，请等它停止后再运行")
            records = [self._append(target, None, planned, submission, start_at=start_at) for target, planned in plans]
        self._notify()
        self.wake()
        return {"submission": submission, "profiles": records}

    def plan(self, target, request, items, models) -> List[Dict[str, Any]]:
        seen, planned = set(), []
        for item in items:
            if not isinstance(item, dict) or set(item) - {"suite", "tasks"}:
                raise ValueError("每个评测集只接受 suite 和 tasks")
            suite = suites.resolved(suites.get(item.get("suite")))
            if suite.id in seen:
                raise ValueError("评测集 " + suite.name + " 重复")
            seen.add(suite.id)
            for model in models:
                run_request = {"suite": suite.id, "model": model, "tasks": item.get("tasks"),
                               "attempts": request.get("attempts", 1)}
                if request.get("max_tokens") is not None:
                    run_request["max_tokens"] = request["max_tokens"]
                label = suite.name if len(models) == 1 else f"{suite.name} · {model}"
                planned.append(self.planned(target, run_request, request.get("executor"), label))
        return planned

    def launch_now(self, request: Any) -> Dict[str, Any]:
        """One dataset started at once, on the profile of the configured
        bundle and the request's features (the CLI's `bench run`)."""
        if not isinstance(request, dict):
            raise ValueError("请求必须是对象")
        if self.runs.setup_running():
            raise ValueError("一键配置正在进行（可能重启 Docker），请等配置结束再启动评测")
        run_request = {k: v for k, v in request.items() if k not in ("features", "executor")}
        target = self.target({"features": request.get("features", DEFAULT_FEATURES)})
        suite_name = suites.resolved(suites.get(run_request.get("suite", suites.DEFAULT_SUITE))).name
        planned = self.planned(target, run_request, request.get("executor"), suite_name)
        with self.lock:
            self._advance()
            block = self.schedule_block_reason()
            if block:
                raise ValueError(block)
            if any(r.get("status") in ACTIVE for r in self.runs.runs()):
                raise ValueError("已有评测正在运行，请等待完成或先停止")
            owner = self.occupying_id()
            if owner:
                raise ValueError("评测配置 " + owner + " 的队列正在运行，请等它结束或先停止")
            record = self._append(target, None, [planned])
            item = record["items"][-1]
            self.launch_item(record, item, request.get("concurrency", 1), self.concurrency().auto)
            if item["status"] == "running":
                item["pinned_concurrency"] = True
            if item["status"] == "pending":
                item.update(status="failed", error=item.pop("waiting")["reason"], finished_at=now())
            if item["status"] == "failed":
                self.settle(record, {r["name"]: r for r in self.runs.runs()})
            self.save(record)
        self._notify()
        if item["status"] == "failed":
            raise ValueError(item["error"])
        return next(r for r in self.runs.runs() if r["name"] == item["run"])

    def target(self, request: Dict[str, Any]) -> Dict[str, Any]:
        """The profile a request runs on: its record, or what creating it
        needs (the bundle choice and the features, or another harness)."""
        if request.get("profile") is not None:
            if "bundle" in request or "features" in request or "harness" in request:
                raise ValueError("已有评测配置的版本和高级功能不能更改")
            record = self.get(request["profile"])
            if record is None:
                raise ValueError("评测配置不存在")
            if record.get("harness"):
                return {"id": record["id"], "harness": record["harness"], "features": []}
            return {"id": record["id"], "metacodes": record["metacodes"], "features": record.get("features") or []}
        harness = checked_harness(request.get("harness"), with_defaults=True)
        if harness:
            if "bundle" in request or request.get("features"):
                raise ValueError("其他 harness 的评测配置不选 metacodes 版本和高级功能")
            return {"id": None, "harness": harness, "features": []}
        features = chosen_features(request.get("features"))
        selected = resolve_executable()
        cfg = settings(self.runs.config_path)
        choices = bundle_choices(cfg, self.runs.config_path, executable=selected)
        wanted = request.get("bundle")
        choice = next((c for c in choices if c["id"] == wanted), None) if wanted else \
            next((c for c in choices if c["current"]), None)
        if choice is None:
            raise ValueError("请选择工作台列出的 metacodes 版本" if wanted else
                             self.runs.run_bundle(cfg, None, None, executable=selected)[1]
                             or "请先配置 metacodes 发行包（bench setup）")
        if not choice["downloaded"]:
            try:
                path = setup.ensure_release(choice["version"], Path(self.runs.config_path).parent / "bundles",
                                            executable=selected)
            except (setup.Failed, OSError, ValueError) as exc:
                raise ValueError(f"下载 metacodes {choice['version']} 失败：{exc}") from None
            choice = next((c for c in bundle_choices(cfg, self.runs.config_path, executable=selected)
                           if c["id"] == path.name and c["downloaded"]), None)
            if choice is None:
                raise ValueError(f"下载的 metacodes {path.name} 不可用")
        return {"id": None, "choice": choice, "features": features}

    def planned(self, target, run_request, executor, suite_name) -> Dict[str, Any]:
        """A dataset checked by a dry run on the profile's bundle, ready to
        queue with the model route it resolved to."""
        if executor is not None:
            run_request["executor"] = executor
        features = list(target["features"])
        run_request["features"] = features
        try:
            if target.get("harness"):
                checked = self.runs.launch(run_request, dry_run=True, harness=target["harness"])
            elif target["id"]:
                checked = self.runs.launch(run_request, dry_run=True, frozen=target["metacodes"])
            else:
                checked = self.runs.launch(run_request, dry_run=True, bundle=target["choice"]["path"],
                                           executable=target["choice"].get("executable"))
        except ValueError as exc:
            raise ValueError(f"{suite_name}：{exc}") from None
        run_request.update(suite=checked["suite"], tasks=checked["tasks"], executor=checked["executor"],
                           attempts=checked["attempts"])
        run_request.pop("concurrency", None)
        run_request.pop("features")
        return {"suite": checked["suite"], **suites.label(checked["suite"]), "tasks": checked["tasks"],
                "model": run_request["model"], "attempts": checked["attempts"],
                "executor": checked["executor"], "features": features,
                "request": run_request, "route": checked["route"], "status": "pending", "run": None,
                "error": None, "queued_at": None, "started_at": None, "finished_at": None}

    def append(self, target, name, planned, *, start_at: Optional[str] = None) -> Dict[str, Any]:
        with self.lock:
            record = self._append(target, name, planned, start_at=start_at)
        self._notify()
        self.wake()
        return record

    def identified(self, target) -> Dict[str, Any]:
        if target["id"] is not None:
            return target
        if target.get("harness"):
            return {"id": harness_profile_id(target["harness"]), "harness": target["harness"], "features": []}
        metacodes = freeze(target["choice"], self.runs.config_path)
        git = builds.provenance(target["choice"]["path"], executable=metacodes["executable"])
        if git:
            metacodes["git"] = git
        return {"id": profile_id(metacodes["digest"], target["features"], metacodes["executable"]),
                "metacodes": metacodes, "features": target["features"]}

    def _append(self, target, name, planned, submission=None, *, start_at: Optional[str] = None) -> Dict[str, Any]:
        target = self.identified(target)
        record = self.get(target["id"])
        if record is None:
            identity = {"harness": target["harness"]} if target.get("harness") else {"metacodes": target["metacodes"]}
            record = {"id": target["id"], "name": name, "status": "finished", "created_at": now(),
                      "started_at": None, "finished_at": None, **identity,
                      "features": target["features"], "items": [], "cancel_requested": False,
                      "url": "/#/profile/" + target["id"]}
        elif record["status"] == "cancelling":
            raise ValueError("评测配置正在停止，请等它停止后再运行")
        if name and not record.get("name"):
            record["name"] = name
        if record["status"] not in PROFILE_ACTIVE:
            record.update(status="queued", cancel_requested=False, finished_at=None)
        queued = now()
        submission = submission or uuid.uuid4().hex
        for item in planned:
            entry = {**item, "queued_at": queued, "submission": submission}
            if start_at is not None:
                entry["start_at"] = start_at
            record["items"].append(entry)
        self.save(record)
        return record

    def rename(self, profile: Any, name: Any) -> Dict[str, Any]:
        name = checked_name(name)
        with self.lock:
            record = self.get(profile)
            if record is None:
                raise ValueError("评测配置不存在")
            record["name"] = name
            self.save(record)
        return {"id": record["id"], "name": name}

    def concurrency(self) -> live_concurrency.Setting:
        return live_concurrency.read_setting(self.concurrency_path,
                                             live_concurrency.Setting(DEFAULT_CONCURRENCY, False))

    def set_concurrency(self, concurrency: Any, auto: Any = False) -> Dict[str, Any]:
        if type(concurrency) is not int or concurrency < 1:
            raise ValueError("concurrency 必须是正整数")
        if type(auto) is not bool:
            raise ValueError("auto 必须是 true 或 false")
        with self.lock:
            self.concurrency_path.parent.mkdir(parents=True, exist_ok=True)
            live_concurrency.write(self.concurrency_path, concurrency, auto)
            warnings = []
            for record in (r for r in self.records() if r.get("status") in PROFILE_ACTIVE):
                for item in (i for i in record["items"] if i["status"] == "running"):
                    item.pop("pinned_concurrency", None)
                self.save(record)
            warnings += self._advance(launch=False)
        self.wake()
        result = {"concurrency": concurrency, "auto_concurrency": auto}
        if not warnings:
            return result
        return {**result, "run": warnings[0]["run"], "warning": "；".join(w["warning"] for w in warnings)}

    def schedule_state(self) -> Dict[str, Any]:
        return schedule.normalize_state(data.read_json(self.schedule_path))

    def _write_schedule_state(self, state: Dict[str, Any]) -> None:
        atomic_json(self.schedule_path, schedule.normalize_state(state))

    def schedule_status(self, at=None) -> Dict[str, Any]:
        return schedule.evaluate(self.schedule_state(), at or self.clock())

    def _request_pause_active(self, runs: Optional[Dict[str, Dict[str, Any]]] = None) -> bool:
        runs = {r["name"]: r for r in self.runs.runs()} if runs is None else runs
        changed = False
        for record in self.records():
            if record.get("status") not in PROFILE_ACTIVE or record.get("cancel_requested"):
                continue
            modified = self.adopt(record, runs)
            to_cancel = []
            for item in record["items"]:
                if item["status"] != "running" or item.get("cancel_requested") or item.get("pause_requested"):
                    continue
                item["pause_requested"] = True
                modified = True
                if item.get("run"):
                    to_cancel.append(item["run"])
            if modified:
                self.save(record)
                changed = True
            for run_name in to_cancel:
                try:
                    self.runs.cancel(run_name)
                except ValueError:
                    pass
        return changed

    def pause(self) -> Dict[str, Any]:
        with self.lock:
            state = self.schedule_state()
            state["paused"] = True
            state["override_until"] = None
            self._write_schedule_state(state)
            self._request_pause_active()
            status = schedule.evaluate(state, self.clock())
        self._notify()
        self.wake()
        return status

    def resume(self, override_window: Any = False) -> Dict[str, Any]:
        if type(override_window) is not bool:
            raise ValueError("override_window 必须是 true 或 false")
        with self.lock:
            now_dt = self.clock()
            state = self.schedule_state()
            state["paused"] = False
            sched = state["schedule"]
            if override_window and sched["enabled"] and not schedule.in_any_window(now_dt, sched):
                state["override_until"] = schedule.next_transition(now_dt, sched)
            else:
                state["override_until"] = None
            self._write_schedule_state(state)
            status = schedule.evaluate(state, now_dt)
        self._notify()
        self.wake()
        return status

    def set_schedule(self, payload: Any) -> Dict[str, Any]:
        sched = schedule.validate_schedule(payload)
        with self.lock:
            now_dt = self.clock()
            state = self.schedule_state()
            state["schedule"] = sched
            state["override_until"] = None
            self._write_schedule_state(state)
            status = schedule.evaluate(state, now_dt)
            if not status["running_allowed"]:
                self._request_pause_active()
        self._notify()
        self.wake()
        return status

    def global_auto_rerun(self) -> bool:
        return data.read_json(self.runs.jobs_dir / ".bench-auto-rerun") is True

    def set_global_auto_rerun(self, enabled: Any) -> Dict[str, Any]:
        if type(enabled) is not bool:
            raise ValueError("enabled 必须是 true 或 false")
        with self.lock:
            atomic_json(self.runs.jobs_dir / ".bench-auto-rerun", enabled)
        return {"global_auto_rerun": enabled}

    def set_auto_rerun(self, profile: Any, enabled: Any) -> Dict[str, Any]:
        if type(enabled) is not bool:
            raise ValueError("enabled 必须是 true 或 false")
        with self.lock:
            record = self.get(profile)
            if record is None:
                raise ValueError("评测配置不存在")
            record["auto_rerun_invalid"] = enabled
            self.save(record)
        return {"id": record["id"], "auto_rerun_invalid": enabled}

    def set_authoritative(self, profile: Any, suite: Any, model: Any, run: Any,
                          check_run: Any = None) -> Dict[str, Any]:
        if not isinstance(suite, str) or not suite:
            raise ValueError("suite 必须是非空字符串")
        if model is not None and not isinstance(model, str):
            raise ValueError("model 必须是字符串或 null")
        model_key = model or ""
        clear = run is None or run == ""
        if not clear and (not isinstance(run, str) or not data.NAME.fullmatch(run)):
            raise ValueError("run 名称无效")
        with self.lock:
            record = self.get(profile)
            if record is None:
                raise ValueError("评测配置不存在")
            if clear:
                table = record.get("authoritative")
                if isinstance(table, dict) and isinstance(table.get(suite), dict):
                    table[suite].pop(model_key, None)
                    if not table[suite]:
                        table.pop(suite, None)
                prune_authoritative(record)
                self.save(record)
                return public(record)
            matches = [item for item in record.get("items") or []
                       if item.get("suite") == suite and (item.get("model") or "") == model_key
                       and run in item_runs(item)]
            if not matches:
                raise ValueError("这个评测结果不属于当前 Profile 的该评测集和模型")
            if not any(item.get("run") != run or item.get("status") in ITEM_DONE for item in matches):
                raise ValueError("请等这个评测结束后再设为权威")
            if check_run is not None:
                check_run(run)
            table = record.get("authoritative")
            if not isinstance(table, dict):
                table = {}
                record["authoritative"] = table
            per_suite = table.get(suite)
            if not isinstance(per_suite, dict):
                per_suite = {}
                table[suite] = per_suite
            per_suite[model_key] = run
            prune_authoritative(record)
            self.save(record)
            return public(record)

    def cancel(self, profile: Any) -> Dict[str, Any]:
        with self.lock:
            record = self.get(profile)
            if record is None:
                raise ValueError("评测配置不存在")
            if record["status"] in PROFILE_ACTIVE:
                record.update(cancel_requested=True, status="cancelling")
                self.adopt(record, {r["name"]: r for r in self.runs.runs()})
                for running in (i for i in record["items"] if i["status"] == "running"):
                    running.pop("pause_requested", None)
                    running.pop("resume_stages", None)
                self.save(record)
                for running in (i for i in record["items"] if i["status"] == "running" and i.get("run")):
                    try:
                        self.runs.cancel(running["run"])
                    except ValueError:
                        pass
        self.wake()
        return {"id": record["id"], "status": record["status"], "cancel_requested": True}

    def record_item(self, profile: Any, index: Any):
        record = self.get(profile)
        if record is None:
            raise ValueError("评测配置不存在")
        if type(index) is int:
            for item in record["items"]:
                if item["index"] == index:
                    return record, item
        raise ValueError("评测集不存在")

    def submission_action(self, profile, submission, action):
        with self.lock:
            record = self.get(profile)
            if record is None:
                raise ValueError("Profile 不存在")
            items = [item for item in record["items"] if item["submission"] == submission]
            if not items:
                raise ValueError("作业不存在")
            if action == "cancel":
                self.adopt(record, {r["name"]: r for r in self.runs.runs()})
                to_cancel = []
                for item in items:
                    if item["status"] == "pending":
                        item.pop("waiting", None)
                        item.pop("start_at", None)
                        item.pop("resume_stages", None)
                        item.update(status="skipped", finished_at=now())
                    elif item["status"] == "running":
                        item.pop("pause_requested", None)
                        item.pop("resume_stages", None)
                        item["cancel_requested"] = True
                        if item.get("run"):
                            to_cancel.append(item["run"])
                self.save(record)
                for run_name in to_cancel:
                    try:
                        self.runs.cancel(run_name)
                    except ValueError:
                        pass
            elif action == "start_now":
                self.adopt(record, {r["name"]: r for r in self.runs.runs()})
                scheduled = [item for item in items if item["status"] == "pending" and item.get("start_at")]
                if not scheduled:
                    raise ValueError("作业里没有等待预约时间的评测集")
                for item in scheduled:
                    item.pop("start_at", None)
                self.save(record)
            elif action == "delete":
                if any(item["status"] not in ITEM_DONE for item in items):
                    raise ValueError("请先取消作业，等所有评测结束后再删除")
                record.setdefault("next_item_index", len(record["items"]))
                record["items"] = [item for item in record["items"] if item["submission"] != submission]
                prune_authoritative(record)
                self.save(record)
            elif action == "run":
                if any(item["status"] not in ITEM_DONE for item in items):
                    raise ValueError("作业还在等待或运行")
                originals = [item for item in items if not item.get("retry")]
                if not originals:
                    raise ValueError("作业没有可重跑的评测集")
                for item in originals:
                    self.prepare_requeue(record, item, item["tasks"])
                self.save(record)
            else:
                raise ValueError("作业操作只能是 cancel、run、start_now 或 delete")
        self._notify()
        self.wake()
        return public(record)

    def cancel_item(self, profile: Any, index: Any) -> Dict[str, Any]:
        with self.lock:
            record, item = self.record_item(profile, index)
            runs = {r["name"]: r for r in self.runs.runs()}
            if self.adopt(record, runs):
                self.settle(record, runs)
                self.save(record)
            if item["status"] != "pending":
                raise ValueError("这个评测集已经不在等待了")
            item.pop("waiting", None)
            item.pop("start_at", None)
            item.pop("resume_stages", None)
            item.update(status="skipped", finished_at=now())
            self.save(record)
        self._notify()
        self.wake()
        return {"id": record["id"], "index": index, "status": item["status"]}

    def stop_item(self, profile: Any, index: Any) -> Dict[str, Any]:
        with self.lock:
            record, item = self.record_item(profile, index)
            runs = {r["name"]: r for r in self.runs.runs()}
            if self.adopt(record, runs):
                self.settle(record, runs)
                self.save(record)
            if item["status"] != "running" or not item.get("run"):
                raise ValueError("这个评测集没有在运行")
            item.pop("pause_requested", None)
            item.pop("resume_stages", None)
            item["cancel_requested"] = True
            self.save(record)
            self.runs.cancel(item["run"])
        self._notify()
        self.wake()
        return {"id": record["id"], "index": index, "status": item["status"]}

    def cancel_run(self, name: Any) -> Dict[str, Any]:
        with self.lock:
            runs = {r["name"]: r for r in self.runs.runs()}
            matched = None
            for record in self.records():
                if record.get("status") not in PROFILE_ACTIVE:
                    continue
                if self.adopt(record, runs):
                    self.settle(record, runs)
                    self.save(record)
                for item in record.get("items") or []:
                    if item.get("status") == "running" and item.get("run") == name:
                        matched = (record, item)
                        break
                if matched is not None:
                    break
            if matched is not None:
                record, item = matched
                item.pop("pause_requested", None)
                item.pop("resume_stages", None)
                item["cancel_requested"] = True
                self.save(record)
            result = self.runs.cancel(name)
        if matched is not None:
            self._notify()
            self.wake()
        return result

    def start_item_now(self, profile: Any, index: Any) -> Dict[str, Any]:
        with self.lock:
            record, item = self.record_item(profile, index)
            runs = {r["name"]: r for r in self.runs.runs()}
            if self.adopt(record, runs):
                self.settle(record, runs)
                self.save(record)
            if item["status"] != "pending":
                raise ValueError("这个评测集已经不在等待了")
            if not item.get("start_at"):
                raise ValueError("这个评测集没有设置预约时间")
            item.pop("start_at", None)
            self.save(record)
        self._notify()
        self.wake()
        return public(record)

    def requeue_item(self, profile: Any, index: Any, tasks: List[str], *, resume: bool = False,
                     stages: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
        with self.lock:
            record, item = self.record_item(profile, index)
            self.prepare_requeue(record, item, tasks, resume=resume, stages=stages)
            self.save(record)
        self.wake()
        return public(record)

    @staticmethod
    def prepare_requeue(record, item, tasks, *, resume=False, stages=None):
        if record["status"] == "cancelling":
            raise ValueError("评测配置正在停止，请等它停止后再运行")
        if item["status"] not in ITEM_DONE:
            raise ValueError("这个评测集还在等待或运行")
        if not isinstance(item.get("request"), dict):
            raise ValueError("这个评测集是早期版本排的，请在评测配置上重新运行")
        stage_list = [
            {"tasks": list(stage["tasks"]), "attempts": int(stage["attempts"])}
            for stage in (stages or [])
            if stage.get("tasks") and int(stage.get("attempts") or 0) > 0
        ]
        if resume and stages is not None:
            if not stage_list:
                raise ValueError("这个评测集没有要运行的题")
        elif not tasks:
            raise ValueError("这个评测集没有要运行的题")
        if isinstance(item.get("run"), str) and item["run"]:
            item.setdefault("run_statuses", {})[item["run"]] = item["status"]
        if resume:
            resumed = current_runs(item)
            if resumed:
                item["resumed_runs"] = resumed
            else:
                item.pop("resumed_runs", None)
        else:
            previous = item_runs(item)
            if previous:
                item["previous_runs"] = previous
            else:
                item.pop("previous_runs", None)
            item.pop("resumed_runs", None)
        for key in ("waiting", "auto_rerun", "auto_rerun_error", "cancel_requested", "pause_requested", "start_at",
                    "resume_stages", "concurrency", "pinned_concurrency"):
            item.pop(key, None)
        request = {key: value for key, value in item["request"].items() if key != "concurrency"}
        if resume and stages is not None:
            request["tasks"] = stage_list[0]["tasks"]
            request["attempts"] = stage_list[0]["attempts"]
            if len(stage_list) > 1:
                item["resume_stages"] = stage_list[1:]
        else:
            request["tasks"] = list(tasks)
            request["attempts"] = int(item.get("attempts") or 1)
        item.update(request=request, status="pending", run=None, error=None, started_at=None, finished_at=None)
        item["queued_at"] = now()
        if record["status"] not in PROFILE_ACTIVE:
            record.update(status="queued", cancel_requested=False, finished_at=None)

    def invalid_tasks(self, run: str) -> List[str]:
        receipt = data.read_json(self.runs.records / (run + ".json")) or {}
        if receipt.get("result_owner"):
            groups = (receipt.get("worker_summary") or {}).get("tasks") or {}
            return sorted(task for task, summary in groups.items() if summary["counts"]["invalid"])
        job_dir = self.runs.jobs_dir / run
        if not job_dir.is_dir():
            return []
        rows = data.job_view(job_dir)["rows"]
        return sorted({row["task"] for row in rows if row["status"] == "invalid"})

    def queue_invalid_rerun(self, record: Dict[str, Any], item: Dict[str, Any]) -> None:
        next_round = item.get("auto_rerun", 0) + 1
        if item["status"] != "finished" or next_round > MAX_AUTO_RERUNS:
            return
        if not (record.get("auto_rerun_invalid") or self.global_auto_rerun()):
            return
        if not item.get("run") or not isinstance(item.get("request"), dict):
            return
        try:
            tasks = self.invalid_tasks(item["run"])
        except Exception as exc:
            item["auto_rerun_error"] = f"读取结果失败，没有自动重跑无效的题：{exc}"
            return
        if tasks:
            self.prepare_requeue(record, item, tasks, resume=True)
            item["auto_rerun"] = next_round
            self.save(record)

    # -------------------------------------------------------------- scheduler

    def advance(self, stop: Optional[threading.Event] = None) -> None:
        """Move every active profile forward by at most one step."""
        with self.lock:
            self._advance(stop=stop)

    def _run_valid_counts(self, name: str) -> Dict[str, int]:
        receipt = data.read_json(self.runs.records / (name + ".json")) or {}
        if receipt.get("result_owner"):
            groups = (receipt.get("worker_summary") or {}).get("tasks") or {}
            return {task: int(summary.get("valid", 0)) for task, summary in groups.items() if isinstance(summary, dict)}
        job_dir = self.runs.jobs_dir / name
        if not job_dir.is_dir():
            return {}
        counts: Dict[str, int] = {}
        for row in data.job_view(job_dir)["rows"]:
            task = row.get("task")
            if not task:
                continue
            counts.setdefault(task, 0)
            if row.get("status") not in ("running", "invalid"):
                counts[task] += 1
        return counts

    def _requeue_paused_item(self, item: Dict[str, Any]) -> bool:
        if not isinstance(item.get("request"), dict):
            item.pop("pause_requested", None)
            item.pop("resume_stages", None)
            return False
        attempts = int(item.get("attempts") or 1)
        active_set = set(item_request_tasks(item))
        for stage in item.get("resume_stages") or []:
            active_set.update(stage.get("tasks") or [])
        base_tasks = list(item.get("tasks") or [])
        target_tasks = [task for task in base_tasks if task in active_set]
        for task in item_request_tasks(item):
            if task not in target_tasks:
                target_tasks.append(task)
        kept_runs: List[str] = []
        dropped_runs: List[str] = []
        completed: Dict[str, int] = {}
        for name in current_runs(item):
            per_task = self._run_valid_counts(name)
            if any(count > 0 for count in per_task.values()):
                kept_runs.append(name)
                for task, count in per_task.items():
                    completed[task] = completed.get(task, 0) + count
            else:
                dropped_runs.append(name)
        stages = plan_deficit_stages(target_tasks, completed, attempts)
        if not stages:
            item.pop("pause_requested", None)
            item.pop("resume_stages", None)
            item.update(status="finished", error=None)
            return False
        if kept_runs:
            item["resumed_runs"] = kept_runs
        else:
            item.pop("resumed_runs", None)
        if dropped_runs:
            previous = list(item.get("previous_runs") or [])
            for name in dropped_runs:
                if name not in previous:
                    previous.append(name)
            item["previous_runs"] = previous
        for key in ("waiting", "pause_requested", "cancel_requested", "resume_stages", "concurrency", "pinned_concurrency"):
            item.pop(key, None)
        request = {key: value for key, value in item["request"].items() if key != "concurrency"}
        request["tasks"] = stages[0]["tasks"]
        request["attempts"] = stages[0]["attempts"]
        if len(stages) > 1:
            item["resume_stages"] = stages[1:]
        item.update(request=request, status="pending", run=None, error=None, started_at=None, finished_at=None)
        return True

    def _advance(self, launch: bool = True, stop: Optional[threading.Event] = None) -> List[Dict[str, Any]]:
        now_dt = self.clock()
        state = self.schedule_state()
        state_changed = False
        if state["override_until"] is not None:
            override_dt = schedule.parse_utc(state["override_until"])
            if not state["schedule"]["enabled"] or schedule.in_any_window(now_dt, state["schedule"]) \
                    or override_dt is None or now_dt >= override_dt:
                state["override_until"] = None
                self._write_schedule_state(state)
                state_changed = True
        status = schedule.evaluate(state, now_dt)
        schedule_key = (
            status["mode"],
            status["running_allowed"],
            status["next_resume_at"],
            status["next_pause_at"],
            status["override_until"],
        )
        schedule_changed = self._last_schedule_key is not None and schedule_key != self._last_schedule_key
        self._last_schedule_key = schedule_key
        runs = {r["name"]: r for r in self.runs.runs()}
        records = sorted((r for r in self.records() if r.get("status") in PROFILE_ACTIVE), key=queued_since)
        before = [json.dumps(record, sort_keys=True) for record in records]
        for record in records:
            if self.adopt(record, runs):
                self.save(record)
            self.settle(record, runs)
            if not status["running_allowed"] and not record.get("cancel_requested"):
                to_cancel = []
                for item in record["items"]:
                    if item["status"] == "running" and not item.get("cancel_requested") and not item.get("pause_requested"):
                        item["pause_requested"] = True
                        if item.get("run"):
                            to_cancel.append(item["run"])
                if to_cancel:
                    self.save(record)
                    for run_name in to_cancel:
                        try:
                            self.runs.cancel(run_name)
                        except ValueError:
                            pass
        active = [r for r in records if r["status"] in PROFILE_ACTIVE]
        own = {i.get("run") for r in active for i in r["items"] if i["status"] == "running"}
        standalone = any(r.get("status") in ACTIVE and name not in own for name, r in runs.items())
        warnings = self.fill(
            active,
            runs,
            launch and status["running_allowed"] and not standalone and not self.runs.setup_running(),
            stop=stop,
            at=now_dt,
        )
        records_changed = False
        for record, saved in zip(records, before):
            if json.dumps(record, sort_keys=True) != saved:
                self.save(record)
                records_changed = True
        if state_changed or records_changed or schedule_changed:
            self._notify()
        return warnings

    def adopt(self, record: Dict[str, Any], runs: Dict[str, Dict[str, Any]]) -> bool:
        known = {name for item in record.get("items") or [] for name in item_runs(item)}
        pending = sorted(
            (item for item in record.get("items") or [] if item.get("status") == "pending"),
            key=lambda item: (item.get("queued_at") or "", item.get("index", 0)),
        )
        if not pending:
            return False
        candidates = sorted(
            (run for run in runs.values() if run.get("profile") == record["id"] and run.get("name") not in known),
            key=lambda run: (run.get("created_at") or "", run.get("name") or ""),
        )
        adopted = False
        for run in candidates:
            created = data.parse_time(run.get("created_at"))
            match = next((item for item in pending if matches_orphaned_run(item, run, created)), None)
            if match is None:
                continue
            attach_launched_run(record, match, run)
            known.add(run["name"])
            adopted = True
        return adopted

    def settle(self, record: Dict[str, Any], runs: Dict[str, Dict[str, Any]]) -> None:
        items = record["items"]
        running = []
        for current in (i for i in items if i["status"] == "running"):
            run = runs.get(current.get("run"))
            if run is not None and run.get("status") in ACTIVE:
                if (record.get("cancel_requested") or current.get("cancel_requested") or current.get("pause_requested")) \
                        and run["status"] != "cancelling":
                    try:
                        self.runs.cancel(run["name"])
                    except ValueError:
                        pass
                if run.get("stop_pending"):
                    current["error"] = run.get("error")
                running.append(current)
                continue
            current.update(status=run["status"] if run else "interrupted",
                           error=(run or {}).get("error") or (None if run else "运行记录丢失"),
                           finished_at=(run or {}).get("finished_at") or now())
            if isinstance(current.get("run"), str) and current["run"]:
                current.setdefault("run_statuses", {})[current["run"]] = current["status"]
            if current.get("pause_requested") and not record.get("cancel_requested") and not current.get("cancel_requested"):
                if current["status"] in ("cancelled", "interrupted"):
                    if self._requeue_paused_item(current):
                        continue
                else:
                    current.pop("pause_requested", None)
            else:
                current.pop("pause_requested", None)
            if record.get("cancel_requested") or current.get("cancel_requested"):
                current.pop("resume_stages", None)
            elif current["status"] == "finished" and current.get("resume_stages") and isinstance(current.get("request"), dict):
                stages = list(current["resume_stages"])
                next_stage = stages.pop(0)
                if stages:
                    current["resume_stages"] = stages
                else:
                    current.pop("resume_stages", None)
                resumed = current_runs(current)
                if resumed:
                    current["resumed_runs"] = resumed
                request = {key: value for key, value in current["request"].items() if key != "concurrency"}
                request["tasks"] = list(next_stage["tasks"])
                request["attempts"] = int(next_stage["attempts"])
                for key in ("waiting", "concurrency", "pinned_concurrency"):
                    current.pop(key, None)
                current.update(request=request, status="pending", run=None, error=None, started_at=None, finished_at=None)
                continue
            if not record.get("cancel_requested") and not current.get("cancel_requested"):
                self.queue_invalid_rerun(record, current)
        if record.get("cancel_requested"):
            if not running:
                for item in items:
                    if item["status"] == "pending":
                        item["status"] = "skipped"
                record.update(status="cancelled", finished_at=now())
            return
        if not running:
            if any(i["status"] == "pending" for i in items):
                if record.get("status") == "running":
                    record["status"] = "queued"
            else:
                record.update(status="finished", finished_at=now())

    def fill(self, records: List[Dict[str, Any]], runs: Dict[str, Dict[str, Any]], launch: bool,
             stop: Optional[threading.Event] = None, at=None) -> List[Dict[str, Any]]:
        setting = self.concurrency()
        skipped: set = set()
        stalled = set() if launch else {record["id"] for record in records
                                        if any(i["status"] == "pending" and i.get("waiting") for i in record["items"])}
        while True:
            if stop is not None and stop.is_set():
                return []
            adjust, start = self.allocate(records, runs, setting.limit, skipped, stalled, at=at)
            if not launch:
                break
            blocked = None
            for (record, item), share in start:
                if stop is not None and stop.is_set():
                    return []
                if self.launch_item(record, item, share, setting.auto) != "running":
                    blocked = (record, item)
                    break
            if blocked is None:
                break
            record, item = blocked
            skipped.add(id(item))
            if item["status"] == "pending":
                stalled.add(record["id"])
            runs = {r["name"]: r for r in self.runs.runs()}
        warnings = []
        for (record, item), share in adjust:
            if stop is not None and stop.is_set():
                break
            wanted = live_concurrency.Setting(share, setting.auto is True)
            name = item["run"]
            if live_concurrency.read_setting(self.runs.records / (name + ".concurrency"), None) != wanted \
                    or item.get("concurrency") != wanted.limit:
                try:
                    self.runs.set_concurrency(name, *wanted)
                    item.update(concurrency=wanted.limit, auto_concurrency=wanted.auto)
                except (ValueError, OSError) as exc:
                    warnings.append({"run": name, "warning": f"并发数已保存，当前运行调整失败：{exc}"})
        return warnings

    @staticmethod
    def allocate(records, runs, limit, skipped, stalled, at=None):
        running = [(record, item) for record in records for item in record["items"] if item["status"] == "running"]
        adjustable = [(record, item) for record, item in running
                      if adjustable_run(item, runs.get(item.get("run"))) and known_suite(item["suite"])]
        adjusted = {id(item) for _, item in adjustable}
        held = sum(item.get("concurrency") or 1 for _, item in running if id(item) not in adjusted)
        room = limit - held - len(adjustable)
        waiting = interleave([[(record, item) for item in sorted((i for i in record["items"]
                                                                  if i["status"] == "pending" and id(i) not in skipped
                                                                  and schedule.is_item_due(i, at)),
                                                                 key=lambda i: i.get("queued_at") or "")]
                              for record in records if not record.get("cancel_requested") and record["id"] not in stalled])
        admitted = waiting[:max(0, room)]
        room -= len(admitted)
        shares = spread(room, [share_cap(item, limit) for _, item in adjustable + admitted])
        return list(zip(adjustable, shares)), list(zip(admitted, shares[len(adjustable):]))

    def launch_item(self, record: Dict[str, Any], item: Dict[str, Any], concurrency: int, auto: bool) -> str:
        try:
            suites.get(item["suite"])
            if not record.get("harness") and \
                    frozen_digest(Path(record["metacodes"]["bundle"])) != record["metacodes"]["digest"]:
                raise ValueError("冻结的 metacodes 发行包已被修改，这个评测配置不再运行")
            request = {**item["request"], "concurrency": concurrency, "auto_concurrency": auto}
            features = item.get("features")
            if features is None:
                features = list(record.get("features") or [])
            if features:
                request["features"] = features
            launched = self.runs.launch(request, frozen=record.get("metacodes"), harness=record.get("harness"),
                                        profile=record["id"], profile_item=item.get("index"),
                                        pinned=item.get("route"))
            attach_launched_run(record, item, launched, concurrency)
            self.save(record)
            return "running"
        except ExecutorUnreachable as exc:
            waiting = item.setdefault("waiting", {"since": time.time()})
            waiting["reason"] = str(exc)
            if time.time() - waiting["since"] > self.UNREACHABLE_WAIT:
                item.update(status="failed", finished_at=now(),
                            error=f"执行机器 {self.UNREACHABLE_WAIT // 60} 分钟内一直连不上：{exc}")
                self.save(record)
                return "failed"
            self.save(record)
            return "waiting"
        except (ValueError, OSError) as exc:
            item.update(status="failed", error=str(exc), finished_at=now())
            self.save(record)
            return "failed"

    def wake(self) -> None:
        self._wake.set()

    def start(self, interval: float = 2.0) -> None:
        self._stop.clear()

        def loop() -> None:
            while not self._stop.is_set():
                try:
                    self.advance(stop=self._stop)
                except Exception as exc:  # the scheduler must outlive one bad record
                    print(f"bench profiles: {type(exc).__name__}: {exc}", flush=True)
                self._wake.wait(interval)
                self._wake.clear()

        self._thread = threading.Thread(target=loop, name="bench-profiles", daemon=True)
        self._thread.start()

    def request_stop(self) -> None:
        self._stop.set()
        self.wake()

    def stop(self) -> None:
        self.request_stop()
        thread = self._thread
        if thread is not None and thread is not threading.current_thread():
            thread.join(timeout=10.0)

    # -------------------------------------------------------------- migration

    def merge_batches(self) -> None:
        """Fold every batch record of an earlier version into the profile of
        its frozen bundle and features, then remove the batch record."""
        legacy = self.runs.jobs_dir / LEGACY_BATCHES_DIR
        try:
            paths = sorted(legacy.glob("*.json"))
        except OSError:
            return
        batches = [(p, b) for p, b in ((p, data.read_json(p)) for p in paths)
                   if isinstance(b, dict) and isinstance(b.get("metacodes"), dict) and b["metacodes"].get("digest")]
        with self.lock:
            for path, batch in sorted(batches, key=lambda pair: pair[1].get("created_at") or ""):
                features = batch.get("features") or []
                pid = profile_id(batch["metacodes"]["digest"], features,
                                 batch["metacodes"].get("executable") or DEFAULT_EXECUTABLE)
                record = self.get(pid) or {
                    "id": pid, "name": batch.get("name"), "status": "finished", "created_at": batch.get("created_at"),
                    "started_at": None, "finished_at": None, "metacodes": batch["metacodes"], "features": features,
                    "items": [], "cancel_requested": False, "url": "/#/profile/" + pid, "batches": []}
                record.setdefault("batches", [])
                if batch["id"] not in record["batches"]:
                    record["batches"].append(batch["id"])
                    for item in batch.get("items") or []:
                        record["items"].append({**item, "model": batch.get("model"), "attempts": batch.get("attempts"),
                                                "executor": batch.get("executor"), "queued_at": batch.get("created_at"),
                                                "submission": batch["id"]})
                    record["started_at"] = record.get("started_at") or batch.get("started_at")
                    record["finished_at"] = max(filter(None, (record.get("finished_at"), batch.get("finished_at"))),
                                                default=None)
                    if batch.get("status") in PROFILE_ACTIVE:
                        record.update(status=batch["status"], cancel_requested=bool(batch.get("cancel_requested")))
                    elif record["status"] not in PROFILE_ACTIVE:
                        record["status"] = batch.get("status") or "finished"
                    self.save(record)
                path.unlink(missing_ok=True)
        try:
            legacy.rmdir()
        except OSError:
            pass


def current_runs(item: Dict[str, Any]) -> List[str]:
    names = [name for name in item.get("resumed_runs") or [] if isinstance(name, str) and name]
    run = item.get("run")
    if isinstance(run, str) and run and run not in names:
        names.append(run)
    return names


def item_runs(item: Dict[str, Any]) -> List[str]:
    names: List[str] = []
    for name in (*(item.get("previous_runs") or ()), *current_runs(item)):
        if isinstance(name, str) and name and name not in names:
            names.append(name)
    return names


def item_request_tasks(item: Dict[str, Any]) -> List[str]:
    request = item.get("request")
    if isinstance(request, dict) and isinstance(request.get("tasks"), list):
        return list(request["tasks"])
    return list(item.get("tasks") or [])


def item_request_attempts(item: Dict[str, Any]) -> int:
    request = item.get("request")
    if isinstance(request, dict) and request.get("attempts") is not None:
        return int(request["attempts"])
    return int(item.get("attempts") or 1)


def plan_deficit_stages(tasks: List[str], completed: Dict[str, int], attempts: int) -> List[Dict[str, Any]]:
    by_deficit: Dict[int, List[str]] = {}
    for task in tasks:
        deficit = attempts - completed.get(task, 0)
        if deficit > 0:
            by_deficit.setdefault(deficit, []).append(task)
    return [{"tasks": by_deficit[deficit], "attempts": deficit} for deficit in sorted(by_deficit, reverse=True)]


def matches_orphaned_run(item: Dict[str, Any], run: Dict[str, Any], run_created) -> bool:
    if item.get("status") != "pending":
        return False
    queued = data.parse_time(item.get("queued_at"))
    if queued is None or run_created is None or run_created < queued:
        return False
    profile_item = run.get("profile_item")
    if profile_item is not None and item.get("index") != profile_item:
        return False
    if profile_item is None and run.get("status") not in ACTIVE:
        return False
    if item.get("suite") != run.get("suite"):
        return False
    if item.get("model") != run.get("model"):
        return False
    if item.get("executor") != run.get("executor"):
        return False
    if item_request_attempts(item) != run.get("attempts"):
        return False
    return item_request_tasks(item) == list(run.get("tasks") or [])


def attach_launched_run(record: Dict[str, Any], item: Dict[str, Any], run: Dict[str, Any],
                        concurrency: Optional[int] = None) -> None:
    seq = record.get("next_run_seq", 0)
    record["next_run_seq"] = seq + 1
    item.setdefault("run_seqs", {})[run["name"]] = seq
    item.pop("waiting", None)
    item.pop("start_at", None)
    effective_concurrency = concurrency if concurrency is not None else run.get("concurrency")
    started_at = run.get("created_at") or now()
    item.update(status="running", run=run["name"], started_at=started_at, concurrency=effective_concurrency,
                auto_concurrency=bool(run.get("auto_concurrency", False)))
    if record.get("status") != "cancelling":
        record["status"] = "running"
    record["started_at"] = record.get("started_at") or started_at


def forget_item_run(item: Dict[str, Any], name: str) -> bool:
    changed = False
    if item.get("run") == name:
        item["run"] = None
        changed = True
    for field in ("resumed_runs", "previous_runs"):
        values = item.get(field)
        if isinstance(values, list) and name in values:
            kept = [entry for entry in values if entry != name]
            if kept:
                item[field] = kept
            else:
                item.pop(field, None)
            changed = True
    for field in ("run_seqs", "run_statuses"):
        mapping = item.get(field)
        if isinstance(mapping, dict) and name in mapping:
            mapping.pop(name, None)
            if not mapping:
                item.pop(field, None)
            changed = True
    return changed


def queued_since(record: Dict[str, Any]) -> str:
    waiting = [i.get("queued_at") or "" for i in record.get("items") or [] if i.get("status") in ("pending", "running")]
    return min(waiting, default=record.get("created_at") or "")


def restore_submissions(record):
    items = record.get("items") or []
    for index, item in enumerate(items):
        item.setdefault("index", index)
        if item.get("submission"):
            continue
        item["submission"] = "legacy-" + str(item.get("queued_at") or index)
        if not item.get("auto_rerun"):
            continue
        queued = data.parse_time(item.get("queued_at"))
        sources = []
        for previous in items[:index]:
            if previous.get("status") != "finished" or previous.get("auto_rerun", 0) + 1 != item["auto_rerun"]:
                continue
            if any(previous.get(k) != item.get(k) for k in ("suite", "model", "executor", "attempts", "route")):
                continue
            finished = data.parse_time(previous.get("finished_at"))
            if finished and queued and finished > queued:
                continue
            if set(item.get("tasks") or []).issubset(previous.get("tasks") or []):
                sources.append((finished, previous["submission"]))
        if sources and queued and all(time for time, _ in sources):
            latest = max(time for time, _ in sources)
            sources = [source for source in sources if source[0] == latest]
        owners = {owner for _, owner in sources}
        if len(owners) == 1:
            item.update(submission=owners.pop(), retry=True)
    return record


def runs_of(record: Dict[str, Any], receipts: List[Dict[str, Any]]) -> List[str]:
    """Every run a profile owns: its queued datasets, and any receipt that
    names it (or one of the batches merged into it)."""
    owners = {record["id"], *(record.get("batches") or [])}
    names = {name for item in record.get("items") or [] for name in item_runs(item)}
    names |= {r.get("name") for r in receipts if r.get("profile") in owners or r.get("batch") in owners}
    return sorted(n for n in names if isinstance(n, str) and data.NAME.fullmatch(n))


def dataset_concurrency(suite_id: str, concurrency: int) -> int:
    return suites.capped_concurrency(suites.resolved(suites.get(suite_id)), concurrency)


def adjustable_run(item: Dict[str, Any], run: Optional[Dict[str, Any]]) -> bool:
    return bool(run is not None and run.get("status") in ACTIVE and run["status"] != "cancelling" and not run.get("stop_pending")
                and not item.get("pinned_concurrency"))


def known_suite(suite_id: str) -> bool:
    try:
        suites.get(suite_id)
    except ValueError:
        return False
    return True


def item_trials(item: Dict[str, Any]) -> int:
    request = item.get("request") if isinstance(item.get("request"), dict) else {}
    tasks = request.get("tasks") or item.get("tasks") or []
    attempts = request.get("attempts") or item.get("attempts") or 1
    return max(1, len(tasks) * int(attempts))


def share_cap(item: Dict[str, Any], limit: int) -> int:
    if not known_suite(item["suite"]):
        return 1
    return max(1, min(dataset_concurrency(item["suite"], limit), item_trials(item)))


def spread(room: int, caps: List[int]) -> List[int]:
    shares = [1] * len(caps)
    while room > 0:
        grown = False
        for index, cap in enumerate(caps):
            if room > 0 and shares[index] < cap:
                shares[index] += 1
                room -= 1
                grown = True
        if not grown:
            break
    return shares


def interleave(queues: List[List[Any]]) -> List[Any]:
    return [entry for row in itertools.zip_longest(*queues) for entry in row if entry is not None]


def version_label(record: Dict[str, Any]) -> Optional[str]:
    if record.get("harness"):
        return harness_view(record["harness"])["label"]
    label = (record.get("metacodes") or {}).get("label")
    return "v" + label if label else None


def authoritative_map(record: Dict[str, Any]) -> Dict[tuple[str, str], str]:
    raw = record.get("authoritative")
    if not isinstance(raw, dict):
        return {}
    available = {(item.get("suite"), item.get("model") or "", run)
                 for item in record.get("items") or [] if isinstance(item, dict) for run in item_runs(item)}
    found: Dict[tuple[str, str], str] = {}
    for suite, per_model in raw.items():
        if not isinstance(suite, str) or not isinstance(per_model, dict):
            continue
        for model_key, run in per_model.items():
            if not isinstance(model_key, str) or not isinstance(run, str) or not run:
                continue
            if (suite, model_key, run) in available:
                found[(suite, model_key)] = run
    return found


def authoritative_dict(mapping: Dict[tuple[str, str], str]) -> Dict[str, Dict[str, str]]:
    nested: Dict[str, Dict[str, str]] = {}
    for (suite, model_key), run in sorted(mapping.items()):
        nested.setdefault(suite, {})[model_key] = run
    return nested


def prune_authoritative(record: Dict[str, Any]) -> bool:
    before = record.get("authoritative")
    cleaned = authoritative_dict(authoritative_map(record))
    if cleaned:
        record["authoritative"] = cleaned
    else:
        record.pop("authoritative", None)
    return record.get("authoritative") != before


def forget_profile_run(record: Dict[str, Any], name: str) -> bool:
    changed = False
    for item in record.get("items") or []:
        if forget_item_run(item, name):
            changed = True
    return prune_authoritative(record) or changed


def submission_labels(record: Dict[str, Any]) -> Dict[str, str]:
    labels: Dict[str, str] = {}
    for item in record.get("items") or []:
        sub = item.get("submission")
        if sub and sub not in labels:
            labels[sub] = f"作业 {len(labels) + 1}"
    return labels


def public(record: Dict[str, Any]) -> Dict[str, Any]:
    """A profile record without the internal per-item launch requests."""
    value = restore_submissions(json.loads(json.dumps(record)))
    value["default_name"] = default_name(record)
    if value.get("harness"):
        value["harness"] = harness_view(value["harness"])
    value["profile_version_label"] = version_label(value)
    value.pop("concurrency", None)
    value.pop("auto_concurrency", None)
    auth = authoritative_map(value)
    labels = submission_labels(value)
    value["authoritative"] = authoritative_dict(auth)
    for item in value.get("items") or []:
        if item.get("status") == "pending":
            item.pop("concurrency", None)
        item["submission_label"] = labels.get(item.get("submission"))
        item["authoritative"] = bool(item.get("run") and auth.get((item["suite"], item.get("model") or "")) == item.get("run"))
        if item.get("resumed_runs") and isinstance(item.get("request"), dict):
            request_tasks = list(item["request"].get("tasks") or [])
            staged_tasks = [t for s in item.get("resume_stages") or [] for t in s.get("tasks") or []]
            total_resume_tasks = len(dict.fromkeys(request_tasks + staged_tasks))
            if item.get("status") in ("pending", "running") and total_resume_tasks:
                item["resume_tasks_count"] = total_resume_tasks
        item.pop("request", None)
        item.pop("resume_stages", None)
        item.pop("route", None)
        item.pop("run_seqs", None)
        item.pop("run_statuses", None)
    return value
