from __future__ import annotations

import json
import re
from collections import Counter
from typing import Any, Callable, Dict, Iterable, List, Optional

SYMPTOMS = {
    "trajectory_missing": "没有留下轨迹",
    "ended_without_action": "最后无动作结束",
    "slow_first_reply": "首轮生成过长",
    "ended_after_edit": "改完未验证",
    "missing_dependency": "缺依赖",
}
LONG_GENERATION_MS = 60_000
ACTION_HEAD = 20
ACTION_TAIL = 20
COMMAND_CHARS = 160
OUTPUT_CHARS = 100
FINAL_CHARS = 400
ARGUMENT_KEYS = ("cmd", "command", "file_path", "path", "pattern")
OUTPUT_HEADER = re.compile(r"^(Chunk ID:|Wall time:|Original token count:|Output:|Process running with session ID\b)")
EXIT_CODE = re.compile(r"^(?:Process exited with code|Exit code:)\s*(-?\d+)")
CLIPPED_ARGUMENT = re.compile(r'"(?:' + "|".join(ARGUMENT_KEYS) + r')":\s*"((?:[^"\\]|\\.)*)')


def first_line(text: Any, limit: int) -> str:
    value = text if isinstance(text, str) else json.dumps(text, ensure_ascii=False)
    line = next((part.strip() for part in value.splitlines() if part.strip()), "")
    return line if len(line) <= limit else line[:limit] + "…"


def output_summary(content: Any) -> str:
    text = content if isinstance(content, str) else json.dumps(content, ensure_ascii=False)
    exit_code = None
    for line in text.splitlines():
        line = line.strip()
        matched = EXIT_CODE.match(line)
        if matched:
            exit_code = int(matched.group(1))
            continue
        if line and not OUTPUT_HEADER.match(line):
            body = first_line(line, OUTPUT_CHARS)
            return f"退出码 {exit_code}：{body}" if exit_code else body
    return f"退出码 {exit_code}" if exit_code else ""


def call_text(arguments: Any) -> str:
    if isinstance(arguments, str):
        try:
            arguments = json.loads(arguments)
        except ValueError:
            clipped = CLIPPED_ARGUMENT.search(arguments)
            if clipped is None:
                return arguments
            try:
                return json.loads('"' + clipped.group(1) + '"')
            except ValueError:
                return clipped.group(1)
    if isinstance(arguments, dict):
        for key in ARGUMENT_KEYS:
            if isinstance(arguments.get(key), str):
                return arguments[key]
    return json.dumps(arguments, ensure_ascii=False)


def actions(steps: Iterable[Dict[str, Any]]) -> List[str]:
    lines = []
    for step in steps:
        outputs = {item.get("call"): item for item in step.get("observations") or []}
        for call in step.get("tool_calls") or []:
            result = outputs.get(call.get("id"))
            outcome = ""
            if result is not None:
                outcome = " → " + ("错误 " if result.get("is_error") else "") + output_summary(result.get("content") or "")
            lines.append(f"{call.get('name')} `{first_line(call_text(call.get('arguments')), COMMAND_CHARS)}`{outcome}")
    return lines


def card(job: str, detail: Dict[str, Any]) -> Dict[str, Any]:
    row = detail.get("row") or {}
    tests = detail.get("tests") or {}
    steps = detail.get("steps") or []
    finals = [step for step in steps if step.get("source") == "agent" and (step.get("message") or "").strip()]
    return {
        "job": job,
        "trial": row.get("trial"),
        "task": row.get("task"),
        "status": row.get("status"),
        "cause": row.get("cause"),
        "reward": row.get("reward"),
        "tests": {"passed": tests.get("passed"), "total": tests.get("total")} if tests else None,
        "turns": row.get("turns"),
        "tool_calls": row.get("tool_calls"),
        "requests": row.get("requests"),
        "output_tokens": row.get("output_tokens"),
        "elapsed_s": row.get("elapsed_s"),
        "symptoms": list(row.get("symptoms") or []),
        "verifier_errors": list(row.get("verifier_errors") or []),
        "failed_tests": [f"{test.get('name')}: {first_line(test.get('message') or '', OUTPUT_CHARS)}"
                         for test in tests.get("tests") or [] if test.get("status") == "failed"],
        "long_generations": [
            {"seq": request.get("seq"), "offset_s": request.get("offset_s"),
             "output_tokens": request.get("output_tokens"), "generation_ms": request.get("generation_ms")}
            for request in detail.get("requests") or []
            if (request.get("generation_ms") or 0) >= LONG_GENERATION_MS
        ],
        "actions": actions(steps),
        "final_message": first_line(finals[-1]["message"], FINAL_CHARS) if finals else "",
        "exception": detail.get("exception_message") or "",
    }


def number(value: Optional[float], unit: str = "") -> str:
    if value is None:
        return "—"
    if abs(value) >= 1000:
        return f"{value / 1000:.1f}k{unit}"
    return f"{value:.0f}{unit}"


def symptom_names(keys: Iterable[str]) -> str:
    return "、".join(SYMPTOMS.get(key, key) for key in keys) or "无"


def render_card(item: Dict[str, Any]) -> List[str]:
    tests = item["tests"]
    reward = "—" if item["reward"] is None else f"{item['reward']:.2f}"
    head = (f"### {item['job']} · {item['trial']}：{item['status']}"
            + (f"（{item['cause']}）" if item["cause"] else "")
            + f"，reward {reward}"
            + (f"，测试 {tests['passed']}/{tests['total']}" if tests else ""))
    lines = [head, "",
             f"- 轮次 {item['turns'] if item['turns'] is not None else '—'}，工具调用 "
             f"{item['tool_calls'] if item['tool_calls'] is not None else '—'}，模型请求 {item['requests'] or 0}，"
             f"输出 {number(item['output_tokens'])} token，用时 {number(item['elapsed_s'], 's')}",
             f"- 症状：{symptom_names(item['symptoms'])}"]
    if item["exception"]:
        lines.append(f"- 异常：{first_line(item['exception'], OUTPUT_CHARS)}")
    if item["verifier_errors"]:
        lines.append(f"- 判分报错类型：{'、'.join(item['verifier_errors'])}")
    lines += [f"- 失败测试：{name}" for name in item["failed_tests"]]
    if item["long_generations"]:
        lines.append("- 长生成：" + "；".join(
            f"#{g['seq']} +{number(g['offset_s'], 's')} 输出 {number(g['output_tokens'])} token 用时 {number((g['generation_ms'] or 0) / 1000, 's')}"
            for g in item["long_generations"]))
    calls = item["actions"]
    if calls:
        lines += ["", f"动作（共 {len(calls)} 次）："]
        shown = list(enumerate(calls, 1))
        if len(calls) > ACTION_HEAD + ACTION_TAIL:
            shown = shown[:ACTION_HEAD] + [(None, f"…省略 {len(calls) - ACTION_HEAD - ACTION_TAIL} 次…")] + shown[-ACTION_TAIL:]
        lines += [f"{index}. {text}" if index else text for index, text in shown]
    if item["final_message"]:
        lines += ["", f"最终回复：{item['final_message']}"]
    return lines + [""]


def render_cards(cards: List[Dict[str, Any]]) -> str:
    lines: List[str] = []
    for task in sorted({item["task"] for item in cards}, key=str):
        lines += [f"## {task}", ""]
        for item in cards:
            if item["task"] == task:
                lines += render_card(item)
    return "\n".join(lines).rstrip() + "\n"


def symptom_summary(job: Dict[str, Any]) -> Dict[str, Any]:
    rows = job.get("rows") or []
    counts: Counter = Counter()
    tasks: Dict[str, List[str]] = {}
    for row in rows:
        for key in row.get("symptoms") or []:
            counts[key] += 1
            tasks.setdefault(key, [])
            if row.get("task") not in tasks[key]:
                tasks[key].append(row.get("task"))
    return {"job": job.get("name"), "trials": len(rows),
            "symptoms": [{"symptom": key, "label": SYMPTOMS.get(key, key), "trials": count, "tasks": sorted(tasks[key])}
                         for key, count in counts.most_common()]}


def render_summary(summary: Dict[str, Any]) -> str:
    lines = [f"## {summary['job']}（{summary['trials']} 个 trial）", ""]
    if not summary["symptoms"]:
        return "\n".join(lines + ["没有发现症状。", ""])
    lines += ["| 症状 | trial 数 | 涉及任务 |", "|---|---|---|"]
    lines += [f"| {item['label']} | {item['trials']} | {', '.join(item['tasks'])} |" for item in summary["symptoms"]]
    return "\n".join(lines + [""])


def collect(job_view: Callable[[str], Optional[Dict[str, Any]]], trial_view: Callable[[str, str], Optional[Dict[str, Any]]],
            jobs: List[str], tasks: List[str], trials: List[str]) -> Dict[str, Any]:
    views = []
    for name in jobs:
        view = job_view(name)
        if view is None:
            raise ValueError("没有这个作业：" + name)
        views.append(view)
    if not tasks and not trials:
        return {"summaries": [symptom_summary(view) for view in views]}
    cards = []
    for view in views:
        for row in view.get("rows") or []:
            if (tasks and row.get("task") not in tasks) or (trials and row.get("trial") not in trials):
                continue
            detail = trial_view(view["name"], row["trial"])
            if detail is not None:
                cards.append(card(view["name"], detail))
    if not cards:
        raise ValueError("没有符合条件的 trial")
    return {"cards": cards}


EXPLAIN_RUBRIC = """下面是一个 coding agent 在评测任务上若干次尝试的摘要卡片（结果、测试、长生成、每次工具调用一行、最终回复）。
请只依据卡片内容分析，卡片里没有的信息就说没有，不要猜测或编造：

1. 每次尝试：结果的直接原因（引用卡片里的失败测试、报错或具体动作）；浪费时间或步骤的地方；漏掉的检查；离通过还差什么。
2. 跨尝试比较：通过的尝试做对了什么；失败尝试的共同原因；哪些问题出在 agent（harness）本身、可以由 agent 改进，哪些取决于模型或任务。

用中文回答，简洁，先给结论再给依据。"""


def explain_prompt(cards: List[Dict[str, Any]]) -> str:
    return EXPLAIN_RUBRIC + "\n\n" + render_cards(cards)


def render(value: Dict[str, Any]) -> str:
    if "summaries" in value:
        return "\n".join(render_summary(summary) for summary in value["summaries"])
    return render_cards(value["cards"])
