from sys import float_info


SOURCE = "https://artificialanalysis.ai/zh/agents/coding-agents"


def _text(value):
    return value.strip() if isinstance(value, str) else ""


def _object(value):
    return value if isinstance(value, dict) else {}


def _metric(value, maximum=None):
    if type(value) in (int, float) and 0 <= value <= (maximum if maximum is not None else float_info.max):
        return value
    return None


def _row(raw):
    row = _object(raw)
    ident = _text(row.get("id"))
    harness = _text(_object(row.get("agent")).get("name"))
    model = _text(row.get("model_label")) or _text(_object(row.get("model")).get("name"))
    if not ident or not harness or not model:
        raise ValueError("Artificial Analysis 数据缺少结果标识、Harness 或模型")
    evaluations = row.get("evaluations")
    rewards = {}
    if isinstance(evaluations, list):
        for value in evaluations:
            ev = _object(value)
            name = _text(ev.get("name")) or _text(ev.get("slug"))
            rate = _metric(_object(ev.get("reward_hacking")).get("reward_hacking_rate"), 1)
            if name and rate is not None:
                rewards[name] = rate
    return ident, {
        "harness": harness,
        "model": model,
        "index": _metric(row.get("coding_agent_index"), 100),
        "tokens": _metric(row.get("total_tokens_per_task")),
        "cost": _metric(row.get("cost_per_task")),
        "cost_note": _text(row.get("cost_caveat")),
        "seconds": _metric(row.get("time_per_task_seconds")),
        "refusals": _metric(_object(row.get("safety")).get("refusal_rate"), 1),
        "reward_hacking": rewards,
    }


def snapshot(document):
    pages = document if isinstance(document, list) else [document]
    if not pages:
        raise ValueError("Artificial Analysis 导出为空")
    version = _text(_object(pages[0]).get("coding_agent_index_version"))
    if not version:
        raise ValueError("Artificial Analysis 导出缺少指数版本")
    seen_pages = set()
    entries = {}
    for page in pages:
        value = _object(page)
        pagination = _object(value.get("pagination"))
        number = pagination.get("page")
        if (value.get("coding_agent_index_version") != version
                or pagination.get("total_pages") != len(pages)
                or type(number) is not int or not 1 <= number <= len(pages)
                or number in seen_pages or not isinstance(value.get("data"), list)):
            raise ValueError("Artificial Analysis 导出须包含同一指数版本的完整分页")
        seen_pages.add(number)
        for raw in value["data"]:
            ident, row = _row(raw)
            if ident in entries:
                raise ValueError("Artificial Analysis 导出包含重复结果")
            entries[ident] = row
    return {"source": SOURCE, "version": version, "rows": list(entries.values())}
