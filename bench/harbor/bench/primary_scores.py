import json
from functools import lru_cache
from pathlib import Path
from statistics import mean
from sys import float_info

from bench.harbor.suites import FRONTIER_HARNESS_EVAL_1_1


INDEX_TASKS = {"frontiercode-aa-2.0": 132, "terminal-bench-4.1": 66, "swe-atlas-qna-aa": 124}
FRONTIER = "frontier-harness-eval-1.1"
TELEMETRY = ("cost_usd", "total_tokens", "input_tokens", "cache_read_tokens", "cache_write_tokens",
             "reasoning_tokens", "output_tokens", "agent_seconds", "wall_seconds")
REFUSALS = ("refusal_rate", "blocked_rate", "fallback_rate")


def _unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"duplicate key: {key}")
        result[key] = value
    return result


def _number(value, field, maximum=float_info.max):
    if type(value) not in (float, int) or not 0 <= value <= maximum:
        raise ValueError(f"invalid {field}")
    return value


@lru_cache(maxsize=1)
def atlas_criteria():
    path = Path(__file__).resolve().parents[1] / "suites" / "swe_atlas_qna_aa_criteria.json"
    return json.loads(path.read_text(encoding="utf-8"))


def _atlas_grade(task, row):
    tracked_changes = row.get("tracked_files_modified")
    if type(tracked_changes) is not bool:
        raise ValueError("Atlas rubric votes require tracked_files_modified")
    criteria = atlas_criteria()[task]
    votes = row["rubric_votes"]
    if not isinstance(votes, dict) or votes.keys() != criteria.keys():
        raise ValueError("expected votes for every criterion of this task")
    resolved = not tracked_changes
    for key, ballots in votes.items():
        if not isinstance(ballots, list) or len(ballots) != 5 or any(type(v) is not bool for v in ballots):
            raise ValueError(f"{key}: expected five boolean votes")
        if (sum(ballots) >= 3) != (criteria[key] == "positive"):
            resolved = False
    return int(resolved)


def _attempt(suite, task, row):
    if not isinstance(row, dict):
        raise ValueError("expected a graded attempt")
    outcome = row.get("outcome")
    if "rubric_votes" in row and (suite != "swe-atlas-qna-aa" or outcome != "graded" or "score" in row):
        raise ValueError("rubric_votes requires an Atlas graded attempt without an explicit score")
    if outcome == "graded":
        score = _atlas_grade(task, row) if "rubric_votes" in row else _number(row.get("score"), "score", 1)
        if suite in ("terminal-bench-4.1", "swe-atlas-qna-aa") and score not in (0, 1):
            raise ValueError(f"{suite} requires a binary verdict")
        if suite == "frontiercode-aa-2.0" and 0 < score < 0.7:
            raise ValueError("FrontierCode-AA requires zero or a score of at least 0.7")
    elif outcome in ("error", "timeout", "blocked", "reward_hacking"):
        if row.get("score") is not None and _number(row["score"], "score", 1) != 0:
            raise ValueError(f"{outcome} requires a zero score")
        score = 0
    else:
        raise ValueError(f"unknown attempt outcome: {outcome}")
    fallback = row.get("fallback", False)
    if type(fallback) is not bool:
        raise ValueError("fallback must be a boolean")
    result = {"score": score, "refusal_rate": int(outcome == "blocked" or fallback),
              "blocked_rate": int(outcome == "blocked"), "fallback_rate": int(fallback),
              "reward_hacking_rate": int(outcome == "reward_hacking")}
    for field in TELEMETRY:
        value = row.get(field)
        result[field] = _number(value, field) if value is not None else None
    return result


def _average(rows, key):
    values = [r[key] for r in rows if r[key] is not None]
    return mean(values) if values else None


def _suite(suite, expected, record):
    if not isinstance(record, dict) or not isinstance(record.get("tasks"), dict):
        raise ValueError(f"{suite}: expected a tasks object")
    tasks = record["tasks"]
    if len(tasks) > expected or any(not task.strip() for task in tasks):
        raise ValueError(f"{suite}: invalid task set")
    if suite == FRONTIER and not tasks.keys() <= set(FRONTIER_HARNESS_EVAL_1_1):
        raise ValueError(f"{suite}: unknown task")
    if suite == "swe-atlas-qna-aa" and not tasks.keys() <= atlas_criteria().keys():
        raise ValueError(f"{suite}: unknown task")
    complete_tasks = []
    fields = ("score", *REFUSALS, "reward_hacking_rate", *TELEMETRY)
    for task, slots in tasks.items():
        if not isinstance(slots, dict) or not slots.keys() <= {"1", "2", "3"}:
            raise ValueError(f"{suite}/{task}: expected retained attempt slots 1, 2, 3")
        try:
            attempts = [_attempt(suite, task, row) for row in slots.values()]
        except ValueError as exc:
            raise ValueError(f"{suite}/{task}: {exc}") from exc
        if len(attempts) == 3:
            complete_tasks.append({key: _average(attempts, key) for key in fields})
    complete = len(complete_tasks) == expected
    aggregates = {key: _average(complete_tasks, key) if complete else None for key in fields}
    if record.get("integrity_review_complete") is not True:
        aggregates["reward_hacking_rate"] = None
    return {"expected_tasks": expected, "complete_tasks": len(complete_tasks), **aggregates}


def report(document):
    if not isinstance(document, dict) or not isinstance(document.get("variant"), str) or not document["variant"].strip():
        raise ValueError("expected an agent variant")
    suites = document.get("suites")
    expected = {**INDEX_TASKS, FRONTIER: len(FRONTIER_HARNESS_EVAL_1_1)}
    if not isinstance(suites, dict) or not suites.keys() <= expected.keys():
        raise ValueError("expected primary benchmark suite IDs")
    reports = {key: _suite(key, size, suites.get(key, {"tasks": {}})) for key, size in expected.items()}
    components = [reports[key] for key in INDEX_TASKS]
    complete = all(row["score"] is not None for row in components)
    index = 100 * mean(row["score"] for row in components) if complete else None
    metrics = {key: _average(components, key) if complete else None for key in (*REFUSALS, *TELEMETRY)}
    return {"variant": document["variant"], "index_version": "2.1", "local_index": index,
            "index_metrics": metrics, "suites": reports}


def read_report(path):
    with path.open(encoding="utf-8") as stream:
        return report(json.load(stream, object_pairs_hook=_unique_object))
