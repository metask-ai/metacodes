from __future__ import annotations

import os
import shutil
import subprocess
import tarfile
from pathlib import Path
from typing import Dict, List, Optional

from bench.harbor.adapters import _common as c
from bench.workbuddy import WORKBUDDY_PINNED_COMMIT, WORKBUDDY_VERIFIER, dataset_patches, source

GENERATOR_VERSION = "1"
DATASET_REPOSITORY = "tencent/workbuddy-bench"
DATASET_REVISION = "3e8ad839685c589d83a1dd60fe2d15eabb75f27a"
ARCHIVE_SHA256 = {
    "code": "f60394e44341f45f66af17ba69efc51ceadc61f17c08aa89e4af35b51f6f34e1",
    "office": "89d4480b483ca2e0555ba96cc7d73c16c78802b17cd822044d5f7f27ab0558bf",
    "sec": "f615f55b2ce68294eca6bef658d3a135978ca1e7f00b8e712292a2738f79c3f3",
    "web": "bf4e0258501a7007d547eeb5f3e9cfb7dd648feaaa4f3dbc23dbae87758e0b66",
}
TASK_COUNTS = {"code": 80, "office": 50, "sec": 60, "web": 70}
TIMEOUT_MULTIPLIER = 2.0
JUDGED = ("web", "office")
UNVERIFIED = ("sec",)
VERIFIER_ENV = {"web": {"WEB_BENCH_LLM_JUDGE_MODE": "full", "WEB_BENCH_LLM_TIMEOUT_SEC": "1200"}}
JUDGE = {
    "default_model": "kimi-k3.1-pro",
    "env": {"api_key": "WORKBUDDY_VERIFIER_LLM_API_KEY", "base_url": "WORKBUDDY_VERIFIER_LLM_BASE_URL",
            "model": "WORKBUDDY_VERIFIER_LLM_MODEL", "ca_file": "SSL_CERT_FILE"},
}
UNPACK = ".unpack"


def archive(subset: str) -> str:
    return f"wb-bench-{subset}-v1.0"


def pin(subset: str) -> c.Pin:
    name = archive(subset) + ".tar.gz"
    return c.Pin(name=name, sha256=ARCHIVE_SHA256[subset],
                 url=f"https://huggingface.co/datasets/{DATASET_REPOSITORY}/resolve/{DATASET_REVISION}/{name}")


def suite_id(subset: str) -> str:
    return "workbuddy-" + subset


def verifier(subset: str) -> Optional[str]:
    return None if subset in UNVERIFIED else WORKBUDDY_VERIFIER


def judge(subset: str) -> Optional[Dict]:
    return JUDGE if subset in JUDGED else None


def check(subset: str, ctx) -> List[str]:
    if subset in JUDGED and ctx.auth_mode() != "metask" and not (ctx.cfg.get("judges") or {}).get(suite_id(subset)):
        return [f"WorkBuddy {subset} 请在 judges.{suite_id(subset)}.model 配置导入的 <provider>/<model>，"
                "或使用 Metask 账号模式（--auth metask）"]
    return []


def extract(path: Path, into: Path) -> None:
    with tarfile.open(path, "r:gz") as bundle:
        for member in bundle.getmembers():
            target = (into / member.name).resolve()
            if not (member.isfile() or member.isdir()) or into.resolve() not in (target, *target.parents):
                raise c.SourceIntegrityError(f"{path.name}: unexpected member {member.name}")
        bundle.extractall(into)


def apply_patches(root: Path, patches: List[Path]) -> None:
    env = {**os.environ, "GIT_CEILING_DIRECTORIES": str(root.parent)}
    for patch in patches:
        done = subprocess.run(["git", "apply", "--whitespace=nowarn", str(patch)], cwd=str(root), env=env,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
        if done.returncode != 0:
            raise c.SourceIntegrityError(f"{patch.name} 无法应用：{(done.stderr or done.stdout).strip()[-300:]}")


def build(subset: str, bundle: Path, patches: List[Path], out: Path) -> None:
    unpack = out / UNPACK
    (unpack / "datasets").mkdir(parents=True)
    extract(bundle, unpack / "datasets")
    apply_patches(unpack, patches)
    dataset = unpack / "datasets" / archive(subset)
    for entry in sorted(dataset.iterdir()):
        if entry.name == "tasks":
            for task in sorted(entry.iterdir()):
                os.replace(task, out / task.name)
        else:
            os.replace(entry, out / entry.name)
    shutil.rmtree(unpack)
    found = c.task_ids(out)
    if len(found) != TASK_COUNTS[subset]:
        raise c.SourceIntegrityError(f"{archive(subset)}: {len(found)} tasks, expected {TASK_COUNTS[subset]}")


def prepare(subset: str, dest: Path, ctx) -> Path:
    checkout = source(ctx.root)
    patches = dataset_patches(checkout, archive(subset))
    source_pin = pin(subset)
    return c.prepare_dataset(
        dest,
        suite_id=suite_id(subset),
        fingerprint=c.fingerprint_of(GENERATOR_VERSION, source_pin, WORKBUDDY_PINNED_COMMIT, files=patches),
        fetch_sources=lambda cache: {source_pin.name: c.fetch(source_pin, cache)},
        build=lambda inputs, out: build(subset, inputs[source_pin.name], patches, out),
        provenance={"dataset": f"{DATASET_REPOSITORY}@{DATASET_REVISION}", "archive": source_pin.describe(),
                    "workbuddy_commit": WORKBUDDY_PINNED_COMMIT, "patches": [p.name for p in patches]},
    )
