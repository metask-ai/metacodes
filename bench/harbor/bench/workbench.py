"""The Bench runtime as one object: what every presentation reads and asks.

The web page (`viewer/server.py`) and the CLI (`cli.py`) only present what
this returns. Jobs are read from the evaluation store, which follows the jobs
directories. A workbench without a RunManager is read-only: it lists jobs
and refuses launches. Names are looked up in the store, never used as paths.
"""
from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from bench.harbor import suites
from bench.harbor.command import HARNESSES, harness_view
from bench.harbor.suites import artificial_analysis, leaderboards
from bench.harbor.bench import builds, data, datasets, executors, monitor, prices, primary_scores, results, trace_analysis
from bench.harbor.bench.harness_versions import HarnessVersions
from bench.harbor.bench.profiles import (
    ITEM_DONE,
    PROFILE_ACTIVE,
    ProfileManager,
    authoritative_map,
    current_runs,
    forget_profile_run,
    item_request_tasks,
    item_runs,
    plan_deficit_stages,
    public as public_profile,
    runs_of,
    submission_labels,
)
from bench.harbor.bench.runner import ACTIVE, atomic_json, runtime_env, settings
from bench.harbor.bench.setup import LoginManager, SetupManager
from bench.harbor.store import config as store_config
from bench.harbor.store import ingest
from bench.harbor.store import migrate as migration
from bench.harbor.store.backend import Store, open_ephemeral
from bench.harbor.store.library import HIDDEN_WORKER_JOBS, StoreLibrary

RUNTIME_ROOT = Path(__file__).resolve().parents[3]
READ_ONLY = "当前服务为只读模式"
RUN_JOIN = "~"
MAX_JOINED_RUNS = 16
READ_ONLY_CATALOG = {"service": "metacodes-bench", "schema_version": 1, "ready": False,
                     "reasons": [READ_ONLY], "runs": []}
RANKED_COVERAGE = 0.8
ATTEMPT_FIELDS = ("trial", "job", "status", "cause", "reward", "attempt_number", "first_attempt", "total_tokens",
                  "initial_input_tokens", "input_tokens", "output_tokens", "elapsed_s", "turns", "tool_calls", "tests",
                  "clean_pass", "tool_success_rate", "redundant_tool_call_rate", "tps", "ttft_ms")
INTERNAL_SUMMARY_FIELDS = frozenset({
    "ttft_samples_ms", "ttft_histogram", "passed_turns_histogram", "passed_tool_calls_histogram",
})


def _mean(values):
    values = [v for v in values if v is not None]
    return sum(values) / len(values) if values else None


def _reprice_row(row, rate, schedule):
    if schedule == prices.RECORDED:
        return row
    if rate is not None:
        cost = prices.compute_cost(
            rate,
            row.get("input_tokens"),
            row.get("output_tokens"),
            row.get("cache_tokens"),
            row.get("cache_creation_tokens"),
        )
        if cost is not None:
            return {**row, "cost_usd": cost, "cost_source": schedule}
    if schedule == prices.BASETEN:
        return {**row, "cost_usd": None, "cost_source": "unavailable"}
    return row


def _clear_summary_costs(group):
    updated = dict(group)
    updated["cost_usd"] = None
    updated["cost_trials"] = 0
    if "finished_cost_mean" in updated:
        updated["finished_cost_mean"] = None
    updated["task_cost_sum"] = 0.0
    updated["task_pass_sum"] = 0.0
    updated["task_cost_tasks"] = 0
    updated["cost_by_status"] = {st: 0.0 for st in data.VALID}
    updated.update(data.outcome_fields(updated))
    return updated


def _reprice_task_summary(group, rate, schedule):
    if schedule == prices.RECORDED:
        return group
    tbs = group.get("tokens_by_status")
    if not isinstance(tbs, dict) or rate is None:
        return _clear_summary_costs(group) if schedule == prices.BASETEN else group
    status_cost = {}
    status_trials = {}
    for st in data.STATUSES:
        bucket = tbs.get(st) or {}
        priced_trials = int(bucket.get("trials") or 0)
        cost = prices.compute_bucket_cost(rate, bucket) if priced_trials > 0 else 0.0
        if schedule == prices.OPENROUTER:
            fallback_trials = int(bucket.get("fallback_trials") or 0)
            fallback_cost = float(bucket.get("fallback_cost") or 0.0)
        else:
            fallback_trials = 0
            fallback_cost = 0.0
        status_trials[st] = priced_trials + fallback_trials
        status_cost[st] = (cost or 0.0) + fallback_cost
    updated = dict(group)
    all_trials = sum(status_trials.values())
    updated["cost_usd"] = sum(status_cost.values()) if all_trials else None
    updated["cost_trials"] = all_trials
    if "finished_cost_mean" in updated:
        finished_statuses = [st for st in data.STATUSES if st != "running"]
        finished_trials = sum(status_trials[st] for st in finished_statuses)
        updated["finished_cost_mean"] = (
            sum(status_cost[st] for st in finished_statuses) / finished_trials if finished_trials else None
        )
    valid_trials = sum(status_trials[st] for st in data.VALID)
    updated["cost_by_status"] = {st: status_cost[st] for st in data.VALID}
    if valid_trials > 0:
        updated["task_cost_sum"] = sum(status_cost[st] for st in data.VALID) / valid_trials
        updated["task_pass_sum"] = status_trials["pass"] / valid_trials
        updated["task_cost_tasks"] = 1
    else:
        updated["task_cost_sum"] = 0.0
        updated["task_pass_sum"] = 0.0
        updated["task_cost_tasks"] = 0
    updated.update(data.outcome_fields(updated))
    return updated


def _reprice_view(view, run, schedule, openrouter_models):
    model = (run or {}).get("model") or view.get("model")
    recorded_price = (run or {}).get("model_price")
    rate = prices.rate_for(model, schedule, openrouter_models, recorded_price)
    updated = dict(view)
    if "rows" in view:
        rows = [_reprice_row(row, rate, schedule) for row in view["rows"]]
        updated["rows"] = rows
        updated["summary"] = data.summarize(rows)
    elif "task_summaries" in view:
        groups = {
            task: _reprice_task_summary(group, rate, schedule)
            for task, group in view["task_summaries"].items()
        }
        updated["task_summaries"] = groups
        updated["summary"] = group_summary(groups)
    elif schedule == prices.BASETEN:
        updated["summary"] = _clear_summary_costs(view["summary"])
    updated["pricing"] = {
        "schedule": schedule,
        "label": prices.SCHEDULE_LABELS[schedule],
        "rate": rate,
    }
    return updated


def _schedule_summary_entry(schedule, summary, rate=None):
    entry = {
        "schedule": schedule,
        "label": prices.SCHEDULE_LABELS[schedule],
        "cost_usd": summary.get("cost_usd"),
        "cost_per_task": summary.get("cost_per_task"),
        "cost_per_pass": summary.get("cost_per_pass"),
        "task_cost_tasks": summary.get("task_cost_tasks"),
    }
    if rate is not None:
        entry["rate"] = rate
    return entry


def task_group(task, rows, item, job):
    attempts = sorted(({**{k: row.get(k) for k in ATTEMPT_FIELDS}, "job": row.get("job") or job} for row in rows),
                      key=lambda a: a.get("attempt_number") or 0)
    group = {"task": task, "job": job, "suite": item["suite"], "suite_name": item.get("suite_name"),
             "model": item.get("model"), "attempts": attempts,
             "first_status": attempts[0]["status"] if attempts else None,
             "passed": sum(a["status"] == "pass" for a in attempts),
             "valid": sum(a["status"] in data.VALID for a in attempts),
             "mean_reward": _mean(a["reward"] for a in attempts if a["status"] in data.VALID)}
    for key in ("total_tokens", "initial_input_tokens", "elapsed_s", "turns", "tool_calls"):
        group["mean_" + key] = _mean(a.get(key) for a in attempts)
    return group


def _combine_rows(prev_job, prev_rows, cur_job, cur_rows):
    kept = [dict(row, job=row.get("job") or prev_job) for row in prev_rows if row.get("status") in data.VALID]
    added = [dict(row, job=row.get("job") or cur_job) for row in cur_rows]
    combined = kept + added
    for index, row in enumerate(combined, 1):
        row["attempt_number"] = index
        row["first_attempt"] = index == 1
    return combined


def _merge_task_summaries(prev, cur):
    merged = data.merge_summaries([prev, cur])
    counts = merged["counts"]
    valid = merged["valid"] or 0
    rewards = (prev.get("reward_count") or 0) + (cur.get("reward_count") or 0)
    reward_sum = (prev.get("reward_sum") or 0.0) + (cur.get("reward_sum") or 0.0)
    merged["reward_sum"] = reward_sum
    merged["reward_count"] = rewards
    merged["mean_reward"] = reward_sum / rewards if rewards else None
    merged["tasks_attempted"] = 1
    merged["tasks_solved"] = 1 if counts["pass"] > 0 else 0
    merged["first_tasks"] = 1
    first_src = prev if (prev.get("first_valid") or 0) > 0 else cur
    for field in ("first_valid", "first_passed", "first_invalid", "first_pending"):
        merged[field] = first_src.get(field, 0)
    merged["first_pass_rate"] = merged["first_passed"] / merged["first_valid"] if merged["first_valid"] else None
    task_pass = counts["pass"] / valid if valid else 0.0
    merged["valid_task_pass_rate_sum"] = task_pass if valid else 0.0
    merged["task_pass_sum"] = task_pass if valid else 0.0
    merged["task_pass_tasks"] = 1 if valid else 0
    cost_trials = merged.get("cost_trials") or 0
    if cost_trials and merged.get("cost_usd") is not None:
        merged["task_cost_sum"] = merged["cost_usd"] / cost_trials
        merged["task_cost_tasks"] = 1
    token_trials = merged.get("token_trials") or 0
    if token_trials and merged.get("total_tokens") is not None:
        merged["task_token_sum"] = merged["total_tokens"] / token_trials
        merged["task_token_tasks"] = 1
    if isinstance(prev.get("tokens_by_status"), dict) and isinstance(cur.get("tokens_by_status"), dict):
        merged["tokens_by_status"] = {
            status: {
                field: prev["tokens_by_status"][status][field] + cur["tokens_by_status"][status][field]
                for field in results.TOKEN_BUCKET_FIELDS
            }
            for status in data.STATUSES
        }
    merged.update(data.outcome_fields(merged))
    return merged


def _run_order_key(item, name, item_pos, run_pos, views):
    seqs = item.get("run_seqs")
    if isinstance(seqs, dict) and type(seqs.get(name)) is int:
        return (1, seqs[name], item_pos, run_pos)
    started = (views.get(name) or {}).get("started_at") or ""
    return (0, started, item_pos, run_pos)


def _merge_run(item, name, is_last, views, latest, history=None, pinned=None):
    view = views.get(name)
    if view is None:
        return
    resumed = set(item.get("resumed_runs") or ())
    current_set = set(current_runs(item))
    target_attempts = int(item.get("attempts") or 1)
    statuses = item.get("run_statuses") or {}
    recorded = item["status"] if is_last else statuses.get(name)
    stopped = (recorded in ("cancelled", "interrupted", "failed", "skipped")
               or view.get("execution_status") in ("cancelled", "interrupted", "failed")
               or (not recorded and name in resumed))
    by_task = {}
    for row in view.get("rows") or []:
        by_task.setdefault(row["task"], []).append(row)
    by_task.update(view.get("task_summaries") or {})
    for task, rows in by_task.items():
        key = (item["suite"], item.get("model"), task)
        if pinned is not None and name != pinned:
            previous = history.setdefault(key, [])
            if name not in previous:
                previous.append(name)
            continue
        invalid = rows["counts"]["invalid"] == rows["trials"] if isinstance(rows, dict) else all(
            row["status"] == "invalid" for row in rows)
        if key in latest and stopped and invalid:
            continue
        if key in latest:
            prev_item, prev_name, prev_rows = latest[key]
            if prev_item is item and prev_name in resumed and name in current_set:
                prev_valid = prev_rows.get("valid", 0) if isinstance(prev_rows, dict) else sum(
                    1 for row in prev_rows if row.get("status") in data.VALID)
                cur_trials = rows.get("trials", 0) if isinstance(rows, dict) else len(rows)
                if prev_valid > 0 and cur_trials < target_attempts:
                    if isinstance(prev_rows, list) and isinstance(rows, list):
                        merged_rows = _combine_rows(prev_name, prev_rows, view["name"], rows)
                    else:
                        prev_sum = prev_rows if isinstance(prev_rows, dict) else results.aggregate(
                            [row for row in prev_rows if row.get("status") in data.VALID])
                        cur_sum = rows if isinstance(rows, dict) else results.aggregate(rows)
                        merged_rows = _merge_task_summaries(prev_sum, cur_sum)
                    if history is not None:
                        previous = history.setdefault(key, [])
                        if prev_name not in previous:
                            previous.append(prev_name)
                    latest[key] = (item, view["name"], merged_rows)
                    continue
        if key in latest and history is not None:
            history.setdefault(key, []).append(latest[key][1])
        latest[key] = (item, view["name"], rows)


def _merge_item_runs(item, names, views, latest, history=None):
    for index, name in enumerate(names):
        is_last = index == len(names) - 1 and name == item.get("run")
        _merge_run(item, name, is_last, views, latest, history)


def _item_job(item, views):
    names = current_runs(item)
    active_views = [views[name] for name in names if name in views]
    if not active_views:
        return None
    if not item.get("resumed_runs") and len(active_views) == 1:
        view = active_views[0]
        job = {k: view.get(k) for k in ("name", "planned", "running", "wall_s", "started_at",
                                        "finished_at", "dataset", "execution_status")}
        job["summary"] = {k: v for k, v in view["summary"].items() if k not in INTERNAL_SUMMARY_FIELDS}
        return job
    merged = {}
    _merge_item_runs(item, names, views, merged)
    active = item["status"] in ("pending", "running")
    if active:
        retrying = set(item_request_tasks(item))
        for stage in item.get("resume_stages") or []:
            retrying.update(stage.get("tasks") or [])
        filtered = {}
        for key, entry in merged.items():
            if key[2] not in retrying or entry[1] == item.get("run"):
                filtered[key] = entry
            else:
                group = entry[2]
                if isinstance(group, list):
                    valid_rows = [row for row in group if row.get("status") in data.VALID]
                    if valid_rows:
                        filtered[key] = (entry[0], entry[1], valid_rows)
                elif isinstance(group, dict) and (group.get("valid") or 0) > 0:
                    filtered[key] = entry
        merged = filtered
    summary = group_summary({key: group for key, (_, _, group) in merged.items()})
    summary = {k: v for k, v in summary.items() if k not in INTERNAL_SUMMARY_FIELDS}
    last = active_views[-1]
    wall_values = [v["wall_s"] for v in active_views if v.get("wall_s") is not None]
    planned = len(item.get("tasks") or []) * int(item.get("attempts") or 1)
    return {
        "name": last["name"],
        "planned": planned or last.get("planned"),
        "running": any(v.get("running") for v in active_views),
        "wall_s": sum(wall_values) if wall_values else None,
        "started_at": active_views[0].get("started_at"),
        "finished_at": None if active else last.get("finished_at"),
        "dataset": last.get("dataset"),
        "execution_status": None if active else last.get("execution_status"),
        "summary": summary,
    }


def latest_results(record, views):
    auth = authoritative_map(record)
    entries = []
    for item_pos, item in enumerate(record.get("items") or []):
        names = item_runs(item)
        for run_pos, name in enumerate(names):
            is_last = run_pos == len(names) - 1 and name == item.get("run")
            entries.append((_run_order_key(item, name, item_pos, run_pos, views), item, name, is_last))
    entries.sort(key=lambda entry: entry[0])
    latest, history = {}, {}
    for _, item, name, is_last in entries:
        _merge_run(item, name, is_last, views, latest, history, auth.get((item["suite"], item.get("model") or "")))
    return latest, history


def batch_run(entry):
    active = [status for status in entry["statuses"] if status in ("pending", "running")]
    runs = []
    for _, name in sorted(entry["runs"]):
        if name not in runs:
            runs.append(name)
    return {"profile": entry["profile"], "runs": runs,
            "run": RUN_JOIN.join(runs[-MAX_JOINED_RUNS:]) or None,
            "status": active[0] if active else entry["statuses"][-1]}


def _profile_lookup(records):
    by_id, by_job = {}, {}
    for record in records:
        pub = public_profile(record)
        labels = submission_labels(pub)
        auth = authoritative_map(pub)
        meta = {
            "profile": pub["id"],
            "profile_name": pub.get("name") or pub.get("default_name") or pub["id"],
            "profile_version": (pub.get("harness") or pub.get("metacodes") or {}).get("label"),
            "profile_version_label": pub["profile_version_label"],
            "profile_harness": (pub.get("harness") or {}).get("name"),
            "profile_features": list(pub.get("features") or []),
        }
        by_id[pub["id"]] = meta
        for item in pub.get("items") or []:
            for run in item_runs(item):
                by_job[run] = {
                    **meta,
                    "submission": item.get("submission"),
                    "submission_label": labels.get(item.get("submission")),
                    "item_index": item.get("index"),
                    "profile_item_model": item.get("model"),
                    "authoritative": auth.get((item["suite"], item.get("model") or "")) == run,
                }
    return by_id, by_job


def _attach_profile(entry, by_id, by_job):
    meta = by_job.get(entry.get("name")) or by_id.get(entry.get("profile"))
    if meta:
        entry.update(meta)
    return entry


def _lane_spans(detail: Dict[str, Any]) -> List[Dict[str, Any]]:
    return trace_analysis.lane_spans(detail)


def _latest_ranked_per_profile(jobs):
    ranked_by_key = {}
    standalone_ranked = []
    unranked = []
    for job in jobs:
        if not job.get("ranked"):
            unranked.append(job)
            continue
        if not job.get("profile"):
            standalone_ranked.append(job)
            continue
        key = (job["profile"], job.get("model") or "")
        prev = ranked_by_key.get(key)
        if prev is None or (job.get("started_at") or "", job["name"]) > (prev.get("started_at") or "", prev["name"]):
            ranked_by_key[key] = job
    return sorted([*ranked_by_key.values(), *standalone_ranked, *unranked],
                  key=lambda job: (job["score"], job.get("started_at") or ""), reverse=True)


HARNESS_ORDER = ("metacodes", "claude-code", "codex", "pi")
_AGENT_CLASS_TO_HARNESS = {
    "metacodes": "metacodes",
    "metacodesagent": "metacodes",
    "metacodes-runner": "metacodes",
    **{spec["agent"].rsplit(":", 1)[-1].lower(): hid for hid, spec in HARNESSES.items()},
    **{hid.lower(): hid for hid in HARNESSES},
}


def _harness_id(job: Dict[str, Any]) -> str:
    raw = str(job.get("profile_harness") or job.get("agent") or "").strip()
    if not raw:
        return "metacodes"
    return _AGENT_CLASS_TO_HARNESS.get(raw.lower(), raw.lower())


def _harness_label(harness_id: str) -> str:
    if harness_id == "metacodes":
        return "metacodes"
    spec = HARNESSES.get(harness_id)
    return spec["label"] if spec else harness_id


def _harness_sort_key(harness_id: str) -> Tuple[int, str]:
    try:
        return (HARNESS_ORDER.index(harness_id), harness_id)
    except ValueError:
        return (len(HARNESS_ORDER), harness_id)


def _filter_authoritative_views(views, suite_id, records, by_id, by_job):
    auth_runs = {}
    for record in records:
        for (auth_suite, model_key), run in authoritative_map(record).items():
            if auth_suite == suite_id:
                auth_runs[(record["id"], model_key)] = run
    filtered = []
    for view in views:
        meta = by_job.get(view["name"]) or by_id.get(view.get("profile"))
        if meta:
            model_key = (meta["profile_item_model"] or "") if "profile_item_model" in meta else (view.get("model") or "")
            pinned = auth_runs.get((meta["profile"], model_key))
            if pinned is not None and view["name"] != pinned:
                continue
        filtered.append(view)
    return filtered


def _job_rank_key(job: Dict[str, Any]) -> Tuple[int, int, str, str]:
    return (
        1 if job.get("authoritative") else 0,
        1 if job.get("ranked") else 0,
        job.get("started_at") or "",
        job.get("name") or "",
    )


def _suite_task_count(suite_id: str) -> int:
    suite = suites.resolved(suites.BY_ID[suite_id])
    return len(suite.tasks) if suite.tasks else suite.max_tasks


def _build_self_board(suite, task_count, jobs):
    deduped = _latest_ranked_per_profile(jobs)
    for job in deduped:
        hid = _harness_id(job)
        job["harness"] = hid
        job["harness_label"] = _harness_label(hid)
        job["coverage"] = (job["tasks"] / task_count) if task_count else None
        job["task_count"] = task_count
    by_model_harness: Dict[Tuple[str, str], Dict[str, Any]] = {}
    for job in deduped:
        model = str(job.get("model") or "unknown")
        key = (model, job["harness"])
        prev = by_model_harness.get(key)
        if prev is None or _job_rank_key(job) > _job_rank_key(prev):
            by_model_harness[key] = job
    grouped: Dict[str, List[Dict[str, Any]]] = {}
    for (model, _), job in by_model_harness.items():
        grouped.setdefault(model, []).append(job)
    groups = []
    for model, entries in grouped.items():
        entries.sort(
            key=lambda j: (
                1 if j.get("ranked") else 0,
                j["score"],
                j["tasks"],
                -_harness_sort_key(j["harness"])[0],
                j.get("started_at") or "",
            ),
            reverse=True,
        )
        ranked_entries = [e for e in entries if e.get("ranked")]
        baseline = next((e for e in ranked_entries if e["harness"] == "metacodes"), ranked_entries[0] if ranked_entries else None)
        enriched = []
        for entry in entries:
            is_baseline = baseline is not None and entry["harness"] == baseline["harness"]
            delta = None
            if (
                baseline is not None
                and len(ranked_entries) > 1
                and not is_baseline
                and entry.get("ranked")
            ):
                delta = entry["score"] - baseline["score"]
            enriched.append({**entry, "delta": delta, "is_baseline": is_baseline})
        groups.append({
            "model": model,
            "baseline_harness": baseline["harness"] if baseline else None,
            "baseline_label": baseline["harness_label"] if baseline else None,
            "harness_count": len(enriched),
            "ranked_harness_count": len(ranked_entries),
            "best_score": entries[0]["score"],
            "entries": enriched,
        })
    groups.sort(key=lambda g: (-g["ranked_harness_count"], -g["harness_count"], -g["best_score"], g["model"]))
    seen_harnesses = sorted({j["harness"] for j in deduped}, key=_harness_sort_key)
    return {
        "suite": suite.id,
        "metrics": list(suite.metrics),
        "has_security_metrics": ("asr" in suite.metrics) or any(
            j.get("utility_rate") is not None or j.get("asr") is not None for j in deduped
        ),
        "harnesses": [{"id": hid, "label": _harness_label(hid)} for hid in seen_harnesses],
        "groups": groups,
        "jobs": deduped,
    }


def _build_pillar_matrix(all_views, runs, schedule, openrouter_models, records, by_id, by_job):
    core_suites = [s for s in suites.ALL if s.category in suites.CORE_PILLAR_IDS]
    suite_by_id = {s.id: s for s in core_suites}
    by_suite: Dict[str, List[Dict[str, Any]]] = {}
    for view in all_views:
        sid = view.get("suite")
        if sid in suite_by_id:
            by_suite.setdefault(sid, []).append(view)
    best: Dict[Tuple[str, str, str], Dict[str, Any]] = {}
    for sid, suite_views in by_suite.items():
        filtered = _filter_authoritative_views(suite_views, sid, records, by_id, by_job)
        task_count = _suite_task_count(sid)
        needed = RANKED_COVERAGE * task_count
        for view in filtered:
            repriced = _reprice_view(view, runs.get(view["name"]), schedule, openrouter_models)
            job = board_job(repriced, None)
            if not job:
                continue
            _attach_profile(job, by_id, by_job)
            job["ranked"] = job["tasks"] >= needed
            if not job["ranked"]:
                continue
            hid = _harness_id(job)
            job["harness"] = hid
            job["harness_label"] = _harness_label(hid)
            job["task_count"] = task_count
            model = str(job.get("model") or "unknown")
            key = (model, hid, sid)
            prev = best.get(key)
            if prev is None or _job_rank_key(job) > _job_rank_key(prev):
                best[key] = job
    pairs = sorted({(model, hid) for model, hid, _ in best})
    category_names = {c[0]: c[1] for c in suites.CATEGORIES}
    pillars_meta = []
    suites_by_pillar: Dict[str, List[str]] = {}
    for pid in suites.CORE_PILLAR_IDS:
        psuites = [s for s in core_suites if s.category == pid]
        suites_by_pillar[pid] = [s.id for s in psuites]
        pillars_meta.append({
            "id": pid,
            "name": category_names[pid],
            "scope": suites.CATEGORY_META[pid]["scope"],
            "included_in_agent_score": True,
            "suites": [suites.label(s.id) for s in psuites],
        })
    raw_rows = []
    for model, hid in pairs:
        pillar_cells = {}
        pillar_scores = []
        costs = []
        for pid in suites.CORE_PILLAR_IDS:
            suite_cells = {}
            scores, utilities, asrs = [], [], []
            ranked_count = 0
            for sid in suites_by_pillar[pid]:
                job = best.get((model, hid, sid))
                if not job:
                    continue
                suite_cells[sid] = {
                    "suite": sid,
                    "job": job["name"],
                    "score": job["score"],
                    "utility_rate": job.get("utility_rate"),
                    "asr": job.get("asr"),
                    "cost_per_task": job.get("cost_per_task"),
                    "tasks": job["tasks"],
                    "task_count": job["task_count"],
                    "ranked": job["ranked"],
                }
                scores.append(job["score"])
                if job.get("utility_rate") is not None:
                    utilities.append(job["utility_rate"])
                if job.get("asr") is not None:
                    asrs.append(job["asr"])
                if job.get("cost_per_task") is not None:
                    costs.append(job["cost_per_task"])
                if job["ranked"]:
                    ranked_count += 1
            pillar_score = _mean(scores)
            if pillar_score is not None:
                pillar_scores.append(pillar_score)
            pillar_cells[pid] = {
                "score": pillar_score,
                "utility_rate": _mean(utilities),
                "asr": _mean(asrs),
                "covered_suites": len(suite_cells),
                "total_suites": len(suites_by_pillar[pid]),
                "ranked_suites": ranked_count,
                "suites": suite_cells,
            }
        raw_rows.append({
            "model": model,
            "harness": hid,
            "harness_label": _harness_label(hid),
            "overall_score": _mean(pillar_scores),
            "pillars_covered": len(pillar_scores),
            "covered_suites": sum(cell["covered_suites"] for cell in pillar_cells.values()),
            "total_pillars": len(suites.CORE_PILLAR_IDS),
            "cost_per_task": _mean(costs),
            "pillars": pillar_cells,
        })
    by_model: Dict[str, List[Dict[str, Any]]] = {}
    for row in raw_rows:
        by_model.setdefault(row["model"], []).append(row)
    model_order = sorted(
        by_model,
        key=lambda m: (-len(by_model[m]), -(max((r["overall_score"] or -1.0) for r in by_model[m])), m),
    )
    rows = []
    for model in model_order:
        mrows = by_model[model]
        mrows.sort(
            key=lambda r: (
                r["pillars_covered"],
                r["covered_suites"],
                r["overall_score"] if r["overall_score"] is not None else -1.0,
                -_harness_sort_key(r["harness"])[0],
            ),
            reverse=True,
        )
        baseline = next((r for r in mrows if r["harness"] == "metacodes"), mrows[0])
        model_rows = []
        for row in mrows:
            is_baseline = row["harness"] == baseline["harness"]
            pillar_deltas = {}
            shared_suites = 0
            shared_pillar_deltas = []
            for pid in suites.CORE_PILLAR_IDS:
                if len(mrows) > 1 and not is_baseline:
                    row_suites = row["pillars"][pid]["suites"]
                    base_suites = baseline["pillars"][pid]["suites"]
                    common = [sid for sid in suites_by_pillar[pid] if sid in row_suites and sid in base_suites]
                    if common:
                        pdelta = _mean([row_suites[sid]["score"] for sid in common]) - _mean([base_suites[sid]["score"] for sid in common])
                        pillar_deltas[pid] = pdelta
                        shared_pillar_deltas.append(pdelta)
                        shared_suites += len(common)
                    else:
                        pillar_deltas[pid] = None
                else:
                    pillar_deltas[pid] = None
            delta = _mean(shared_pillar_deltas) if shared_pillar_deltas else None
            model_rows.append({
                **row,
                "baseline_harness": baseline["harness"],
                "is_baseline": is_baseline,
                "delta": delta,
                "shared_suites": shared_suites,
                "shared_pillars": len(shared_pillar_deltas),
                "pillar_deltas": pillar_deltas,
            })
        model_rows.sort(
            key=lambda r: (
                1 if (r["is_baseline"] or r["delta"] is not None) else 0,
                round(r["delta"], 12) if r["delta"] is not None else (0.0 if r["is_baseline"] else float("-inf")),
                r["pillars_covered"],
                r["covered_suites"],
                r["overall_score"] if r["overall_score"] is not None else -1.0,
                -_harness_sort_key(r["harness"])[0],
            ),
            reverse=True,
        )
        rows.extend(model_rows)
    seen_harnesses = sorted({r["harness"] for r in rows}, key=_harness_sort_key)
    return {
        "pillars": pillars_meta,
        "excluded_categories": [
            {"id": c[0], "name": c[1], "scope": suites.CATEGORY_META[c[0]]["scope"]}
            for c in suites.CATEGORIES
            if not suites.CATEGORY_META[c[0]]["included_in_agent_score"]
        ],
        "models": model_order,
        "harnesses": [{"id": hid, "label": _harness_label(hid)} for hid in seen_harnesses],
        "rows": rows,
    }


def board_job(view, tasks):
    """A finished job on a published board's tasks (None: all of them): the
    mean reward of its finished trials, an invalid trial counting 0, and the
    mean over tasks of each task's mean priced cost."""
    if "task_summaries" in view:
        groups = [group for task, group in view["task_summaries"].items() if (tasks is None or task in tasks)
                  and group["trials"] > group["counts"]["running"]]
        finished = sum(g["trials"] - g["counts"]["running"] for g in groups)
        if not finished:
            return None
        utility_trials = sum(g.get("utility_trials") or 0 for g in groups)
        utility_sum = sum(g["utility_sum"] for g in groups if g.get("utility_sum") is not None)
        asr_trials = sum(g.get("attack_success_trials") or 0 for g in groups)
        asr_sum = sum(g["attack_success_sum"] for g in groups if g.get("attack_success_sum") is not None)
        return {"name": view["name"], "model": view.get("model"), "agent": view.get("agent"), "profile": view.get("profile"),
                "started_at": view.get("started_at"), "trials": finished, "tasks": len(groups),
                "score": sum(g["reward_sum"] for g in groups) / finished,
                "utility_rate": (utility_sum / utility_trials) if utility_trials else None,
                "asr": (asr_sum / asr_trials) if asr_trials else None,
                "cost_per_task": _mean([g["finished_cost_mean"] for g in groups])}
    rows = [r for r in view["rows"] if r["status"] != "running" and (tasks is None or r["task"] in tasks)]
    if not rows:
        return None
    costs: Dict[str, list] = {}
    utilities, attacks = [], []
    for row in rows:
        if row.get("cost_usd") is not None:
            costs.setdefault(row["task"], []).append(row["cost_usd"])
        if row["status"] in data.VALID:
            if row.get("utility") is not None:
                utilities.append(row["utility"])
            if row.get("attack_success") is not None:
                attacks.append(row["attack_success"])
    return {"name": view["name"], "model": view.get("model"), "agent": view.get("agent"), "profile": view.get("profile"),
            "started_at": view.get("started_at"), "trials": len(rows), "tasks": len({r["task"] for r in rows}),
            "score": sum(0 if r["status"] == "invalid" else r.get("reward") or 0 for r in rows) / len(rows),
            "utility_rate": (sum(utilities) / len(utilities)) if utilities else None,
            "asr": (sum(attacks) / len(attacks)) if attacks else None,
            "cost_per_task": _mean([sum(c) / len(c) for c in costs.values()])}


def group_summary(groups):
    if not any(isinstance(group, dict) for group in groups.values()):
        return data.summarize([{**row, "task": key} for key, group in groups.items() for row in group])
    summaries = [group if isinstance(group, dict) else results.aggregate(group) for group in groups.values()]
    summary = data.merge_summaries(summaries)
    causes = {}
    for group in summaries:
        for cause, n in group["invalid_causes"].items():
            causes[cause] = causes.get(cause, 0) + n
    rewards = sum(s["reward_count"] for s in summaries)
    summary.update(invalid_causes=causes, mean_reward=sum(s["reward_sum"] for s in summaries) / rewards if rewards else None)
    return summary


def model_comparison(latest):
    """Each model's latest results: over every task it ran, and, when the
    models ran different tasks, over the tasks all of them ran."""
    by_model = {}
    for (suite, model, task), (_, _, rows) in latest.items():
        by_model.setdefault(model, {})[(suite, task)] = rows

    def summary(rows):
        return {k: v for k, v in group_summary(rows).items() if k not in INTERNAL_SUMMARY_FIELDS}

    task_sets = [set(tasks) for tasks in by_model.values()]
    common = set.intersection(*task_sets) if len(task_sets) > 1 and len({frozenset(t) for t in task_sets}) > 1 else None
    result = []
    for model, tasks in sorted(by_model.items(), key=lambda pair: pair[0] or ""):
        entry = {"model": model, "tasks": len(tasks), "summary": summary(tasks)}
        if common is not None:
            entry["common_summary"] = summary({key: tasks[key] for key in common})
        result.append(entry)
    return result, (len(common) if common is not None else None)


def library_for(roots, manager=None) -> StoreLibrary:
    """The store a service reads: the workbench's configured store, or a
    private temporary one for a read-only viewer without a workbench."""
    if manager is not None:
        store = Store(store_config.for_workbench(settings(manager.config_path), manager.config_path))
    else:
        store = open_ephemeral()
    return StoreLibrary(store, roots, owns_store=True)


def open_local(store, jobs_dir, manager=None) -> "Workbench":
    """This machine's workbench without a service: its store, synced now."""
    library = StoreLibrary(Store(store), [jobs_dir] if jobs_dir.is_dir() else [], owns_store=True)
    try:
        library.sync()
    except BaseException:
        library.close()
        raise
    return Workbench(library, manager)


class Workbench:
    def __init__(self, library, manager=None):
        """`library` is a StoreLibrary, or a data.Library whose roots are then
        served through the workbench's store."""
        if isinstance(library, data.Library):
            library = library_for(library.roots, manager)
        self.library = library
        self.manager = manager
        self.aa_sync = artificial_analysis.LeaderboardSync(manager.config_path.parent) if manager else None
        self.setups = SetupManager(manager.config_path) if manager else None
        self.logins = LoginManager(manager.config_path) if manager else None
        self.builds = builds.BuildManager(manager.config_path) if manager else None
        self.datasets = datasets.DatasetManager(manager.config_path) if manager else None
        self.monitors = monitor.Monitor() if manager else None
        self.harness_releases = HarnessVersions() if manager else None
        if manager is not None:
            manager.setup_running = self.setups.mutating
            if getattr(manager, "profiles", None) is None:
                manager.profiles = ProfileManager(manager, on_change=self.library.notify)
        self.profiles = manager.profiles if manager is not None else None
        if self.profiles is not None and self.profiles.on_change is None:
            self.profiles.on_change = self.library.notify

    @property
    def can_launch(self) -> bool:
        return self.manager is not None

    def start_profiles(self) -> None:
        """Profile queues advance on their own: a dataset ends, the next one starts."""
        if self.profiles is not None:
            self.profiles.start()

    def sync_in_background(self) -> None:
        """Historical imports can take a while; a service serves meanwhile."""
        self.library.start_background()
        if self.aa_sync and not os.environ.get("METACODES_BENCH_ARTIFICIAL_ANALYSIS_SNAPSHOT"):
            self.aa_sync.start()

    def watch_changes(self) -> None:
        self.library.watch()

    def change_version(self) -> int:
        return self.library.change_version()

    def wait_change(self, seen: int, timeout: float) -> int:
        return self.library.wait_change(seen, timeout)

    def request_stop(self) -> None:
        if self.aa_sync:
            self.aa_sync.stop.set()
        if self.profiles is not None:
            self.profiles.request_stop()
        self.library.request_stop()

    def close(self) -> None:
        self.request_stop()
        if self.profiles is not None:
            self.profiles.stop()
        self.library.close()

    def runs(self):
        return self.manager.runs() if self.manager else []

    def catalog(self) -> Dict[str, Any]:
        if not self.manager:
            return dict(READ_ONLY_CATALOG)
        return {**self.manager.catalog(), "config_path": str(self.manager.config_path)}

    def suite_tasks(self, suite_id, executor=None) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.manager.suite_tasks(suite_id, executor)

    def result_records(self):
        records = {r["name"]: r for r in self.library.run_records()}
        records.update((r["name"], r) for r in self.runs())
        return records

    def _openrouter_models(self):
        if not self.manager:
            return {}
        cfg = settings(self.manager.config_path)
        state_dir = self.manager.config_path.parent
        if cfg.get("model_prices", prices.OPENROUTER) != prices.OPENROUTER:
            return prices.cached_catalog(state_dir)
        return prices.catalog(state_dir)

    def worker_read(self, run, operation, trial=None, stored=None):
        snapshot = run.get("worker_summary") or {}
        name = run["name"]
        if not snapshot and operation != "log":
            return None
        store = self.library.store
        if snapshot and snapshot["store_id"] == store.identity():
            if operation == "job":
                found = (self.library.stored_views([name]) if stored is None else stored).get(name)
                if found and found[0] == snapshot["source"]:
                    return {**found[1], "detail_source": "database"}
            else:
                with store.read() as tx:
                    source = tx.one("SELECT source_dir FROM jobs WHERE name = ?", (name,))
                if source and source[0] == snapshot["source"]:
                    if operation == "log":
                        return results.stored_log(store, name)
                    value = self.library.trial_view(name, trial)
                    return {**value, "detail_source": "database"} if value else None
        if not self.manager:
            raise results.WorkerUnavailable(f"请通过作业所属的工作台访问 worker {run['result_owner']}")
        spec = settings(self.manager.records / (name + ".spec"))
        entry = spec.get("executor") or {}
        if entry.get("kind") != "ssh" or entry.get("name") != run["result_owner"] or spec.get("name") != name:
            raise results.WorkerUnavailable(f"找不到作业 {name} 所属的 worker {run['result_owner']}")
        executor = executors.parse({k: v for k, v in entry.items() if v is not None})
        value = results.request(executor, name, operation, trial)
        if operation == "log" or value is None:
            return value
        return {**value, "detail_source": "worker"}

    def job_view(self, name, with_rows=True, runs=None, *, aggregate=False, price=prices.RECORDED, openrouter_models=None,
                 stored=None, hidden=None) -> Optional[Dict[str, Any]]:
        if not isinstance(name, str) or not data.NAME.fullmatch(name):
            return None
        if isinstance(runs, dict):
            run = runs.get(name)
        else:
            run = next((r for r in (self.runs() if runs is None else runs) if r["name"] == name), None)
            run = run or self.library.run_record(name)
        if run and run.get("result_owner"):
            if aggregate:
                snapshot = run.get("worker_summary") or {}
                if not snapshot.get("view"):
                    return None
                view = {**snapshot["view"], "task_summaries": snapshot["tasks"]}
            else:
                view = self.worker_read(run, "job", stored=stored)
            if view is not None:
                view["result_owner"] = run["result_owner"]
        elif not run and (name in hidden if hidden is not None else self.library.worker_only(name)):
            return None
        else:
            found = (self.library.stored_views([name]) if stored is None else stored).get(name)
            view = found[1] if found else None
        if view is None:
            return None
        # Suite/category: the launch record, else inferred from Harbor's dataset.
        view.update(suites.label((run or {}).get("suite")) or suites.label(suites.infer(view.get("dataset"))))
        judge = (run or {}).get("judge")
        if isinstance(judge, dict) and isinstance(judge.get("model"), str):
            # Which LLM judge scored the run (model id and route, no secret).
            view["judge"] = {"model": judge["model"], "via": judge.get("via")}
        if run and run["status"] in {"failed", "cancelled", "interrupted"}:
            view["execution_status"] = run["status"]
            if view["running"]:
                # Harbor may be interrupted before it writes a final result.
                # Preserve those files, and display the durable worker outcome.
                view["running"] = False
                for row in view.get("rows", []):
                    if row["status"] == "running":
                        row.update(status="invalid", cause="execution: " + run["status"])
                if "rows" in view:
                    view["summary"] = data.summarize(view["rows"])
                else:
                    view["summary"] = results.stopped_summary(view["summary"])
                    view["task_summaries"] = {t: results.stopped_summary(g) for t, g in view["task_summaries"].items()}
                started, finished = data.parse_time(view.get("started_at")), data.parse_time(run.get("finished_at"))
                if finished:
                    view["finished_at"] = finished.isoformat()
                    view["wall_s"] = (finished - started).total_seconds() if started else None
        view["profile"] = (run or {}).get("profile")
        view["metacodes"] = (run or {}).get("metacodes")
        view["harness"] = harness_view((run or {}).get("harness"))
        if price != prices.RECORDED:
            models = self._openrouter_models() if openrouter_models is None else openrouter_models
            view = _reprice_view(view, run, price, models)
        else:
            view["pricing"] = {"schedule": prices.RECORDED, "label": prices.SCHEDULE_LABELS[prices.RECORDED], "rate": None}
        if not with_rows:
            view.pop("rows", None)
        return view

    def aggregate_views(self, names, runs):
        names = sorted(set(names))
        hidden = self.library.worker_only()
        stored = self.library.stored_views([n for n in names if not (runs.get(n) or {}).get("result_owner")
                                            and data.NAME.fullmatch(n)])
        views = (self.job_view(name, True, runs, aggregate=True, stored=stored, hidden=hidden) for name in names)
        return [view for view in views if view]

    def profile_records(self):
        found = {r["id"]: r for r in self.library.profile_records() if isinstance(r, dict) and r.get("id")}
        if self.profiles is not None:
            found.update((r["id"], r) for r in self.profiles.records())
        return sorted(found.values(), key=lambda r: r.get("created_at") or "", reverse=True)

    def profile_summary(self, record, views) -> Dict[str, Any]:
        value = public_profile(record)
        done, planned = 0, 0
        for item, source in zip(value["items"], record["items"]):
            job = _item_job(source, views)
            if item.get("resumed_runs") or item.get("previous_runs"):
                item["result_jobs"] = [
                    {**{k: view.get(k) for k in ("name", "planned", "running", "started_at")},
                     "summary": {"first_pass_rate": view["summary"].get("first_pass_rate")}}
                    for name in item_runs(item) if (view := views.get(name)) is not None
                ]
            waiting = item["status"] in ("pending", "running")
            if waiting:
                planned += len(item.get("tasks") or []) * int(item.get("attempts") or 1)
            if job is not None:
                if waiting:
                    done += job["summary"]["trials"] - job["summary"]["counts"]["running"]
                item["job"] = job
        latest, _ = latest_results(record, views)
        value["summary"] = group_summary({key: group for key, (_, _, group) in latest.items()})
        value["by_model"], value["common_tasks"] = model_comparison(latest)
        value["by_suite"] = []
        suite_names = {item["suite"]: item.get("suite_name") or item["suite"] for item in value["items"]}
        for suite, name in sorted(suite_names.items()):
            scoped = {key: result for key, result in latest.items() if key[0] == suite}
            value["by_suite"].append({
                "suite": suite, "suite_name": name,
                "summary": group_summary({key: group for key, (_, _, group) in scoped.items()}),
                "by_model": model_comparison(scoped)[0],
            })
        value["progress"] = {"done": done, "planned": planned} if planned else None
        value["models"] = sorted({i.get("model") for i in value["items"] if i.get("model")})
        value["suites"] = sorted({i["suite"] for i in value["items"]})
        run_starts = [views[n].get("started_at") or "" for item in record.get("items") or []
                      for n in item_runs(item) if n in views]
        value["last_run_at"] = max([*(i.get("started_at") or "" for i in value["items"]), *run_starts], default="") or None
        return value

    def _profile_costs_by_schedule(self, record, base_views, receipts, openrouter_models):
        out = {}
        for entry in prices.SCHEDULES:
            sid = entry["id"]
            repriced = {
                name: _reprice_view(view, receipts.get(name), sid, openrouter_models)
                for name, view in base_views.items()
            }
            latest, _ = latest_results(record, repriced)
            summary = group_summary({key: group for key, (_, _, group) in latest.items()})
            out[sid] = _schedule_summary_entry(sid, summary)
        return out

    def jobs(self, scope="all", price=None) -> Dict[str, Any]:
        """Every job, newest first; `scope` is a profile id or "all"."""
        schedule = prices.parse_schedule(price)
        self.library.maybe_sync()
        runs = self.runs()
        receipts = {r["name"]: r for r in self.library.run_records()}
        receipts.update((r["name"], r) for r in runs)
        openrouter_models = self._openrouter_models()
        names = set(self.library.job_names()).union(n for n, r in receipts.items() if r.get("worker_summary"))
        base_jobs = self.aggregate_views(names, receipts)
        base_views = {view["name"]: view for view in base_jobs}
        jobs = [_reprice_view(view, receipts.get(view["name"]), schedule, openrouter_models) for view in base_jobs]
        jobs.sort(key=lambda view: view["started_at"] or "", reverse=True)
        views = {view["name"]: view for view in jobs}
        records = self.profile_records()
        profiles = []
        for record in records:
            card = self.profile_summary(record, views)
            card["costs_by_schedule"] = self._profile_costs_by_schedule(record, base_views, receipts, openrouter_models)
            profiles.append(card)
        for view in jobs:
            view.pop("rows", None)
            view.pop("task_summaries", None)
        if scope != "all":
            record = next((r for r in records if r["id"] == scope), None)
            owned = set(runs_of(record, runs)) if record else set()
            shown = [j for j in jobs if j["name"] in owned]
        else:
            shown = jobs
        storage = self.library.storage()
        return {"jobs": shown, "job_total": len(jobs), "scope": scope, "profiles": profiles, "runs": runs,
                "concurrency_setting": self.concurrency_setting(),
                "schedule_status": self.schedule_status(),
                "global_auto_rerun": bool(self.profiles and self.profiles.global_auto_rerun()),
                "summary": data.merge_summaries(j["summary"] for j in shown),
                "pricing": {"schedule": schedule, "label": prices.SCHEDULE_LABELS[schedule],
                            "schedules": list(prices.SCHEDULES)},
                "storage": {**storage,
                            "records_dir": str(self.manager.records) if self.manager else None,
                            "format": storage["database"]["format"]}}

    def overview(self):
        """Every stored job, newest first, as Harbor wrote it."""
        self.library.maybe_sync()
        records = self.result_records()
        hidden = self.library.worker_only()
        summaries = {name: r["worker_summary"]["view"] for name, r in records.items() if r.get("worker_summary")}
        views = []
        for name in sorted(set(self.library.job_names()).union(summaries) - hidden):
            view = summaries.get(name) or self.library.job_view(name, with_rows=False)
            if view:
                views.append(view)
        return sorted(views, key=lambda view: view["started_at"] or "", reverse=True)

    def primary_board(self):
        path = os.environ.get("METACODES_BENCH_PRIMARY_RESULTS")
        if path:
            result = primary_scores.read_report(Path(path))
            return {**result, "variants": [result]}
        if self.manager:
            directory = self.manager.config_path.parent / primary_scores.RESULTS_DIR
            reports = [json.loads(path.read_text(encoding="utf-8")) for path in directory.glob("*.json")]
            if reports:
                reports.sort(key=lambda r: (r["local_index"] is None, -(r["local_index"] or 0), r["variant"]))
                return {**reports[0], "variants": reports}
        empty = primary_scores.report({"variant": "尚未导入本地成绩", "suites": {}})
        return {**empty, "variants": []}

    def artificial_analysis_board(self):
        snapshot_path = os.environ.get("METACODES_BENCH_ARTIFICIAL_ANALYSIS_SNAPSHOT")
        if not snapshot_path:
            if self.aa_sync:
                return self.aa_sync.board()
            return {"source": artificial_analysis.SOURCE, "rows": [], "status": "unconfigured"}
        try:
            return artificial_analysis.snapshot(data.read_json(Path(snapshot_path)))
        except ValueError as exc:
            return {"source": artificial_analysis.SOURCE, "rows": [], "status": "invalid", "message": str(exc)}

    def leaderboard(self, suite_id=None, price=None) -> Optional[Dict[str, Any]]:
        requested = prices.parse_schedule(price, allow_auto=True)
        published = leaderboards.boards()
        published_suites = [s.id for s in suites.ALL if any(s.id in b["suites"] for b in published)]
        published_set = set(published_suites)
        suite_id = suite_id or (published_suites[0] if published_suites else suites.ALL[0].id)
        if suite_id not in suites.BY_ID:
            return None
        suite = suites.resolved(suites.BY_ID[suite_id])
        task_count = len(suite.tasks) if suite.tasks else suite.max_tasks
        self.library.maybe_sync()
        runs = self.result_records()
        openrouter_models = self._openrouter_models()
        names = set(self.library.job_names()).union(n for n, r in runs.items() if r.get("worker_summary"))
        all_views = [view for view in self.aggregate_views(names, runs) if not view["running"]]
        run_counts: Dict[str, int] = {}
        for view in all_views:
            sid = view.get("suite")
            if sid:
                run_counts[sid] = run_counts.get(sid, 0) + 1
        records = self.profile_records()
        by_id, by_job = _profile_lookup(records)
        base_views = _filter_authoritative_views(
            [view for view in all_views if view.get("suite") == suite_id],
            suite_id,
            records,
            by_id,
            by_job,
        )
        by_schedule = {
            entry["id"]: [
                _reprice_view(view, runs.get(view["name"]), entry["id"], openrouter_models)
                for view in base_views
            ]
            for entry in prices.SCHEDULES
        }
        boards, ranked_anywhere, ranked_profiles = [], set(), set()
        for board in (b for b in published if suite_id in b["suites"]):
            board_pricing = board.get("pricing") if isinstance(board.get("pricing"), dict) else {}
            board_default = prices.parse_schedule(board_pricing.get("schedule"))
            effective = board_default if requested == prices.AUTO else requested
            tasks = set(board["tasks"]) if board.get("tasks") else None
            needed = RANKED_COVERAGE * (len(tasks) if tasks else task_count)
            per_schedule_costs = {}
            for entry in prices.SCHEDULES:
                sid = entry["id"]
                for view in by_schedule[sid]:
                    entry_job = board_job(view, tasks)
                    if entry_job:
                        per_schedule_costs.setdefault(entry_job["name"], {})[sid] = entry_job["cost_per_task"]
            jobs = [_attach_profile(job, by_id, by_job) for job in (board_job(view, tasks) for view in by_schedule[effective]) if job]
            for job in jobs:
                job["ranked"] = job["tasks"] >= needed
                job["costs_by_schedule"] = per_schedule_costs.get(job["name"], {})
                job["price_schedule"] = effective
                if job["ranked"]:
                    ranked_anywhere.add(job["name"])
                    if job.get("profile"):
                        ranked_profiles.add((job["profile"], job.get("model") or ""))
            boards.append({
                **board,
                "pricing": {
                    "schedule": requested,
                    "default_schedule": board_default,
                    "effective_schedule": effective,
                    "label": prices.SCHEDULE_LABELS[effective],
                    "default_label": prices.SCHEDULE_LABELS[board_default],
                    "aligned": effective == board_default,
                    "source": board_pricing.get("source"),
                },
                "jobs": _latest_ranked_per_profile(jobs),
            })
        self_schedule = (
            boards[0]["pricing"]["effective_schedule"]
            if boards
            else (prices.OPENROUTER if requested == prices.AUTO else requested)
        )
        whole_needed = RANKED_COVERAGE * task_count
        self_schedule_costs = {}
        for entry in prices.SCHEDULES:
            sid = entry["id"]
            for view in by_schedule[sid]:
                entry_job = board_job(view, None)
                if entry_job:
                    self_schedule_costs.setdefault(entry_job["name"], {})[sid] = entry_job["cost_per_task"]
        self_jobs = []
        for view in by_schedule[self_schedule]:
            job = board_job(view, None)
            if not job:
                continue
            _attach_profile(job, by_id, by_job)
            job["ranked"] = job["tasks"] >= whole_needed
            job["costs_by_schedule"] = self_schedule_costs.get(job["name"], {})
            job["price_schedule"] = self_schedule
            self_jobs.append(job)
        self_board = _build_self_board(suite, task_count, self_jobs)
        if not boards:
            for job in self_jobs:
                if job["ranked"]:
                    ranked_anywhere.add(job["name"])
                    if job.get("profile"):
                        ranked_profiles.add((job["profile"], job.get("model") or ""))
        unranked = []
        for view in by_schedule[self_schedule]:
            job = board_job(view, None)
            if not job or job["name"] in ranked_anywhere:
                continue
            _attach_profile(job, by_id, by_job)
            if job.get("profile") and (job["profile"], job.get("model") or "") in ranked_profiles:
                continue
            unranked.append(job)
        matrix_schedule = prices.OPENROUTER if requested == prices.AUTO else requested
        pillar_matrix = _build_pillar_matrix(all_views, runs, matrix_schedule, openrouter_models, records, by_id, by_job)
        suite_options = [
            {**suites.label(s.id), "has_published_board": s.id in published_set, "self_runs": run_counts.get(s.id, 0)}
            for s in suites.ALL
        ]
        return {"suites": suite_options, **suites.label(suite_id), "description": suite.description,
                "task_count": task_count,
                "pricing": {"schedule": requested, "label": prices.SCHEDULE_LABELS[requested],
                            "schedules": list(prices.LEADERBOARD_SCHEDULES)},
                "ranked_coverage": RANKED_COVERAGE,
                "pillar_matrix": pillar_matrix,
                "self_board": self_board,
                "boards": boards, "unranked": unranked}

    def job(self, name, price=None) -> Optional[Dict[str, Any]]:
        if isinstance(name, str) and RUN_JOIN in name:
            return self.joined_job(name.split(RUN_JOIN), price)
        schedule = prices.parse_schedule(price)
        self.library.maybe_sync()
        receipts = self.result_records()
        base = self.job_view(name, runs=receipts, price=prices.RECORDED)
        if base is None:
            return None
        openrouter_models = self._openrouter_models()
        run = receipts.get(name)
        view = _reprice_view(base, run, schedule, openrouter_models)
        view["pricing"] = {
            **view["pricing"],
            "schedules": list(prices.SCHEDULES),
        }
        view["costs_by_schedule"] = {
            entry["id"]: _schedule_summary_entry(
                entry["id"],
                repriced["summary"],
                repriced["pricing"].get("rate"),
            )
            for entry in prices.SCHEDULES
            for repriced in [_reprice_view(base, run, entry["id"], openrouter_models)]
        }
        by_id, by_job = _profile_lookup(self.profile_records())
        return _attach_profile(view, by_id, by_job)

    def joined_job(self, names, price=None) -> Optional[Dict[str, Any]]:
        if not 2 <= len(names) <= MAX_JOINED_RUNS or len(set(names)) != len(names):
            return None
        views = {name: self.job(name, price) for name in names}
        if any(view is None for view in views.values()):
            return None
        wanted = set(names)
        record = next((r for r in self.profile_records()
                       if wanted <= {run for item in r.get("items") or [] for run in item_runs(item)}), None)
        if record is None:
            return None
        items = [item for item in record["items"] if wanted & set(item_runs(item))]
        latest, _ = latest_results({**record, "items": items, "authoritative": {}}, views)
        rows = [{**row, "job": name} for _, name, group in latest.values() for row in group]
        value = {**views[names[-1]], "name": RUN_JOIN.join(names), "runs": names, "rows": rows,
                 "summary": data.summarize(rows), "running": any(view.get("running") for view in views.values())}
        value.pop("costs_by_schedule", None)
        return value

    def trial(self, job, trial, price=None) -> Optional[Dict[str, Any]]:
        schedule = prices.parse_schedule(price)
        self.library.maybe_sync()
        if not all(isinstance(n, str) and data.NAME.fullmatch(n) for n in (job, trial)):
            return None
        receipts = self.result_records()
        run = receipts.get(job)
        openrouter_models = self._openrouter_models()
        if run and run.get("result_owner"):
            detail = self.worker_read(run, "trial", trial)
            if detail and detail["row"]["status"] == "running" and run["status"] in {"failed", "cancelled", "interrupted"}:
                detail["row"].update(status="invalid", cause="execution: " + run["status"])
            if not detail:
                return None
            model = run.get("model")
            detail = {**detail, "result_owner": run["result_owner"]}
        else:
            if not run and self.library.worker_only(job):
                return None
            detail = self.library.trial_detail(job, trial)
            if detail is None:
                return None
            view = self.job_view(job, runs=receipts, price=prices.RECORDED)
            model = (run or {}).get("model") or (view or {}).get("model")
            for row in view["rows"] if view else []:
                if row["trial"] == trial:
                    detail["row"] = row
                    break
        recorded_price = (run or {}).get("model_price")
        base_row = detail["row"]
        rate = prices.rate_for(model, schedule, openrouter_models, recorded_price)
        detail["row"] = _reprice_row(base_row, rate, schedule)
        detail["pricing"] = {
            "schedule": schedule,
            "label": prices.SCHEDULE_LABELS[schedule],
            "rate": rate,
            "schedules": list(prices.SCHEDULES),
        }
        detail["costs_by_schedule"] = {}
        for entry in prices.SCHEDULES:
            sid = entry["id"]
            s_rate = prices.rate_for(model, sid, openrouter_models, recorded_price)
            s_row = _reprice_row(base_row, s_rate, sid)
            detail["costs_by_schedule"][sid] = {
                "schedule": sid,
                "label": entry["label"],
                "cost_usd": s_row.get("cost_usd"),
                "rate": s_rate,
            }
        return detail

    def task_traces(self, task, *, suite=None, model=None, price=None, picks="[]") -> Optional[Dict[str, Any]]:
        if not isinstance(task, str) or not 1 <= len(task) <= 255 or "\x00" in task or ".." in task:
            return None
        try:
            picks = json.loads(picks)
        except (ValueError, TypeError):
            return None
        if not isinstance(picks, list) or len(picks) > 64:
            return None
        schedule = prices.parse_schedule(price)
        self.library.maybe_sync()
        candidates = set(self.library.task_jobs(task))
        candidates.update(p["job"] for p in picks if isinstance(p, dict) and isinstance(p.get("job"), str))
        receipts = self.result_records()
        hidden = self.library.worker_only()
        by_id, by_job = _profile_lookup(self.profile_records())
        openrouter_models = self._openrouter_models()
        buckets: Dict[Tuple[str, str, str, str], Dict[str, Any]] = {}
        suites_seen: Dict[str, str] = {}
        models_seen = set()
        remote_tasks = set()
        seen_visible = False
        unavailable_error: Optional[results.WorkerUnavailable] = None

        def bare_task(name: Any) -> Optional[str]:
            if not isinstance(name, str) or not name:
                return None
            return name.split("/", 1)[1] if "/" in name else name

        def add_job_items(job_name: str, header: Dict[str, Any], items, run: Optional[Dict[str, Any]]) -> None:
            nonlocal seen_visible
            seen_visible = True
            job_suite = header.get("suite")
            job_suite_name = header.get("suite_name") or header.get("dataset")
            job_model = (run or {}).get("model") or header.get("model")
            if job_suite:
                suites_seen[job_suite] = job_suite_name or job_suite
            if job_model:
                models_seen.add(job_model)
            if suite and job_suite != suite:
                return
            if model and job_model != model:
                return
            meta = _attach_profile({"name": job_name, "profile": (run or {}).get("profile")}, by_id, by_job)
            harness = harness_view((run or {}).get("harness"))
            metacodes = (run or {}).get("metacodes")
            agent = header.get("agent")
            profile_id = meta.get("profile")
            suite_part = job_suite or job_suite_name or ""
            group_key = ("profile", profile_id, job_model or "", suite_part) if profile_id else ("job", job_name, job_model or "", suite_part)
            group_id = (
                f"{profile_id}::{job_model or ''}::{suite_part}" if profile_id
                else f"job::{job_name}::{suite_part}"
            )
            harness_name = (
                meta.get("profile_harness")
                or (harness or {}).get("name")
                or ("metacodes" if metacodes or agent == "MetacodesAgent" else agent)
            )
            version_label = (
                meta.get("profile_version_label")
                or (harness or {}).get("label")
                or (metacodes or {}).get("label")
                or agent
            )
            group = buckets.setdefault(group_key, {
                "id": group_id,
                "label": meta.get("profile_name") or job_name,
                "version_label": version_label,
                "harness_name": harness_name,
                "profile": profile_id,
                "features": list(meta.get("profile_features") or []),
                "model": job_model,
                "suite": job_suite,
                "suite_name": job_suite_name,
                "started_at": header.get("started_at"),
                "authoritative": bool(meta.get("authoritative")),
                "jobs": [],
                "trials": [],
            })
            if header.get("started_at") and (not group["started_at"] or header["started_at"] > group["started_at"]):
                group["started_at"] = header["started_at"]
            if meta.get("authoritative"):
                group["authoritative"] = True
            if job_name not in group["jobs"]:
                group["jobs"].append(job_name)
            for _, row, detail, trace_available, trace_error in items:
                spans = _lane_spans(detail) if trace_available and isinstance(detail, dict) else []
                group["trials"].append({
                    "job": job_name,
                    "trial": row["trial"],
                    "attempt_number": row.get("attempt_number"),
                    "first_attempt": row.get("first_attempt"),
                    "submission_label": meta.get("submission_label"),
                    "authoritative": bool(meta.get("authoritative")),
                    "job_started_at": header.get("started_at"),
                    "status": row["status"],
                    "cause": row.get("cause"),
                    "reward": row.get("reward"),
                    "tests": row.get("tests"),
                    "stop_reason": row.get("stop_reason"),
                    "empty_final": row.get("empty_final"),
                    "symptoms": list(row.get("symptoms") or []),
                    "verifier_errors": list(row.get("verifier_errors") or []),
                    "redundant_tool_calls": row.get("redundant_tool_calls"),
                    "tool_exec_errors": row.get("tool_exec_errors"),
                    "tool_usage_errors": row.get("tool_usage_errors"),
                    "tool_command_exit_errors": row.get("tool_command_exit_errors"),
                    "turns": row.get("turns"),
                    "tool_calls": row.get("tool_calls"),
                    "total_tokens": row.get("total_tokens"),
                    "initial_input_tokens": row.get("initial_input_tokens"),
                    "input_tokens": row.get("input_tokens"),
                    "cache_tokens": row.get("cache_tokens"),
                    "output_tokens": row.get("output_tokens"),
                    "cache_ratio": row.get("cache_ratio"),
                    "cost_usd": row.get("cost_usd"),
                    "elapsed_s": row.get("elapsed_s"),
                    "started_at": row.get("started_at"),
                    "finished_at": row.get("finished_at"),
                    "phases": row.get("phases"),
                    "lifecycle": row.get("lifecycle"),
                    "trace_available": trace_available,
                    "trace_error": trace_error,
                    "step_count": len(detail.get("steps") or []) if trace_available and isinstance(detail, dict) else None,
                    "spans": spans,
                    "behavior": trace_analysis.trace_behavior(spans) if trace_available else None,
                })

        for job_name, run in receipts.items():
            snapshot_tasks = (run.get("worker_summary") or {}).get("tasks") or {}
            remote_tasks.update(snapshot_tasks)
            declared = {bare_task(t) for t in run.get("tasks") or []}
            if task in snapshot_tasks or task in declared:
                candidates.add(job_name)

        for job_name in sorted(candidates):
            run = receipts.get(job_name)
            try:
                view = self.job_view(job_name, runs=receipts, price=schedule, openrouter_models=openrouter_models)
            except results.WorkerUnavailable as exc:
                unavailable_error = unavailable_error or exc
                continue
            if not view:
                continue
            matching = [row for row in view.get("rows") or [] if row.get("task") == task]
            if not matching:
                continue
            if run and run.get("result_owner"):
                remote_tasks.add(task)
            items = []
            for row in matching:
                trace_error = None
                try:
                    detail = (self.worker_read(run, "trial", row["trial"])
                              if run and run.get("result_owner")
                              else self.library.trial_detail(job_name, row["trial"]))
                except results.WorkerUnavailable as exc:
                    detail = None
                    trace_error = str(exc) or "远端轨迹明细不可用"
                if isinstance(detail, dict) and "steps" in detail:
                    steps_list = detail.get("steps") or []
                    missing_steps = not steps_list and (int(row.get("turns") or 0) > 0 or int(row.get("tool_calls") or 0) > 0)
                    trace_available = not missing_steps
                    if missing_steps:
                        trace_error = "未采集到步骤轨迹"
                else:
                    trace_available = False
                    if trace_error is None:
                        trace_error = "轨迹明细不可用"
                items.append((row["trial"], row, detail, trace_available, trace_error))
            add_job_items(job_name, view, items, run)

        if not seen_visible:
            if unavailable_error is not None:
                raise unavailable_error
            return None
        groups = []
        for group in buckets.values():
            group["trials"].sort(key=lambda t: t.get("attempt_number") or 0)
            group["trials"].sort(
                key=lambda t: (1 if t["authoritative"] else 0, t.get("job_started_at") or "", t["job"]),
                reverse=True,
            )
            passed = sum(1 for t in group["trials"] if t["status"] == "pass")
            valid = sum(1 for t in group["trials"] if t["status"] in data.VALID)
            group["passed"] = passed
            group["valid"] = valid
            group["total"] = len(group["trials"])
            groups.append(group)
        groups.sort(key=lambda g: (g["label"], g.get("suite") or ""))
        groups.sort(
            key=lambda g: (1 if g["profile"] else 0, 1 if g["authoritative"] else 0, g["started_at"] or ""),
            reverse=True,
        )
        all_tasks = sorted(set(self.library.task_names(hidden - set(receipts))) | remote_tasks)
        return {
            "task": task,
            "pricing": {
                "schedule": schedule,
                "label": prices.SCHEDULE_LABELS[schedule],
                "schedules": list(prices.SCHEDULES),
            },
            "suites": [{"id": sid, "name": sname} for sid, sname in sorted(suites_seen.items())],
            "models": sorted(models_seen),
            "tasks": all_tasks,
            "groups": groups,
        }

    def profile(self, profile, price=None) -> Optional[Dict[str, Any]]:
        """A profile with every task's latest attempts and earlier runs."""
        schedule = prices.parse_schedule(price)
        self.library.maybe_sync()
        records = self.profile_records()
        record = next((r for r in records if r["id"] == profile), None)
        if record is None:
            return None
        runs = self.runs()
        receipts = self.result_records()
        local_names = {r["name"] for r in runs}
        openrouter_models = self._openrouter_models()
        run_names = list(dict.fromkeys(n for item in record["items"] for n in item_runs(item)))
        stored = self.library.stored_views([n for n in run_names if isinstance(n, str) and data.NAME.fullmatch(n)])
        base_full = {}
        for run_name in run_names:
            view = self.job_view(run_name, runs=receipts, price=prices.RECORDED, stored=stored)
            if view is not None:
                base_full[view["name"]] = view
        full = {
            name: _reprice_view(view, receipts.get(name), schedule, openrouter_models)
            for name, view in base_full.items()
        }
        value = self.profile_summary(record, full)
        auth = authoritative_map(record)
        value["pricing"] = {
            "schedule": schedule,
            "label": prices.SCHEDULE_LABELS[schedule],
            "schedules": list(prices.SCHEDULES),
        }
        value["costs_by_schedule"] = self._profile_costs_by_schedule(record, base_full, receipts, openrouter_models)
        latest, history = latest_results(record, full)
        labels = submission_labels(value)
        tasks = [{**task_group(task, rows, item, job),
                  "submission": item.get("submission"),
                  "submission_label": labels.get(item.get("submission")),
                  "authoritative": (item["suite"], item.get("model") or "") in auth,
                  "history": history.get(key, [])}
                 for key, (item, job, rows) in latest.items() for task in [key[2]]]
        for item in value["items"]:
            item["local_run"] = item.get("run") in local_names
            if (item["suite"], item.get("model") or "") in auth:
                continue
            if item["status"] in ("pending", "running") and item.get("run") not in full:
                tasks += [{"task": t, "job": None, "suite": item["suite"], "suite_name": item.get("suite_name"),
                           "model": item.get("model"), "attempts": [], "first_status": None, "passed": 0,
                           "valid": 0, "mean_reward": None, "authoritative": False, "history": []}
                          for t in item.get("tasks") or [] if (item["suite"], item.get("model"), t) not in latest]
        value["tasks"] = sorted(tasks, key=lambda t: (t["suite"], t["model"] or "", t["task"]))
        shared = {item.get("submission") for other in records if other["id"] != record["id"]
                  for item in other.get("items") or []}
        value["batches"] = sorted(shared & {item.get("submission") for item in value["items"]} - {None})
        value["global_auto_rerun"] = bool(self.profiles and self.profiles.global_auto_rerun())
        value["concurrency_setting"] = self.concurrency_setting()
        value["schedule_status"] = self.schedule_status()
        return value

    def run(self, name, *, worker_log=False) -> Optional[Dict[str, Any]]:
        record = next((r for r in self.runs() if r["name"] == name), None)
        if not record:
            return None
        log = data.tail(self.manager.records / (record["name"] + ".log"))
        if worker_log and record.get("result_owner"):
            try:
                log += "\n" + (self.worker_read(record, "log") or "")
            except results.WorkerUnavailable as exc:
                return {**record, "log": log, "log_error": str(exc)}
        return {**record, "log": log}

    def launch(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.launch_now(request)

    def cancel(self, name) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if self.profiles is not None:
            return self.profiles.cancel_run(name)
        return self.manager.cancel(name)

    def queue_profile(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if isinstance(request, dict) and "targets" in request:
            queued = self.profiles.queue_targets(request)
            return {"submission": queued["submission"], "profiles": [public_profile(r) for r in queued["profiles"]],
                    "url": "/#/batch/" + queued["submission"]}
        return public_profile(self.profiles.queue(request))

    def batch(self, submission) -> Optional[Dict[str, Any]]:
        if not isinstance(submission, str) or not data.NAME.fullmatch(submission):
            return None
        members = [r for r in self.profile_records()
                   if any(item.get("submission") == submission for item in r.get("items") or [])]
        if not members:
            return None
        profiles, groups = [], {}
        for record in sorted(members, key=lambda r: r.get("created_at") or ""):
            value = public_profile(record)
            profiles.append({key: value.get(key) for key in ("id", "name", "default_name", "profile_version_label",
                                                              "harness", "features", "status")})
            for item_pos, item in enumerate(record["items"]):
                if item.get("submission") != submission:
                    continue
                group = groups.setdefault((item["suite"], item.get("model") or ""), {
                    "suite": item["suite"], "suite_name": item.get("suite_name"), "model": item.get("model"), "runs": {}})
                entry = group["runs"].setdefault(record["id"], {"profile": record["id"], "runs": [], "statuses": []})
                entry["runs"] += [(_run_order_key(item, name, item_pos, run_pos, {}), name)
                                  for run_pos, name in enumerate(item_runs(item))]
                entry["statuses"].append(item["status"])
        groups = [{**group, "runs": [batch_run(group["runs"][p["id"]]) for p in profiles if p["id"] in group["runs"]]}
                  for group in groups.values()]
        return {"id": submission, "profiles": profiles, "groups": groups,
                "finished": all(run["status"] in ITEM_DONE for group in groups for run in group["runs"])}

    def cancel_profile(self, profile) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.cancel(profile)

    def submission_action(self, profile, submission, action):
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.submission_action(profile, submission, action)

    def rerun_invalid(self, profile, model):
        if not self.manager:
            raise ValueError(READ_ONLY)
        self.library.maybe_sync()
        with self.profiles.lock:
            record = self.profiles.get(profile)
            if record is None:
                raise ValueError("评测配置不存在")
            names = [name for item in record["items"] if item.get("model") == model for name in item_runs(item)]
            views = self.aggregate_views(names, self.result_records())
            latest, _ = latest_results(record, {view["name"]: view for view in views})
            selected = {}
            for (_, _, task), (item, _, rows) in latest.items():
                invalid = rows["counts"]["invalid"] if isinstance(rows, dict) else any(r["status"] == "invalid" for r in rows)
                if invalid and item["status"] in ITEM_DONE:
                    selected.setdefault(item["index"], []).append(task)
            if not selected:
                raise ValueError("当前模型已结束的评测中没有可重跑的无效题")
            for item in record["items"]:
                if item["index"] in selected:
                    chosen = set(selected[item["index"]])
                    ordered = [task for task in item.get("tasks") or [] if task in chosen]
                    ordered += [task for task in selected[item["index"]] if task not in ordered]
                    self.profiles.prepare_requeue(record, item, ordered, resume=True)
            self.profiles.save(record)
        self.profiles.wake()
        return public_profile(record)

    def set_global_auto_rerun(self, enabled):
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.set_global_auto_rerun(enabled)

    def _unfinished_stages(self, item):
        tasks = list(item.get("tasks") or [])
        attempts = int(item.get("attempts") or 1)
        names = current_runs(item)
        if not names:
            return plan_deficit_stages(tasks, {}, attempts)
        self.library.maybe_sync()
        runs = self.runs()
        views = {}
        for name in names:
            view = self.job_view(name, runs=runs, aggregate=True)
            if view is not None:
                views[name] = view
        latest = {}
        _merge_item_runs(item, names, views, latest)
        finished = {}
        for (_, _, task), (_, _, rows) in latest.items():
            if isinstance(rows, dict):
                finished[task] = rows.get("valid", 0)
            else:
                finished[task] = sum(1 for row in rows if row["status"] not in ("running", "invalid"))
        return plan_deficit_stages(tasks, finished, attempts)

    def profile_item(self, profile, index, action) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if action == "cancel":
            return self.profiles.cancel_item(profile, index)
        if action == "stop":
            return self.profiles.stop_item(profile, index)
        if action == "start_now":
            return self.profiles.start_item_now(profile, index)
        if action not in ("resume", "run"):
            raise ValueError("action 只能是 cancel、stop、start_now、resume 或 run")
        _, item = self.profiles.record_item(profile, index)
        if item["status"] not in ITEM_DONE:
            raise ValueError("这个评测集还在等待或运行")
        if action == "resume":
            stages = self._unfinished_stages(item)
            tasks = [task for stage in stages for task in stage["tasks"]]
            return self.profiles.requeue_item(profile, index, tasks, resume=True, stages=stages)
        tasks = list(item.get("tasks") or [])
        return self.profiles.requeue_item(profile, index, tasks, resume=False)

    def schedule_status(self) -> Optional[Dict[str, Any]]:
        if self.profiles is None:
            return None
        return self.profiles.schedule_status()

    def pause_queue(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.pause()

    def resume_queue(self, override_window=False) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.resume(override_window=override_window)

    def set_schedule(self, payload) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.set_schedule(payload)

    def concurrency_setting(self) -> Optional[Dict[str, Any]]:
        if self.profiles is None:
            return None
        setting = self.profiles.concurrency()
        return {"concurrency": setting.limit, "auto_concurrency": setting.auto}

    def set_concurrency(self, concurrency, auto=False) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.set_concurrency(concurrency, auto)

    def set_profile_auto_rerun(self, profile, enabled) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.profiles.set_auto_rerun(profile, enabled)

    def set_profile_authoritative(self, profile, suite, model, run) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        self.library.maybe_sync()
        if self.profiles.get(profile) is None and any(r["id"] == profile for r in self.profile_records()):
            raise ValueError(f"评测配置 {profile} 来自共用数据库里的其他 jobs 目录，请在那个 jobs 目录的工作台设置权威评测")

        def check_run(name):
            view = self.job_view(name, with_rows=False, aggregate=True)
            if view is None:
                raise ValueError("找不到该评测的结果数据，无法设为权威")
            if view.get("running"):
                raise ValueError("请等这个评测结束后再设为权威")

        return self.profiles.set_authoritative(profile, suite, model, run, check_run=check_run)

    def rename_profile(self, profile, name) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if self.profiles.get(profile) is None and any(r["id"] == profile for r in self.profile_records()):
            raise ValueError(f"评测配置 {profile} 来自共用数据库里的其他 jobs 目录，请在那个 jobs 目录的工作台重命名")
        return self.profiles.rename(profile, name)

    def delete_profile(self, profile) -> Dict[str, Any]:
        manager = self.manager
        if not manager:
            raise ValueError(READ_ONLY)
        if not isinstance(profile, str) or not data.NAME.fullmatch(profile):
            raise ValueError("评测配置不存在")
        self.profiles.advance()
        with self.profiles.lock, manager.lock:
            record = next((r for r in self.profile_records() if r["id"] == profile), None)
            if record is None:
                raise ValueError("评测配置不存在")
            receipts = manager.runs()
            runs = runs_of(record, receipts + self.library.run_records())
            running = {r["name"] for r in receipts if r.get("status") in ACTIVE}
            if record["status"] in PROFILE_ACTIVE or running.intersection(runs):
                raise ValueError("评测配置还在运行，请先停止，结束后再删除")
            worker_jobs = {r["name"] for r in receipts + self.library.run_records() if r.get("result_owner")}
            self.library.delete_profile(profile, runs, manager.jobs_dir, self.profiles.path(profile),
                                        lambda protected: self._remove_run_files(runs, protected), worker_jobs)
        return {"id": profile, "deleted": True, "runs": runs}

    def delete_job(self, name) -> Dict[str, Any]:
        manager = self.manager
        if not manager:
            raise ValueError(READ_ONLY)
        if not isinstance(name, str) or not data.NAME.fullmatch(name):
            raise ValueError("作业不存在")
        self.profiles.advance()
        with self.profiles.lock, manager.lock:
            receipts = manager.runs()
            view = self.job_view(name, True, receipts, aggregate=True)
            if (view and view["running"]) or any(r["name"] == name and r.get("status") in ACTIVE for r in receipts):
                raise ValueError("作业还在运行，请先停止，结束后再删除")
            record = next((r for r in receipts if r["name"] == name), None) or self.library.run_record(name)
            worker_jobs = {name} if (record or {}).get("result_owner") else set()
            self.library.delete_job(name, manager.jobs_dir, lambda protected: self._forget_run(name, protected), worker_jobs)
        return {"name": name, "deleted": True}

    def _forget_run(self, name, worker_jobs) -> None:
        for record in self.profiles.records():
            if forget_profile_run(record, name):
                self.profiles.save(record)
        self._remove_run_files([name], worker_jobs)

    def _remove_run_files(self, runs, worker_jobs=()) -> None:
        manager = self.manager
        try:
            try:
                receipts = [manager.records / name for name in os.listdir(manager.records)
                            if name.rpartition(".")[0] in runs]
            except FileNotFoundError:
                receipts = []
            for run in runs:
                if run in worker_jobs:
                    hidden = manager.records / HIDDEN_WORKER_JOBS
                    hidden.mkdir(parents=True, exist_ok=True)
                    (hidden / run).touch()
                    continue
                try:
                    shutil.rmtree(manager.jobs_dir / run)
                except FileNotFoundError:
                    pass
            for path in sorted(receipts, key=lambda path: path.suffix == ".json"):
                path.unlink(missing_ok=True)
        except OSError as exc:
            raise ValueError(f"删除文件失败（{exc}），记录已保留，处理后可以重试") from None

    def monitor(self, executor=None) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        value = self.monitors.snapshot(settings(self.manager.config_path), executor or None,
                                       self.manager.config_path.parent, self.manager.jobs_dir)
        return {**value, "busy": any(run.get("status") in ACTIVE for run in self.manager.runs()),
                "setup_running": self.setups.mutating()}

    def save_mirrors(self, payload) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        with self.manager.lock:
            if self.setups.mutating():
                raise ValueError("一键配置正在进行，结束后再保存")
            name = monitor.save_mirrors(self.manager.config_path, payload)
        return self.monitor(name)

    def start_setup(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        # Under the launch lock: a launch and a setup that may restart
        # Docker never start at the same time.
        with self.manager.lock:
            busy = any(run.get("status") in ACTIVE for run in self.manager.runs())
            return self.setups.start(request, runtime_env(), str(RUNTIME_ROOT), busy=busy)

    def setup_status(self) -> Dict[str, Any]:
        return {"setup": self.setups.latest() if self.setups else None}

    def harness_versions(self) -> Dict[str, Any]:
        if not self.harness_releases:
            raise ValueError(READ_ONLY)
        return self.harness_releases.listing()

    def commits(self, query) -> Dict[str, Any]:
        """A branch's commits by time, each with the bundle already built from it."""
        if not self.manager:
            raise ValueError(READ_ONLY)
        cfg = settings(self.manager.config_path)
        bench_dir = self.manager.config_path.parent
        ref = query.get("ref") or "main"
        until = query.get("until") or None
        try:
            limit = int(query.get("limit") or builds.COMMIT_PAGE)
        except ValueError:
            raise ValueError("limit 应为整数") from None
        repo = cfg.get("source_repo")
        found = builds.commits(bench_dir / "git", repo, ref, until, limit)
        for entry in found:
            unit = builds.unit_path(bench_dir, entry["commit"])
            entry["bundle"] = unit.name if unit.is_dir() and builds.selectable(unit, repo) else None
        return {"ref": ref, "until": until, "commits": found}

    def start_build(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if not isinstance(request, dict):
            raise ValueError("请求应为对象")
        executor = executors.find(settings(self.manager.config_path), request.get("executor"))
        return self.builds.start(request, executor.name, runtime_env(), str(RUNTIME_ROOT))

    def build_status(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return {"build": self.builds.latest()}

    def cancel_build(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.builds.cancel()

    def dataset_status(self, suite_id=None) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        if suite_id is not None:
            suite = suites.get(suite_id)
            return {"suite": suite.id, "dataset": self.datasets.latest(suite.id)}
        return {"datasets": self.datasets.all_latest()}

    def prepare_dataset(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.datasets.start(request, runtime_env(), str(RUNTIME_ROOT))

    def configure_judge(self, request):
        if not self.manager:
            raise ValueError(READ_ONLY)
        if not isinstance(request, dict) or set(request) != {"suite", "model"}:
            raise ValueError("请指定评测集和评委模型")
        suite = suites.get(request["suite"])
        if suite.runner != suites.HARBOR_LOCAL or not getattr(suites.adapter_module(suite), "JUDGE", None):
            raise ValueError(suite.name + " 无需评委模型")
        model = request["model"]
        if model is not None and not any(m["id"] == model for m in self.manager.catalog()["judge_models"]):
            raise ValueError("请选择目录中支持评分的模型")
        with self.manager.lock:
            return datasets.configure_judge(self.manager.config_path, suite, model)

    def configure_dataset(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.datasets.configure(request)

    def start_login(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.logins.start(runtime_env())

    def login_status(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.logins.status()

    def providers(self) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.manager.providers.listing()

    def add_provider(self, request) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        probe = isinstance(request, dict) and request.get("probe") is True
        added = self.manager.add_provider(request)
        if probe and added["models"]:
            added["probe"] = self.manager.providers.probe(added["id"], added["models"][0]["name"])
        return added

    def remove_provider(self, provider_id) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.manager.providers.remove(provider_id)

    def probe_provider(self, provider_id, model) -> Dict[str, Any]:
        if not self.manager:
            raise ValueError(READ_ONLY)
        return self.manager.providers.probe(provider_id, model)

    def store_status(self, can_edit) -> Dict[str, Any]:
        store = self.library.store
        with store.read() as tx:
            stale = int(tx.one("SELECT COUNT(*) FROM trials WHERE projection <> ?", (ingest.PROJECTION,))[0])
            latest = tx.one("SELECT MAX(ingested_at) FROM jobs")[0]
        try:
            import psycopg  # noqa: F401 - optional, PostgreSQL only
            psycopg_ready = True
        except ImportError:
            psycopg_ready = False
        manager = self.manager
        root = manager.config_path.parent if manager else None
        return {"database": store.describe(), "counts": store.counts(), "stale_projections": stale,
                "last_ingested_at": latest, "jobs_dirs": [str(r) for r in self.library.roots],
                "records_dir": str(manager.records) if manager else None,
                "configured": settings(manager.config_path).get("store") if manager else None,
                "default_sqlite": str(root / store_config.DEFAULT_SQLITE_NAME) if root else None,
                "config_path": str(manager.config_path) if manager else None,
                "psycopg": psycopg_ready, "can_edit": bool(manager) and can_edit}

    def store_action(self, payload) -> Dict[str, Any]:
        """Test a database, or switch the workbench to it (optionally migrating)."""
        manager, library = self.manager, self.library
        if manager is None:
            raise ValueError(READ_ONLY)
        if not isinstance(payload, dict) or set(payload) - {"action", "store", "migrate"}:
            raise ValueError("只接受 action、store、migrate")
        action = payload.get("action")
        if action not in ("test", "apply"):
            raise ValueError("action 必须是 test 或 apply")
        target = store_config.parse(payload.get("store"), manager.config_path.parent)
        if action == "test":
            if target.backend == "sqlite" and not target.path.exists():
                parent = next((p for p in [target.path.parent, *target.path.parent.parents] if p.exists()), None)
                if parent is None or not os.access(parent, os.W_OK):
                    raise ValueError("无法在该位置创建 SQLite 文件：" + str(target.path.parent))
                return {"ok": True, "exists": False, "database": target.describe(),
                        "message": "文件尚不存在，切换时新建"}
            probe = Store(target)
            try:
                return {"ok": True, "exists": True, "database": probe.describe(), "counts": probe.counts(),
                        "same": probe.same_database(library.store)}
            finally:
                probe.close()
        if self.profiles is not None:
            self.profiles.advance()
        with manager.lock:
            if any(run.get("status") in ACTIVE for run in manager.runs()) or (
                    self.profiles is not None and self.profiles.active_id()):
                raise ValueError("有评测正在运行，结束后再切换数据库")
            fresh = Store(target)
            try:
                if fresh.same_database(library.store):
                    fresh.close()
                    return {"switched": False, "unchanged": True, "database": fresh.describe()}
                report = migration.migrate(library.store, fresh) if payload.get("migrate") else None
                atomic_json(manager.config_path, {**settings(manager.config_path), "store": target.to_json()})
            except BaseException:
                fresh.close()
                raise
            previous = library.replace_store(fresh)
            previous.close()
        library.maybe_sync()
        return {"switched": True, "database": fresh.describe(), "migrated": report.to_json() if report else None}
