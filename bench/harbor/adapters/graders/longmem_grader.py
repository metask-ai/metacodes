from __future__ import annotations

import argparse
import collections
import json
import re
import string
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

MAX_ANSWER_CHARS = 4000
_ARTICLES = re.compile(r"\b(a|an|the)\b")
_PUNCT = set(string.punctuation)
_PREFIX = re.compile(r"^(?:final\s+answer|answer)\s*[:\-]\s*", re.IGNORECASE)
_ABSTENTION_PATTERNS = (
    re.compile(r"\b(?:cannot|can't|unable to)\s+(?:answer|determine|tell|confirm|know)\b", re.IGNORECASE),
    re.compile(r"\b(?:not|no)\s+(?:have\s+)?(?:enough\s+|sufficient\s+)?information\b", re.IGNORECASE),
    re.compile(r"\b(?:do|does|did)\s+not\s+have\s+(?:enough|sufficient|any)?\s*information\b", re.IGNORECASE),
    re.compile(r"\b(?:don't|doesn't|didn't)\s+have\s+(?:enough|sufficient|any)?\s*information\b", re.IGNORECASE),
    re.compile(r"\b(?:not|never)\s+(?:mentioned|stated|provided|specified|discussed|recorded)\b", re.IGNORECASE),
    re.compile(r"\b(?:does|do|did)\s+not\s+(?:mention|state|contain|provide|specify)\b", re.IGNORECASE),
    re.compile(r"\b(?:doesn't|don't|didn't)\s+(?:mention|state|contain|provide|specify)\b", re.IGNORECASE),
    re.compile(r"\b(?:unanswerable|unknown|insufficient\s+information|no\s+record)\b", re.IGNORECASE),
    re.compile(r"(?:无法回答|无法确定|信息不足|没有提到|未提及|没有相关记录|不知道)"),
)


def normalize(text: str) -> str:
    cleaned = _PREFIX.sub("", text.strip()).lower()
    cleaned = "".join(" " if ch in _PUNCT else ch for ch in cleaned)
    cleaned = _ARTICLES.sub(" ", cleaned)
    return " ".join(cleaned.split())


def is_abstention(text: str) -> bool:
    return any(pattern.search(text) for pattern in _ABSTENTION_PATTERNS)


def token_f1(prediction: str, gold: str) -> float:
    pred_tokens = prediction.split()
    gold_tokens = gold.split()
    if not pred_tokens or not gold_tokens:
        return 0.0
    common = collections.Counter(pred_tokens) & collections.Counter(gold_tokens)
    same = sum(common.values())
    if same == 0:
        return 0.0
    precision = same / len(pred_tokens)
    recall = same / len(gold_tokens)
    return 2.0 * precision * recall / (precision + recall)


def read_answer(path: Path) -> Optional[str]:
    try:
        raw = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    lines = [line.strip() for line in raw.strip().splitlines() if line.strip()]
    if not lines:
        return None
    return " ".join(lines)[:MAX_ANSWER_CHARS].strip()


def match_gold(prediction_norm: str, gold_norm: str) -> Tuple[bool, float]:
    if not prediction_norm or not gold_norm:
        return False, 0.0
    if prediction_norm == gold_norm:
        return True, 1.0
    score = token_f1(prediction_norm, gold_norm)
    gold_tokens = gold_norm.split()
    if len(gold_tokens) <= 4:
        pattern = r"\b" + re.escape(gold_norm) + r"\b"
        if re.search(pattern, prediction_norm):
            return True, max(score, 0.85)
        return False, score
    return score >= 0.75, score


def grade(spec_path: Path, answer_path: Path) -> Tuple[int, Dict[str, object]]:
    spec = json.loads(spec_path.read_text(encoding="utf-8"))
    abstention = bool(spec.get("abstention"))
    answer = read_answer(answer_path)
    if answer is None:
        return 0, {"error": "no answer was submitted", "abstention": abstention}
    if abstention:
        matched = is_abstention(answer)
        return (1 if matched else 0), {
            "answer": answer,
            "abstention": True,
            "abstained": matched,
        }
    golds = [str(spec["answer"])] + [str(a) for a in (spec.get("aliases") or [])]
    norm_golds = [g for g in (normalize(item) for item in golds) if g]
    pred_norm = normalize(answer)
    best_f1 = 0.0
    matched = False
    for gold in norm_golds:
        ok, f1 = match_gold(pred_norm, gold)
        if f1 > best_f1:
            best_f1 = f1
        if ok:
            matched = True
    return (1 if matched else 0), {
        "answer": answer,
        "normalized": pred_norm,
        "abstention": False,
        "f1": round(best_f1, 4),
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--spec", type=Path, required=True)
    parser.add_argument("--answer", type=Path, required=True)
    parser.add_argument("--reward", type=Path, required=True)
    parser.add_argument("--details", type=Path)
    args = parser.parse_args(argv)
    reward, details = grade(args.spec, args.answer)
    args.reward.parent.mkdir(parents=True, exist_ok=True)
    args.reward.write_text("%d\n" % reward, encoding="utf-8")
    if args.details:
        args.details.parent.mkdir(parents=True, exist_ok=True)
        args.details.write_text(json.dumps(details, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    print("reward=%d" % reward)
    return 0


if __name__ == "__main__":
    sys.exit(main())
