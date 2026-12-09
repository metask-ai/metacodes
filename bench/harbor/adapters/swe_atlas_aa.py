import json
import re
import shutil
import subprocess
from pathlib import Path

from bench.harbor.adapters import _common as c

SUITE_ID = "swe-atlas-qna-aa"
REVISION = "1f28d51b6e191e9f2bfdc22b09d92eecdab6654e"
BASE = "https://huggingface.co/datasets/ArtificialAnalysis/SWE-Atlas-QnA-AA"
RAW = f"{BASE}/raw/{REVISION}/"
DATA = c.Pin("atlas.parquet", f"{BASE}/resolve/{REVISION}/data/test-00000-of-00001.parquet",
             sha256="c78b998726e9e7762807050adf79f18406f14dbf61a6fb87cc7dc0c0858f5d74")
CONFIG = c.Pin("rubric.yaml", RAW + "rubric_evaluation_config.yaml",
               sha256="64aede9dccf2d60d9ecc50ae0bdfc8452028c2cdfd1e049bcfcf162569b85c91")
LICENSE = c.Pin("LICENSE", RAW + "LICENSE", sha256="c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4")
NOTICE = c.Pin("NOTICE", RAW + "NOTICE", sha256="5ea9f8035f189adcc1e600caf813b9216ca68fc32fd9ef5aa3fc6e612e1b85a4")
REPOSITORIES = {"kovidgoyal/kitty", "paperless-ngx/paperless-ngx", "grafana/grafana",
                "Automattic/wp-calypso", "grafana/k6"}
JUDGE = {"default_model": "gpt-6-luna", "published_model": "gpt-6-luna",
         "env": {"api_key": "JUDGE_API_KEY", "base_url": "JUDGE_BASE_URL", "model": "JUDGE_MODEL",
                 "ca_file": "SSL_CERT_FILE"}}
GRADER = Path(__file__).with_name("graders") / "swe_atlas_aa_grader.py"
DECODE = """
import json, sys, yaml
import pyarrow.parquet as pq
columns = ['task_id', 'prompt', 'repository_url', 'repository_base_commit', 'docker_image', 'category', 'rubric']
with open(sys.argv[2], encoding='utf8') as stream:
    judge = yaml.safe_load(stream)['evaluators']['rubrics_evaluator']
print(json.dumps([pq.read_table(sys.argv[1], columns=columns).to_pylist(), judge]))
"""


def check(ctx):
    if ctx.auth_mode() == "provider" and not (ctx.cfg.get("judges") or {}).get(SUITE_ID):
        return ["SWE-Atlas-QnA-AA 需要为该评测选择评委模型"]
    return []


def validate_judge_tasks(dataset, tasks, judge):
    if judge["model"].removeprefix("openai/") == JUDGE["published_model"]:
        return
    expected = GRADER.read_bytes()
    for task in tasks:
        grader = dataset / task / "tests" / "grade.py"
        if not grader.is_file() or grader.read_bytes() != expected:
            raise ValueError(f"SWE-Atlas-QnA-AA 的题目 {task} 需要更新评分脚本，请在工作台重新准备数据集后使用自选评委")


def _build(inputs, scratch):
    uv = shutil.which("uv")
    if not uv:
        raise ValueError("准备 SWE-Atlas-QnA-AA 需要 uv 读取官方 Parquet 数据")
    output = subprocess.check_output([uv, "run", "--isolated", "--no-project", "--python", "3.12",
                                      "--with", "pyarrow==19.0.1", "--with", "PyYAML==6.0.2",
                                      "python", "-c", DECODE, inputs[DATA.name], inputs[CONFIG.name]], timeout=900)
    rows, judge = json.loads(output)
    for pin in (LICENSE, NOTICE):
        shutil.copyfile(inputs[pin.name], scratch / pin.name)
    for row in rows:
        if row["repository_url"] not in REPOSITORIES or row["category"] == "Security":
            continue
        task, commit, image = row["task_id"], row["repository_base_commit"], row["docker_image"]
        if not (re.fullmatch("[a-f0-9]{24}", task) and re.fullmatch("[a-f0-9]{40}", commit)
                and re.fullmatch(r"ghcr\.io/scaleapi/[\w./:-]+", image)):
            raise ValueError("无效的 SWE-Atlas 任务元数据")
        answer = "/app/answer.txt"
        state = "/tmp/atlas-worktree"
        collect = (f"cd /app && git diff --quiet {commit} --; rc=$?; "
                   f'case "$rc" in 0) echo clean;; 1) echo changed;; *) exit "$rc";; esac > {state} && date -u +%F >> {state}')
        config = c.base_task_config(task_id=task, description=row["repository_url"], keywords=["qna"],
                                    metadata={"suite": SUITE_ID, "commit": commit}, artifacts=[answer, state],
                                    agent_timeout_sec=10800, verifier_timeout_sec=7200, cpus=4,
                                    memory_mb=8192, storage_mb=20480, collect=[{"command": collect}])
        config["verifier"]["environment"]["network_mode"] = "public"
        c.write_task(scratch / task, {
            "task.toml": c.task_toml(config),
            "instruction.md": row["prompt"] + "\n\nWrite your final answer to /app/answer.txt.\n",
            "environment/Dockerfile": f"FROM {image}\nWORKDIR /app\nRUN git config --global --add safe.directory /app "
                                      f"&& git reset --hard {commit} && git clean -fdq\n",
            "tests/Dockerfile": f"FROM {c.PYTHON_312_IMAGE}\nCOPY . /tests/\n",
            "tests/test.sh": "#!/bin/sh\nset -eu\nexec python3 /tests/grade.py\n",
            "tests/grade.py": GRADER.read_bytes(),
            "tests/spec.json": json.dumps({"prompt": row["prompt"], "rubric": json.loads(row["rubric"]),
                                           "judge": judge}, ensure_ascii=False),
        })


def prepare(dest, ctx):
    pins = (DATA, CONFIG, LICENSE, NOTICE)
    return c.prepare_dataset(dest, suite_id=SUITE_ID,
                             fingerprint=c.fingerprint_of(REVISION, files=[Path(__file__), GRADER, Path(c.__file__)]),
                             fetch_sources=lambda cache: {p.name: c.fetch(p, cache) for p in pins}, build=_build,
                             provenance={"revision": REVISION, "sources": [p.describe() for p in pins]})
