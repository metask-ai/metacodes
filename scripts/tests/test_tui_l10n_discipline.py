from __future__ import annotations

import json
import re
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
CRATE = ROOT / "apps/cli/tui-rs"

LITERALS = {
    "app/dialog.rs": 1,
    "app/gateway_list.rs": 2,
    "app/model_picker.rs": 9,
    "app/next_step.rs": 1,
    "app/openrouter.rs": 0,
    "permission_mode.rs": 6,
    "term/clipboard.rs": 0,
    "transcript/tool_card.rs": 54,
    "view/dialog.rs": 0,
    "view/model_picker.rs": 2,
    "view/panel.rs": 0,
}
UNSAID = {
    "gateway.unlisted": {"reason"},
    "gateway.unread": {"reason"},
    "gateway.unread_built_in": {"reason"},
    "gateway.unread_last": {"reason"},
    "openrouter.not_downloaded": {"reason"},
    "picker.keys_unknown": {"reason"},
}
MODEL_OR_LOG = ("kernel/", "commands/macros.rs", "term/console_log.rs")

CJK = "\u3400-\u9fff"
VALUE = re.compile(r"\{([a-z][a-z_]*)\}")
FIXED = re.compile(
    r"`[^`]+`"
    r"|https?://[^\s，。）]+"
    r"|(?<![\w/}])/[a-z][a-z-]*"
    r"|(?<!\w)--[a-z][a-z-]*"
    r"|\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b"
)
STYLE = (
    (re.compile("[\u2018\u2019\u201c\u201d]"), "a curly quote; use 「」"),
    (re.compile("\u2014"), "a dash; end the sentence or use a comma"),
    (re.compile("\u2026\u2026"), "an ideographic ellipsis; use one …"),
    (re.compile(f"[{CJK}][,;:!?]"), "half-width punctuation after a Chinese character"),
    (re.compile(f"[{CJK}][A-Za-z0-9]|[A-Za-z0-9][{CJK}]"), "Chinese and Latin text without a space"),
    (re.compile("您"), "您; use 你"),
)
WORDS = re.compile(r"[A-Za-z][a-z'’]+")


def table(text: str) -> dict:
    def once(pairs):
        found = {}
        for key, value in pairs:
            if key in found:
                raise ValueError(f"{key} is written twice")
            found[key] = value
        return found

    return json.loads(text, object_pairs_hook=once)


def forms(message) -> list[str]:
    return list(message.values()) if isinstance(message, dict) else [message]


def table_problems(english: dict, chinese: dict) -> list[str]:
    problems = [f"{key}: not translated" for key in english if key not in chinese]
    problems += [f"{key}: not in en.json" for key in chinese if key not in english]
    for key, message in english.items():
        if key not in chinese:
            continue
        translated = chinese[key]
        if not isinstance(translated, str):
            problems.append(f"{key}: Chinese has one form")
            continue
        source = forms(message)[-1]
        if set(VALUE.findall(source)) - UNSAID.get(key, set()) != set(VALUE.findall(translated)):
            problems.append(f"{key}: the values differ")
        if sorted(FIXED.findall(source)) != sorted(FIXED.findall(translated)):
            problems.append(f"{key}: a command, flag, variable or address differs")
        for pattern, why in STYLE:
            if pattern.search(translated):
                problems.append(f"{key}: {why}")
    return problems


def skip_group(source: str, at: int) -> int:
    depth = 0
    while at < len(source):
        text = literal(source, at)
        if text is not None:
            at = text[1]
            continue
        if source[at] in "([{":
            depth += 1
        elif source[at] in ")]}":
            depth -= 1
            if depth == 0:
                return at + 1
        at += 1
    return at


def literal(source: str, at: int):
    if source.startswith("//", at):
        end = source.find("\n", at)
        return None, len(source) if end < 0 else end
    raw = re.compile(r'b?r(#*)"').match(source, at)
    if raw and not (at and (source[at - 1].isalnum() or source[at - 1] == "_")):
        close = '"' + raw.group(1)
        end = source.index(close, raw.end())
        return source[raw.end():end], end + len(close)
    if source[at] == '"':
        end = at + 1
        while source[end] != '"':
            end += 2 if source[end] == "\\" else 1
        return source[at + 1:end], end + 1
    char = re.compile(r"'(?:\\[^']+|[^\\'])'").match(source, at)
    if char:
        return None, char.end()
    return None


def production_texts(source: str):
    at = 0
    while at < len(source):
        if source.startswith("#[", at):
            end = skip_group(source, at + 1)
            if re.match(r"#\[(?:test\]|cfg\((?:all\()?test)", source[at:end]):
                body = re.compile(r"[{;]").search(source, end)
                end = skip_group(source, body.start()) if body and body.group() == "{" else end
            at = end
            continue
        found = literal(source, at)
        if found is None:
            at += 1
            continue
        if found[0] is not None:
            yield at, found[0]
        at = found[1]


def is_prose(text: str) -> bool:
    bare = re.sub(r"\\u\{[0-9a-fA-F]+\}|\\[^\"]", " ", text).replace('\\"', '"')
    bare = re.sub(r"\{[^{}]*\}", " ", bare).strip()
    words = WORDS.findall(bare)
    if not words or re.search(r'"\s*:', bare):
        return False
    if " " not in bare:
        return bool(re.fullmatch(r"[A-Z][a-z]+[.…!?:]?", bare))
    return len(words) >= 2


def literal_problems(root: Path, budget: dict[str, int]) -> list[str]:
    problems = []
    for name, allowed in budget.items():
        source = (root / "src" / name).read_text(encoding="utf-8")
        texts = [text for _, text in production_texts(source) if is_prose(text)]
        if len(texts) > allowed:
            problems.append(f"{name}: {len(texts)} English texts of its own, {allowed} allowed: {texts}")
        elif len(texts) < allowed:
            problems.append(f"{name}: {len(texts)} English texts are left; lower LITERALS from {allowed}")
    return problems


def reader_problems(root: Path) -> list[str]:
    problems = []
    for path in sorted((root / "src").rglob("*.rs")):
        name = path.relative_to(root / "src").as_posix()
        source = path.read_text(encoding="utf-8")
        if name.startswith(MODEL_OR_LOG) and re.search(r"\bl10n::", source):
            problems.append(f"{name}: what the model or a log reads stays English")
        for call in re.finditer(r"console_log::record\(", source):
            if "l10n::" in source[call.start():skip_group(source, call.end() - 1)]:
                problems.append(f"{name}: a log line stays English")
    return problems


class Tables(unittest.TestCase):
    def test_the_two_tables_agree(self) -> None:
        tables = [
            table((CRATE / "l10n" / name).read_text(encoding="utf-8")) for name in ("en.json", "zh-CN.json")
        ]
        self.assertEqual(table_problems(*tables), [])

    def test_a_difference_between_the_tables_is_named(self) -> None:
        english = {
            "a.b": "Run `x` with --fast or /model, {name}",
            "a.c": {"one": "{n} file in A_B", "other": "{n} files in A_B"},
            "a.d": "See https://a.test/x.",
        }
        chinese = {
            "a.b": "用 --fast 运行 `x`，或 /model，{name}",
            "a.c": "A_B 里有 {n} 个文件",
            "a.d": "见 https://a.test/x.",
        }
        self.assertEqual(table_problems(english, chinese), [])
        for key, text, why in (
            ("a.b", "用 --fast 运行 `x`，或 /model", "values differ"),
            ("a.b", "用 --quick 运行 `x`，或 /model，{name}", "command, flag"),
            ("a.b", "用 --fast 运行 `y`，或 /model，{name}", "command, flag"),
            ("a.b", "用 --fast 运行 `x`，或 /models，{name}", "command, flag"),
            ("a.c", "B_A 里有 {n} 个文件", "command, flag"),
            ("a.c", {"one": "{n} A_B", "other": "{n} A_B"}, "one form"),
            ("a.d", "见 https://b.test/x.", "command, flag"),
            ("a.d", "见“这里” https://a.test/x.", "curly quote"),
            ("a.d", "见——https://a.test/x.", "dash"),
            ("a.d", "见…… https://a.test/x.", "ellipsis"),
            ("a.d", "见, https://a.test/x.", "half-width"),
            ("a.d", "见https://a.test/x.", "without a space"),
            ("a.d", "请您见 https://a.test/x.", "您"),
        ):
            problems = table_problems(english, {**chinese, key: text})
            self.assertTrue(any(key in p and why in p for p in problems), (text, problems))
        missing = {key: text for key, text in chinese.items() if key != "a.b"}
        self.assertEqual(table_problems(english, missing), ["a.b: not translated"])
        self.assertEqual(table_problems(english, {**chinese, "a.z": "多"}), ["a.z: not in en.json"])

    def test_a_key_written_twice_is_refused(self) -> None:
        with self.assertRaisesRegex(ValueError, "a.b is written twice"):
            table('{"a.b": "x", "a.b": "y"}')


class Sources(unittest.TestCase):
    def test_moved_files_gain_no_english_of_their_own(self) -> None:
        self.assertEqual(literal_problems(CRATE, LITERALS), [])

    def test_the_model_and_the_logs_read_english(self) -> None:
        self.assertEqual(reader_problems(CRATE), [])

    def test_each_kind_of_text_is_counted_or_not(self) -> None:
        source = r'''
#[derive(Debug)]
struct A;
// "a comment is not"
const KEY: &str = "tool_name";
fn shown() {
    push("Two words"); push("Done"); push(r#"raw "quoted" words"#); push('"');
    push(format!("{count} more lines")); push("{a}: {b}"); push("{\"key\": \"some value\"}");
}
#[test]
fn a_test() { push("Not this one"); }
#[cfg(test)]
mod tests { fn x() { push("Nor this one"); } }
fn after() { push("But this one"); }
'''
        texts = [text for _, text in production_texts(source) if is_prose(text)]
        self.assertEqual(
            texts, ["Two words", "Done", 'raw "quoted" words', "{count} more lines", "But this one"]
        )

    def test_a_new_text_a_removed_one_and_a_translated_log_are_named(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name, source in {
                "view/a.rs": 'fn a() { push("Two words"); }',
                "kernel/real.rs": "fn a() { send(crate::l10n::a_b()); }",
                "view/b.rs": "fn a() { console_log::record(|| crate::l10n::a_b()); push(crate::l10n::a_b()); }",
                "view/c.rs": 'fn a() { console_log::record(|| "x".into()); push(crate::l10n::a_b()); }',
            }.items():
                path = root / "src" / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(source, encoding="utf-8")
            self.assertEqual(literal_problems(root, {"view/a.rs": 1}), [])
            self.assertIn("1 English texts of its own, 0 allowed", literal_problems(root, {"view/a.rs": 0})[0])
            self.assertIn("lower LITERALS from 2", literal_problems(root, {"view/a.rs": 2})[0])
            self.assertEqual(
                reader_problems(root),
                [
                    "kernel/real.rs: what the model or a log reads stays English",
                    "view/b.rs: a log line stays English",
                ],
            )


if __name__ == "__main__":
    unittest.main()
