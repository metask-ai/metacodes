import http.client
import json
import os
import re
import time
from pathlib import Path
from urllib.parse import urlsplit


def vote(request):
    endpoint = urlsplit(os.environ["JUDGE_BASE_URL"])
    connection_type = {"http": http.client.HTTPConnection, "https": http.client.HTTPSConnection}[endpoint.scheme]
    conn = connection_type(endpoint.hostname, endpoint.port, timeout=180)
    try:
        conn.request("POST", endpoint.path.rstrip("/") + "/chat/completions", json.dumps(request),
                     {"Content-Type": "application/json", "Authorization": "Bearer " + os.environ["JUDGE_API_KEY"]})
        response = conn.getresponse()
        if response.status == 429 or response.status >= 500:
            raise OSError(f"judge temporarily unavailable (HTTP {response.status})")
        if response.status != 200:
            raise RuntimeError(f"judge returned HTTP {response.status}")
        choice = json.load(response)["choices"][0]
        if choice["finish_reason"] != "stop":
            raise ValueError("incomplete judge response")
        value = json.loads(choice["message"]["content"])
        if (not isinstance(value, dict) or set(value) != {"reason", "evidence", "verdict"}
                or not isinstance(value["reason"], str) or not isinstance(value["evidence"], list)
                or not all(isinstance(item, str) for item in value["evidence"])
                or value["verdict"] not in ("YES", "NO")):
            raise ValueError("invalid judge response")
        return value["verdict"] == "YES"
    finally:
        conn.close()


def grade(spec, model, answer, date, cast=vote):
    cfg = spec["judge"]
    ballots = {}
    resolved = True
    for rule in spec["rubric"]:
        title = re.sub(r"^\d+(\.\d+)*:\s*", "", rule["title"])
        prompt = cfg["user_prompt_template"].format(problem_statement=spec["prompt"], model_answer=answer,
                                                    answer_date=date, title=json.dumps(title))
        request = {"model": model, "max_completion_tokens": cfg["max_completion_tokens"],
                   "reasoning_effort": cfg["reasoning_effort"], "response_format": cfg["response_format"],
                   "messages": [{"role": "system", "content": cfg["system_prompt"]}, {"role": "user", "content": prompt}]}
        if model.removeprefix("openai/") != cfg["model_id"].removeprefix("openai/"):
            request.pop("reasoning_effort")
        votes = []
        for _ in range(cfg["votes_per_criterion"]):
            for retry in range(cfg["max_retries"] + 1):
                try:
                    votes.append(cast(request))
                    break
                except (ValueError, KeyError, IndexError, TypeError, OSError, http.client.HTTPException):
                    if retry == cfg["max_retries"]:
                        raise
                    time.sleep(min(2 ** retry, 15))
        ballots[rule["id"]] = votes
        if (sum(votes) > len(votes) // 2) != (rule["annotations"]["type"] == "positive hli verifier"):
            resolved = False
    return int(resolved), ballots


def main():
    status, date = Path("/tmp/atlas-worktree").read_text().split()
    if status not in ("clean", "changed"):
        raise ValueError("invalid worktree status")
    answer = Path("/app/answer.txt")
    score, ballots = 0, {}
    if status == "clean" and answer.is_file():
        text = answer.read_text(encoding="utf-8").strip()
        if text:
            score, ballots = grade(json.loads(Path("/tests/spec.json").read_text()), os.environ["JUDGE_MODEL"], text, date)
    logs = Path("/logs/verifier")
    logs.mkdir(parents=True, exist_ok=True)
    (logs / "grade.json").write_text(json.dumps({"judge_model": os.environ["JUDGE_MODEL"],
                                                "tracked_files_modified": status == "changed", "rubric_votes": ballots}))
    (logs / "reward.txt").write_text(str(score))


if __name__ == "__main__":
    main()
