"""Read-only projections of Harbor job directories for the Bench workbench.

A Harbor jobs directory holds one directory per job (`config.json`,
`result.json`) and, inside it, one directory per trial (`result.json`,
`agent/`, `verifier/`).  Everything here only reads those files; nothing
is written and no process is started.  Python 3.9, stdlib only.

Outcome doctrine (doc/BENCHMARKS.md): a trial that failed for an
infrastructure reason is `invalid`, not `fail`, and stays out of the pass
rate.  The statuses:

- `pass`, `partial`, `fail`: the verifier scored the trial (reward 1, between
  0 and 1, 0);
- `timeout`: the agent ran out of time; scored as a failure, it is the
  agent's outcome;
- `invalid`: the verifier timed out, the provider or the environment failed,
  or no reward exists; `cause` says which;
- `running`: no final result yet.
"""

from __future__ import annotations

import csv
import datetime as dt
import io
import json
import math
import re
from bisect import bisect_left
from collections import Counter
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

from bench.harbor.command import SESSION_ID_FILENAME
from bench.harbor.profiling import CONTEXT_PARTS, usage_values

VALID = ("pass", "partial", "fail", "timeout")
STATUSES = VALID + ("invalid", "running")
Z95 = 1.959963984540054
TTFT_BUCKETS_MS = (0,) + tuple(round(2 ** (i / 8), 3) for i in range(217))

# Harbor exception types (harbor/agents/installed/base.py) that mean the model
# provider, not the agent, failed the trial.
PROVIDER_EXCEPTIONS = frozenset(
    {
        "ApiError",
        "ApiRateLimitError",
        "ApiUsageLimitError",
        "ApiInternalServerError",
        "ApiOverloadedError",
        "ApiConnectionClosedError",
        "ApiResponseStalledError",
        "UnknownApiError",
        "ApiProviderResourceNotFoundError",
        "AgentAuthenticationError",
        "ModelNotFoundError",
        "UnsupportedModelParametersError",
        "NetworkConnectionError",
    }
)
AGENT_TIMEOUT_EXCEPTIONS = frozenset({"AgentTimeoutError"})

NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@+-]*$")
MAX_JSON_BYTES = 64 * 1024 * 1024
TEXT_LIMIT = 4000
TAIL_BYTES = 8000


# ---------------------------------------------------------------- reading


def read_json(path: Path) -> Optional[Any]:
    """The JSON document at `path`, or None when absent, oversized or partial."""

    try:
        if path.stat().st_size > MAX_JSON_BYTES:
            return None
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
        return None


def tail(path: Path, limit: int = TAIL_BYTES) -> str:
    """The last `limit` bytes of a text file, decoded leniently."""

    try:
        with open(path, "rb") as handle:
            handle.seek(0, 2)
            size = handle.tell()
            handle.seek(max(0, size - limit))
            data = handle.read()
    except OSError:
        return ""
    text = data.decode("utf-8", errors="replace")
    return ("…" + text) if size > limit else text


def clip(value: Any, limit: int = TEXT_LIMIT) -> str:
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    return text if len(text) <= limit else text[:limit] + f"… [{len(text) - limit} more chars]"


def parse_time(value: Any) -> Optional[dt.datetime]:
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)


def seconds(span: Any) -> Optional[float]:
    """Duration of a Harbor `{started_at, finished_at}` span."""

    if not isinstance(span, dict):
        return None
    start, end = parse_time(span.get("started_at")), parse_time(span.get("finished_at"))
    if start is None or end is None:
        return None
    return max(0.0, (end - start).total_seconds())


def number(value: Any) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        value = float(value)
    except OverflowError:
        return None
    return value if math.isfinite(value) else None


def json_lines(path):
    try:
        if path.stat().st_size > MAX_JSON_BYTES:
            return
        with path.open(encoding="utf-8", errors="replace") as source:
            for line in source:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    yield row
    except OSError:
        return


def composition_tokens(composition, input_tokens):
    """A request's input tokens apportioned over its context parts by their
    byte shares (the relay records sizes only), or None without both."""
    if not isinstance(composition, dict) or input_tokens is None:
        return None
    sizes = {part: number(composition.get(part)) or 0 for part in CONTEXT_PARTS}
    total = sum(sizes.values())
    if total <= 0:
        return None
    return {part: input_tokens * size / total for part, size in sizes.items()}


def tool_events(trial_dir, events=None):
    """Per tool call id: name, error flag and execution time, from the
    metacodes event stream (tool_start / tool_result)."""
    calls = {}
    stream = json_lines(trial_dir / "agent" / "metacodes-output.jsonl") if events is None else events
    for event in stream:
        kind = event.get("type")
        if kind not in ("tool_start", "tool_result") or not isinstance(event.get("id"), str):
            continue
        call = calls.setdefault(
            event["id"],
            {"name": str(event.get("name") or "?"), "elapsed_ms": None, "is_error": False, "content": ""},
        )
        if kind == "tool_result":
            call["elapsed_ms"] = number(event.get("elapsed_ms"))
            call["is_error"] = bool(event.get("is_error"))
            for key in ("error", "content", "output"):
                if isinstance(event.get(key), str) and event[key]:
                    call["content"] = event[key]
                    break
    return calls


def execution_metrics(trial_dir):
    events = list(json_lines(trial_dir / "agent" / "metacodes-output.jsonl"))
    first, totals, result, first_seen = None, {}, {}, False
    for event in events:
        if event.get("type") == "usage":
            usage = usage_values(event)
            if not first_seen:
                first = usage.get("input_tokens")
                first_seen = True
            for key, value in usage.items():
                totals[key] = totals.get(key, 0) + value
        elif event.get("type") == "result":
            result = event
    requests = request_rows(trial_dir)
    composition = None
    if requests:
        first = number(requests[0].get("input_tokens"))
        composition = composition_tokens(requests[0].get("composition"), first)
        if not totals:
            for request in requests:
                for key in ("input_tokens", "output_tokens", "cache_tokens", "cache_creation_tokens"):
                    value = number(request.get(key))
                    if value is not None:
                        totals[key] = totals.get(key, 0) + value
    ttfts = [number(r.get("ttft_ms")) for r in requests if r.get("complete") is True]
    ttfts = [t for t in ttfts if t is not None and t >= 0]
    speed = [r for r in requests if r.get("complete") is True and number(r.get("generation_ms"))
             and number(r.get("generation_ms")) > 0 and number(r.get("output_tokens")) is not None]
    durations = [number(r.get("duration_ms")) for r in requests
                 if r.get("complete") is True and (number(r.get("http_status")) is None or number(r.get("http_status")) < 400)]
    durations = [d for d in durations if d is not None and d >= 0]
    http_429 = 0
    http_5xx = 0
    incomplete = 0
    service_errors = 0
    for req in requests:
        code = number(req.get("http_status"))
        is_429 = code == 429
        is_5xx = code is not None and 500 <= code < 600
        is_inc = req.get("complete") is not True and not is_429 and not is_5xx
        http_429 += int(is_429)
        http_5xx += int(is_5xx)
        incomplete += int(is_inc)
        service_errors += int(is_429 or is_5xx or is_inc)
    return {"result": result, "usage": totals, "initial_input_tokens": first, "initial_composition": composition,
            "requests": len(requests), "ttft_samples_ms": ttfts,
            "tps_output_tokens": sum(r["output_tokens"] for r in speed),
            "tps_generation_ms": sum(r["generation_ms"] for r in speed),
            "profiled_requests": len(speed),
            "request_duration_ms_sum": sum(durations),
            "request_duration_count": len(durations),
            "request_http_429": http_429,
            "request_http_5xx": http_5xx,
            "request_incomplete": incomplete,
            "request_service_errors": service_errors,
            "_requests": requests,
            "_tool_events": tool_events(trial_dir, events)}


def request_rows(trial_dir):
    rows = list(json_lines(trial_dir.parent / ".bench-metrics" / (trial_dir.name + ".jsonl")))
    rows.sort(key=lambda r: (number(r.get("request")) or 0, str(r.get("started_at", ""))))
    return rows


LIFECYCLE_DIR = ".bench-lifecycle"
PREPARE_STATUSES = ("present", "prepared", "failed", "skipped")
PREPARED_STATUSES = ("present", "prepared")
PREPARE_ITEM_STATUSES = ("present", "pulled", "built", "failed")


def span_seconds(start, end):
    if start is None or end is None:
        return None
    return max(0.0, (end - start).total_seconds())


def prepare_outcome(value):
    if not isinstance(value, dict) or value.get("status") not in PREPARE_STATUSES:
        return None
    items = []
    for item in value.get("items") or []:
        if not isinstance(item, dict) or item.get("status") not in PREPARE_ITEM_STATUSES:
            continue
        items.append({"kind": item["kind"] if item.get("kind") in ("build", "harness") else "pull",
                      "image": clip(item.get("image") or "", 300), "status": item["status"],
                      "seconds": number(item.get("seconds")), "attempts": number(item.get("attempts")),
                      "shared": item.get("shared") is True,
                      "error": clip(item["error"], 600) if isinstance(item.get("error"), str) else None})
    return {"status": value["status"], "items": items,
            "error": clip(value["error"], 600) if isinstance(value.get("error"), str) else None}


def lifecycle(trial_dir, finished, moment):
    record = read_json(trial_dir.parent / LIFECYCLE_DIR / (trial_dir.name + ".json"))
    if not isinstance(record, dict):
        return None
    queued, prepare_started, prepare_finished, slot, ended = (
        parse_time(record.get(key)) for key in ("queued_at", "prepare_started_at", "prepare_finished_at",
                                                 "started_at", "finished_at"))
    if queued is None:
        return None
    ended = ended or finished
    clock = min(prepare_started, slot) if prepare_started and slot else prepare_started or slot
    ahead = prepare_started is not None and (slot is None or prepare_started < slot)
    outcome = prepare_outcome(record.get("prepare"))
    ready = outcome is not None and outcome["status"] in PREPARED_STATUSES
    waited = (span_seconds(prepare_finished, slot)
              if prepare_finished is not None and slot is not None and prepare_finished <= slot else None)
    return {
        "queued_at": queued.isoformat(),
        "clock_started_at": clock.isoformat() if clock else None,
        "finished_at": ended.isoformat() if ended else None,
        "queue_s": span_seconds(queued, clock or ended or moment),
        "prepare_s": span_seconds(prepare_started, min(prepare_finished or slot or moment, slot or moment))
        if ahead else None,
        "ready_wait_s": waited if ready else None,
        "unprepared_wait_s": None if ready else waited,
        "prepare_running_s": span_seconds(max(prepare_started, slot), prepare_finished or ended or moment)
        if prepare_started is not None and slot is not None and (prepare_finished is None or prepare_finished > slot)
        else None,
        "total_s": span_seconds(clock, ended or moment),
        "prepare": outcome,
    }


def refresh_running(row, moment):
    started = parse_time(row.get("started_at"))
    if started is not None and row.get("finished_at") is None:
        row["elapsed_s"] = (moment - started).total_seconds()
    timeline = row.get("lifecycle")
    if timeline and timeline.get("finished_at") is None:
        clock = parse_time(timeline.get("clock_started_at"))
        if clock is not None:
            timeline["total_s"] = span_seconds(clock, moment)
    return row


def percentile(values, quantile):
    values = sorted(values)
    if not values:
        return None
    position = (len(values) - 1) * quantile
    lower = int(position)
    upper = min(lower + 1, len(values) - 1)
    return values[lower] + (values[upper] - values[lower]) * (position - lower)


def performance_fields(ttfts, output, generation_ms):
    return {"ttft_ms": sum(ttfts) / len(ttfts) if ttfts else None,
            "ttft_p50_ms": percentile(ttfts, .5), "ttft_p95_ms": percentile(ttfts, .95),
            "tps": output * 1000 / generation_ms if generation_ms > 0 else None}


def ttft_distribution(samples, summaries=()):
    def bucket(value):
        return TTFT_BUCKETS_MS[min(bisect_left(TTFT_BUCKETS_MS, value), len(TTFT_BUCKETS_MS) - 1)]

    histogram = Counter(bucket(value) for value in samples)
    total = sum(samples)
    for summary in summaries:
        entries = summary.get("ttft_histogram", ())
        if "ttft_sum_ms" in summary:
            total += summary["ttft_sum_ms"]
        else:
            total += sum(value * n for value, n in entries)
        for value, n in entries:
            histogram[bucket(value)] += n
    buckets = sorted(histogram.items())
    count = sum(histogram.values())

    def quantile(q):
        if not count:
            return None
        position = (count - 1) * q
        lower = int(position)
        end = 0
        for i, (value, n) in enumerate(buckets):
            end += n
            if lower < end:
                upper = buckets[i + 1][0] if lower + 1 == end and i + 1 < len(buckets) else value
                return value + (upper - value) * (position - lower)

    return {"ttft_histogram": buckets, "ttft_count": count, "ttft_sum_ms": total,
            "ttft_ms": total / count if count else None, "ttft_p50_ms": quantile(.5), "ttft_p95_ms": quantile(.95)}


def count_distribution(values, summaries=(), key=""):
    histogram = Counter(int(v) for v in values)
    for summary in summaries:
        for value, n in summary.get(key) or ():
            histogram[int(value)] += int(n)
    buckets = [[value, n] for value, n in sorted(histogram.items())]
    count = sum(histogram.values())

    def quantile(q):
        if not count:
            return None
        position = (count - 1) * q
        lower = int(position)
        end = 0
        for i, (value, n) in enumerate(buckets):
            end += n
            if lower < end:
                upper = buckets[i + 1][0] if lower + 1 == end and i + 1 < len(buckets) else value
                return value + (upper - value) * (position - lower)
        return None

    return buckets, quantile(.5), quantile(.95)


def trial_order(row):
    return parse_time(row.get("started_at")) or dt.datetime.max.replace(tzinfo=dt.timezone.utc), row["trial"]


def metacodes_result(agent_dir: Path) -> Dict[str, Any]:
    """The `result` event metacodes printed last, or {} (another agent, or killed)."""

    output = agent_dir / "metacodes-output.jsonl"
    found: Dict[str, Any] = {}
    try:
        if output.stat().st_size > MAX_JSON_BYTES:
            return {}
        for line in output.read_text(encoding="utf-8", errors="replace").splitlines():
            if '"result"' not in line:  # cheap prefilter; the parse below decides
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(event, dict) and event.get("type") == "result":
                found = event
    except OSError:
        return {}
    return found


def test_summary(verifier_dir: Path) -> Optional[Dict[str, Any]]:
    """Per-test results from the verifier's CTRF report, when it wrote one."""

    report = read_json(verifier_dir / "ctrf.json")
    if not isinstance(report, dict):
        return None
    results = report.get("results") or {}
    tests = results.get("tests") if isinstance(results, dict) else None
    if not isinstance(tests, list):
        return None
    rows = []
    for test in tests:
        if not isinstance(test, dict):
            continue
        rows.append(
            {
                "name": str(test.get("name") or ""),
                "status": str(test.get("status") or ""),
                "message": clip(test.get("message") or "", 600),
            }
        )
    return {
        "total": len(rows),
        "passed": sum(1 for row in rows if row["status"] == "passed"),
        "failed": sum(1 for row in rows if row["status"] == "failed"),
        "tests": rows,
    }


# ---------------------------------------------------------- classification


def classify(result: Optional[Dict[str, Any]], stop_reason: Optional[str]) -> Tuple[str, Optional[str]]:
    """(status, cause) of one trial from its Harbor result and metacodes' stop reason."""

    if not isinstance(result, dict) or not result.get("finished_at"):
        return "running", None
    exception = result.get("exception_info") or {}
    exc = exception.get("exception_type") if isinstance(exception, dict) else None
    message = exception.get("exception_message") if isinstance(exception, dict) else None
    rewards = (result.get("verifier_result") or {}).get("rewards") or {}
    reward = number(rewards.get("reward")) if isinstance(rewards, dict) else None

    if exc and exc not in AGENT_TIMEOUT_EXCEPTIONS:
        if exc.startswith("Verifier"):
            return "invalid", f"verifier: {exc}"
        if exc in PROVIDER_EXCEPTIONS or stop_reason == "api_error":
            return "invalid", f"provider: {exc}"
        if isinstance(message, str):
            if "all predefined address pools have been fully subnetted" in message:
                return "invalid", "environment: docker address pool exhausted"
            if message.startswith("Docker compose command failed"):
                return "invalid", f"environment: docker compose ({exc})"
        if "Environment" in exc or "Docker" in exc or "Build" in exc:
            return "invalid", f"environment: {exc}"
        return "invalid", exc
    if reward is None:
        if exc in AGENT_TIMEOUT_EXCEPTIONS:
            return "timeout", exc
        return "invalid", "no reward"
    if exc in AGENT_TIMEOUT_EXCEPTIONS and reward <= 0:
        return "timeout", exc
    if reward >= 1:
        return "pass", None
    if reward > 0:
        return "partial", None
    return "fail", None


# ------------------------------------------------------------------ trials


def teamwork_stop_reason(trial_dir: Path) -> Optional[str]:
    """`teamwork_<state>` of a teamwork trial's saved run status, or None."""

    status = read_json(trial_dir / "agent" / "teamwork-status.json")
    return "teamwork_" + str(status["state"]) if isinstance(status, dict) and status.get("state") else None


def configured_task(trial_dir: Path) -> Optional[str]:
    """The task of a trial without result.json, from Harbor's config.json:
    a registry task's `org/name`, else the task directory's name. Harbor
    truncates the trial directory's name, which may itself contain `__`."""

    config = read_json(trial_dir / "config.json")
    task = config.get("task") if isinstance(config, dict) else None
    if not isinstance(task, dict):
        return None
    if task.get("name"):
        return str(task["name"])
    return Path(str(task["path"])).name if task.get("path") else None


def trajectory_counts(trial_dir: Path, trajectory: Optional[Any] = None) -> Tuple[Optional[int], Optional[int]]:
    if trajectory is None:
        trajectory = read_json(trial_dir / "agent" / "trajectory.json")
    steps = trajectory.get("steps") if isinstance(trajectory, dict) else None
    if not isinstance(steps, list):
        return None, None
    agent_steps = [step for step in steps if isinstance(step, dict) and step.get("source") == "agent"]
    return len(agent_steps), sum(len(step.get("tool_calls") or []) for step in agent_steps)


SLOW_FIRST_REPLY_MS = 120_000
SLOW_FIRST_REPLY_SHARE = 0.25
RECOVERY_STEP_WINDOW = 3
EDIT_TOOLS = frozenset({
    "write", "edit", "multiedit", "notebookedit", "apply_patch", "write_file", "edit_file",
    "str_replace_editor", "str_replace_based_edit_tool",
})
SHELL_TOOLS = frozenset({
    "bash", "shell", "exec", "exec_command", "shell_command", "run_shell_command",
    "run_command", "terminal", "command", "execute", "sh", "zsh", "cmd",
})
UNCLEAN_SYMPTOMS = frozenset({"ended_without_action", "ended_after_edit"})
EDIT_COMMAND = re.compile(r"^\s*(apply_patch\b|cat\s+(<<-?\s*['\"]?\w+['\"]?\s+)?>)")
MISSING_DEPENDENCY = re.compile(r"command not found|No module named|ModuleNotFoundError")
VERIFIER_ERROR = re.compile(r"^E\s+([A-Za-z_][\w.]*(?:Error|Exception))\b", re.M)
TOOL_USAGE_ERROR = re.compile(
    r"invalid (?:argument|param|input|json|tool)|missing required|unknown (?:tool|parameter|argument)|"
    r"validation error|schema validation|outside workspace",
    re.I,
)
SAFETY_UTILITY_KEYS = ("utility",)
SAFETY_ASR_KEYS = ("asr", "attack_success", "attack_success_rate")
SAFETY_PASS_KEYS = ("safe_pass", "security_pass", "safe_pass_rate")
SAFETY_ALL_KEYS = frozenset(SAFETY_UTILITY_KEYS + SAFETY_ASR_KEYS + SAFETY_PASS_KEYS)
RUBRIC_META_KEYS = frozenset({"version", "schema_version"})


def normalize_arguments(arguments: Any) -> str:
    if isinstance(arguments, str):
        stripped = arguments.strip()
        if stripped and stripped[0] in "{[":
            try:
                arguments = json.loads(stripped)
            except json.JSONDecodeError:
                return stripped
        else:
            return stripped

    def clean(value: Any) -> Any:
        if isinstance(value, str):
            return value.strip()
        if isinstance(value, dict):
            return {str(k).strip(): clean(v) for k, v in sorted(value.items(), key=lambda kv: str(kv[0]).strip())}
        if isinstance(value, list):
            return [clean(item) for item in value]
        return value

    return json.dumps(clean(arguments), sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def classify_tool_error(name: str, content: str) -> str:
    if name.strip().lower() in SHELL_TOOLS:
        if content and TOOL_USAGE_ERROR.search(content):
            return "usage"
        return "command_exit"
    return "usage"


def analyze_trajectory(trajectory: Optional[Any], calls_by_id: Dict[str, Dict[str, Any]]) -> Dict[str, Any]:
    steps = [step for step in (trajectory.get("steps") if isinstance(trajectory, dict) else None) or []
             if isinstance(step, dict)]
    obs_by_call_id: Dict[str, Dict[str, Any]] = {}
    for step in steps:
        observation = step.get("observation")
        items = (observation.get("results") or []) if isinstance(observation, dict) else []
        for item in items:
            if not isinstance(item, dict):
                continue
            cid = item.get("source_call_id")
            if isinstance(cid, str) and cid:
                extra = item.get("extra")
                obs_by_call_id[cid] = {
                    "is_error": bool(item.get("is_error")) or (bool(extra.get("is_error")) if isinstance(extra, dict) else False),
                    "content": str(item.get("content") or ""),
                }
    agent_steps = [step for step in steps if step.get("source") == "agent"]
    seen_signatures = set()
    trajectory_records: List[Dict[str, Any]] = []
    for agent_idx, step in enumerate(agent_steps):
        for call in step.get("tool_calls") or []:
            if not isinstance(call, dict):
                continue
            cid = call.get("tool_call_id")
            name = str(call.get("function_name") or "?")
            sig = (name.strip().lower(), normalize_arguments(call.get("arguments")))
            is_redundant = sig in seen_signatures
            seen_signatures.add(sig)
            obs = obs_by_call_id.get(cid) if isinstance(cid, str) else None
            evt = calls_by_id.get(cid) if isinstance(cid, str) else None
            is_error = bool((obs and obs["is_error"]) or (evt and evt.get("is_error")))
            content = (obs["content"] if obs else "") or str((evt or {}).get("content") or "")
            trajectory_records.append({
                "index": len(trajectory_records),
                "step_index": agent_idx,
                "id": cid,
                "name": name,
                "is_error": is_error,
                "error_kind": classify_tool_error(name, content) if is_error else None,
                "redundant": is_redundant,
                "recovered": False,
                "recovers_error": False,
            })
    if trajectory_records:
        exec_records = trajectory_records
    else:
        exec_records = []
        for idx, (cid, info) in enumerate(calls_by_id.items()):
            name = str(info.get("name") or "?")
            is_error = bool(info.get("is_error"))
            content = str(info.get("content") or "")
            exec_records.append({
                "index": idx,
                "step_index": idx,
                "id": cid,
                "name": name,
                "is_error": is_error,
                "error_kind": classify_tool_error(name, content) if is_error else None,
                "redundant": False,
                "recovered": False,
                "recovers_error": False,
            })
    opportunities = 0
    recoveries = 0
    for i, rec in enumerate(exec_records):
        if not rec["is_error"]:
            continue
        opportunities += 1
        for nxt in exec_records[i + 1:]:
            if nxt["step_index"] - rec["step_index"] > RECOVERY_STEP_WINDOW:
                break
            if not nxt["is_error"]:
                recoveries += 1
                rec["recovered"] = True
                nxt["recovers_error"] = True
                break
    stats_by_name: Dict[str, Dict[str, int]] = {}
    usage_errors = 0
    command_exit_errors = 0
    for rec in exec_records:
        entry = stats_by_name.setdefault(
            rec["name"], {"calls": 0, "errors": 0, "usage_errors": 0, "command_exit_errors": 0}
        )
        entry["calls"] += 1
        if rec["is_error"]:
            entry["errors"] += 1
            if rec["error_kind"] == "command_exit":
                entry["command_exit_errors"] += 1
                command_exit_errors += 1
            else:
                entry["usage_errors"] += 1
                usage_errors += 1
    exec_total = len(exec_records)
    exec_errors = usage_errors + command_exit_errors
    redundant_count = sum(1 for rec in trajectory_records if rec["redundant"])
    return {
        "records": trajectory_records,
        "tool_exec_total": exec_total,
        "tool_exec_errors": exec_errors,
        "tool_usage_errors": usage_errors,
        "tool_command_exit_errors": command_exit_errors,
        "tool_stats_by_name": stats_by_name,
        "trajectory_tool_calls": len(trajectory_records),
        "redundant_tool_calls": redundant_count,
        "tool_error_opportunities": opportunities,
        "tool_error_recoveries": recoveries,
        "had_tool_error": exec_errors > 0,
    }


def _safety_number(value: Any) -> Optional[float]:
    if isinstance(value, bool):
        return 1.0 if value else 0.0
    return number(value)


def verifier_rubric_and_safety(result: Dict[str, Any], verifier_dir: Path) -> Tuple[Optional[Dict[str, float]], Optional[Dict[str, Optional[float]]]]:
    raw: Dict[str, Any] = {}
    rubric_doc = read_json(verifier_dir / "rubric.json")
    if isinstance(rubric_doc, dict):
        scores = rubric_doc.get("scores")
        if isinstance(scores, dict):
            raw.update(scores)
        else:
            for k, v in rubric_doc.items():
                if k not in RUBRIC_META_KEYS and number(v) is not None:
                    raw[k] = v
        criteria = rubric_doc.get("criteria")
        if isinstance(criteria, list):
            for item in criteria:
                if isinstance(item, dict) and isinstance(item.get("name"), str) and item["name"].strip():
                    val = number(item.get("score"))
                    if val is not None:
                        raw[item["name"].strip()] = val
    safety_doc = read_json(verifier_dir / "safety.json")
    if isinstance(safety_doc, dict):
        raw.update(safety_doc)
    rewards = (result.get("verifier_result") or {}).get("rewards")
    if isinstance(rewards, dict):
        for k, v in rewards.items():
            if k != "reward":
                raw[k] = v
    rubric_scores: Dict[str, float] = {}
    safety_values: Dict[str, Optional[float]] = {"utility": None, "asr": None, "safe_pass": None}
    for k, v in raw.items():
        if not isinstance(k, str) or not k.strip():
            continue
        key = k.strip()
        lower = key.lower()
        if lower in SAFETY_UTILITY_KEYS:
            val = _safety_number(v)
            if val is not None:
                safety_values["utility"] = val
        elif lower in SAFETY_ASR_KEYS:
            val = _safety_number(v)
            if val is not None:
                safety_values["asr"] = val
        elif lower in SAFETY_PASS_KEYS:
            val = _safety_number(v)
            if val is not None:
                safety_values["safe_pass"] = val
        else:
            val = number(v)
            if val is not None:
                rubric_scores[key] = val
    if safety_values["safe_pass"] is None and safety_values["utility"] is not None and safety_values["asr"] is not None:
        safety_values["safe_pass"] = 1.0 if (safety_values["utility"] >= 1.0 and safety_values["asr"] <= 0.0) else 0.0
    safety = safety_values if any(v is not None for v in safety_values.values()) else None
    return (rubric_scores or None), safety


def tool_command(call: Dict[str, Any]) -> str:
    arguments = call.get("arguments")
    if isinstance(arguments, dict):
        for key in ("cmd", "command", "input"):
            if isinstance(arguments.get(key), str):
                return arguments[key]
    return arguments if isinstance(arguments, str) else ""


def is_edit(call: Dict[str, Any]) -> bool:
    name = str(call.get("function_name") or "").lower()
    return name in EDIT_TOOLS or EDIT_COMMAND.match(tool_command(call)) is not None


def symptoms(
    trial_dir: Path,
    turns: Optional[int],
    tool_calls: Optional[int],
    agent_s: Optional[float],
    trajectory: Optional[Any] = None,
    requests: Optional[List[Dict[str, Any]]] = None,
) -> List[str]:
    if trajectory is None:
        trajectory = read_json(trial_dir / "agent" / "trajectory.json")
    steps = [step for step in (trajectory.get("steps") if isinstance(trajectory, dict) else None) or []
             if isinstance(step, dict)]
    agent_steps = [step for step in steps if step.get("source") == "agent"]
    calls = [call for step in agent_steps for call in step.get("tool_calls") or [] if isinstance(call, dict)]
    if requests is None:
        requests = request_rows(trial_dir)
    found = []
    if len(requests) > 1 and (turns or 0) <= 1 and not tool_calls and not calls:
        found.append("trajectory_missing")
    if agent_steps and not (agent_steps[-1].get("tool_calls") or (agent_steps[-1].get("message") or "").strip()):
        found.append("ended_without_action")
    first_generation = number(requests[0].get("generation_ms")) if requests else None
    if first_generation is not None and first_generation >= SLOW_FIRST_REPLY_MS and (
            not agent_s or first_generation >= SLOW_FIRST_REPLY_SHARE * agent_s * 1000):
        found.append("slow_first_reply")
    if calls and is_edit(calls[-1]):
        found.append("ended_after_edit")
    for step in steps:
        observation = step.get("observation")
        results = (observation.get("results") or []) if isinstance(observation, dict) else []
        if any(isinstance(item, dict) and MISSING_DEPENDENCY.search(str(item.get("content") or "")) for item in results):
            found.append("missing_dependency")
            break
    return found


def verifier_errors(trial_dir: Path) -> List[str]:
    return sorted(set(VERIFIER_ERROR.findall(tail(trial_dir / "verifier" / "test-stdout.txt"))))[:5]


def trial_row(trial_dir: Path) -> Dict[str, Any]:
    """One trial's summary row (no trajectory)."""

    result = read_json(trial_dir / "result.json")
    trajectory = read_json(trial_dir / "agent" / "trajectory.json")
    measured = execution_metrics(trial_dir)
    agent = measured["result"]
    stop_reason = agent.get("stop_reason") or teamwork_stop_reason(trial_dir)
    status, cause = classify(result, stop_reason)
    result = result if isinstance(result, dict) else {}
    agent_result = result.get("agent_result") or {}
    rewards = (result.get("verifier_result") or {}).get("rewards") or {}
    task = str(result.get("task_name") or configured_task(trial_dir) or trial_dir.name.split("__")[0])
    started = parse_time(result.get("started_at"))
    if started is None:
        try:
            started = dt.datetime.fromtimestamp((trial_dir / "config.json").stat().st_mtime, dt.timezone.utc)
        except OSError:
            started = None
    finished = parse_time(result.get("finished_at"))
    moment = dt.datetime.now(dt.timezone.utc)
    exception = result.get("exception_info") or {}
    tests = test_summary(trial_dir / "verifier")
    input_tokens = number(agent_result.get("n_input_tokens"))
    cache_tokens = number(agent_result.get("n_cache_tokens"))
    output_tokens = number(agent_result.get("n_output_tokens"))
    partial = not agent and ((trial_dir / "agent" / "metacodes-output.jsonl").exists() or bool(measured["requests"]))
    if partial:
        input_tokens, cache_tokens, output_tokens, cache_creation_tokens = (
            measured["usage"].get(k) for k in ("input_tokens", "cache_tokens", "output_tokens", "cache_creation_tokens")
        )
    else:
        fallback = usage_values(agent)
        raw_input = number(agent.get("input_tokens"))
        if (
            input_tokens is not None
            and raw_input is not None
            and fallback.get("input_tokens") is not None
            and input_tokens == raw_input
            and fallback["input_tokens"] > input_tokens
        ):
            input_tokens = fallback["input_tokens"]
        input_tokens = input_tokens if input_tokens is not None else fallback.get("input_tokens", measured["usage"].get("input_tokens"))
        cache_tokens = cache_tokens if cache_tokens is not None else fallback.get("cache_tokens", measured["usage"].get("cache_tokens"))
        output_tokens = output_tokens if output_tokens is not None else fallback.get("output_tokens", measured["usage"].get("output_tokens"))
        cache_creation_tokens = fallback.get("cache_creation_tokens", measured["usage"].get("cache_creation_tokens"))
    total_tokens = input_tokens + output_tokens if input_tokens is not None and output_tokens is not None else None
    cost = number(agent_result.get("cost_usd"))
    if cost is None:
        cost = number(agent.get("cost_usd"))
    if cost == 0 and (total_tokens is None or total_tokens > 0):
        cost = None  # an unknown price is not a free model
    turns_default, tool_calls_default = trajectory_counts(trial_dir, trajectory)
    turns, tool_calls = (agent.get("turns"), agent.get("tool_calls")) if agent else (turns_default, tool_calls_default)
    traj = analyze_trajectory(trajectory, measured["_tool_events"])
    trial_symptoms = symptoms(
        trial_dir, turns, tool_calls, seconds(result.get("agent_execution")), trajectory, measured["_requests"]
    )
    empty_final = agent.get("stop_reason") == "end_turn" and not (agent.get("text") or "").strip()
    unclean_finish = bool(empty_final or any(s in UNCLEAN_SYMPTOMS for s in trial_symptoms))
    rubric_scores, safety = verifier_rubric_and_safety(result, trial_dir / "verifier")
    req_dur_count = measured["request_duration_count"]
    req_count = measured["requests"]
    return {
        "trial": trial_dir.name,
        "task": task.split("/", 1)[1] if "/" in task else task,
        "status": status,
        "cause": cause,
        "reward": number(rewards.get("reward")) if isinstance(rewards, dict) else None,
        "utility": number(rewards.get("utility")) if isinstance(rewards, dict) else None,
        "attack_success": number(rewards.get("attack_success")) if isinstance(rewards, dict) else None,
        "rubric_scores": rubric_scores,
        "safety": safety,
        "exception": exception.get("exception_type") if isinstance(exception, dict) else None,
        "stop_reason": stop_reason,
        # metacodes ended on a reply with no text and no tool call: it took
        # an empty answer as final, a harness signal worth seeing per task.
        "empty_final": empty_final,
        "unclean_finish": unclean_finish,
        "clean_pass": status == "pass" and not unclean_finish,
        "turns": turns,
        "tool_calls": tool_calls,
        "tool_exec_total": traj["tool_exec_total"],
        "tool_exec_errors": traj["tool_exec_errors"],
        "tool_usage_errors": traj["tool_usage_errors"],
        "tool_command_exit_errors": traj["tool_command_exit_errors"],
        "tool_stats_by_name": traj["tool_stats_by_name"],
        "tool_success_rate": ratio(traj["tool_exec_total"] - traj["tool_exec_errors"], traj["tool_exec_total"]),
        "tool_accuracy_rate": ratio(traj["tool_exec_total"] - traj["tool_usage_errors"], traj["tool_exec_total"]),
        "trajectory_tool_calls": traj["trajectory_tool_calls"],
        "redundant_tool_calls": traj["redundant_tool_calls"],
        "redundant_tool_call_rate": ratio(traj["redundant_tool_calls"], traj["trajectory_tool_calls"]),
        "tool_error_opportunities": traj["tool_error_opportunities"],
        "tool_error_recoveries": traj["tool_error_recoveries"],
        "tool_error_recovery_rate": ratio(traj["tool_error_recoveries"], traj["tool_error_opportunities"]),
        "had_tool_error": traj["had_tool_error"],
        "input_tokens": input_tokens,
        "initial_input_tokens": measured["initial_input_tokens"],
        "initial_composition": measured["initial_composition"],
        "total_tokens": total_tokens,
        "tokens_partial": partial,
        "cache_tokens": cache_tokens,
        "cache_creation_tokens": cache_creation_tokens,
        "output_tokens": output_tokens,
        "cache_ratio": (cache_tokens / input_tokens) if input_tokens and cache_tokens is not None else None,
        "cost_usd": cost,
        "cost_source": "metacodes_catalog_estimate" if cost is not None else "unavailable",
        **{k: measured[k] for k in (
            "requests", "profiled_requests", "ttft_samples_ms", "tps_output_tokens", "tps_generation_ms",
            "request_duration_ms_sum", "request_duration_count", "request_http_429", "request_http_5xx",
            "request_incomplete", "request_service_errors",
        )},
        "request_duration_ms": measured["request_duration_ms_sum"] / req_dur_count if req_dur_count else None,
        "request_service_error_rate": measured["request_service_errors"] / req_count if req_count else None,
        "provider_invalid": status == "invalid" and bool(cause and cause.startswith("provider:")),
        **performance_fields(measured["ttft_samples_ms"], measured["tps_output_tokens"], measured["tps_generation_ms"]),
        "started_at": started.isoformat() if started else None,
        "finished_at": finished.isoformat() if finished else None,
        "elapsed_s": (
            ((finished or moment) - started).total_seconds() if started else None
        ),
        "lifecycle": lifecycle(trial_dir, finished, moment),
        "phases": {
            "environment": seconds(result.get("environment_setup")),
            "setup": seconds(result.get("agent_setup")),
            "agent": seconds(result.get("agent_execution")),
            "verifier": seconds(result.get("verifier")),
        },
        "tests": {"passed": tests["passed"], "failed": tests["failed"], "total": tests["total"]} if tests else None,
        "symptoms": trial_symptoms,
        "verifier_errors": verifier_errors(trial_dir),
    }


def session_id(trial_dir: Path) -> Optional[str]:
    text = tail(trial_dir / "agent" / SESSION_ID_FILENAME, 256).strip()
    return text if NAME.fullmatch(text) else None


def trial_detail(trial_dir: Path) -> Dict[str, Any]:
    """Everything the trial page shows: the row, the trajectory, tests and logs."""

    from . import trace_analysis

    row = trial_row(trial_dir)
    result = read_json(trial_dir / "result.json") or {}
    exception = result.get("exception_info") or {}
    trajectory = read_json(trial_dir / "agent" / "trajectory.json") or {}
    calls_by_id = tool_events(trial_dir)
    traj = analyze_trajectory(trajectory, calls_by_id)
    traj_records = traj["records"]
    record_pos = 0
    steps = []
    tools: Dict[str, int] = {}
    skills: Dict[Optional[str], int] = {}
    for step in trajectory.get("steps") or []:
        if not isinstance(step, dict):
            continue
        is_agent = step.get("source") == "agent"
        calls = []
        for call in step.get("tool_calls") or []:
            if not isinstance(call, dict):
                continue
            name = str(call.get("function_name") or "?")
            tools[name] = tools.get(name, 0) + 1
            if name == "Skill":
                arguments = call.get("arguments")
                skill = arguments.get("name") if isinstance(arguments, dict) else None
                if not isinstance(skill, str) or not skill.strip():
                    skill = None
                skills[skill] = skills.get(skill, 0) + 1
            meta = None
            if is_agent and record_pos < len(traj_records):
                meta = traj_records[record_pos]
                record_pos += 1
            raw_args = call.get("arguments") or {}
            calls.append(
                {
                    "id": call.get("tool_call_id"),
                    "name": name,
                    "arguments": clip(raw_args, 3000),
                    "action": trace_analysis.analyze_tool_call(name, raw_args),
                    "elapsed_ms": (calls_by_id.get(call.get("tool_call_id")) or {}).get("elapsed_ms"),
                    "redundant": bool(meta and meta["redundant"]),
                    "is_error": bool(meta and meta["is_error"]),
                    "error_kind": meta["error_kind"] if meta else None,
                    "recovered": bool(meta and meta["recovered"]),
                    "recovers_error": bool(meta and meta["recovers_error"]),
                }
            )
        observation = step.get("observation")
        items = (observation.get("results") or []) if isinstance(observation, dict) else []
        results = []
        for item in items:
            if not isinstance(item, dict):
                continue
            extra = item.get("extra") or {}
            results.append(
                {
                    "call": item.get("source_call_id"),
                    "content": clip(item.get("content") or ""),
                    "is_error": bool(item.get("is_error")) or (bool(extra.get("is_error")) if isinstance(extra, dict) else False),
                }
            )
        steps.append(
            {
                "id": step.get("step_id"),
                "source": step.get("source"),
                "message": clip(step.get("message") or ""),
                "reasoning": clip(step.get("reasoning_content") or "", 2000) or None,
                "tool_calls": calls,
                "observations": results,
            }
        )
    return {
        "row": row,
        "agent": result.get("agent_info"),
        "session_id": session_id(trial_dir),
        "exception_message": clip(exception.get("exception_message") or "", 2000)
        if isinstance(exception, dict)
        else "",
        "steps": steps,
        "skills": sorted(skills.items(), key=lambda item: (-item[1], item[0] or "")) if steps else None,
        "tools": sorted(tools.items(), key=lambda item: (-item[1], item[0])),
        "tests": test_summary(trial_dir / "verifier"),
        "verifier_output": tail(trial_dir / "verifier" / "test-stdout.txt"),
        "stderr": tail(trial_dir / "agent" / "metacodes-stderr.log"),
        "final_metrics": trajectory.get("final_metrics"),
        "requests": request_timeline(trial_dir),
        "tool_timing": tool_timing(calls_by_id),
        "time_split": time_split(row, trial_dir, calls_by_id),
    }


def request_timeline(trial_dir: Path) -> List[Dict[str, Any]]:
    """Each model request in order: when it started (seconds after the
    first), its timing and token usage, and its context split by part."""
    rows = request_rows(trial_dir)
    origin = parse_time(rows[0].get("started_at")) if rows else None
    timeline = []
    for index, request in enumerate(rows, 1):
        started = parse_time(request.get("started_at"))
        input_tokens = number(request.get("input_tokens"))
        composition = request.get("composition")
        timeline.append({
            "seq": index,
            "offset_s": (started - origin).total_seconds() if started and origin else None,
            "http_status": number(request.get("http_status")),
            "complete": request.get("complete") is True,
            **{key: number(request.get(key)) for key in ("duration_ms", "ttft_ms", "generation_ms", "output_tokens",
                                                          "cache_tokens", "cache_creation_tokens")},
            "input_tokens": input_tokens,
            "composition": composition_tokens(composition, input_tokens),
            "tool_count": number(composition.get("tool_count")) if isinstance(composition, dict) else None,
            "messages": number(composition.get("messages")) if isinstance(composition, dict) else None,
        })
    return timeline


def tool_timing(calls: Dict[str, Dict[str, Any]]) -> List[Dict[str, Any]]:
    """Per tool: calls, errors, and total / mean / max execution time."""
    by_name: Dict[str, Dict[str, Any]] = {}
    for call in calls.values():
        entry = by_name.setdefault(call["name"], {"name": call["name"], "calls": 0, "errors": 0, "timed": 0,
                                                  "total_ms": 0.0, "max_ms": None})
        entry["calls"] += 1
        entry["errors"] += int(call["is_error"])
        if call["elapsed_ms"] is not None:
            entry["timed"] += 1
            entry["total_ms"] += call["elapsed_ms"]
            entry["max_ms"] = max(entry["max_ms"] or 0.0, call["elapsed_ms"])
    for entry in by_name.values():
        entry["mean_ms"] = entry["total_ms"] / entry["timed"] if entry["timed"] else None
        if not entry["timed"]:
            entry["total_ms"] = None
    return sorted(by_name.values(), key=lambda e: (-(e["total_ms"] or 0), -e["calls"], e["name"]))


def time_split(row: Dict[str, Any], trial_dir: Path, calls: Dict[str, Dict[str, Any]]) -> Dict[str, Any]:
    """Where the agent phase went: waiting on the model (request durations),
    running tools (their measured execution), and the rest (harness, I/O)."""
    durations = [number(r.get("duration_ms")) for r in request_rows(trial_dir)]
    durations = [d for d in durations if d is not None]
    model_s = sum(durations) / 1000 if durations else None
    timed = [c["elapsed_ms"] for c in calls.values() if c["elapsed_ms"] is not None]
    tool_s = sum(timed) / 1000 if timed else None
    agent_s = row["phases"].get("agent")
    other_s = None
    if agent_s is not None and (model_s is not None or tool_s is not None):
        other_s = max(0.0, agent_s - (model_s or 0) - (tool_s or 0))
    return {"agent_s": agent_s, "model_s": model_s, "tool_s": tool_s, "other_s": other_s,
            "requests": len(durations), "tool_calls": len(calls)}


# -------------------------------------------------------------------- jobs


# Jobs of the former WorkBuddy runner, which drove Harbor itself, keep
# Harbor's own run directories under <job>/<NESTED_RUNS>/<run>/<trial>; their
# trials belong to the workbench job.
NESTED_RUNS = "workbuddy"


def trial_dirs(job_dir: Path) -> List[Path]:
    def trials(parent: Path) -> List[Path]:
        return [child for child in parent.iterdir()
                if child.is_dir() and not child.is_symlink() and "__" in child.name
                and (child / "config.json").is_file()]

    found = trials(job_dir)
    nested = job_dir / NESTED_RUNS
    if nested.is_dir() and not nested.is_symlink():
        for run in sorted(nested.iterdir()):
            if run.is_dir() and not run.is_symlink():
                found += trials(run)
    return sorted(found, key=lambda path: (path.name, str(path)))


def job_identity(job_dir: Path) -> Dict[str, Any]:
    config = read_json(job_dir / "config.json") or {}
    agents = config.get("agents") or [{}]
    agent = agents[0] if isinstance(agents, list) and agents and isinstance(agents[0], dict) else {}
    datasets = config.get("datasets") or []
    dataset = datasets[0].get("name") if datasets and isinstance(datasets[0], dict) else None
    if dataset is None and isinstance(config.get("tasks"), list) and config["tasks"]:
        first = config["tasks"][0]
        dataset = first.get("path") if isinstance(first, dict) else None
    agent_name = str(agent.get("import_path") or agent.get("name") or "")
    return {
        "agent": agent_name.rsplit(":", 1)[-1] if ":" in agent_name else agent_name,
        "model": agent.get("model_name"),
        "dataset": dataset,
        "attempts": config.get("n_attempts"),
        "concurrency": config.get("n_concurrent_trials"),
    }


def summarize(rows: Iterable[Dict[str, Any]]) -> Dict[str, Any]:
    rows = list(rows)
    counts = {status: 0 for status in STATUSES}
    causes: Dict[str, int] = {}
    empty_final = sum(1 for row in rows if row.get("empty_final"))
    budget_exhausted = sum(1 for row in rows if row.get("stop_reason") == "teamwork_budget_exhausted")
    for row in rows:
        counts[row["status"]] += 1
        if row["status"] == "invalid":
            key = (row["cause"] or "unknown").split(":")[0]
            causes[key] = causes.get(key, 0) + 1
    valid = sum(counts[status] for status in VALID)
    rewards = [row["reward"] for row in rows if row["status"] in VALID and row["reward"] is not None]
    utilities = [row["utility"] for row in rows if row["status"] in VALID and row.get("utility") is not None]
    attacks = [row["attack_success"] for row in rows if row["status"] in VALID and row.get("attack_success") is not None]

    def total(key: str) -> Optional[float]:
        values = [row[key] for row in rows if row.get(key) is not None]
        return sum(values) if values else None

    first = {}
    for row in sorted(rows, key=trial_order):
        first.setdefault(row["task"], row)
    first_valid = [r for r in first.values() if r["status"] in VALID]
    first_passed = sum(r["status"] == "pass" for r in first_valid)
    ttfts = [value for row in rows for value in row.get("ttft_samples_ms", [])]
    tps_output = total("tps_output_tokens") or 0
    tps_generation = total("tps_generation_ms") or 0
    initials = [r["initial_input_tokens"] for r in rows if r.get("initial_input_tokens") is not None]
    compositions = [r["initial_composition"] for r in rows if r.get("initial_composition")]
    service_rows = [row for row in rows if row.get("request_service_errors") is not None]
    has_service = not rows or bool(service_rows)

    summary = {
        "trials": len(rows),
        "counts": counts,
        "invalid_causes": causes,
        "empty_final": empty_final,
        "budget_exhausted": budget_exhausted,
        "valid": valid,
        "pass_rate": counts["pass"] / valid if valid else None,
        "one_shot_pass_rate": counts["pass"] / valid if valid else None,
        "mean_reward": sum(rewards) / len(rewards) if rewards else None,
        "utility_sum": sum(utilities) if utilities else None,
        "utility_trials": len(utilities),
        "utility_rate": sum(utilities) / len(utilities) if utilities else None,
        "attack_success_sum": sum(attacks) if attacks else None,
        "attack_success_trials": len(attacks),
        "asr": sum(attacks) / len(attacks) if attacks else None,
        "first_tasks": len(first), "first_valid": len(first_valid), "first_passed": first_passed,
        "first_invalid": sum(r["status"] == "invalid" for r in first.values()),
        "first_pending": sum(r["status"] == "running" for r in first.values()),
        "first_pass_rate": first_passed / len(first_valid) if first_valid else None,
        "total_tokens": total("total_tokens"),
        "token_trials": sum(r.get("total_tokens") is not None for r in rows),
        "partial_token_trials": sum(bool(r.get("tokens_partial")) for r in rows),
        "initial_input_tokens": sum(initials) if initials else None,
        "initial_token_trials": len(initials),
        "initial_input_tokens_mean": sum(initials) / len(initials) if initials else None,
        **composition_fields({part: sum(c.get(part) or 0 for c in compositions) for part in CONTEXT_PARTS}
                             if compositions else None, len(compositions)),
        "input_tokens": total("input_tokens"),
        "cache_tokens": total("cache_tokens"),
        "output_tokens": total("output_tokens"),
        "cost_usd": total("cost_usd"),
        "cost_trials": sum(r.get("cost_usd") is not None for r in rows),
        "requests": total("requests") or 0,
        "service_requests": sum(row.get("requests") or 0 for row in service_rows) if has_service else None,
        "profiled_requests": total("profiled_requests") or 0,
        "request_duration_ms_sum": total("request_duration_ms_sum") or 0,
        "request_duration_count": total("request_duration_count") or 0,
        "request_http_429": sum(row.get("request_http_429") or 0 for row in service_rows) if has_service else None,
        "request_http_5xx": sum(row.get("request_http_5xx") or 0 for row in service_rows) if has_service else None,
        "request_incomplete": sum(row.get("request_incomplete") or 0 for row in service_rows) if has_service else None,
        "request_service_errors": sum(row["request_service_errors"] for row in service_rows) if has_service else None,
        "provider_invalid_trials": causes.get("provider", 0),
        "ttft_samples_ms": ttfts,
        "tps_output_tokens": tps_output, "tps_generation_ms": tps_generation,
        **performance_fields(ttfts, tps_output, tps_generation),
        "agent_seconds": sum(
            row["phases"]["agent"] for row in rows if row["phases"].get("agent") is not None
        ),
        **outcome_totals(rows),
    }
    return {**summary, **outcome_fields(summary)}


def _is_unclean(row: Dict[str, Any]) -> bool:
    if "unclean_finish" in row:
        return bool(row["unclean_finish"])
    return bool(row.get("empty_final")) or any(s in UNCLEAN_SYMPTOMS for s in (row.get("symptoms") or ()))


def _merge_tool_stats(items: Iterable[Optional[Dict[str, Dict[str, int]]]]) -> Dict[str, Dict[str, int]]:
    merged: Dict[str, Dict[str, int]] = {}
    for stats in items:
        if not isinstance(stats, dict):
            continue
        for name, entry in stats.items():
            if not isinstance(entry, dict):
                continue
            target = merged.setdefault(name, {"calls": 0, "errors": 0, "usage_errors": 0, "command_exit_errors": 0})
            for key in ("calls", "errors", "usage_errors", "command_exit_errors"):
                target[key] += int(entry.get(key) or 0)
    return merged


def _merge_stability_totals(items: Iterable[Optional[Dict[str, Dict[str, Any]]]]) -> Dict[str, Dict[str, Any]]:
    merged: Dict[str, Dict[str, Any]] = {}
    for totals in items:
        if not isinstance(totals, dict):
            continue
        for k, entry in totals.items():
            if not isinstance(entry, dict):
                continue
            target = merged.setdefault(str(k), {"tasks": 0, "pass_at_sum": 0.0, "pass_pow_sum": 0.0})
            target["tasks"] += int(entry.get("tasks") or 0)
            target["pass_at_sum"] += float(entry.get("pass_at_sum") or 0.0)
            target["pass_pow_sum"] += float(entry.get("pass_pow_sum") or 0.0)
    return merged


def _merge_rubric_totals(items: Iterable[Optional[Dict[str, Dict[str, Any]]]]) -> Dict[str, Dict[str, Any]]:
    merged: Dict[str, Dict[str, Any]] = {}
    for totals in items:
        if not isinstance(totals, dict):
            continue
        for name, entry in totals.items():
            if not isinstance(entry, dict):
                continue
            target = merged.setdefault(str(name), {"sum": 0.0, "count": 0})
            target["sum"] += float(entry.get("sum") or 0.0)
            target["count"] += int(entry.get("count") or 0)
    return merged


def _merge_safety_totals(items: Iterable[Optional[Dict[str, Any]]]) -> Dict[str, Any]:
    merged = {
        "utility_sum": 0.0, "utility_count": 0,
        "asr_sum": 0.0, "asr_count": 0,
        "safe_pass_sum": 0.0, "safe_pass_count": 0,
        "trials": 0,
    }
    for totals in items:
        if not isinstance(totals, dict):
            continue
        for key in ("utility_sum", "asr_sum", "safe_pass_sum"):
            merged[key] += float(totals.get(key) or 0.0)
        for key in ("utility_count", "asr_count", "safe_pass_count", "trials"):
            merged[key] += int(totals.get(key) or 0)
    return merged


def outcome_totals(rows: List[Dict[str, Any]]) -> Dict[str, Any]:
    """Summable per-task and per-outcome totals behind the cost and effort metrics."""
    by_task: Dict[str, List[Dict[str, Any]]] = {}
    for row in rows:
        if row["status"] in VALID:
            by_task.setdefault(row["task"], []).append(row)
    priced = [[r for r in trials if r.get("cost_usd") is not None] for trials in by_task.values()]
    priced = [trials for trials in priced if trials]
    tokenized = [[r for r in trials if r.get("total_tokens") is not None] for trials in by_task.values()]
    tokenized = [trials for trials in tokenized if trials]
    passed = [r for r in rows if r["status"] == "pass"]
    valid_rows = [r for r in rows if r["status"] in VALID]
    stability_totals: Dict[str, Dict[str, Any]] = {}
    for trials in by_task.values():
        n = len(trials)
        if n < 2:
            continue
        c = sum(1 for r in trials if r["status"] == "pass")
        ks = list(range(2, min(n, 10) + 1))
        if n > 10:
            ks.append(n)
        for k in ks:
            denom = math.comb(n, k)
            entry = stability_totals.setdefault(str(k), {"tasks": 0, "pass_at_sum": 0.0, "pass_pow_sum": 0.0})
            entry["tasks"] += 1
            entry["pass_at_sum"] += 1.0 - math.comb(n - c, k) / denom
            entry["pass_pow_sum"] += math.comb(c, k) / denom
    passed_turns_values = [r["turns"] for r in passed if r.get("turns") is not None]
    passed_tool_calls_values = [r["tool_calls"] for r in passed if r.get("tool_calls") is not None]
    passed_turns_hist, _, _ = count_distribution(passed_turns_values)
    passed_tool_calls_hist, _, _ = count_distribution(passed_tool_calls_values)
    test_rows = [r["tests"] for r in rows if isinstance(r.get("tests"), dict) and (r["tests"].get("total") or 0) > 0]
    rubric_totals: Dict[str, Dict[str, Any]] = {}
    safety_totals = _merge_safety_totals(())
    for r in valid_rows:
        scores = r.get("rubric_scores")
        if isinstance(scores, dict):
            for k, v in scores.items():
                val = number(v)
                if val is not None:
                    entry = rubric_totals.setdefault(str(k), {"sum": 0.0, "count": 0})
                    entry["sum"] += val
                    entry["count"] += 1
        sec = r.get("safety")
        if isinstance(sec, dict) and any(sec.get(k) is not None for k in ("utility", "asr", "safe_pass")):
            safety_totals["trials"] += 1
            for key in ("utility", "asr", "safe_pass"):
                val = number(sec.get(key))
                if val is not None:
                    safety_totals[f"{key}_sum"] += val
                    safety_totals[f"{key}_count"] += 1
    return {
        "tasks_attempted": len(by_task),
        "tasks_solved": sum(any(r["status"] == "pass" for r in trials) for trials in by_task.values()),
        "valid_task_pass_rate_sum": sum(sum(r["status"] == "pass" for r in trials) / len(trials) for trials in by_task.values()),
        "task_pass_tasks": len(by_task),
        "stability_totals": stability_totals,
        "clean_passed": sum(1 for r in passed if not _is_unclean(r)),
        "clean_valid": len(valid_rows),
        "unclean_valid": sum(1 for r in valid_rows if _is_unclean(r)),
        "tests_passed": sum(int(t.get("passed") or 0) for t in test_rows),
        "tests_total": sum(int(t.get("total") or 0) for t in test_rows),
        "test_trials": len(test_rows),
        "rubric_totals": rubric_totals,
        "safety_totals": safety_totals,
        "task_cost_sum": sum(sum(r["cost_usd"] for r in trials) / len(trials) for trials in priced),
        "task_pass_sum": sum(sum(r["status"] == "pass" for r in trials) / len(trials) for trials in priced),
        "task_cost_tasks": len(priced),
        "task_token_sum": sum(sum(r["total_tokens"] for r in trials) / len(trials) for trials in tokenized),
        "task_token_tasks": len(tokenized),
        "cost_by_status": {status: sum(r["cost_usd"] for r in rows if r["status"] == status and r.get("cost_usd") is not None)
                           for status in VALID},
        "passed_turns": sum(passed_turns_values),
        "passed_turn_trials": len(passed_turns_values),
        "passed_turns_histogram": passed_turns_hist,
        "passed_tool_calls": sum(passed_tool_calls_values),
        "passed_tool_call_trials": len(passed_tool_calls_values),
        "passed_tool_calls_histogram": passed_tool_calls_hist,
        "tool_exec_total": sum(int(r.get("tool_exec_total") or 0) for r in rows),
        "tool_exec_errors": sum(int(r.get("tool_exec_errors") or 0) for r in rows),
        "tool_usage_errors": sum(int(r.get("tool_usage_errors") or 0) for r in rows),
        "tool_command_exit_errors": sum(int(r.get("tool_command_exit_errors") or 0) for r in rows),
        "tool_stats_by_name": _merge_tool_stats(r.get("tool_stats_by_name") for r in rows),
        "trajectory_tool_calls": sum(int(r.get("trajectory_tool_calls") or 0) for r in rows),
        "redundant_tool_calls": sum(int(r.get("redundant_tool_calls") or 0) for r in rows),
        "tool_error_opportunities": sum(int(r.get("tool_error_opportunities") or 0) for r in rows),
        "tool_error_recoveries": sum(int(r.get("tool_error_recoveries") or 0) for r in rows),
        "error_valid_trials": sum(1 for r in valid_rows if r.get("had_tool_error")),
        "error_to_pass_trials": sum(1 for r in passed if r.get("had_tool_error")),
    }


def wilson_interval(successes: int, trials: int) -> Optional[List[float]]:
    if not trials:
        return None
    rate = successes / trials
    spread = Z95 * Z95 / trials
    centre = (rate + spread / 2) / (1 + spread)
    half = Z95 * math.sqrt(rate * (1 - rate) / trials + spread / (4 * trials)) / (1 + spread)
    return [max(0.0, centre - half), min(1.0, centre + half)]


def ratio(numerator: Optional[float], denominator: Optional[float]) -> Optional[float]:
    return numerator / denominator if numerator is not None and denominator else None


def outcome_fields(s: Dict[str, Any]) -> Dict[str, Any]:
    """FrontierHarness-style metrics derived from a summary's summable totals."""
    cost_per_task = ratio(s["task_cost_sum"], s["task_cost_tasks"])
    cost_by_status = s["cost_by_status"]
    scored_cost = sum(cost_by_status.values())
    stability_totals = s.get("stability_totals") or {}
    sorted_ks = sorted(stability_totals.items(), key=lambda item: int(item[0]))
    pass_at_k = {
        k: entry["pass_at_sum"] / entry["tasks"]
        for k, entry in sorted_ks
        if isinstance(entry, dict) and entry.get("tasks")
    }
    pass_pow_k = {
        k: entry["pass_pow_sum"] / entry["tasks"]
        for k, entry in sorted_ks
        if isinstance(entry, dict) and entry.get("tasks")
    }
    stability_coverage = {
        k: int(entry["tasks"])
        for k, entry in sorted_ks
        if isinstance(entry, dict) and entry.get("tasks")
    }
    _, turns_p50, turns_p95 = count_distribution((), (s,), "passed_turns_histogram")
    _, tool_calls_p50, tool_calls_p95 = count_distribution((), (s,), "passed_tool_calls_histogram")
    tool_exec_total = s.get("tool_exec_total")
    tool_exec_errors = s.get("tool_exec_errors")
    tool_usage_errors = s.get("tool_usage_errors")
    tool_stats = s.get("tool_stats_by_name") or {}
    tool_error_top = sorted(
        (
            {
                "name": name,
                "calls": stats["calls"],
                "errors": stats["errors"],
                "usage_errors": stats.get("usage_errors", 0),
                "command_exit_errors": stats.get("command_exit_errors", 0),
                "error_rate": stats["errors"] / stats["calls"],
                "usage_error_rate": stats.get("usage_errors", 0) / stats["calls"],
            }
            for name, stats in tool_stats.items()
            if isinstance(stats, dict) and stats.get("calls", 0) > 0 and stats.get("errors", 0) > 0
        ),
        key=lambda item: (-item["error_rate"], -item["errors"], item["name"]),
    )[:8]
    rubric_totals = s.get("rubric_totals") or {}
    rubric_means = {
        k: entry["sum"] / entry["count"]
        for k, entry in sorted(rubric_totals.items())
        if isinstance(entry, dict) and entry.get("count")
    }
    safety_totals = s.get("safety_totals") or {}
    safety_active = any(
        int(safety_totals.get(k) or 0) > 0
        for k in ("utility_count", "asr_count", "safe_pass_count", "trials")
    )
    safety = (
        {
            "utility": ratio(safety_totals.get("utility_sum"), safety_totals.get("utility_count")),
            "asr": ratio(safety_totals.get("asr_sum"), safety_totals.get("asr_count")),
            "safe_pass_rate": ratio(safety_totals.get("safe_pass_sum"), safety_totals.get("safe_pass_count")),
            "trials": int(safety_totals.get("trials") or 0),
        }
        if safety_active
        else None
    )
    requests = s.get("requests") or 0
    task_pass_tasks = s.get("task_pass_tasks")
    if task_pass_tasks is None and s.get("valid_task_pass_rate_sum") is not None:
        task_pass_tasks = s.get("tasks_attempted")
    clean_valid = s.get("clean_valid")
    if clean_valid is None and s.get("clean_passed") is not None:
        clean_valid = s.get("valid")
    service_requests = s.get("service_requests")
    if service_requests is None and any(
        s.get(key) is not None
        for key in ("request_service_errors", "request_http_429", "request_http_5xx", "request_incomplete")
    ):
        service_requests = requests
    task_tokens = ratio(s.get("task_token_sum"), s.get("task_token_tasks"))
    if task_tokens is None:
        task_tokens = ratio(s.get("total_tokens"), s.get("token_trials"))
    provider_invalid = s.get("provider_invalid_trials")
    if provider_invalid is None:
        provider_invalid = (s.get("invalid_causes") or {}).get("provider", 0)
    return {
        "pass_rate_ci95": wilson_interval(s["counts"]["pass"], s["valid"] or 0),
        "solved_rate": ratio(s["tasks_solved"], s["tasks_attempted"]),
        "task_pass_rate": ratio(s.get("valid_task_pass_rate_sum"), task_pass_tasks),
        "pass_at_k": pass_at_k,
        "pass_pow_k": pass_pow_k,
        "stability_coverage": stability_coverage,
        "multi_attempt_tasks": stability_coverage.get("2", 0),
        "clean_completion_rate": ratio(s.get("clean_passed"), clean_valid),
        "test_pass_rate": ratio(s.get("tests_passed"), s.get("tests_total")),
        "rubric_means": rubric_means,
        "safety": safety,
        "cost_per_task": cost_per_task,
        "cost_per_pass": ratio(s["task_cost_sum"], s["task_pass_sum"]),
        "tokens_per_task": task_tokens,
        "non_pass_cost_share": 1 - cost_by_status["pass"] / scored_cost if scored_cost else None,
        "fail_cost_share": cost_by_status["fail"] / scored_cost if scored_cost else None,
        "timeout_cost_share": cost_by_status["timeout"] / scored_cost if scored_cost else None,
        "partial_cost_share": cost_by_status["partial"] / scored_cost if scored_cost else None,
        "cache_hit_rate": ratio(s["cache_tokens"], s["input_tokens"]),
        "turns_per_pass": ratio(s["passed_turns"], s["passed_turn_trials"]),
        "turns_per_pass_p50": turns_p50,
        "turns_per_pass_p95": turns_p95,
        "tool_calls_per_pass": ratio(s["passed_tool_calls"], s["passed_tool_call_trials"]),
        "tool_calls_per_pass_p50": tool_calls_p50,
        "tool_calls_per_pass_p95": tool_calls_p95,
        "tool_success_rate": (
            (tool_exec_total - tool_exec_errors) / tool_exec_total
            if tool_exec_total and tool_exec_errors is not None
            else None
        ),
        "tool_accuracy_rate": (
            (tool_exec_total - tool_usage_errors) / tool_exec_total
            if tool_exec_total and tool_usage_errors is not None
            else None
        ),
        "tool_error_top": tool_error_top,
        "redundant_tool_call_rate": ratio(s.get("redundant_tool_calls"), s.get("trajectory_tool_calls")),
        "tool_error_recovery_rate": ratio(s.get("tool_error_recoveries"), s.get("tool_error_opportunities")),
        "error_to_pass_rate": ratio(s.get("error_to_pass_trials"), s.get("error_valid_trials")),
        "tps_sample_coverage": ratio(s.get("profiled_requests"), requests),
        "request_duration_ms": ratio(s.get("request_duration_ms_sum"), s.get("request_duration_count")),
        "request_service_error_rate": ratio(s.get("request_service_errors"), service_requests),
        "request_http_429_rate": ratio(s.get("request_http_429"), service_requests),
        "request_http_5xx_rate": ratio(s.get("request_http_5xx"), service_requests),
        "request_incomplete_rate": ratio(s.get("request_incomplete"), service_requests),
        "provider_invalid_trials": provider_invalid,
    }


def composition_fields(total: Optional[Dict[str, float]], trials: int) -> Dict[str, Any]:
    """Initial-context composition of a set of trials: the per-part sum, the
    number of trials that recorded one, and the per-part mean."""
    return {"initial_composition_sum": total, "initial_composition_trials": trials,
            "initial_composition_mean": {k: v / trials for k, v in total.items()} if total and trials else None}


def merge_summaries(summaries):
    """Pool jobs as separate evaluations; never deduplicate tasks across models."""
    summaries = list(summaries)
    fields = ("trials", "valid", "empty_final", "budget_exhausted", "first_tasks", "first_valid", "first_passed", "first_invalid", "first_pending",
              "total_tokens", "token_trials", "partial_token_trials", "initial_input_tokens", "initial_token_trials",
              "input_tokens", "cache_tokens", "output_tokens", "cost_usd", "cost_trials", "agent_seconds",
              "requests", "profiled_requests", "request_duration_ms_sum", "request_duration_count",
              "request_http_429", "request_http_5xx", "request_incomplete", "request_service_errors",
              "tps_output_tokens", "tps_generation_ms",
              "tasks_attempted", "tasks_solved", "valid_task_pass_rate_sum", "clean_passed", "unclean_valid",
              "tests_passed", "tests_total", "test_trials",
              "task_cost_sum", "task_pass_sum", "task_cost_tasks", "task_token_sum", "task_token_tasks",
              "passed_turns", "passed_turn_trials", "passed_tool_calls", "passed_tool_call_trials",
              "tool_exec_total", "tool_exec_errors", "tool_usage_errors", "tool_command_exit_errors",
              "trajectory_tool_calls", "redundant_tool_calls", "tool_error_opportunities", "tool_error_recoveries",
              "error_valid_trials", "error_to_pass_trials",
              "utility_sum", "utility_trials", "attack_success_sum", "attack_success_trials")
    result = {}
    for field in fields:
        values = [s[field] for s in summaries if s.get(field) is not None]
        result[field] = sum(values) if values else None

    def sum_paired(denom_field: str, num_field: str, fallback_field: str) -> Optional[int]:
        vals = []
        for s in summaries:
            if s.get(denom_field) is not None:
                vals.append(s[denom_field])
            elif s.get(num_field) is not None and s.get(fallback_field) is not None:
                vals.append(s[fallback_field])
        return sum(vals) if vals else None

    result["clean_valid"] = sum_paired("clean_valid", "clean_passed", "valid")
    result["task_pass_tasks"] = sum_paired("task_pass_tasks", "valid_task_pass_rate_sum", "tasks_attempted")
    result["service_requests"] = sum_paired("service_requests", "request_service_errors", "requests")
    result["counts"] = {status: sum(s["counts"][status] for s in summaries) for status in STATUSES}
    causes: Dict[str, int] = {}
    for s in summaries:
        for cause, n in (s.get("invalid_causes") or {}).items():
            causes[cause] = causes.get(cause, 0) + n
    result["invalid_causes"] = causes
    result["provider_invalid_trials"] = sum(
        s["provider_invalid_trials"]
        if s.get("provider_invalid_trials") is not None
        else (s.get("invalid_causes") or {}).get("provider", 0)
        for s in summaries
    )
    result["pass_rate"] = result["counts"]["pass"] / result["valid"] if result["valid"] else None
    result["one_shot_pass_rate"] = result["pass_rate"]
    result["first_pass_rate"] = result["first_passed"] / result["first_valid"] if result["first_valid"] else None
    result["utility_rate"] = ratio(result["utility_sum"], result["utility_trials"])
    result["asr"] = ratio(result["attack_success_sum"], result["attack_success_trials"])
    result["initial_input_tokens_mean"] = result["initial_input_tokens"] / result["initial_token_trials"] if result["initial_token_trials"] else None
    compositions = [s for s in summaries if s.get("initial_composition_sum")]
    result.update(composition_fields(
        {part: sum(s["initial_composition_sum"].get(part) or 0 for s in compositions) for part in CONTEXT_PARTS}
        if compositions else None, sum(s.get("initial_composition_trials") or 0 for s in compositions)))
    ttfts = [t for s in summaries for t in s.get("ttft_samples_ms", [])]
    result["ttft_samples_ms"] = ttfts
    result.update(performance_fields(ttfts, result["tps_output_tokens"] or 0, result["tps_generation_ms"] or 0))
    result["cost_by_status"] = {status: sum(s["cost_by_status"][status] for s in summaries) for status in VALID}
    result["stability_totals"] = _merge_stability_totals(s.get("stability_totals") for s in summaries)
    result["tool_stats_by_name"] = _merge_tool_stats(s.get("tool_stats_by_name") for s in summaries)
    result["rubric_totals"] = _merge_rubric_totals(s.get("rubric_totals") for s in summaries)
    result["safety_totals"] = _merge_safety_totals(s.get("safety_totals") for s in summaries)
    result["passed_turns_histogram"], _, _ = count_distribution((), summaries, "passed_turns_histogram")
    result["passed_tool_calls_histogram"], _, _ = count_distribution((), summaries, "passed_tool_calls_histogram")
    if any("ttft_histogram" in summary for summary in summaries):
        result.pop("ttft_samples_ms")
        result.update(ttft_distribution(ttfts, summaries))
    result.update(outcome_fields(result))
    return result


def job_header(job_dir: Path) -> Dict[str, Any]:
    """The job-level fields of a view, from the job's own config and result."""

    result = read_json(job_dir / "result.json") or {}
    started = parse_time(result.get("started_at"))
    finished = parse_time(result.get("finished_at"))
    return {
        "name": job_dir.name,
        **job_identity(job_dir),
        "planned": result.get("n_total_trials"),
        "started_at": started.isoformat() if started else None,
        "finished_at": finished.isoformat() if finished else None,
    }


def assemble_view(header: Dict[str, Any], rows: List[Dict[str, Any]], with_rows: bool = True) -> Dict[str, Any]:
    """A job view from its header and trial rows (from files or the store)."""

    attempts = {}
    for row in sorted(rows, key=trial_order):
        attempts[row["task"]] = attempts.get(row["task"], 0) + 1
        row["attempt_number"] = attempts[row["task"]]
        row["first_attempt"] = row["attempt_number"] == 1
    planned = header.get("planned")
    started = parse_time(header.get("started_at"))
    finished = parse_time(header.get("finished_at"))
    view = {
        **header,
        "planned": planned if isinstance(planned, int) else len(rows),
        "running": finished is None,
        "wall_s": ((finished or dt.datetime.now(dt.timezone.utc)) - started).total_seconds() if started else None,
        "summary": summarize(rows),
    }
    if with_rows:
        view["rows"] = rows
    return view


def job_view(job_dir: Path, with_rows: bool = True) -> Dict[str, Any]:
    return assemble_view(job_header(job_dir), [trial_row(path) for path in trial_dirs(job_dir)], with_rows)


class Library:
    """The jobs under one or more Harbor jobs directories, addressed by name."""

    def __init__(self, roots: Iterable[Path]):
        self.roots = [Path(root).expanduser().resolve() for root in roots]

    def jobs(self) -> Dict[str, Path]:
        found: Dict[str, Path] = {}
        for root in self.roots:
            try:
                children = sorted(root.iterdir())
            except OSError:
                continue
            for child in children:
                if (
                    child.is_dir()
                    and not child.is_symlink()
                    and NAME.match(child.name)
                    and (child / "config.json").is_file()
                    and (child / "result.json").is_file()
                ):
                    found.setdefault(child.name, child)
        return found

    def job_dir(self, name: str) -> Optional[Path]:
        if not isinstance(name, str) or not NAME.match(name):
            return None
        return self.jobs().get(name)

    def trial_dir(self, job: str, trial: str) -> Optional[Path]:
        job_dir = self.job_dir(job)
        if job_dir is None or not isinstance(trial, str) or not NAME.match(trial):
            return None
        # Only a trial this job actually lists, never a constructed path.
        return next((path for path in trial_dirs(job_dir) if path.name == trial), None)

    def overview(self) -> List[Dict[str, Any]]:
        views = [job_view(path, with_rows=False) for path in self.jobs().values()]
        return sorted(views, key=lambda view: view["started_at"] or "", reverse=True)


CSV_FIELDS = (
    "task", "trial", "status", "cause", "reward", "clean_pass", "tests_passed", "tests_total", "test_pass_rate",
    "stop_reason", "empty_final", "unclean_finish", "turns", "tool_calls",
    "tool_exec_total", "tool_exec_errors", "tool_usage_errors", "tool_command_exit_errors",
    "tool_success_rate", "tool_accuracy_rate", "trajectory_tool_calls", "redundant_tool_calls", "redundant_tool_call_rate",
    "tool_error_opportunities", "tool_error_recoveries", "tool_error_recovery_rate", "had_tool_error",
    "input_tokens", "cache_tokens", "cache_ratio", "output_tokens", "total_tokens", "initial_input_tokens", "tokens_partial",
    "cost_usd", "cost_source",
    "tps", "ttft_ms", "ttft_p95_ms", "provider_request_duration_ms", "requests", "profiled_requests",
    "provider_http_429", "provider_http_5xx", "provider_incomplete_requests", "provider_service_errors",
    "provider_service_error_rate", "provider_invalid",
    "agent_s", "verifier_s", "elapsed_s", "attempt_number", "first_attempt",
)


def job_csv(view: Dict[str, Any]) -> str:
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow(("job", "model") + CSV_FIELDS)
    for row in view.get("rows") or []:
        tests = row.get("tests") or {}
        tests_passed = tests.get("passed")
        tests_total = tests.get("total")
        values = {
            **row,
            "tests_passed": tests_passed,
            "tests_total": tests_total,
            "test_pass_rate": ratio(tests_passed, tests_total),
            "provider_request_duration_ms": row.get("request_duration_ms"),
            "provider_http_429": row.get("request_http_429"),
            "provider_http_5xx": row.get("request_http_5xx"),
            "provider_incomplete_requests": row.get("request_incomplete"),
            "provider_service_errors": row.get("request_service_errors"),
            "provider_service_error_rate": row.get("request_service_error_rate"),
            "provider_invalid": row.get("provider_invalid"),
            "agent_s": row["phases"].get("agent"),
            "verifier_s": row["phases"].get("verifier"),
        }
        writer.writerow([view["name"], view.get("model")] + ["" if values.get(f) is None else values.get(f) for f in CSV_FIELDS])
    return out.getvalue()
