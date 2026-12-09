from __future__ import annotations

import contextlib
import datetime as dt
import getopt
import inspect
import json
import os
import subprocess
import sys
import threading
import uuid
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple
from urllib.parse import urlsplit

from bench.harbor import suites
from bench.harbor.adapters import _common as adapter_common
from bench.harbor.bench.runner import atomic_json, settings

try:
    import fcntl
except ImportError:
    fcntl = None

PREPARE_FIELDS = frozenset({"suite", "hf_token", "hf_endpoint"})
CONFIG_FIELDS = frozenset({"suite", "path"})


def _now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat()


def _write(path: Path, value: Dict[str, Any]) -> None:
    staged = Path(path).with_name(Path(path).name + ".tmp")
    staged.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
    os.replace(staged, path)


@contextlib.contextmanager
def _config_lock(config_path: Path):
    lock_path = config_path.parent / ".workbench.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with open(lock_path, "a+", encoding="utf-8") as handle:
        if fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def _require_local_suite(suite_id: Any) -> Tuple[suites.Suite, Any]:
    suite = suites.resolved(suites.get(suite_id))
    if suite.runner != suites.HARBOR_LOCAL:
        raise ValueError(suite.name + " 不需要准备数据集")
    module = suites.adapter_module(suite)
    if module is None:
        raise ValueError(suite.name + " 适配器尚未接入")
    return suite, module


def _suite_task_ids(module: Any, dataset: Path) -> List[str]:
    lister = getattr(module, "tasks", suites.local_tasks)
    return [t for t in lister(dataset) if isinstance(t, str) and suites.TASK.fullmatch(t)]


def _update_dataset_config(config_path: Path, suite_id: str, value: Optional[str]) -> Dict[str, Any]:
    with _config_lock(config_path):
        cfg = settings(config_path)
        datasets_cfg = dict(cfg.get("datasets") or {})
        if value is None:
            datasets_cfg.pop(suite_id, None)
        else:
            datasets_cfg[suite_id] = value
        if datasets_cfg:
            cfg["datasets"] = datasets_cfg
        else:
            cfg.pop("datasets", None)
        atomic_json(config_path, cfg)
        return cfg


def configure_judge(config_path, suite, model):
    with _config_lock(config_path):
        cfg = settings(config_path)
        judges = dict(cfg.get("judges") or {})
        if model is None:
            judges.pop(suite.id, None)
        else:
            judges[suite.id] = {"model": model}
        if judges:
            cfg["judges"] = judges
        else:
            cfg.pop("judges", None)
        suites.judge(suite, cfg, root=config_path.parent)
        atomic_json(config_path, cfg)
    return {"suite": suite.id, "model": model}


def prepare_suite(
    suite_id: str,
    root: Path,
    config_path: Optional[Path] = None,
    cfg: Optional[Dict[str, Any]] = None,
    env: Optional[Dict[str, str]] = None,
    log=None,
) -> Dict[str, Any]:
    suite, module = _require_local_suite(suite_id)
    root_path = Path(root)
    active_cfg = settings(config_path) if cfg is None and config_path is not None else dict(cfg or {})
    dest = root_path / "datasets" / suite.id
    try:
        params = inspect.signature(module.prepare).parameters
    except (TypeError, ValueError):
        params = {}
    kwargs: Dict[str, Any] = {}
    if "ctx" in params:
        kwargs["ctx"] = suites.Context(active_cfg, root_path, env=env)
    if "log" in params and log is not None:
        kwargs["log"] = log
    produced = Path(module.prepare(dest, **kwargs)).resolve()
    default_resolved = dest.resolve()
    tasks = _suite_task_ids(module, produced)
    if not tasks:
        raise ValueError(f"{suite.name} 数据集准备完成，但目录 {produced} 中未找到有效任务")
    if produced != default_resolved:
        if config_path is not None:
            _update_dataset_config(Path(config_path), suite.id, str(produced))
        if cfg is not None:
            cfg.setdefault("datasets", {})[suite.id] = str(produced)
    else:
        existing = (active_cfg.get("datasets") or {}).get(suite.id)
        if existing and Path(existing).expanduser().resolve() != default_resolved:
            if config_path is not None:
                _update_dataset_config(Path(config_path), suite.id, None)
            if cfg is not None and isinstance(cfg.get("datasets"), dict):
                cfg["datasets"].pop(suite.id, None)
                if not cfg["datasets"]:
                    cfg.pop("datasets", None)
    return {"suite": suite.id, "dataset": str(produced), "task_count": len(tasks)}


def validate_dataset_dir(suite_id: Any, raw_path: Any) -> Tuple[suites.Suite, Path, List[str]]:
    suite, module = _require_local_suite(suite_id)
    if not isinstance(raw_path, str):
        raise ValueError("数据集目录必须是字符串")
    text = raw_path.strip()
    if not text or "\x00" in text or "\r" in text or "\n" in text:
        raise ValueError("数据集目录路径无效")
    expanded = Path(text).expanduser()
    if not expanded.is_absolute():
        raise ValueError("请填写本地数据集目录的绝对路径")
    try:
        resolved = expanded.resolve()
    except OSError as exc:
        raise ValueError(f"无法解析目录路径：{exc}") from None
    if not resolved.exists() or not resolved.is_dir():
        raise ValueError(f"目录不存在或不可访问：{resolved}")
    marker = adapter_common.read_marker(resolved)
    if isinstance(marker, dict):
        marker_suite = marker.get("suite")
        if isinstance(marker_suite, str) and marker_suite and marker_suite != suite.id:
            raise ValueError(f"目录属于 {marker_suite} 数据集，不能用于 {suite.name}")
    tasks = _suite_task_ids(module, resolved)
    if not tasks:
        raise ValueError(f"目录 {resolved} 中未找到有效的 {suite.name} 任务（需要包含 task.toml 的任务子目录）")
    return suite, resolved, tasks


def configure_dataset_dir(config_path: Path, suite_id: Any, raw_path: Any) -> Dict[str, Any]:
    suite, _ = _require_local_suite(suite_id)
    cfg_path = Path(config_path)
    root = cfg_path.parent
    if raw_path is None or (isinstance(raw_path, str) and not raw_path.strip()):
        saved = None
    else:
        _, resolved, _ = validate_dataset_dir(suite.id, raw_path)
        saved = str(resolved)
    updated_cfg = _update_dataset_config(cfg_path, suite.id, saved)
    ctx = suites.Context(updated_cfg, root)
    try:
        count: Optional[int] = len(suites.task_ids(suite, ctx))
    except suites.Unavailable:
        count = None
    own_reasons = suites.readiness(suite, ctx)
    return {
        "suite": suite.id,
        "configured": bool(saved),
        "dataset_path": str(ctx.dataset_dir(suite)),
        "default_path": str(root / "datasets" / suite.id),
        "task_count": count,
        "ready": not own_reasons,
        "reasons": own_reasons,
    }


def _validate_hf_token(raw: Any) -> Optional[str]:
    if raw is None:
        return None
    if not isinstance(raw, str):
        raise ValueError("hf_token 必须是字符串")
    value = raw.strip()
    if not value:
        return None
    if any(ch in value for ch in ("\r", "\n", "\x00")):
        raise ValueError("hf_token 包含非法字符")
    return value


def _validate_hf_endpoint(raw: Any) -> Optional[str]:
    if raw is None:
        return None
    if not isinstance(raw, str):
        raise ValueError("hf_endpoint 必须是字符串")
    value = raw.strip()
    if not value:
        return None
    if any(ch.isspace() or ch == "\x00" for ch in value):
        raise ValueError("hf_endpoint 不能包含空白或非法字符")
    parts = urlsplit(value)
    if parts.scheme not in ("http", "https") or not parts.netloc:
        raise ValueError("hf_endpoint 必须是有效的 http:// 或 https:// 地址")
    return value.rstrip("/")


def _redact(text: str, secrets: Iterable[str]) -> str:
    cleaned = text
    for secret in secrets:
        if secret:
            cleaned = cleaned.replace(secret, "[REDACTED]")
    return cleaned


class _RedactingStream:
    def __init__(self, target, secrets: Tuple[str, ...]):
        self._target = target
        self._secrets = secrets

    def write(self, data: str) -> int:
        return self._target.write(_redact(data, self._secrets))

    def flush(self) -> None:
        self._target.flush()

    def isatty(self) -> bool:
        return False


class DatasetManager:
    LOG_TAIL = 80

    def __init__(self, config_path: Path):
        self.config_path = Path(config_path)
        self.directory = self.config_path.parent / "dataset-prep"
        self.lock = threading.Lock()
        self.processes: Dict[str, subprocess.Popen] = {}
        self.active_ids: Dict[str, str] = {}

    def _is_alive_locked(self, suite_id: str, ident: Optional[str] = None) -> bool:
        proc = self.processes.get(suite_id)
        if proc is None or proc.poll() is not None:
            return False
        if ident is not None and self.active_ids.get(suite_id) != ident:
            return False
        return True

    def latest(self, suite_id: str) -> Optional[Dict[str, Any]]:
        suite = suites.get(suite_id)
        suite_dir = self.directory / suite.id
        files = sorted(suite_dir.glob("*.json"), key=lambda p: (p.stat().st_mtime, p.name)) if suite_dir.is_dir() else []
        if not files:
            return None
        latest_file = files[-1]
        try:
            value = json.loads(latest_file.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return None
        if not isinstance(value, dict):
            return None
        with self.lock:
            alive = self._is_alive_locked(suite.id, value.get("id"))
        if value.get("status") == "running" and not alive:
            value = {**value, "status": "interrupted"}
        try:
            lines = latest_file.with_suffix(".log").read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            lines = []
        return {**value, "log": lines[-self.LOG_TAIL:]}

    def all_latest(self) -> Dict[str, Dict[str, Any]]:
        result: Dict[str, Dict[str, Any]] = {}
        if not self.directory.is_dir():
            return result
        for child in sorted(self.directory.iterdir()):
            if child.is_dir() and child.name in suites.BY_ID:
                item = self.latest(child.name)
                if item is not None:
                    result[child.name] = item
        return result

    def start(self, request: Any, runtime_env: Dict[str, str], cwd: str) -> Dict[str, Any]:
        if not isinstance(request, dict) or set(request) - PREPARE_FIELDS:
            raise ValueError("只接受 suite、hf_token、hf_endpoint")
        suite, _ = _require_local_suite(request.get("suite"))
        hf_token = _validate_hf_token(request.get("hf_token"))
        hf_endpoint = _validate_hf_endpoint(request.get("hf_endpoint"))
        with self.lock:
            if self._is_alive_locked(suite.id):
                raise ValueError(f"{suite.name} 数据集正在准备中，请等待完成")
            suite_dir = self.directory / suite.id
            suite_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
            ident = dt.datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
            started_at = _now()
            progress = suite_dir / (ident + ".json")
            record = {"id": ident, "suite": suite.id, "status": "running", "started_at": started_at}
            _write(progress, record)
            child_env = dict(runtime_env)
            if hf_token is not None:
                child_env["HF_TOKEN"] = hf_token
            if hf_endpoint is not None:
                child_env["HF_ENDPOINT"] = hf_endpoint
            argv = [
                sys.executable,
                "-m",
                "bench.harbor.bench.datasets",
                "--config",
                str(self.config_path),
                "--suite",
                suite.id,
                "--progress",
                str(progress),
            ]
            with progress.with_suffix(".log").open("wb") as log_file:
                process = subprocess.Popen(
                    argv,
                    cwd=cwd,
                    env=child_env,
                    stdin=subprocess.DEVNULL,
                    stdout=log_file,
                    stderr=log_file,
                    start_new_session=True,
                )
            self.processes[suite.id] = process
            self.active_ids[suite.id] = ident
            threading.Thread(target=process.wait, daemon=True).start()
            return record

    def configure(self, request: Any) -> Dict[str, Any]:
        if not isinstance(request, dict) or set(request) - CONFIG_FIELDS:
            raise ValueError("只接受 suite、path")
        suite, _ = _require_local_suite(request.get("suite"))
        with self.lock:
            if self._is_alive_locked(suite.id):
                raise ValueError(f"{suite.name} 正在准备数据集，请等它结束后再修改目录")
        return configure_dataset_dir(self.config_path, suite.id, request.get("path"))


def main(argv=None) -> int:
    names = ("config", "suite", "progress")
    try:
        options, rest = getopt.getopt(sys.argv[1:] if argv is None else argv, "", [n + "=" for n in names])
    except getopt.GetoptError as exc:
        print("bench datasets: " + str(exc), file=sys.stderr)
        return 2
    parsed = {key[2:]: value for key, value in options}
    if rest or set(parsed) != set(names):
        print("usage: datasets.py --config <workbench.json> --suite SUITE --progress FILE", file=sys.stderr)
        return 2
    config_path = Path(parsed["config"])
    suite_id = parsed["suite"]
    progress = Path(parsed["progress"])
    secrets = tuple(
        value
        for value in (
            os.environ.get("HF_TOKEN", "").strip(),
            os.environ.get("HUGGING_FACE_HUB_TOKEN", "").strip(),
        )
        if value
    )
    if secrets:
        sys.stdout = _RedactingStream(sys.stdout, secrets)
        sys.stderr = _RedactingStream(sys.stderr, secrets)
    try:
        base = json.loads(progress.read_text(encoding="utf-8"))
        if not isinstance(base, dict):
            base = {}
    except (OSError, ValueError):
        base = {}
    base.setdefault("suite", suite_id)
    base.setdefault("started_at", _now())

    def emit(text: str) -> None:
        print(_redact(str(text), secrets), file=sys.stderr, flush=True)

    try:
        emit(f"开始准备 {suite_id} 数据集…")
        result = prepare_suite(suite_id, config_path.parent, config_path=config_path, log=emit)
        emit(f"{result['suite']} 准备完成：{result['task_count']} 道任务 → {result['dataset']}")
        _write(
            progress,
            {
                **base,
                "status": "done",
                "finished_at": _now(),
                "dataset": result["dataset"],
                "task_count": result["task_count"],
            },
        )
        return 0
    except Exception as exc:
        message = _redact(str(exc) or type(exc).__name__, secrets)
        emit("准备失败：" + message)
        _write(
            progress,
            {
                **base,
                "status": "failed",
                "finished_at": _now(),
                "error": message,
            },
        )
        return 1
    finally:
        if secrets:
            log_path = progress.with_suffix(".log")
            try:
                sys.stdout.flush()
                sys.stderr.flush()
                raw_log = log_path.read_text(encoding="utf-8", errors="replace")
                cleaned_log = _redact(raw_log, secrets)
                if cleaned_log != raw_log:
                    log_path.write_text(cleaned_log, encoding="utf-8")
            except OSError:
                pass


if __name__ == "__main__":
    raise SystemExit(main())
