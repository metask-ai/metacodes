import http.client
import json
import threading
from datetime import datetime, timezone
from sys import float_info


SOURCE = "https://artificialanalysis.ai/zh/agents/coding-agents"


def _api_page(key, page):
    connection = http.client.HTTPSConnection("artificialanalysis.ai", timeout=30)
    try:
        connection.request("GET", f"/api/v2/language/agents/coding?page={page}", headers={"x-api-key": key})
        response = connection.getresponse()
        if response.status != 200:
            raise ValueError(f"官方 API 返回 HTTP {response.status}")
        return json.load(response)
    finally:
        connection.close()


class LeaderboardSync:
    def __init__(self, root):
        self.key_file = root / "artificial-analysis.key"
        self.cache = root / "artificial-analysis-board.json"
        self.stop = threading.Event()
        self.message = ""

    def refresh(self):
        from bench.harbor.bench.runner import atomic_json
        key = self.key_file.read_text(encoding="utf-8").strip()
        if not key or not key.isascii() or not key.isprintable():
            raise ValueError("榜单 API 密钥文件格式无效")
        pages = [_api_page(key, 1)]
        count = _object(_object(pages[0]).get("pagination")).get("total_pages")
        if type(count) is not int or count < 1:
            raise ValueError("官方 API 分页无效")
        for number in range(2, count + 1):
            if self.stop.is_set():
                return
            pages.append(_api_page(key, number))
        board = snapshot(pages)
        atomic_json(self.cache, {**board, "synced_at": datetime.now(timezone.utc).isoformat()})

    def _run(self):
        while not self.stop.is_set():
            try:
                self.refresh()
                self.message = ""
            except (OSError, ValueError, http.client.HTTPException) as exc:
                self.message = str(exc) if isinstance(exc, ValueError) and str(exc).startswith("官方 API 返回 HTTP ") else "官方榜单同步失败"
            self.stop.wait(600 if self.message else 3600)

    def start(self):
        if self.key_file.is_file():
            threading.Thread(target=self._run, name="aa-leaderboard", daemon=True).start()

    def board(self):
        try:
            board = json.loads(self.cache.read_text(encoding="utf-8"))
        except FileNotFoundError:
            if not self.key_file.is_file():
                return {"source": SOURCE, "rows": [], "status": "unconfigured"}
            board = {"source": SOURCE, "rows": [], "status": "syncing", "message": "正在同步官方榜单"}
        if self.message:
            board["message"] = self.message
        return board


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
