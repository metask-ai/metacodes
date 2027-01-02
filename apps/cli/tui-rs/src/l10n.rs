use std::cell::Cell;
use std::path::Path;
use std::sync::atomic::AtomicU8;
use std::sync::atomic::Ordering;

use serde_json::Value;

include!(concat!(env!("OUT_DIR"), "/l10n.rs"));

pub const LANGUAGE_ENV: &str = "METACODES_LANG";
pub const LANGUAGE_KEY: &str = "language";
const REFUSED_VALUE_WIDTH: usize = 40;

#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Lang {
    #[default]
    En,
    ZhCn,
}

struct Texts {
    text: &'static str,
    ends: &'static [u32],
}

static CURRENT: AtomicU8 = AtomicU8::new(Lang::En as u8);

thread_local! {
    static HERE: Cell<Option<Lang>> = const { Cell::new(None) };
}

impl Texts {
    fn get(&self, index: usize) -> &'static str {
        let start = index
            .checked_sub(1)
            .map_or(0, |before| self.ends[before] as usize);
        &self.text[start..self.ends[index] as usize]
    }
}

impl Lang {
    pub fn parse(tag: &str) -> Option<Self> {
        let tag = tag.trim().to_ascii_lowercase();
        match tag.split(['-', '_', '.', '@']).next() {
            Some("en") => Some(Lang::En),
            Some("zh") => Some(Lang::ZhCn),
            _ => None,
        }
    }

    pub const fn tag(self) -> &'static str {
        match self {
            Lang::En => "en",
            Lang::ZhCn => "zh-CN",
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Lang::En => "English",
            Lang::ZhCn => "中文",
        }
    }

    fn texts(self) -> &'static Texts {
        match self {
            Lang::En => &EN,
            Lang::ZhCn => &ZH_CN,
        }
    }
}

pub fn current() -> Lang {
    HERE.get()
        .unwrap_or_else(|| match CURRENT.load(Ordering::Relaxed) {
            code if code == Lang::ZhCn as u8 => Lang::ZhCn,
            _ => Lang::En,
        })
}

pub fn set(lang: Lang) {
    CURRENT.store(lang as u8, Ordering::Relaxed);
}

pub fn with<T>(lang: Lang, body: impl FnOnce() -> T) -> T {
    struct Restore(Option<Lang>);
    impl Drop for Restore {
        fn drop(&mut self) {
            HERE.set(self.0);
        }
    }
    let _restore = Restore(HERE.replace(Some(lang)));
    body()
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Choice {
    pub lang: Lang,
    pub refused: Option<String>,
}

impl Choice {
    fn of(place: &str, tag: Option<&str>, shown: &str) -> Self {
        match tag.and_then(Lang::parse) {
            Some(lang) => Choice {
                lang,
                refused: None,
            },
            None => {
                let visible: String = shown
                    .chars()
                    .map(|c| {
                        if c.is_control() {
                            char::REPLACEMENT_CHARACTER
                        } else {
                            c
                        }
                    })
                    .collect();
                let value = crate::text::truncate_to_width(&visible, REFUSED_VALUE_WIDTH);
                Choice {
                    lang: Lang::En,
                    refused: Some(language_unsupported(&place, &format!("\"{value}\""))),
                }
            }
        }
    }
}

pub fn choose(env: Option<&str>, config: Option<(&Path, &Value)>) -> Choice {
    if let Some(tag) = env.filter(|tag| !tag.trim().is_empty()) {
        return Choice::of(LANGUAGE_ENV, Some(tag), tag);
    }
    let Some((path, root)) = config else {
        return Choice::default();
    };
    match root.get(LANGUAGE_KEY) {
        None | Some(Value::Null) => Choice::default(),
        Some(Value::String(tag)) => Choice::of(&path.display().to_string(), Some(tag), tag),
        Some(other) => Choice::of(&path.display().to_string(), None, &other.to_string()),
    }
}

pub fn chosen(state_root: Option<&Path>) -> Choice {
    let env = std::env::var_os(LANGUAGE_ENV).map(|tag| tag.to_string_lossy().into_owned());
    let config = state_root.and_then(|root| {
        let path = root.join("config.json");
        let root = serde_json::from_str(&std::fs::read_to_string(&path).ok()?).ok()?;
        Some((path, root))
    });
    choose(
        env.as_deref(),
        config.as_ref().map(|(path, root)| (path.as_path(), root)),
    )
}

pub fn here(english: &'static str) -> &'static str {
    if current() == Lang::En {
        return english;
    }
    (0..EN.ends.len())
        .find(|index| EN.get(*index) == english)
        .map_or(english, pick)
}

pub fn hook_notification(message: &str) -> Option<String> {
    if current() == Lang::En {
        return None;
    }
    let cmd = message
        .strip_prefix("PreToolUse hook `")?
        .strip_suffix("` did not run to completion; the tool call was blocked.")?;
    Some(hook_did_not_finish(&cmd))
}

pub fn notification(message: &str) -> Option<String> {
    if current() == Lang::En {
        return None;
    }
    hook_notification(message)
        .or_else(|| subagent_unsent_overrides_notice(message))
        .or_else(|| image_limit_notification(message))
}

pub fn unsent_overrides_notice(message: &str) -> Option<String> {
    if current() == Lang::En {
        return None;
    }
    let body = message.strip_prefix("Not sent on ")?.strip_suffix('.')?;
    let (route, fields) = body.split_once(": ")?;
    if route.is_empty() || fields.is_empty() {
        return None;
    }
    Some(unsent_overrides_main(&route, &fields))
}

fn subagent_unsent_overrides_notice(message: &str) -> Option<String> {
    let fields =
        message.strip_prefix("subagent request overrides not sent on this provider/model: ")?;
    if fields.is_empty() {
        return None;
    }
    Some(unsent_overrides_subagent(&fields))
}

fn is_digits(text: &str) -> bool {
    !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit())
}

fn image_limit_notification(message: &str) -> Option<String> {
    if message == english::IMAGE_LIMIT_OMITTED_ONE_SHORT {
        return Some(image_limit_omitted_one_short().to_string());
    }
    if message == english::IMAGE_LIMIT_OMITTED_MANY_SHORT {
        return Some(image_limit_omitted_many_short().to_string());
    }
    if message == english::IMAGE_LIMIT_ABORTED_SHORT {
        return Some(image_limit_aborted_short().to_string());
    }
    if message == english::IMAGE_LIMIT_REPLACED_ONE_SHORT {
        return Some(image_limit_replaced_one_short().to_string());
    }
    if message == english::IMAGE_LIMIT_REPLACED_MANY_SHORT {
        return Some(image_limit_replaced_many_short().to_string());
    }
    if let Some(rest) = message.strip_prefix(
        "image limit: replaced 1 earlier image in conversation history with a placeholder (",
    ) {
        let body = rest.strip_suffix("-byte image budget")?;
        let (bytes, budget) = body.split_once(" bytes) to fit the ")?;
        if !is_digits(bytes) || !is_digits(budget) {
            return None;
        }
        return Some(image_limit_replaced_one(&bytes, &budget));
    }
    if let Some(rest) = message.strip_prefix("image limit: replaced ") {
        let (count, rest) =
            rest.split_once(" earlier images in conversation history with placeholders (")?;
        let body = rest.strip_suffix("-byte image budget")?;
        let (bytes, budget) = body.split_once(" bytes total) to fit the ")?;
        if !is_digits(count) || !is_digits(bytes) || !is_digits(budget) {
            return None;
        }
        return Some(image_limit_replaced_many(&count, &bytes, &budget));
    }
    if let Some(rest) = message.strip_prefix(
        "request aborted: message history still exceeds request cap after clearing images (",
    ) {
        let body = rest.strip_suffix(" bytes)")?;
        let (actual, cap) = body.split_once(" bytes > ")?;
        if !is_digits(actual) || !is_digits(cap) {
            return None;
        }
        return Some(image_limit_aborted(&actual, &cap));
    }
    if let Some(rest) = message.strip_prefix("image limit: omitted image ") {
        let (ordinal, rest) = rest.split_once(" of ")?;
        if !is_digits(ordinal) {
            return None;
        }
        let body = rest.strip_suffix(" bytes)")?;
        let (rest, cap) = body.rsplit_once(" bytes (request cap ")?;
        if !is_digits(cap) {
            return None;
        }
        let (rest, budget) = rest.rsplit_once("); exceeded remaining image budget of ")?;
        if !is_digits(budget) {
            return None;
        }
        let rest = rest.strip_suffix(" bytes")?;
        let (rest, bytes) = rest.rsplit_once(", ")?;
        if !is_digits(bytes) {
            return None;
        }
        if let Some((total, inner)) = rest.split_once(" (tool_use_id=") {
            if !is_digits(total) {
                return None;
            }
            let (tool_use_id, media_type) = inner.split_once(", ")?;
            if tool_use_id.is_empty() || media_type.is_empty() {
                return None;
            }
            return Some(image_limit_omitted_one_tool(
                &ordinal,
                &total,
                &tool_use_id,
                &media_type,
                &bytes,
                &budget,
                &cap,
            ));
        }
        let (total, media_type) = rest.split_once(" (")?;
        if !is_digits(total) || media_type.is_empty() {
            return None;
        }
        return Some(image_limit_omitted_one(
            &ordinal,
            &total,
            &media_type,
            &bytes,
            &budget,
            &cap,
        ));
    }
    if let Some(rest) = message.strip_prefix("image limit: omitted ") {
        let (omitted, rest) = rest.split_once(" of ")?;
        let (total, rest) = rest.split_once(" new images (")?;
        let (bytes, rest) = rest.split_once(" bytes total, first omitted: image ")?;
        let (first_ordinal, rest) = rest.split_once(' ')?;
        let (media_type, rest) = rest.split_once("); exceeded remaining image budget of ")?;
        let (budget, rest) = rest.split_once(" bytes (request cap ")?;
        let cap = rest.strip_suffix(" bytes)")?;
        if !is_digits(omitted)
            || !is_digits(total)
            || !is_digits(bytes)
            || !is_digits(first_ordinal)
            || !is_digits(budget)
            || !is_digits(cap)
            || media_type.is_empty()
        {
            return None;
        }
        return Some(image_limit_omitted_many(
            &omitted,
            &total,
            &bytes,
            &first_ordinal,
            &media_type,
            &budget,
            &cap,
        ));
    }
    None
}

type LocalizedText = fn() -> &'static str;
type LeanRefusalReason = (&'static str, LocalizedText);

const LEAN_REFUSAL_REASONS: [LeanRefusalReason; 23] = [
    (
        english::LEAN_REFUSAL_DIGEST_MISMATCH,
        lean_refusal_digest_mismatch,
    ),
    (
        english::LEAN_REFUSAL_REATTESTATION_FAILED,
        lean_refusal_reattestation_failed,
    ),
    (
        english::LEAN_REFUSAL_CONFIGURATION_MISSING,
        lean_refusal_configuration_missing,
    ),
    (
        english::LEAN_REFUSAL_CONFIGURATION_INVALID,
        lean_refusal_configuration_invalid,
    ),
    (
        english::LEAN_REFUSAL_AUTO_DOWNLOAD_DISABLED,
        lean_refusal_auto_download_disabled,
    ),
    (
        english::LEAN_REFUSAL_CONFIG_INVALID,
        lean_refusal_config_invalid,
    ),
    (
        english::LEAN_REFUSAL_KERNEL_ENV_INVALID,
        lean_refusal_kernel_env_invalid,
    ),
    (
        english::LEAN_REFUSAL_KERNEL_STALE,
        lean_refusal_kernel_stale,
    ),
    (english::LEAN_REFUSAL_TIMEOUT, lean_refusal_timeout),
    (english::LEAN_REFUSAL_ABORTED, lean_refusal_aborted),
    (
        english::LEAN_REFUSAL_ARCHIVE_PIN_MISSING,
        lean_refusal_archive_pin_missing,
    ),
    (
        english::LEAN_REFUSAL_ARCHIVE_PIN_FORMAT_MISMATCH,
        lean_refusal_archive_pin_format_mismatch,
    ),
    (
        english::LEAN_REFUSAL_UNSUPPORTED_ARCHIVE_FORMAT,
        lean_refusal_unsupported_archive_format,
    ),
    (
        english::LEAN_REFUSAL_SOURCE_NOT_FOUND,
        lean_refusal_source_not_found,
    ),
    (
        english::LEAN_REFUSAL_SYMLINK_REFUSED,
        lean_refusal_symlink_refused,
    ),
    (
        english::LEAN_REFUSAL_REMOVE_FAILED,
        lean_refusal_remove_failed,
    ),
    (
        english::LEAN_REFUSAL_NO_WRITABLE_LOCATION,
        lean_refusal_no_writable_location,
    ),
    (
        english::LEAN_REFUSAL_CURL_UNAVAILABLE,
        lean_refusal_curl_unavailable,
    ),
    (
        english::LEAN_REFUSAL_INVALID_ARCHIVE_PIN,
        lean_refusal_invalid_archive_pin,
    ),
    (english::LEAN_REFUSAL_INVALID_URL, lean_refusal_invalid_url),
    (
        english::LEAN_REFUSAL_INTEGRITY_FAILED,
        lean_refusal_integrity_failed,
    ),
    (
        english::LEAN_REFUSAL_ARCHIVE_EXTRACT_FAILED,
        lean_refusal_archive_extract_failed,
    ),
    (
        english::LEAN_REFUSAL_INSTALL_FAILED,
        lean_refusal_install_failed,
    ),
];

fn split_rules_refusal_dir_and_reason(body: &str) -> Option<(&str, String)> {
    for (reason, localized) in LEAN_REFUSAL_REASONS {
        if let Some(dir) = body
            .strip_suffix(reason)
            .and_then(|rest| rest.strip_suffix(": "))
            && !dir.is_empty()
        {
            return Some((dir, localized().to_string()));
        }
    }
    let (dir, reason) = body.split_once(": ")?;
    if dir.is_empty() || reason.is_empty() {
        return None;
    }
    Some((dir, reason.to_string()))
}

pub fn run_error(message: &str) -> Option<String> {
    if current() == Lang::En {
        return None;
    }
    let (prefix, detail) = if message.starts_with("project rule activation refused for ") {
        ("", message)
    } else if let Some((head, rest)) = message.split_once(": ")
        && head.starts_with(|c: char| c.is_ascii_uppercase())
        && head.bytes().all(|b| b.is_ascii_alphanumeric())
        && rest.starts_with("project rule activation refused for ")
    {
        (&message[..head.len() + 2], rest)
    } else {
        return None;
    };
    let rest = detail.strip_prefix("project rule activation refused for ")?;
    if let Some(body) = rest.strip_suffix(
        "; run metacodes doctor, then metacodes lean install if the Lean component needs repair",
    ) {
        let (dir, reason) = split_rules_refusal_dir_and_reason(body)?;
        return Some(format!("{prefix}{}", rules_refused_repair(&dir, &reason)));
    }
    if let Some(body) = rest.strip_suffix("; run metacodes doctor") {
        let (dir, reason) = split_rules_refusal_dir_and_reason(body)?;
        return Some(format!("{prefix}{}", rules_refused_doctor(&dir, &reason)));
    }
    None
}

pub fn unsaved_compaction_warning(message: &str) -> Option<String> {
    if current() == Lang::En {
        return None;
    }
    let (body, retry) = match message.strip_suffix(" metacodes will try again with the next save.")
    {
        Some(rest) => (rest, true),
        None => (message, false),
    };
    let (what, rest) = if let Some(rest) = body.strip_prefix(english::COMPACT_UNSAVED_FAILED) {
        (compact_unsaved_failed(), rest)
    } else {
        let rest = body.strip_prefix(english::COMPACT_UNSAVED_WRITTEN)?;
        (compact_unsaved_written(), rest)
    };
    let tail = if retry { compact_unsaved_retry() } else { "" };
    if rest == ". The disk may be full." {
        Some(format!("{what}。{}{tail}", save_reason_disk_full()))
    } else if rest == ": permission denied." {
        Some(format!(
            "{what}：{}。{tail}",
            save_reason_permission_denied()
        ))
    } else if rest == ": the session's directory is gone." {
        Some(format!("{what}：{}。{tail}", save_reason_path_not_found()))
    } else if rest == ": the path is too long." {
        Some(format!("{what}：{}。{tail}", save_reason_path_too_long()))
    } else if rest == ": the session's files are in use." {
        Some(format!("{what}：{}。{tail}", save_reason_lock_busy()))
    } else if rest == ": out of memory." {
        Some(format!("{what}：{}。{tail}", save_reason_out_of_memory()))
    } else if rest == ": a newer version wrote the session's files." {
        Some(format!(
            "{what}：{}。{tail}",
            save_reason_unsupported_format()
        ))
    } else {
        None
    }
}

fn translate_batch_char_kind(kind: &str) -> Option<&'static str> {
    match kind {
        english::MCP_BATCH_CHAR_NUL => Some(mcp_batch_char_nul()),
        english::MCP_BATCH_CHAR_LINE_BREAK => Some(mcp_batch_char_line_break()),
        english::MCP_BATCH_CHAR_DOUBLE_QUOTE => Some(mcp_batch_char_double_quote()),
        english::MCP_BATCH_CHAR_ENV_EXPANSION => Some(mcp_batch_char_env_expansion()),
        english::MCP_BATCH_CHAR_SHELL_META => Some(mcp_batch_char_shell_meta()),
        _ => None,
    }
}

pub fn mcp_failure_detail(detail: &str) -> String {
    if current() == Lang::En || detail.is_empty() {
        return detail.to_string();
    }
    match detail {
        english::MCP_DETAIL_STARTUP_TIMEOUT => return mcp_detail_startup_timeout().to_string(),
        english::MCP_DETAIL_COMMAND_NOT_FOUND => return mcp_detail_command_not_found().to_string(),
        english::MCP_DETAIL_SPAWN_FAILED => return mcp_detail_spawn_failed().to_string(),
        english::MCP_DETAIL_EXITED_SEE_LOG => return mcp_detail_exited_see_log().to_string(),
        english::MCP_DETAIL_EXITED => return mcp_detail_exited().to_string(),
        english::MCP_DETAIL_CANCELED => return mcp_detail_canceled().to_string(),
        english::MCP_DETAIL_BATCH_EXTENDED_PREFIX => {
            return mcp_detail_batch_extended_prefix().to_string();
        }
        english::MCP_DETAIL_BATCH_RESERVED_DEVICE => {
            return mcp_detail_batch_reserved_device().to_string();
        }
        english::MCP_DETAIL_BATCH_NOT_ABSOLUTE => {
            return mcp_detail_batch_not_absolute().to_string();
        }
        english::MCP_DETAIL_BATCH_UNSUPPORTED_EXT => {
            return mcp_detail_batch_unsupported_ext().to_string();
        }
        english::MCP_DETAIL_BATCH_PATH_UTF8 => return mcp_detail_batch_path_utf8().to_string(),
        english::MCP_DETAIL_BATCH_FALLBACK => return mcp_detail_batch_fallback().to_string(),
        _ => {}
    }

    const ARG_CHAR_SUFFIX: &str = ", which cannot be passed safely through a Windows .cmd/.bat script; run `node` (or the target `.exe`) with the full `.js` script path instead, or connect over HTTP MCP for complex URLs";
    if let Some(rest) = detail
        .strip_prefix("argument #")
        .and_then(|s| s.strip_suffix(ARG_CHAR_SUFFIX))
        && let Some((index, kind)) = rest.split_once(" contains ")
        && !index.is_empty()
        && index.bytes().all(|b| b.is_ascii_digit())
        && let Some(localized_kind) = translate_batch_char_kind(kind)
    {
        return mcp_detail_batch_arg_char(&index, &localized_kind);
    }

    const PATH_CHAR_PREFIX: &str = "the Windows .cmd/.bat script path contains ";
    const PATH_CHAR_SUFFIX: &str = ", which cmd.exe cannot run safely; move it to a path without special characters or run `node` (or the target `.exe`) with the full `.js` script path instead";
    if let Some(kind) = detail
        .strip_prefix(PATH_CHAR_PREFIX)
        .and_then(|s| s.strip_suffix(PATH_CHAR_SUFFIX))
        && let Some(localized_kind) = translate_batch_char_kind(kind)
    {
        return mcp_detail_batch_path_char(&localized_kind);
    }

    const CMDLINE_LONG_PREFIX: &str = "the Windows .cmd/.bat command line (";
    const CMDLINE_LONG_SUFFIX: &str = "-character Windows limit; shorten the arguments or run `node` (or the target `.exe`) directly instead of a .cmd/.bat wrapper";
    if let Some(rest) = detail
        .strip_prefix(CMDLINE_LONG_PREFIX)
        .and_then(|s| s.strip_suffix(CMDLINE_LONG_SUFFIX))
        && let Some((actual, limit)) = rest.split_once(" UTF-16 characters) exceeds the ")
        && !actual.is_empty()
        && actual.bytes().all(|b| b.is_ascii_digit())
        && !limit.is_empty()
        && limit.bytes().all(|b| b.is_ascii_digit())
    {
        return mcp_detail_batch_cmdline_long(&actual, &limit);
    }

    const ARG_UTF8_SUFFIX: &str = " is not valid UTF-8 and cannot be passed to a Windows .cmd/.bat script; fix the encoding in the MCP server configuration";
    if let Some(index) = detail
        .strip_prefix("argument #")
        .and_then(|s| s.strip_suffix(ARG_UTF8_SUFFIX))
        && !index.is_empty()
        && index.bytes().all(|b| b.is_ascii_digit())
    {
        return mcp_detail_batch_arg_utf8(&index);
    }

    detail.to_string()
}

fn pick(index: usize) -> &'static str {
    current().texts().get(index)
}

fn fill(template: &str, values: &[(&str, &dyn std::fmt::Display)]) -> String {
    use std::fmt::Write;
    let mut out = String::with_capacity(template.len() + 32);
    let mut rest = template;
    while let Some(at) = rest.find(['{', '}']) {
        out.push_str(&rest[..at]);
        let mark = &rest[at..=at];
        let after = &rest[at + 1..];
        if let Some(escaped) = after.strip_prefix(mark) {
            out.push_str(mark);
            rest = escaped;
            continue;
        }
        let end = after.find('}').unwrap_or(after.len());
        if let Some((_, value)) = values.iter().find(|(name, _)| *name == &after[..end]) {
            let _ = write!(out, "{value}");
        }
        rest = after.get(end + 1..).unwrap_or_default();
    }
    out.push_str(rest);
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn config(language: Value) -> Value {
        json!({ "model": "m", "language": language })
    }

    fn from_config(language: Value) -> Choice {
        choose(None, Some((Path::new("config.json"), &config(language))))
    }

    #[test]
    fn a_language_tag_is_read_by_its_first_part() {
        for tag in ["zh", "zh-CN", "zh_CN.UTF-8", "ZH-Hans", "zh-TW", " zh "] {
            assert_eq!(Lang::parse(tag), Some(Lang::ZhCn), "{tag}");
        }
        for tag in ["en", "en-US", "en_GB.UTF-8"] {
            assert_eq!(Lang::parse(tag), Some(Lang::En), "{tag}");
        }
        for tag in ["", "C", "POSIX", "chinese", "zho", "fr", "-zh"] {
            assert_eq!(Lang::parse(tag), None, "{tag}");
        }
    }

    #[test]
    fn nothing_chosen_is_english_without_a_word() {
        assert_eq!(choose(None, None), Choice::default());
        assert_eq!(from_config(Value::Null), Choice::default());
        let other = json!({ "model": "m" });
        let root = Some((Path::new("config.json"), &other));
        assert_eq!(choose(Some("  "), root), Choice::default());
        assert_eq!(Choice::default().lang, Lang::En);
    }

    #[test]
    fn the_variable_is_taken_before_the_configuration() {
        let zh = config("zh-CN".into());
        let root = Some((Path::new("config.json"), &zh));
        assert_eq!(choose(None, root).lang, Lang::ZhCn);
        assert_eq!(choose(Some(""), root).lang, Lang::ZhCn);
        assert_eq!(choose(Some("en"), root).lang, Lang::En);
        let refused = choose(Some("fr"), root);
        assert_eq!(refused.lang, Lang::En);
        assert!(refused.refused.unwrap().starts_with("METACODES_LANG: "));
    }

    #[test]
    fn a_refused_language_is_named_in_one_printable_line() {
        let refused = from_config("fr\u{1b}[31m\n".into()).refused.unwrap();
        assert_eq!(
            refused,
            "config.json: language \"fr\u{fffd}[31m\u{fffd}\" is not supported; the interface stays in English. Use en or zh-CN."
        );
        let long = from_config("x".repeat(500).into()).refused.unwrap();
        assert!(long.contains(&format!("\"{}\"", "x".repeat(REFUSED_VALUE_WIDTH))));
        assert!(from_config(json!(7)).refused.unwrap().contains("\"7\""));
    }

    #[test]
    fn a_message_is_read_in_the_language_of_the_moment() {
        assert_eq!(permission_title(), "Permission required");
        with(Lang::ZhCn, || {
            assert_eq!(permission_title(), "需要你授权");
            with(Lang::En, || {
                assert_eq!(permission_title(), "Permission required")
            });
            assert_eq!(permission_title(), "需要你授权");
            let elsewhere = std::thread::spawn(permission_title).join().unwrap();
            assert_eq!(elsewhere, "Permission required");
        });
        assert_eq!(permission_title(), "Permission required");
    }

    #[test]
    fn the_language_comes_back_after_a_panic() {
        let caught = std::panic::catch_unwind(|| with(Lang::ZhCn, || panic!("inside")));
        assert!(caught.is_err());
        assert_eq!(current(), Lang::En);
    }

    #[test]
    fn a_count_picks_the_english_form_and_is_written_out() {
        assert_eq!(permission_show_all(0), "tab to show all 0 lines");
        assert_eq!(permission_show_all(1), "tab to show all 1 line");
        assert_eq!(permission_show_all(2), "tab to show all 2 lines");
        with(Lang::ZhCn, || {
            assert_eq!(permission_show_all(1), "按 tab 看全部 1 行");
            assert_eq!(permission_show_all(14), "按 tab 看全部 14 行");
        });
    }

    #[test]
    fn an_english_constant_is_shown_in_the_language_of_the_moment() {
        assert_eq!(english::PERMISSION_TITLE, "Permission required");
        assert_eq!(here(english::PERMISSION_TITLE), "Permission required");
        with(Lang::ZhCn, || {
            assert_eq!(here(english::PERMISSION_TITLE), "需要你授权");
            assert_eq!(here("a text of no table"), "a text of no table");
        });
    }

    #[test]
    fn a_value_is_written_as_it_is() {
        assert_eq!(
            permission_allow_in_project(&"{tool} {{x}} }"),
            "Yes, and allow {tool} {{x}} } in this project from now on"
        );
        assert_eq!(
            fill("{{{a}}} {b}{a}", &[("a", &1), ("b", &"二")]),
            "{1} 二1"
        );
    }

    #[test]
    fn hook_and_unsaved_compaction_warnings_translate_only_outside_english() {
        let hook_msg =
            "PreToolUse hook `./check.sh` did not run to completion; the tool call was blocked.";
        assert_eq!(hook_notification(hook_msg), None);
        with(Lang::ZhCn, || {
            assert_eq!(
                hook_notification(hook_msg).as_deref(),
                Some("钩子 `./check.sh` 没有跑完，这次工具没有执行。")
            );
            assert_eq!(hook_notification("other notice"), None);
        });

        let failed_disk = "The compaction was not saved in the session. The disk may be full. metacodes will try again with the next save.";
        let failed_perm = "The compaction was not saved in the session: permission denied. metacodes will try again with the next save.";
        let failed_gone = "The compaction was not saved in the session: the session's directory is gone. metacodes will try again with the next save.";
        let failed_long = "The compaction was not saved in the session: the path is too long. metacodes will try again with the next save.";
        let failed_busy = "The compaction was not saved in the session: the session's files are in use. metacodes will try again with the next save.";
        let failed_oom = "The compaction was not saved in the session: out of memory. metacodes will try again with the next save.";
        let written_fmt = "The compaction is saved in the session. The session's title and other details are not up to date yet: a newer version wrote the session's files.";
        assert_eq!(unsaved_compaction_warning(failed_disk), None);
        with(Lang::ZhCn, || {
            assert_eq!(
                unsaved_compaction_warning(failed_disk).as_deref(),
                Some("压缩结果没有存进会话。可能是磁盘满了。下次保存时 metacodes 会再试一次。")
            );
            assert_eq!(
                unsaved_compaction_warning(failed_perm).as_deref(),
                Some("压缩结果没有存进会话：没有权限。下次保存时 metacodes 会再试一次。")
            );
            assert_eq!(
                unsaved_compaction_warning(failed_gone).as_deref(),
                Some("压缩结果没有存进会话：会话目录不见了。下次保存时 metacodes 会再试一次。")
            );
            assert_eq!(
                unsaved_compaction_warning(failed_long).as_deref(),
                Some("压缩结果没有存进会话：路径太长。下次保存时 metacodes 会再试一次。")
            );
            assert_eq!(
                unsaved_compaction_warning(failed_busy).as_deref(),
                Some(
                    "压缩结果没有存进会话：会话文件正被别的程序占用。下次保存时 metacodes 会再试一次。"
                )
            );
            assert_eq!(
                unsaved_compaction_warning(failed_oom).as_deref(),
                Some("压缩结果没有存进会话：内存不足。下次保存时 metacodes 会再试一次。")
            );
            assert_eq!(
                unsaved_compaction_warning(written_fmt).as_deref(),
                Some(
                    "压缩结果已存进会话，但会话标题和其他信息还没更新：这个会话的文件是更新的版本写的。"
                )
            );
            assert_eq!(unsaved_compaction_warning("other warning"), None);
        });
    }

    #[test]
    fn mcp_failure_details_localize_windows_batch_rejections_and_startup_timeouts() {
        let arg_char = "argument #2 contains a batch special character (&, |, <, >, or ^), which cannot be passed safely through a Windows .cmd/.bat script; run `node` (or the target `.exe`) with the full `.js` script path instead, or connect over HTTP MCP for complex URLs";
        let cmdline_long = "the Windows .cmd/.bat command line (9000 UTF-16 characters) exceeds the 8191-character Windows limit; shorten the arguments or run `node` (or the target `.exe`) directly instead of a .cmd/.bat wrapper";
        let extended_prefix = "Windows .cmd/.bat scripts cannot be started from an extended path prefix such as \\\\?\\ or \\??\\; configure a standard drive path (for example C:\\...) or run `node` (or the target `.exe`) directly";
        let reserved_dev = "the Windows .cmd/.bat script uses a reserved Windows device name (such as CON or NUL) and cannot be executed; rename the script or run `node` (or the target `.exe`) with the full `.js` script path instead";
        let timeout = "no response before the startup timeout";

        assert_eq!(mcp_failure_detail(arg_char), arg_char);
        assert_eq!(mcp_failure_detail(timeout), timeout);

        with(Lang::ZhCn, || {
            let zh_arg = mcp_failure_detail(arg_char);
            assert!(zh_arg.contains("第 2 个参数包含批处理特殊字符"), "{zh_arg}");
            assert!(zh_arg.contains("`node`"), "{zh_arg}");
            assert!(zh_arg.contains("HTTP MCP"), "{zh_arg}");

            let zh_long = mcp_failure_detail(cmdline_long);
            assert!(zh_long.contains("9000 个 UTF-16 字符"), "{zh_long}");
            assert!(zh_long.contains("8191 个字符"), "{zh_long}");

            let zh_ext = mcp_failure_detail(extended_prefix);
            assert!(zh_ext.contains("扩展路径前缀"), "{zh_ext}");

            let zh_dev = mcp_failure_detail(reserved_dev);
            assert!(zh_dev.contains("Windows 保留设备名"), "{zh_dev}");
            assert!(zh_dev.contains("CON"), "{zh_dev}");

            let zh_timeout = mcp_failure_detail(timeout);
            assert_eq!(zh_timeout, "启动超时，未在启动时限内收到服务响应");
        });
    }
}
