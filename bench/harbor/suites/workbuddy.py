"""The `workbuddy` runner kind: WorkBuddy-Bench subsets under the workbench worker.

This drives the pinned integration in bench/workbuddy: a
checkout provisioned by `provision_checkout.sh` (pinned commit, metacodes
overlay, locked `.venv`) and an official subset fetched by WorkBuddy's
`scripts/dataset/fetch-dataset.sh`. Every metacodes run mounts an image of
its own, staged by `stage_artifacts` from the run's metacodes bundle, the
same bundle a Harbor run of that workbench uses; a Claude Code run mounts
WorkBuddy's own Claude Code image of the chosen version. One launch writes a transient model and
job configuration into that checkout, runs WorkBuddy's own runner
(`uv run --frozen bash scripts/run.sh --job <slug>`) under the same durable
worker as Harbor launches (record/spec/cancel/heartbeat), and removes the
two files afterwards so the checkout stays clean for `install_overlay` and
the paid launch gate.

Results: WorkBuddy runs Harbor itself, with `jobs_dir` set to
`<jobs-dir>/<run>/workbuddy`. Harbor creates its own run directories there;
the worker writes the workbench job's `config.json`/`result.json` at
`<jobs-dir>/<run>/`, and the viewer reads the trials from the nested Harbor
run directories (data.trial_dirs).

Scope: these are ordinary (unbudgeted) WorkBuddy runs with the execution
host's Metask account key, not launch-gate receipts; their results are not
quality evidence for the paired studies of the metacodes evaluation harness.
The Web and Office subsets run WorkBuddy's in-container LLM judge through
the same account route as the agent, with the model `judges.<suite id>.model`
from workbench.json (default `DEFAULT_JUDGE_MODEL`).
"""
from __future__ import annotations

import contextlib
import json
import shutil
import socket
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

try:
    import fcntl
except ImportError:
    fcntl = None

from bench.harbor.command import (CLAUDE_CODE_ENV, HARNESSES, claude_code_settings_document, default_settings,
                                  harness_effort, split_model, without_host_credentials)
from bench.workbuddy import WORKBUDDY_JUDGE_KEY_ENV, WORKBUDDY_PINNED_COMMIT

CHECKOUT_ENV = "METACODES_WORKBUDDY_CHECKOUT"
TARGET_PLATFORM = "linux/amd64"  # stage_artifacts.TARGET_PLATFORM
HARNESS = "metacodes/0.1.0"
OVERLAY = Path("configs/harnesses/metacodes/OVERLAY.json")
JUDGED_SUBSETS = ("web", "office")
DEFAULT_JUDGE_MODEL = "kimi-k3.1-pro"
BASE_URL_ENV = "METACODES_BENCH_WORKBUDDY_BASE_URL"
JUDGE_BASE_URL_ENV = "METACODES_BENCH_WORKBUDDY_JUDGE_BASE_URL"
KEY_ENV = "METACODES_BENCH_WORKBUDDY_API_KEY"
RESULTS_DIR = "workbuddy"
FEATURE_PARAMS = {
    "verification_final_gate": "METACODES_VERIFICATION_FINAL_GATE",
    "requirement_ledger": "METACODES_REQUIREMENT_LEDGER",
    "test_integrity": "METACODES_TEST_INTEGRITY",
    "delivery_cadence": "METACODES_DELIVERY_CADENCE",
    "stall_gate": "METACODES_STALL_GATE",
}
AGENT = Path("src/workbuddy_bench/agents/metacodes_agent.py")
CLAUDE_CODE = "claude-code"
CLAUDE_CODE_PRESETS = Path("configs/harnesses/claude-code/presets/settings")
CONTEXT_WINDOW = 200000
COMPACT_PCT = 92
OVERLAY_SOURCE = Path(__file__).resolve().parents[2] / "workbuddy" / "overlay"


def dataset_rel(subset: str) -> str:
    return f"datasets/wb-bench-{subset}-v1.0/tasks"


def checkout(ctx) -> Optional[Path]:
    value = ctx.cfg.get("workbuddy_checkout") or ctx.env.get(CHECKOUT_ENV)
    return Path(value).expanduser() if value else None


def _head(repo: Path) -> str:
    try:
        head = (repo / ".git" / "HEAD").read_text(encoding="utf-8").strip()
        if head.startswith("ref: "):
            head = (repo / ".git" / head[5:]).read_text(encoding="utf-8").strip()
        return head
    except OSError:
        return ""


def _json(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def auth_mode(cfg) -> str:
    return cfg.get("auth_mode") or ("provider" if cfg.get("provider_config") else "metask")


def task_ids(suite, ctx) -> List[str]:
    from bench.harbor.suites import TASK, Unavailable, local_tasks
    repo = checkout(ctx)
    if repo is None:
        raise Unavailable(f"未配置 WorkBuddy checkout：metacodes-bench --workbuddy-checkout <目录>，或设置 {CHECKOUT_ENV}"
                          "（用 bench/workbuddy/provision_checkout.sh 准备）")
    found = [t for t in local_tasks(repo / dataset_rel(suite.subset)) if TASK.fullmatch(t)]
    if not found:
        raise Unavailable(f"{suite.name} 数据集未下载：在 WorkBuddy checkout 中运行 scripts/dataset/fetch-dataset.sh {suite.subset}")
    return found


def readiness(suite, ctx) -> List[str]:
    reasons = []
    if auth_mode(ctx.cfg) != "metask":
        reasons.append("WorkBuddy 评测目前只支持 Metask 账号模式（--auth metask）")
    repo = checkout(ctx)
    if repo is not None:
        if not repo.is_dir():
            reasons.append(f"WorkBuddy checkout 不存在：{repo}")
        else:
            head = _head(repo)
            if head != WORKBUDDY_PINNED_COMMIT:
                reasons.append(f"WorkBuddy checkout 必须是固定提交 {WORKBUDDY_PINNED_COMMIT[:12]}（当前 {head[:12] or '未知'}）")
            overlay = _json(repo / OVERLAY) or {}
            if overlay.get("workbuddy_commit") != WORKBUDDY_PINNED_COMMIT:
                reasons.append("WorkBuddy checkout 未安装 metacodes overlay：python3 -m bench.workbuddy.install_overlay <checkout>")
            if not (repo / ".venv").is_dir():
                reasons.append("WorkBuddy checkout 缺少 .venv：用 provision_checkout.sh 准备（uv sync --frozen）")
    for tool in ("docker", "uv", "bash"):
        if not shutil.which(tool):
            reasons.append(f"未找到 {tool}；WorkBuddy 评测需要它")
    return reasons


def slug(name: str) -> str:
    return "metacodes-" + name


def judge_model(suite, cfg) -> Optional[str]:
    if suite.subset not in JUDGED_SUBSETS:
        return None
    entry = ((cfg or {}).get("judges") or {}).get(suite.id) or {}
    if not isinstance(entry, dict) or set(entry) - {"model"}:
        raise ValueError(f"workbench.json 的 judges.{suite.id} 只接受 model")
    model = entry.get("model", DEFAULT_JUDGE_MODEL)
    from bench.harbor.profiling import JUDGE_MODEL
    if not isinstance(model, str) or not JUDGE_MODEL.fullmatch(model.removeprefix("metask/")):
        raise ValueError(f"judges.{suite.id}.model 无效：{str(model)[:80]}")
    return model.removeprefix("metask/")


def judge_slug(spec) -> str:
    return slug(spec["name"]) + "-judge"


def model_document(name: str, spec, protocol: str = "anthropic", url_env: str = BASE_URL_ENV,
                   max_output_tokens: Optional[int] = None, context_window: int = CONTEXT_WINDOW) -> dict:
    return {"model": {"name": name, "protocols": [protocol],
                      "backend_url_env": url_env, "backend_key_env": KEY_ENV,
                      "context_window": context_window, "max_concurrent": spec["concurrency"],
                      "params": {"max_output_tokens": max_output_tokens or 32768}}}


def job_documents(spec) -> Tuple[dict, dict]:
    """(model config, job config). JSON is valid YAML; WorkBuddy reads YAML."""
    # Account models are listed as `metask/<id>`; the gateway takes the id.
    name = (spec.get("harness") or {}).get("name")
    if spec.get("harness"):
        harness_builder(name)
    window, compact_pct = CONTEXT_WINDOW, COMPACT_PCT
    if name == CLAUDE_CODE:
        settings = agent_settings(spec)
        window, compact_pct = settings["auto_compact_window"], settings["auto_compact_pct"]
    if name and HARNESSES[name]["protocol"].startswith("openai"):
        model = model_document(split_model(spec["model"])[1], spec, "openai", JUDGE_BASE_URL_ENV,
                               max_output_tokens=spec.get("max_tokens"))
    else:
        model = model_document(split_model(spec["model"])[1], spec, max_output_tokens=spec.get("max_tokens"),
                               context_window=window)
    params = {}
    if spec.get("harness"):
        harness = spec["harness"]["name"] + "/" + slug(spec["name"])
    else:
        if spec.get("reasoning_effort"):
            params["METACODES_REASONING_EFFORT"] = spec["reasoning_effort"]
        for feature in spec.get("features") or []:
            params[FEATURE_PARAMS[feature]] = True
        # A run with its own mount image names it through its own harness version.
        harness = "metacodes/" + slug(spec["name"]) if spec["workbuddy"].get("harness_image") else HARNESS
    job = {"model": slug(spec["name"]), "harness": harness, "dataset": dataset_rel(spec["workbuddy"]["subset"]),
           "harness_backend": "local", "model_connection": "local_proxy",
           "jobs_dir": str(Path(spec["jobs_dir"]) / spec["name"] / RESULTS_DIR),
           "n_attempts": spec["attempts"], "record_full_io": False,
           "agent_user": "dev",
           "extra_allowed_hosts": ["host.docker.internal"],
           "task_selection": {"mode": "name", "names": list(spec["tasks"])},
           "orchestrator_override": {"n_concurrent_trials": spec["concurrency"]},
           "context_window": window, "context_compact_pct": compact_pct}
    if params:
        job["harness_params_override"] = params
    if spec.get("workbuddy_judge"):
        job["llm_judge_override"] = {"enabled": True, "mode": "in_container", "model": judge_slug(spec)}
    return model, job


def overlay_current(repo: Path) -> bool:
    try:
        return all((repo / source.relative_to(OVERLAY_SOURCE)).read_bytes() == source.read_bytes()
                   for source in OVERLAY_SOURCE.rglob("*")
                   if source.is_file() and "__pycache__" not in source.parts and source.suffix not in (".pyc", ".pyo"))
    except OSError:
        return False


def refresh_overlay(repo: Path) -> None:
    if overlay_current(repo):
        return
    from bench.workbuddy.install_overlay import OverlayError, install
    try:
        with overlay_lock(repo):
            if not overlay_current(repo):
                install(repo)
    except (OSError, OverlayError) as exc:
        raise ValueError(f"WorkBuddy checkout 的 metacodes overlay 不是当前版本，自动重装失败（{exc}）："
                         "python3 -m bench.workbuddy.install_overlay <checkout> 重新安装") from None


@contextlib.contextmanager
def overlay_lock(repo: Path):
    with open(repo.parent / ("." + repo.name + ".metacodes-overlay.lock"), "a+") as handle:
        if fcntl:
            fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if fcntl:
                fcntl.flock(handle, fcntl.LOCK_UN)


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("", 0))
        return probe.getsockname()[1]


def config_paths(spec) -> List[Path]:
    repo = Path(spec["workbuddy"]["checkout"])
    name = slug(spec["name"]) + ".yaml"
    paths = [repo / "configs" / "models" / name, repo / "configs" / "jobs" / name]
    if spec.get("harness"):
        paths.append(repo / harness_versions(spec["harness"]["name"]) / name)
        if spec["harness"]["name"] == CLAUDE_CODE:
            paths.append(repo / CLAUDE_CODE_PRESETS / (slug(spec["name"]) + ".json"))
    elif spec["workbuddy"].get("harness_image"):
        paths.append(repo / HARNESS_VERSIONS / name)
    if spec.get("workbuddy_judge"):
        paths.append(repo / "configs" / "models" / (judge_slug(spec) + ".yaml"))
    return paths


def harness_version_document(repo: Path, image: str) -> str:
    """The pinned harness version file (HARNESS) with the mount image set to
    `image` (`mount.images.local`, which WorkBuddy otherwise derives as the
    shared HARNESS_IMAGE tag). WorkBuddy deep-merges it over _defaults.yaml."""
    text = (repo / HARNESS_VERSIONS / (HARNESS.split("/")[1] + ".yaml")).read_text(encoding="utf-8")
    lines = text.splitlines()
    tops = [line for line in lines if line.strip() and not line.startswith((" ", "#"))]
    if tops != ["harness:"] or any(line.startswith("  mount:") for line in lines):
        raise ValueError("WorkBuddy harness 版本文件的结构与预期不同，无法为本次运行指定挂载镜像")
    return text.rstrip("\n") + "\n  mount:\n    images:\n      local: " + json.dumps(image) + "\n"


def harness_versions(name: str) -> Path:
    return Path("configs/harnesses") / name / "versions"


def harness_version_file(spec) -> dict:
    return {"harness": {**harness_settings(spec), "mount": {"image_prefix": HARNESS_IMAGE_PREFIX}}}


def agent_settings(spec) -> dict:
    name = spec["harness"]["name"]
    settings = spec["harness"].get("settings")
    if settings is not None:
        return settings
    effort = harness_effort(name, spec.get("reasoning_effort"))
    legacy = {**default_settings(name), **({"reasoning_effort": effort} if effort else {})}
    return {key: value for key, value in legacy.items() if value is not None}


def harness_settings(spec) -> dict:
    name, version = spec["harness"]["name"], spec["harness"]["version"]
    return harness_builder(name)(version, agent_settings(spec), spec["name"])


def claude_code_settings(version: str, settings: dict, run: str) -> dict:
    return {"params": {"CLAUDE_CODE_VERSION": version, "CLAUDE_CODE_MAX_TURNS": settings["max_turns"]},
            "settings_file": str(CLAUDE_CODE_PRESETS / (slug(run) + ".json")),
            "env": {**CLAUDE_CODE_ENV, "CLAUDE_CODE_EFFORT_LEVEL": settings["reasoning_effort"]}}


def codex_settings(version: str, settings: dict, run: str) -> dict:
    return {"params": {"CODEX_VERSION": version, **settings}}


def pi_settings(version: str, settings: dict, run: str) -> dict:
    params = {"PI_VERSION": version}
    if "reasoning_effort" in settings:
        params["PI_THINKING"] = settings["reasoning_effort"]
    return {"params": params}


UNSUPPORTED_SETTINGS = {"pi": ("max_turns",)}


def unsupported_settings(harness) -> List[str]:
    settings = harness.get("settings") or {}
    return [key for key in UNSUPPORTED_SETTINGS.get(harness["name"], ()) if key in settings]


WORKBUDDY_HARNESSES = {CLAUDE_CODE: claude_code_settings, "codex": codex_settings, "pi": pi_settings}


def harness_builder(name: str) -> Callable[[str, dict, str], dict]:
    try:
        return WORKBUDDY_HARNESSES[name]
    except KeyError:
        raise ValueError(f"WorkBuddy 尚不支持 harness {name}") from None


def launch(spec, env) -> Tuple[List[str], str, Dict[str, str]]:
    """Write the transient configs and the workbench job; return argv, cwd, env."""
    from bench.harbor.bench.runner import atomic_json, now
    if spec.get("harness"):
        harness_builder(spec["harness"]["name"])
    wb = spec["workbuddy"]
    if wb["subset"] in JUDGED_SUBSETS and not spec.get("workbuddy_judge"):
        raise ValueError(f"WorkBuddy {wb['subset']} 需要 LLM judge，但本次运行没有评委模型；请把工作台和执行节点更新到同一版本")
    refresh_overlay(Path(wb["checkout"]))
    model, job = job_documents(spec)
    documents = [json.dumps(model, indent=2), json.dumps(job, indent=2)]
    if spec.get("harness"):
        documents.append(json.dumps(harness_version_file(spec), indent=2))
        if spec["harness"]["name"] == CLAUDE_CODE:
            documents.append(json.dumps(claude_code_settings_document(agent_settings(spec)), indent=2))
    elif wb.get("harness_image"):
        documents.append(harness_version_document(Path(wb["checkout"]), wb["harness_image"]).rstrip("\n"))
    if spec.get("workbuddy_judge"):
        documents.append(json.dumps(model_document(spec["workbuddy_judge"], spec, "openai", JUDGE_BASE_URL_ENV), indent=2))
    for path, document in zip(config_paths(spec), documents):
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("x", encoding="utf-8") as output:
            output.write(document)
            output.write("\n")
    root = Path(spec["jobs_dir"]) / spec["name"]
    atomic_json(root / "config.json", {
        "job_name": spec["name"], "runner": "workbuddy",
        "agents": [{"name": (spec.get("harness") or {}).get("name", "metacodes"), "model_name": spec["model"]}],
        "datasets": [{"name": "workbuddy/wb-bench-" + wb["subset"] + "-v1.0"}],
        "n_attempts": spec["attempts"], "n_concurrent_trials": spec["concurrency"]})
    atomic_json(root / "result.json", {"started_at": now(), "finished_at": None,
                                       "n_total_trials": len(spec["tasks"]) * spec["attempts"]})
    child = dict(env)
    child.pop("PYTHONPATH", None)  # WorkBuddy sets its own src path
    child.pop(WORKBUDDY_JUDGE_KEY_ENV, None)
    key = child.pop("METASK_API_KEY", None)
    if not key:
        raise ValueError("缺少账号 Key")
    if spec.get("harness"):
        child = without_host_credentials(child, ())
    child.update({BASE_URL_ENV: spec["account_gateway"].rstrip("/") + "/v1/messages",
                  JUDGE_BASE_URL_ENV: spec["account_gateway"].rstrip("/") + "/v1", KEY_ENV: key,
                  "SHARDS": "1", "SHARD_CONCURRENCY": str(spec["concurrency"]), "PROXY_PORT": str(free_port()),
                  "AUTO_BUILD_HARNESS_MOUNT": "1", "DOCKER_DEFAULT_PLATFORM": TARGET_PLATFORM})
    argv = [wb["uv"], "run", "--frozen", wb["bash"], "scripts/run.sh", "--job", slug(spec["name"])]
    return argv, wb["checkout"], child


def finish(spec):
    """Mark the workbench job finished and remove the transient configs
    (the node that ran it removes them when it ran on an SSH executor)."""
    from bench.harbor.bench import data
    from bench.harbor.bench.runner import atomic_json, now
    for path in config_paths(spec) if "checkout" in spec["workbuddy"] else ():
        try:
            path.unlink()
        except FileNotFoundError:
            pass
    result = Path(spec["jobs_dir"]) / spec["name"] / "result.json"
    value = data.read_json(result)
    if isinstance(value, dict) and not value.get("finished_at"):
        atomic_json(result, {**value, "finished_at": now()})


# environment_preflight.DEFAULT_HARNESS_IMAGE: the shared split-mount image
# run.sh derives when a run names no image of its own.
HARNESS_IMAGE = "workbuddy-bench/harness/" + HARNESS.replace("/", ":")
HARNESS_CONTEXT = Path("configs/harnesses/metacodes/docker")
HARNESS_VERSIONS = Path("configs/harnesses/metacodes/versions")
# (component, SPDX, file under the bundle's share/licenses)
BUNDLE_LICENSES = (("metacodes", "MIT", "metacodes-LICENSE"), ("tinykg", "Apache-2.0", "tinykg-LICENSE"),
                   ("lean4", "Apache-2.0", "lean4-LICENSE"))


def stage_bundle(bundle: Path, output: Path) -> None:
    """Stage a Linux bundle's metacodes, TinyKG, formal kernel and ripgrep
    as split-mount artifacts in `output`."""
    from bench.workbuddy.stage_artifacts import StageError, stage
    bundle = Path(bundle)
    source = (_json(bundle / "manifest.json") or {}).get("source") or {}
    tinykg = _json(bundle / "vendor/tinykg/tinykg.provenance.json") or {}
    licenses = bundle / "share/licenses"
    try:
        stage(output=output, metacodes=bundle / "bin/metacodes", tinykg=bundle / "vendor/tinykg/tinykg",
              formal_kernel=bundle / "libexec/metacodes/metacodes-formal-kernel", ripgrep=bundle / "bin/rg",
              metacodes_commit=str(source.get("commit") or ""), tinykg_commit=str(tinykg.get("source_commit") or ""),
              licenses=[(component, spdx, licenses / name) for component, spdx, name in BUNDLE_LICENSES])
    except StageError as exc:
        raise ValueError(f"metacodes 包 {bundle.name} 不能用于 WorkBuddy：{exc}") from None


RUN_IMAGE_REPOSITORY = "wbm"
HARNESS_IMAGE_PREFIX = "wbh/"


def run_image_tag(name: str) -> str:
    """The mount image tag of one run: no other run builds or moves it."""
    import hashlib
    return RUN_IMAGE_REPOSITORY + ":" + hashlib.sha256(name.encode("utf-8")).hexdigest()[:12]


def build_harness_image(repo: Path, bundle: Path, tag: str, stop, docker: str = "docker") -> bool:
    """Build the mount image of `bundle` as `tag`, from the checkout's
    Dockerfile and artifacts staged in a context of its own. False when
    `stop` was set meanwhile (the build is killed). Raises ValueError when
    the bundle cannot be staged or the build fails."""
    import signal
    import subprocess
    import tempfile
    import time
    from bench.harbor.bench.executors import signal_group
    with tempfile.TemporaryDirectory(prefix="workbuddy-image-") as context, tempfile.TemporaryFile() as output:
        shutil.copy(repo / HARNESS_CONTEXT / "Dockerfile", Path(context) / "Dockerfile")
        stage_bundle(bundle, Path(context) / "artifacts")
        process = subprocess.Popen([docker, "buildx", "build", "--platform", TARGET_PLATFORM, "--load", "--tag", tag,
                                    context], cwd=str(repo), stdin=subprocess.DEVNULL,
                                   stdout=output, stderr=subprocess.STDOUT, start_new_session=True)
        deadline = time.monotonic() + 3600
        while process.poll() is None:
            if stop.is_set() or time.monotonic() > deadline:
                signal_group(process, signal.SIGKILL)
                process.wait()
                if stop.is_set():
                    return False
                raise ValueError("构建 WorkBuddy 挂载镜像超时（1 小时）")
            time.sleep(0.25)
        if process.returncode != 0:
            output.seek(0)
            raise ValueError("构建 WorkBuddy 挂载镜像失败：" + output.read().decode(errors="replace").strip()[-300:])
    return True


def spec_fields(suite, ctx) -> dict:
    return {"checkout": str(checkout(ctx).resolve()), "subset": suite.subset,
            "uv": shutil.which("uv"), "bash": shutil.which("bash")}
