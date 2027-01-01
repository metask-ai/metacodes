#[path = "../../build/l10n.rs"]
mod generator;

use generator::generate;

fn refused(english: &str, chinese: &str) -> String {
    generate(english, chinese).expect_err("the messages are refused")
}

#[test]
fn a_message_becomes_a_function_that_takes_its_values() {
    let source = generate(
        r#"{"a.plain": "Hi", "a.valued": "{b} then {a}, {b}", "a.counted": {"one": "{n} {what}", "other": "{n} {what}s"}, "b.counted": {"one": "x", "other": "xs"}}"#,
        r#"{"a.plain": "你好", "a.valued": "先 {a} 后 {b}", "a.counted": "{n} 个 {what}", "b.counted": "x"}"#,
    )
    .unwrap();
    for function in [
        "pub fn a_plain() -> &'static str { pick(2) }",
        "pub mod english {\npub const A_PLAIN: &str = \"Hi\";\n}",
        "pub fn a_valued(b: &dyn std::fmt::Display, a: &dyn std::fmt::Display) -> String { fill(pick(3), &[(\"b\", b), (\"a\", a)]) }",
        "pub fn a_counted(n: u64, what: &dyn std::fmt::Display) -> String { fill(pick(usize::from(n != 1)), &[(\"n\", &n), (\"what\", what)]) }",
        "pub fn b_counted(n: u64) -> String { fill(pick(usize::from(n != 1) + 4), &[(\"n\", &n)]) }",
    ] {
        assert!(source.contains(function), "{function}\n{source}");
    }
}

#[test]
fn a_message_without_a_translation_is_shown_in_english() {
    let source = generate(
        r#"{"a.b": "Only here", "a.c": "Both"}"#,
        r#"{"a.c": "都有"}"#,
    )
    .unwrap();
    assert!(
        source
            .contains(r#"static ZH_CN: Texts = Texts { text: "Only here都有", ends: &[9, 15] };"#),
        "{source}"
    );
}

#[test]
fn doubled_braces_are_one_brace_in_a_text_without_values() {
    let source = generate(r#"{"a.b": "{{x}}"}"#, r#"{"a.b": "{{x}}"}"#).unwrap();
    assert!(source.contains(r#"text: "{x}""#), "{source}");
}

#[test]
fn messages_the_program_could_not_show_stop_the_build() {
    let same = r#"{"a.b": "x"}"#;
    for (english, chinese, why) in [
        (r#"{"a.b": 1}"#, "{}", "a.b is neither a text nor a pair"),
        (
            r#"{"a.b": {"other": "x"}}"#,
            "{}",
            "a.b is neither a text nor a pair",
        ),
        (r#"{"ab": "x"}"#, "{}", "ab is not of the form"),
        (r#"{"a.B": "x"}"#, "{}", "a.B is not of the form"),
        (
            r#"{"a.b_c": "x", "a.b.c": "y"}"#,
            "{}",
            "another key both become a_b_c",
        ),
        (r#"{"a.b": "{x"}"#, "{}", "unmatched {"),
        (r#"{"a.b": "x}"}"#, "{}", "unmatched }"),
        (r#"{"a.b": "{X}"}"#, "{}", "unmatched {"),
        (r#"{"a.b": "{n}"}"#, "{}", "a.b has no value named n"),
        (same, r#"{"a.c": "x"}"#, "zh-CN: a.c is not in en"),
        (
            same,
            r#"{"a.b": "{who}"}"#,
            "zh-CN: a.b has no value named who",
        ),
        (
            same,
            r#"{"a.b": {"one": "x", "other": "y"}}"#,
            "zh-CN: a.b is counted and en is not",
        ),
        ("{", "{}", "en: "),
    ] {
        let got = refused(english, chinese);
        assert!(got.contains(why), "{why}\n{got}");
    }
}
