from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Dict, List, Mapping, Tuple

from bench.harbor.adapters import _common as c

GENERATOR_VERSION = "1"
SUITE_ID = "longmemeval-s"
SPLIT_SEED = 20260806
SELECTION_ALGORITHM = "sha256-seed-null-question-id-v1"
EXPECTED_CASE_COUNT = 500
ABSTENTION_ORACLE = "I do not have enough information in the conversation history to answer this question."

PIN = c.Pin(
    name="longmemeval_s_cleaned.json",
    url=(
        "https://huggingface.co/datasets/xiaowu0162/longmemeval-cleaned/resolve/"
        "98d7416c24c778c2fee6e6f3006e7a073259d48f/longmemeval_s_cleaned.json"
    ),
    sha256="d6f21ea9d60a0d56f34a05b609c79c88a451d2ae03597821ea3d5a9678c3a442",
    size=277383467,
)

CATEGORY_SHORT = {
    "knowledge-update": "ku",
    "multi-session": "ms",
    "single-session-assistant": "ssa",
    "single-session-preference": "ssp",
    "single-session-user": "ssu",
    "temporal-reasoning": "tr",
}

SUITE = {
    "name": "LongMemEval-S",
    "description": (
        "LongMemEval-S 500 题跨会话长期记忆评测（复用 evals/memory/pins/longmemeval-s-cleaned-500-pin.json 锁定集，"
        "覆盖信息更新、多会话聚合、时间推理与拒答），离线判分，可与 scripts/eval/cli.py run-chained 联动做跨尝试学习。"
    ),
    "default_tasks": [],
    "max_tasks": 500,
    "max_concurrency": 6,
    "arch": "amd64, arm64 (python:3.12-slim-bookworm multi-arch)",
}


def selection_key(question_id: str) -> str:
    raw = f"{SPLIT_SEED}\0{question_id}".encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def task_id_for(question_id: str, question_type: str) -> str:
    short = CATEGORY_SHORT.get(question_type, "mem")
    digest = hashlib.sha256(question_id.encode("utf-8")).hexdigest()[:8]
    return f"longmemeval-s-{short}-{digest}"


def is_abstention_case(question_id: str) -> bool:
    return question_id.endswith("_abs")


def load_cases(source_path: Path) -> List[Dict[str, object]]:
    raw = json.loads(source_path.read_text(encoding="utf-8"))
    if not isinstance(raw, list) or not raw:
        raise c.SourceIntegrityError("longmemeval-s: expected non-empty JSON list")
    ordered = sorted(
        (item for item in raw if isinstance(item, dict) and item.get("question_id")),
        key=lambda item: (selection_key(str(item["question_id"])), str(item["question_id"])),
    )
    return ordered


def _sanitize_sessions(case: Mapping[str, object]) -> Tuple[Dict[str, object], Dict[str, str]]:
    raw_sessions = case.get("haystack_sessions") or []
    raw_dates = case.get("haystack_dates") or []
    index_rows: List[Dict[str, object]] = []
    session_files: Dict[str, str] = {}
    for idx, session in enumerate(raw_sessions, start=1):  # type: ignore[arg-type]
        date = str(raw_dates[idx - 1]) if idx - 1 < len(raw_dates) else ""  # type: ignore[arg-type]
        turns: List[Dict[str, str]] = []
        if isinstance(session, list):
            for turn in session:
                if not isinstance(turn, dict):
                    continue
                turns.append({
                    "role": str(turn.get("role") or ""),
                    "content": str(turn.get("content") or ""),
                })
        rel = f"sessions/session_{idx:03d}.json"
        payload = {"session_index": idx, "date": date, "turns": turns}
        session_files[rel] = json.dumps(payload, indent=1, ensure_ascii=False) + "\n"
        index_rows.append({"session_index": idx, "date": date, "turns": len(turns), "file": rel})
    index_doc = {
        "question_date": str(case.get("question_date") or ""),
        "session_count": len(index_rows),
        "sessions": index_rows,
    }
    return index_doc, session_files


def _agent_dockerfile() -> str:
    return (
        f"FROM {c.PYTHON_312_IMAGE}\n"
        "WORKDIR /app\n"
        "COPY memory/ /app/memory/\n"
    )


def _verifier_dockerfile() -> str:
    return (
        f"FROM {c.PYTHON_312_IMAGE}\n"
        "COPY test.sh longmem_grader.py spec.json /tests/\n"
        "RUN chmod 0755 /tests/test.sh && chmod 0644 /tests/longmem_grader.py \\\n"
        "    && chmod 0600 /tests/spec.json \\\n"
        "    && mkdir -p /app /logs/verifier && chmod 0755 /logs /logs/verifier\n"
    )


def _test_sh() -> str:
    return (
        "#!/bin/bash\n"
        "set -u\n"
        "mkdir -p /logs/verifier\n"
        "python3 /tests/longmem_grader.py --spec /tests/spec.json --answer /app/answer.txt \\\n"
        "  --reward /logs/verifier/reward.txt --details /logs/verifier/grade.json\n"
        "status=$?\n"
        '[ -s /logs/verifier/reward.txt ] || echo 0 > /logs/verifier/reward.txt\n'
        "exit $status\n"
    )


def _instruction(case: Mapping[str, object], session_count: int) -> str:
    question = str(case.get("question") or "").strip()
    question_date = str(case.get("question_date") or "").strip()
    return (
        "# LongMemEval-S Cross-Session Memory Task\n\n"
        f"Reference date: `{question_date}`\n"
        f"Available prior conversation logs: {session_count} sessions under `/app/memory/sessions/` "
        "(indexed in `/app/memory/index.json`).\n\n"
        "## Question\n\n"
        f"{question}\n\n"
        "## Submission\n\n"
        "Inspect the prior conversation logs under `/app/memory/` to answer the question accurately, "
        "accounting for later updates and temporal references relative to the reference date. "
        "If the conversation logs do not contain enough information to answer, state clearly that "
        "there is not enough information in the conversation history.\n\n"
        "Write only your concise final answer to `/app/answer.txt`.\n"
    )


def task_files(case: Mapping[str, object]) -> Tuple[str, Dict[str, c.FileContent]]:
    question_id = str(case["question_id"])
    question_type = str(case.get("question_type") or "unknown")
    tid = task_id_for(question_id, question_type)
    abstention = is_abstention_case(question_id)
    answer = str(case.get("answer") if case.get("answer") is not None else "").strip()
    oracle = ABSTENTION_ORACLE if abstention else answer
    index_doc, session_files = _sanitize_sessions(case)
    config = c.base_task_config(
        task_id=tid,
        description=f"LongMemEval-S ({question_type})",
        keywords=["longmemeval", "memory", question_type],
        metadata={
            "benchmark": SUITE_ID,
            "question_type": question_type,
            "selection_algorithm": SELECTION_ALGORITHM,
            "split_seed": SPLIT_SEED,
            "source": "xiaowu0162/longmemeval-cleaned@98d7416c24c778c2fee6e6f3006e7a073259d48f",
        },
        artifacts=["/app/answer.txt"],
        agent_timeout_sec=600.0,
        verifier_timeout_sec=120.0,
    )
    spec = {
        "task_id": tid,
        "question_type": question_type,
        "abstention": abstention,
        "answer": answer,
    }
    files: Dict[str, c.FileContent] = {
        "task.toml": c.task_toml(config),
        "instruction.md": _instruction(case, int(index_doc["session_count"])),  # type: ignore[arg-type]
        "environment/Dockerfile": _agent_dockerfile(),
        "environment/memory/index.json": json.dumps(index_doc, indent=1, ensure_ascii=False) + "\n",
        "solution/solve.sh": (
            "#!/bin/bash\n"
            "set -euo pipefail\n"
            "mkdir -p /app\n"
            + c.shell_heredoc_file("/app/answer.txt", oracle)
        ),
        "tests/Dockerfile": _verifier_dockerfile(),
        "tests/test.sh": _test_sh(),
        "tests/longmem_grader.py": c.read_template("graders", "longmem_grader.py"),
        "tests/spec.json": json.dumps(spec, indent=1, sort_keys=True, ensure_ascii=False) + "\n",
    }
    for rel, content in session_files.items():
        files[f"environment/memory/{rel}"] = content
    return tid, files


def fetch_source(cache_dir: Path) -> Dict[str, Path]:
    override = os.environ.get("LONGMEMEVAL_S_PATH", "").strip()
    if override:
        local = Path(override)
        if local.is_file() and c.sha256_file(local) == PIN.sha256:
            return {PIN.name: local}
    return {PIN.name: c.fetch(PIN, cache_dir)}


def build(inputs: Dict[str, Path], out: Path) -> None:
    for case in load_cases(inputs[PIN.name]):
        tid, files = task_files(case)
        c.write_task(out / tid, files)


def fingerprint() -> str:
    return c.fingerprint_of(
        SUITE_ID,
        GENERATOR_VERSION,
        PIN,
        SPLIT_SEED,
        SELECTION_ALGORITHM,
        files=[
            Path(__file__).resolve(),
            c.template_path("_common.py"),
            c.template_path("graders", "longmem_grader.py"),
        ],
    )


def prepare(dest: Path) -> Path:
    return c.prepare_dataset(
        Path(dest),
        suite_id=SUITE_ID,
        fingerprint=fingerprint(),
        fetch_sources=fetch_source,
        build=build,
        provenance={
            "dataset": PIN.describe(),
            "pin_reference": "evals/memory/pins/longmemeval-s-cleaned-500-pin.json",
            "selection_algorithm": SELECTION_ALGORITHM,
            "split_seed": SPLIT_SEED,
        },
    )


def tasks(dataset: Path) -> List[str]:
    return c.task_ids(Path(dataset))
