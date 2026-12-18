use ratatui::style::Style;
use ratatui::text::Span;
use serde_json::Value;
use unicode_width::UnicodeWidthStr;

use super::cell::Logical;
use super::cell::Wrap;
use crate::path_style::PathStyle;
use crate::text::markdown::HlState;
use crate::text::markdown::Spans;
use crate::text::markdown::highlight_code_line;
use crate::view::color;
use crate::view::theme;

pub const MAX_OUTPUT_LINES: usize = 10;
pub const MCP_TOOL_PREFIX: &str = "mcp__";
const ARG_SUMMARY_COLS: usize = 60;
const GUTTER_COLS: usize = 5;
const REPLACEMENT_CHAR: &str = "\u{FFFD}";
const MCP_TRUNCATION_NOTE: &str = "\n[MCP error truncated: original_bytes=";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Policy {
    HiddenAll,
    StartOnly,
    Progress,
    LiveBash,
    LiveRead,
    LiveSearch,
    Write,
    Edit,
    ApplyPatch,
    BashOutput,
    WebFetch,
    Agent,
    TaskConfirmation,
    JsonSummary,
    Mcp,
    GenericLive,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Opts {
    pub cols: u16,
    pub verbose: bool,
    pub transcript: bool,
}

const JSON_TOOLS: [&str; 15] = [
    "NotebookEdit",
    "KillShell",
    "Monitor",
    "CronCreate",
    "CronDelete",
    "CronList",
    "EnterWorktree",
    "ExitWorktree",
    "PushNotification",
    "ListMcpResourcesTool",
    "ReadMcpResourceTool",
    "ToolSearch",
    "KgRemember",
    "KgRecall",
    "KgContext",
];

pub fn classify(name: &str) -> Policy {
    match name {
        "AskUserQuestion" | "Skill" | "TaskGet" | "TaskList" | "TaskOutput" | "TaskBatch" => {
            Policy::HiddenAll
        }
        "Task" => Policy::StartOnly,
        "TaskCreate" | "TaskUpdate" | "TaskStop" => Policy::TaskConfirmation,
        "WebSearch" => Policy::Progress,
        "Bash" => Policy::LiveBash,
        "Read" => Policy::LiveRead,
        "Grep" | "Glob" => Policy::LiveSearch,
        "Write" => Policy::Write,
        "Edit" => Policy::Edit,
        "ApplyPatch" => Policy::ApplyPatch,
        "BashOutput" => Policy::BashOutput,
        "WebFetch" => Policy::WebFetch,
        "Agent" => Policy::Agent,
        _ if JSON_TOOLS.contains(&name) => Policy::JsonSummary,
        _ if name.starts_with(MCP_TOOL_PREFIX) => Policy::Mcp,
        _ => Policy::GenericLive,
    }
}

pub fn result_hidden(name: &str) -> bool {
    matches!(classify(name), Policy::HiddenAll | Policy::StartOnly)
}

pub fn show_start_card(name: &str) -> bool {
    !matches!(classify(name), Policy::HiddenAll | Policy::TaskConfirmation)
}

pub fn display_name(name: &str) -> &str {
    match name {
        "WebSearch" => "Web Search",
        "Edit" => "Update",
        _ => name,
    }
}

pub fn has_progress_card(name: &str) -> bool {
    classify(name) == Policy::Progress
}

pub fn uses_live_card(name: &str) -> bool {
    matches!(
        classify(name),
        Policy::LiveBash
            | Policy::LiveRead
            | Policy::LiveSearch
            | Policy::Mcp
            | Policy::GenericLive
            | Policy::ApplyPatch
    )
}

fn commits_call_with_result(name: &str) -> bool {
    matches!(
        classify(name),
        Policy::Mcp | Policy::GenericLive | Policy::ApplyPatch
    )
}

pub fn uses_dynamic_card(name: &str) -> bool {
    has_progress_card(name) || uses_live_card(name)
}

pub fn running_title(name: &str) -> String {
    match name {
        "Bash" => "Running 1 shell command…".into(),
        "Read" => "Reading 1 file…".into(),
        "Grep" => "Searching for 1 pattern…".into(),
        "Glob" => "Finding files…".into(),
        _ => display_name(name).into(),
    }
}

pub fn done_title(name: &str, content: &str) -> String {
    match name {
        "Bash" => "Ran 1 shell command".into(),
        "Read" => "Read 1 file".into(),
        "Grep" => "Searched for 1 pattern".into(),
        "Glob" => {
            let n = content.matches("\\n").count();
            if n > 0 {
                format!("Found {n} file{}", if n == 1 { "" } else { "s" })
            } else {
                "Found files".into()
            }
        }
        _ => display_name(name).into(),
    }
}

fn not_run_title(name: &str) -> Option<&'static str> {
    match name {
        "Bash" => Some("Did not run 1 shell command"),
        "Read" => Some("Did not read 1 file"),
        "Grep" => Some("Did not search for 1 pattern"),
        "Glob" => Some("Did not look for files"),
        _ => None,
    }
}

fn not_finished_title(name: &str) -> Option<&'static str> {
    match name {
        "Bash" => Some("Did not finish 1 shell command"),
        "Read" => Some("Did not finish reading 1 file"),
        "Grep" => Some("Did not finish searching for 1 pattern"),
        "Glob" => Some("Did not finish looking for files"),
        _ => None,
    }
}

pub fn is_aborted(content: &str) -> bool {
    extract_field(content, "code").is_some_and(|code| code.eq_ignore_ascii_case("aborted"))
}

pub const TOOL_INTERRUPTED: &str = "Interrupted · What should metacodes do instead?";

fn pattern(key: &str) -> String {
    format!("\"{key}\":")
}

pub fn extract_field<'a>(args: &'a str, key: &str) -> Option<&'a str> {
    let at = args.find(&pattern(key))? + key.len() + 3;
    let rest = args[at..].trim_start_matches([' ', '\t']);
    let body = rest.strip_prefix('"')?;
    string_body(body)
}

fn string_body(body: &str) -> Option<&str> {
    let b = body.as_bytes();
    let mut p = 0;
    while p < b.len() {
        if b[p] == b'\\' {
            p += 2;
            continue;
        }
        if b[p] == b'"' {
            return Some(&body[..p]);
        }
        p += 1;
    }
    None
}

fn extract_json_string<'a>(args: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{key}\"");
    let at = args.find(&pat)? + pat.len();
    let rest = args[at..].trim_start_matches([' ', '\t', ':']);
    string_body(rest.strip_prefix('"')?)
}

pub fn extract_number(args: &str, key: &str) -> Option<i64> {
    let at = args.find(&pattern(key))? + key.len() + 3;
    let rest = args[at..].trim_start_matches([' ', '\t']);
    let end = rest
        .char_indices()
        .find(|&(i, c)| !(c.is_ascii_digit() || (i == 0 && c == '-')))
        .map_or(rest.len(), |(i, _)| i);
    rest[..end].parse().ok()
}

fn extract_unsigned(args: &str, key: &str) -> Option<u64> {
    let at = args.find(&pattern(key))? + key.len() + 3;
    let rest = args[at..].trim_start_matches([' ', '\t']);
    let end = rest
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(rest.len());
    rest[..end].parse().ok()
}

fn extract_raw<'a>(args: &'a str, key: &str) -> Option<&'a str> {
    let at = args.find(&pattern(key))? + key.len() + 3;
    let rest = args[at..].trim_start_matches([' ', '\t']);
    let end = rest.find([',', '}', ' ']).unwrap_or(rest.len());
    if end == 0 { None } else { Some(&rest[..end]) }
}

pub fn json_unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        let Some(e) = chars.next() else {
            out.push('\\');
            break;
        };
        match e {
            'n' => out.push('\n'),
            't' => out.push('\t'),
            'r' => out.push('\r'),
            '"' => out.push('"'),
            '\\' => out.push('\\'),
            '/' => out.push('/'),
            'u' => match unit(&mut chars) {
                Some(high @ 0xD800..=0xDBFF) => {
                    let mut ahead = chars.clone();
                    let low = (ahead.next() == Some('\\') && ahead.next() == Some('u'))
                        .then(|| unit(&mut ahead))
                        .flatten()
                        .filter(|low| (0xDC00..=0xDFFF).contains(low));
                    match low {
                        Some(low) => {
                            chars = ahead;
                            let code = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
                            out.push(char::from_u32(code).unwrap_or('\u{FFFD}'));
                        }
                        None => out.push('\u{FFFD}'),
                    }
                }
                Some(code) => out.push(char::from_u32(code).unwrap_or('\u{FFFD}')),
                None => out.push('\u{FFFD}'),
            },
            other => out.push(other),
        }
    }
    out
}

fn unit(chars: &mut std::iter::Peekable<std::str::Chars<'_>>) -> Option<u32> {
    let mut code = 0u32;
    for _ in 0..4 {
        let digit = chars.peek()?.to_digit(16)?;
        chars.next();
        code = code * 16 + digit;
    }
    Some(code)
}

pub fn printable_text(text: &str) -> String {
    let mut out = String::new();
    append_printable(&mut out, text);
    out
}

pub fn append_printable(out: &mut String, text: &str) {
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\r' && chars.peek() == Some(&'\n') {
            continue;
        }
        let cp = c as u32;
        let control = (cp < 0x20 && c != '\n' && c != '\t') || (0x7f..0xa0).contains(&cp);
        if control {
            out.push_str(REPLACEMENT_CHAR);
        } else {
            out.push(c);
        }
    }
}

fn first_line(s: &str) -> &str {
    s.split('\n').next().unwrap_or("")
}

fn basename(p: &str) -> &str {
    PathStyle::HOST.file_name(p)
}

pub fn truncate(s: &str, max: usize, ellipsis: &str) -> String {
    if s.width() <= max {
        return s.to_string();
    }
    let ell = ellipsis.width();
    if max < ell {
        return String::new();
    }
    let want = max - ell;
    let mut cols = 0;
    let mut end = 0;
    for (i, ch) in s.char_indices() {
        let w = unicode_width::UnicodeWidthChar::width(ch).unwrap_or(0);
        if cols + w > want {
            break;
        }
        cols += w;
        end = i + ch.len_utf8();
    }
    format!("{}{ellipsis}", &s[..end])
}

fn json_text(value: &Value) -> String {
    serde_json::to_string(value).unwrap_or_default()
}

fn arg_summary(args: &str) -> String {
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(args) else {
        return String::new();
    };
    let mut summary = String::new();
    for (key, value) in &map {
        if !summary.is_empty() {
            summary.push_str(", ");
        }
        append_printable(&mut summary, key);
        summary.push_str(": ");
        summary.push_str(&json_text(value));
    }
    truncate(&summary, ARG_SUMMARY_COLS, "…")
}

fn patch_files_summary(args: &str) -> String {
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(args) else {
        return String::new();
    };
    let Some(Value::String(patch)) = map.get("patch") else {
        return String::new();
    };
    let mut names = String::new();
    for line in patch.split('\n') {
        let path = ["*** Add File: ", "*** Update File: ", "*** Delete File: "]
            .iter()
            .find_map(|m| line.strip_prefix(m));
        let Some(path) = path else { continue };
        if !names.is_empty() {
            names.push_str(", ");
        }
        append_printable(&mut names, basename(path.trim_matches([' ', '\t', '\r'])));
    }
    truncate(&names, ARG_SUMMARY_COLS, "…")
}

pub fn header_arg(name: &str, args: &str) -> String {
    let policy = classify(name);
    match policy {
        Policy::Mcp | Policy::GenericLive => return arg_summary(args),
        Policy::ApplyPatch => return patch_files_summary(args),
        Policy::LiveBash => {
            if let Some(cmd) = extract_field(args, "command") {
                return first_line(&json_unescape(cmd)).to_string();
            }
        }
        Policy::LiveRead | Policy::Edit | Policy::Write => {
            if let Some(p) =
                extract_field(args, "file_path").or_else(|| extract_field(args, "path"))
            {
                return basename(p).to_string();
            }
        }
        Policy::JsonSummary if name == "NotebookEdit" => {
            if let Some(p) =
                extract_field(args, "file_path").or_else(|| extract_field(args, "path"))
            {
                return basename(p).to_string();
            }
        }
        Policy::LiveSearch => {
            if let Some(p) = extract_field(args, "pattern") {
                return p.to_string();
            }
        }
        Policy::WebFetch => {
            if let Some(u) = extract_field(args, "url") {
                return u.to_string();
            }
        }
        Policy::Progress => {
            if let Some(q) = extract_field(args, "query") {
                return format!("\"{q}\"");
            }
        }
        Policy::StartOnly | Policy::Agent => {
            if let Some(d) =
                extract_field(args, "subagent_type").or_else(|| extract_field(args, "description"))
            {
                return d.to_string();
            }
        }
        _ => {}
    }
    String::new()
}

pub fn preview(name: &str, args: &str) -> String {
    if commits_call_with_result(name) {
        return header_arg(name, args);
    }
    let policy = classify(name);
    match policy {
        Policy::LiveBash => {
            if let Some(cmd) = extract_field(args, "command") {
                return format!("$ {}", first_line(&json_unescape(cmd)));
            }
        }
        Policy::LiveRead => {
            if let Some(p) =
                extract_field(args, "file_path").or_else(|| extract_field(args, "path"))
            {
                return basename(p).to_string();
            }
        }
        Policy::Edit | Policy::Write => {
            if let Some(p) =
                extract_field(args, "file_path").or_else(|| extract_field(args, "path"))
            {
                return format!("± {p}");
            }
        }
        Policy::JsonSummary if name == "NotebookEdit" => {
            if let Some(p) =
                extract_field(args, "file_path").or_else(|| extract_field(args, "path"))
            {
                return format!("± {p}");
            }
        }
        Policy::LiveSearch => {
            if let Some(p) = extract_field(args, "pattern") {
                return match extract_field(args, "path") {
                    Some(path) => format!("pattern: \"{p}\", path: \"{path}\""),
                    None => format!("pattern: \"{p}\""),
                };
            }
        }
        Policy::WebFetch => {
            if let Some(u) = extract_field(args, "url") {
                return format!("↗ {u}");
            }
        }
        Policy::Progress => {
            if let Some(q) = extract_field(args, "query") {
                return format!("\"{q}\"");
            }
        }
        Policy::StartOnly | Policy::Agent => {
            let st = extract_field(args, "subagent_type").unwrap_or("general-purpose");
            return match extract_field(args, "description") {
                Some(d) => format!("◆ {st} subagent: {d}"),
                None => format!("◆ {st} subagent"),
            };
        }
        _ => {}
    }
    String::new()
}

fn header(title: &str) -> Logical {
    Logical::spans(
        "⏺ ",
        "  ",
        theme::accent(),
        vec![Span::raw(title.to_string())],
        Wrap::Char,
    )
}

pub fn start_lines(name: &str, input: &str) -> Vec<Logical> {
    let arg = header_arg(name, input);
    let title = if arg.is_empty() {
        display_name(name).to_string()
    } else {
        format!("{}({arg})", display_name(name))
    };
    vec![header(&title)]
}

type Body = Vec<Spans>;

fn line(body: &mut Body, text: &str, style: Style) {
    body.push(vec![Span::styled(text.to_string(), style)]);
}

fn gutter(body: Body) -> Vec<Logical> {
    body.into_iter()
        .enumerate()
        .map(|(i, spans)| {
            let lead = if i == 0 { "  ⎿  " } else { "     " };
            Logical::spans(lead, "     ", theme::dim(), spans, Wrap::Char)
        })
        .collect()
}

pub fn result_lines(
    name: &str,
    input: &str,
    content: &str,
    is_error: bool,
    elapsed_ms: u64,
    opts: Opts,
) -> Vec<Logical> {
    if !is_error && result_hidden(name) {
        return Vec::new();
    }
    let mut out = Vec::new();
    if opts.transcript {
        let mut head = start_lines(name, input);
        let (glyph, style) = header_icon(name, content, is_error);
        if let Some(first) = head.first_mut() {
            first.spans.push(Span::raw(" "));
            first.spans.push(Span::styled(
                format!("{glyph} {:.1}s", elapsed_ms as f64 / 1000.0),
                style,
            ));
        }
        out.extend(head);
    }
    if !content.is_empty() {
        let mut body = Body::new();
        result_body(name, content, is_error, elapsed_ms, opts, &mut body);
        out.extend(gutter(body));
    }
    out
}

fn header_icon(name: &str, content: &str, is_error: bool) -> (&'static str, Style) {
    if !is_error && name == "Bash" {
        if content.contains("\"auto_backgrounded\":true") {
            return ("⏺", theme::warn());
        }
        if extract_number(content, "exit_code").is_some_and(|c| c != 0) {
            return ("✗", theme::danger());
        }
    }
    if is_error {
        ("✗", theme::danger())
    } else {
        ("✓", theme::success())
    }
}

fn bg_job_line(name: &str, content: &str) -> Option<String> {
    if name != "Bash" {
        return None;
    }
    let jid = extract_field(content, "job_id")?;
    let started = extract_field(content, "status").is_some();
    let auto = content.contains("\"auto_backgrounded\":true");
    if !started && !auto {
        return None;
    }
    Some(if auto {
        format!("▶ moved to background job {jid} (exceeded 15s)")
    } else {
        format!("▶ background job {jid}")
    })
}

pub fn live_done_lines(
    name: &str,
    input: &str,
    content: &str,
    is_error: bool,
    elapsed_ms: u64,
    opts: Opts,
) -> Vec<Logical> {
    if commits_call_with_result(name) {
        let mut out = start_lines(name, input);
        out.extend(result_lines(
            name, input, content, is_error, elapsed_ms, opts,
        ));
        return out;
    }
    let denied = is_error && content.contains("\"code\":\"permission_denied\"");
    let aborted = is_error && is_aborted(content);
    let title = match (
        not_run_title(name).filter(|_| denied),
        not_finished_title(name).filter(|_| aborted),
    ) {
        (Some(words), _) | (None, Some(words)) => words.to_string(),
        (None, None) => done_title(name, content),
    };
    let mut out = vec![header(&title)];
    let mut body = Body::new();
    if name == "BashOutput"
        && let Some(summary) = bash_output_summary(content)
    {
        line(&mut body, &summary, theme::dim());
        out.extend(gutter(body));
        return out;
    }
    if let Some(bg) = bg_job_line(name, content) {
        line(&mut body, &bg, theme::dim());
        out.extend(gutter(body));
        return out;
    }
    let preview = preview(name, input);
    if !preview.is_empty() {
        for l in preview.split('\n') {
            line(
                &mut body,
                l.strip_prefix("  ").unwrap_or(l),
                Style::default(),
            );
        }
        out.extend(gutter(body));
    }
    out
}

pub fn live_card_lines(name: &str, input: &str, progress: Option<&str>, width: u16) -> Vec<Spans> {
    let inner = if width > 8 { width as usize - 8 } else { 30 };
    let live = uses_live_card(name);
    let title = if live {
        running_title(name)
    } else {
        display_name(name).to_string()
    };
    let second = if live {
        preview(name, input)
    } else {
        progress
            .filter(|p| !p.is_empty())
            .unwrap_or("Searching…")
            .to_string()
    };
    vec![
        vec![
            Span::styled("⏺", theme::accent()),
            Span::raw(format!(" {title}")),
        ],
        vec![
            Span::raw("  "),
            Span::styled("⎿", theme::dim()),
            Span::raw(" "),
            Span::raw(crate::text::truncate_to_width(&second, inner).to_string()),
        ],
    ]
}

fn result_body(
    name: &str,
    content: &str,
    is_error: bool,
    elapsed_ms: u64,
    opts: Opts,
    out: &mut Body,
) {
    if let Some(hidden) = hidden_output_line(content).filter(|_| !is_error) {
        line(out, &hidden, theme::dim());
        return;
    }
    let policy = classify(name);
    match policy {
        Policy::Mcp => return mcp_result(content, is_error, opts, out),
        Policy::GenericLive => return generic_tool_result(content, is_error, opts, out),
        _ => {}
    }
    if is_error {
        return error_body(content, opts, out);
    }
    match policy {
        Policy::Write => {
            let path = extract_field(content, "file_path")
                .or_else(|| extract_field(content, "path"))
                .unwrap_or("");
            let n = count_written_lines(content);
            if n > 0 && !path.is_empty() {
                line(
                    out,
                    &format!(
                        "Wrote {n} line{} to {}",
                        if n == 1 { "" } else { "s" },
                        basename(path)
                    ),
                    Style::default(),
                );
            }
            edit_diff(content, opts, true, out)
        }
        Policy::Edit => edit_diff(content, opts, false, out),
        Policy::ApplyPatch => {
            let a = extract_unsigned(content, "added").unwrap_or(0);
            let m = extract_unsigned(content, "modified").unwrap_or(0);
            let d = extract_unsigned(content, "deleted").unwrap_or(0);
            line(
                out,
                &format!("Applied patch: {a} added, {m} modified, {d} deleted"),
                Style::default(),
            );
            edit_diff(content, opts, false, out)
        }
        Policy::JsonSummary if name == "NotebookEdit" => {
            if extract_json_string(content, "gitDiff").is_some() {
                let mode = extract_json_string(content, "mode").unwrap_or("edit");
                let path = extract_field(content, "path")
                    .or_else(|| extract_field(content, "file_path"))
                    .unwrap_or("notebook");
                line(
                    out,
                    &format!("{mode} cell in {}", basename(path)),
                    Style::default(),
                );
                return edit_diff(content, opts, false, out);
            }
            json_tool_summary(name, content, opts, out)
        }
        Policy::LiveSearch => {
            let count = content.split('\n').filter(|l| !l.trim().is_empty()).count();
            line(
                out,
                &format!(
                    "Found {count} {}",
                    if count == 1 { "result" } else { "results" }
                ),
                theme::success(),
            );
            if opts.verbose || opts.transcript {
                generic_fold(content, opts, out);
            }
        }
        Policy::LiveRead => {
            let first = first_line(content);
            let summary = if first.contains("image") || first.contains("PDF") {
                first.to_string()
            } else {
                let mut lines = content.matches('\n').count();
                if !content.is_empty() && !content.ends_with('\n') {
                    lines += 1;
                }
                format!("Read {lines} {}", if lines == 1 { "line" } else { "lines" })
            };
            line(out, &summary, theme::dim());
            if opts.verbose || opts.transcript {
                generic_fold(content, opts, out);
            }
        }
        Policy::Progress => {
            let n = content
                .matches("Web search results for query")
                .count()
                .max(1);
            line(
                out,
                &format!("Did {n} search{}", if n == 1 { "" } else { "es" }),
                theme::success(),
            );
            if opts.verbose || opts.transcript {
                generic_fold(content, opts, out);
            }
        }
        Policy::WebFetch => {
            let bytes = extract_number(content, "bytes")
                .or_else(|| extract_number(content, "original_bytes"));
            let recoverable = content.contains("\"projection\":\"artifact\"")
                && content.contains("\"tool\":\"ReadArtifact\"");
            let text = match bytes {
                Some(b) if recoverable => {
                    format!("Received {b} bytes (full result available via ReadArtifact)")
                }
                Some(b) => format!("Received {b} bytes"),
                None => "Fetched".to_string(),
            };
            line(out, &text, theme::success());
            if (opts.verbose || opts.transcript)
                && let Some(body) = extract_field(content, "content")
            {
                generic_fold(&json_unescape(body), opts, out);
            }
        }
        Policy::JsonSummary => json_tool_summary(name, content, opts, out),
        Policy::LiveBash => bash_result(content, opts, out),
        Policy::BashOutput => bash_output_result(content, opts, out),
        Policy::TaskConfirmation | Policy::Agent => task_result(name, content, elapsed_ms, out),
        _ => generic_fold(content, opts, out),
    }
}

fn error_body(content: &str, opts: Opts, out: &mut Body) {
    if is_aborted(content) {
        line(out, TOOL_INTERRUPTED, theme::dim());
        return;
    }
    let human = extract_field(content, "detail")
        .filter(|d| !d.is_empty())
        .or_else(|| extract_field(content, "message").filter(|m| !m.is_empty()));
    if let Some(text) = human {
        for l in json_unescape(text).split('\n') {
            line(out, l, theme::danger());
        }
        return;
    }
    let trimmed = content.trim();
    if trimmed.starts_with('{') || trimmed.starts_with('[') {
        line(out, "[tool error]", theme::danger());
        return;
    }
    generic_fold(&json_unescape(content), opts, out);
}

fn generic_fold(text: &str, opts: Opts, out: &mut Body) {
    let limit = if opts.verbose || opts.transcript {
        usize::MAX
    } else {
        MAX_OUTPUT_LINES
    };
    let lines: Vec<&str> = text.split('\n').collect();
    let total = if text.ends_with('\n') {
        lines.len() - 1
    } else {
        lines.len()
    };
    for l in lines.iter().take(total.min(limit)) {
        line(out, l, Style::default());
    }
    if total > limit {
        line(out, &format!("… +{} lines", total - limit), theme::dim());
    }
}

pub const HIDDEN_OUTPUT_PREFIX: &str = "Output hidden: this command read a stored password.";

pub fn hidden_output_line(content: &str) -> Option<String> {
    let rest = content.strip_prefix(HIDDEN_OUTPUT_PREFIX)?;
    let state = if let Some(code) = rest
        .strip_prefix(" Exit code ")
        .and_then(|tail| tail.split('.').next())
        .and_then(|digits| digits.parse::<i64>().ok())
    {
        format!("exit {code}")
    } else if rest.contains("It was stopped") {
        "stopped".to_string()
    } else {
        "running".to_string()
    };
    Some(format!("Output hidden: read a stored password ({state})"))
}

fn bash_result(content: &str, opts: Opts, out: &mut Body) {
    if let Some(bg) = bg_job_line("Bash", content) {
        line(out, &bg, theme::dim());
        return;
    }
    let stdout = extract_field(content, "stdout");
    let stderr = extract_field(content, "stderr");
    let exit = extract_number(content, "exit_code");
    if stdout.is_none() && exit.is_none() {
        return generic_fold(content, opts, out);
    }
    let mut printed = false;
    if let Some(so) = stdout.filter(|s| !s.is_empty()) {
        let dec = json_unescape(so);
        let trimmed = dec.trim_matches('\n');
        if !trimmed.is_empty() {
            generic_fold(trimmed, opts, out);
            printed = true;
        }
    }
    if let Some(se) = stderr.filter(|s| !s.is_empty()) {
        let dec = json_unescape(se);
        let trimmed = dec.trim_matches('\n');
        if !trimmed.is_empty() {
            line(out, "stderr:", theme::dim());
            generic_fold(trimmed, opts, out);
            printed = true;
        }
    }
    if let Some(code) = exit.filter(|c| *c != 0) {
        line(out, &format!("exit {code}"), theme::danger());
        printed = true;
    }
    if !printed {
        line(out, "(no output)", theme::dim());
    }
}

fn bash_output_summary(content: &str) -> Option<String> {
    let job = extract_field(content, "job_id")?;
    let status = extract_field(content, "status")?;
    let mut s = format!("job {job} · {status}");
    if let Some(code) = extract_number(content, "exit_code") {
        s.push_str(&format!(" {code}"));
    }
    if let Some(raw) = extract_field(content, "stdout") {
        s.push_str(&format!(" · +{} B stdout", json_unescape(raw).len()));
    }
    if let Some(raw) = extract_field(content, "stderr") {
        s.push_str(&format!(" · +{} B stderr", json_unescape(raw).len()));
    }
    if let Some(waited) = extract_number(content, "waited_ms").filter(|w| *w > 0) {
        s.push_str(&format!(" · waited {:.1}s", waited as f64 / 1000.0));
    }
    Some(s)
}

fn bash_output_result(content: &str, opts: Opts, out: &mut Body) {
    let Some(summary) = bash_output_summary(content) else {
        return generic_fold(content, opts, out);
    };
    line(out, &summary, theme::dim());
    let mut printed = false;
    if let Some(raw) = extract_field(content, "stdout") {
        let dec = json_unescape(raw);
        let trimmed = dec.trim_matches('\n');
        if !trimmed.is_empty() {
            generic_fold(trimmed, opts, out);
            printed = true;
        }
    }
    if let Some(raw) = extract_field(content, "stderr") {
        let dec = json_unescape(raw);
        let trimmed = dec.trim_matches('\n');
        if !trimmed.is_empty() {
            line(out, "stderr:", theme::dim());
            generic_fold(trimmed, opts, out);
            printed = true;
        }
    }
    if printed && let Some(code) = extract_number(content, "exit_code").filter(|c| *c != 0) {
        line(out, &format!("exit {code}"), theme::danger());
    }
}

fn fmt_tokens_k(n: i64) -> String {
    if n < 1000 {
        n.to_string()
    } else {
        format!("{:.1}k", n as f64 / 1000.0)
    }
}

fn task_result(name: &str, content: &str, elapsed_ms: u64, out: &mut Body) {
    if name == "TaskCreate" {
        let id = extract_field(content, "id").unwrap_or("?");
        let subject = extract_field(content, "subject").unwrap_or("");
        line(
            out,
            &format!("✓ created task #{id}: {subject}"),
            theme::dim(),
        );
        return;
    }
    if name == "Task" || name == "Agent" {
        let st = extract_field(content, "subagent_type").unwrap_or("subagent");
        if let Some(jid) = extract_field(content, "agent_job_id") {
            line(
                out,
                &format!("◆ {st} subagent started ({jid})"),
                theme::dim(),
            );
            return;
        }
        if extract_field(content, "final_text").is_some()
            || extract_number(content, "tool_calls").is_some()
        {
            let tc = extract_number(content, "tool_calls").unwrap_or(0);
            let tokens = extract_number(content, "tokens").unwrap_or(0);
            let mut s = format!("Done ({tc} tool use{}", if tc == 1 { "" } else { "s" });
            if tc > 0 && tokens > 0 {
                s.push_str(&format!(" · {} tokens", fmt_tokens_k(tokens)));
            }
            if elapsed_ms > 0 {
                s.push_str(&format!(" · {}s", (elapsed_ms + 500) / 1000));
            }
            s.push(')');
            line(out, &s, theme::dim());
            return;
        }
    }
    if content.contains("\"ok\":true") {
        let msg = if content.contains("\"deleted\":true") {
            "task deleted"
        } else if content.contains("\"closed\":true")
            || content.contains("\"status\":\"completed\"")
        {
            "task completed"
        } else {
            "task updated"
        };
        line(out, &format!("✓ {msg}"), theme::dim());
        return;
    }
    generic_fold(content, Opts::default(), out);
}

fn count_written_lines(content: &str) -> usize {
    let Some(diff) = extract_json_string(content, "gitDiff") else {
        return 0;
    };
    json_unescape(diff)
        .split('\n')
        .filter(|l| l.starts_with('+') && !l.starts_with("+++"))
        .count()
}

fn lang_from_path(path: &str) -> &'static str {
    let Some(dot) = path.rfind('.') else {
        return "";
    };
    match &path[dot + 1..] {
        "zig" => "zig",
        "py" => "python",
        "js" => "js",
        "ts" => "ts",
        "jsx" => "jsx",
        "tsx" => "tsx",
        "rs" => "rust",
        "go" => "go",
        "c" | "h" => "c",
        "cpp" | "cc" | "hpp" => "cpp",
        "java" => "java",
        "sh" | "bash" => "bash",
        "json" => "json",
        _ => "",
    }
}

fn leading_uint(s: &str) -> Option<usize> {
    let end = s.find(|c: char| !c.is_ascii_digit()).unwrap_or(s.len());
    s[..end].parse().ok()
}

fn edit_diff(content: &str, opts: Opts, plain: bool, out: &mut Body) {
    let Some(diff) = extract_json_string(content, "gitDiff") else {
        return generic_fold(content, opts, out);
    };
    let diff = json_unescape(diff);
    let path = extract_field(content, "file_path")
        .or_else(|| extract_field(content, "path"))
        .unwrap_or("");
    let lang = extract_field(content, "lang").unwrap_or_else(|| lang_from_path(path));
    let limit = if opts.verbose || opts.transcript {
        usize::MAX
    } else {
        MAX_OUTPUT_LINES
    };
    let cap = color::capability();
    let syn = color::syntax();
    let (mut old_ln, mut new_ln) = (0usize, 0usize);
    let (mut shown, mut total) = (0usize, 0usize);
    let lines: Vec<&str> = diff.split('\n').collect();
    let count = if diff.ends_with('\n') {
        lines.len() - 1
    } else {
        lines.len()
    };
    for l in &lines[..count] {
        if l.starts_with("+++") || l.starts_with("---") {
            continue;
        }
        if l.starts_with("@@") {
            if let Some(dash) = l.find('-') {
                old_ln = leading_uint(&l[dash + 1..]).unwrap_or(old_ln);
            }
            if let Some(plus) = l.find('+') {
                new_ln = leading_uint(&l[plus + 1..]).unwrap_or(new_ln);
            }
            continue;
        }
        let kind = l.as_bytes().first().copied().unwrap_or(b' ');
        total += 1;
        if shown >= limit {
            continue;
        }
        let num = if kind == b'-' { old_ln } else { new_ln };
        let body = if l.is_empty() { "" } else { &l[1..] };
        let mut spans: Spans = Vec::new();
        let num_span = Span::styled(format!("{num:>4} "), theme::dim());
        let mut st = HlState::default();
        if plain {
            let content = if matches!(kind, b'+' | b'-' | b' ') {
                body
            } else {
                l
            };
            spans.push(num_span);
            highlight_code_line(content, lang, &mut st, Style::default(), &mut spans, &syn);
        } else {
            let bg = match kind {
                b'+' => color::diff_add_bg(cap),
                b'-' => color::diff_del_bg(cap),
                _ => None,
            };
            let with_bg = |s: Style| match bg {
                Some(c) => s.bg(c),
                None => s,
            };
            let sign_style = match kind {
                b'+' => theme::success(),
                b'-' => theme::danger(),
                _ => theme::dim(),
            };
            spans.push(Span::styled(num_span.content, with_bg(theme::dim())));
            spans.push(Span::styled(
                (kind as char).to_string(),
                with_bg(sign_style),
            ));
            let base = if kind == b'-' {
                with_bg(color::DIM)
            } else {
                with_bg(Style::default())
            };
            highlight_code_line(body, lang, &mut st, base, &mut spans, &syn);
            if bg.is_some() && opts.cols > 5 {
                let avail = opts.cols as usize - 5;
                let used = 6 + body.width();
                if used < avail {
                    spans.push(Span::styled(
                        " ".repeat(avail - used),
                        with_bg(Style::default()),
                    ));
                }
            }
        }
        out.push(spans);
        match kind {
            b'+' => new_ln += 1,
            b'-' => old_ln += 1,
            _ => {
                old_ln += 1;
                new_ln += 1;
            }
        }
        shown += 1;
    }
    if total > limit {
        line(out, &format!("… +{} lines", total - limit), theme::dim());
    }
}

fn mcp_result_text(output: &str) -> Option<String> {
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(output) else {
        return None;
    };
    let Some(Value::Array(items)) = map.get("content") else {
        return None;
    };
    let mut text = String::new();
    for item in items {
        let Value::Object(item) = item else { continue };
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        let kind = match item.get("type") {
            Some(Value::String(t)) => t.as_str(),
            _ => "content",
        };
        if kind == "text"
            && let Some(Value::String(t)) = item.get("text")
        {
            append_printable(&mut text, t);
            continue;
        }
        text.push('[');
        append_printable(&mut text, kind);
        text.push(']');
    }
    Some(text)
}

fn folded_text(text: &str, opts: Opts, out: &mut Body) {
    if (opts.cols as usize) <= GUTTER_COLS + 1 || opts.verbose || opts.transcript {
        return generic_fold(text, opts, out);
    }
    let capped: Vec<String> = text
        .split('\n')
        .map(|l| truncate(l, opts.cols as usize - GUTTER_COLS, "…"))
        .collect();
    generic_fold(&capped.join("\n"), opts, out);
}

fn mcp_result(content: &str, is_error: bool, opts: Opts, out: &mut Body) {
    if is_error {
        let text = mcp_error_text(content);
        let first = text.as_deref().map(first_line).unwrap_or("");
        if first.is_empty() {
            return error_body(content, opts, out);
        }
        return line(out, first, theme::danger());
    }
    match mcp_result_text(content) {
        Some(text) => folded_text(&text, opts, out),
        None => {
            let trimmed = content.trim();
            if trimmed.is_empty() || trimmed.starts_with('{') || trimmed.starts_with('[') {
                return;
            }
            let mut plain = String::new();
            append_printable(&mut plain, content);
            folded_text(&plain, opts, out);
        }
    }
}

fn mcp_error_text(content: &str) -> Option<String> {
    if let Some(direct) = mcp_result_text(content) {
        return Some(direct);
    }
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(content) else {
        return None;
    };
    let Some(Value::Object(failure)) = map.get("error") else {
        return None;
    };
    let Some(Value::String(detail)) = failure.get("detail") else {
        return None;
    };
    let detail = match detail.rfind(MCP_TRUNCATION_NOTE) {
        Some(at) => &detail[..at],
        None => detail.as_str(),
    };
    if let Some(text) = mcp_result_text(detail) {
        return Some(text);
    }
    if !detail.trim_start().starts_with('{') {
        return None;
    }
    let mut search = 0;
    while let Some(rel) = detail[search..].find("\"text\"") {
        search += rel + 6;
        let rest = detail[search..].trim_start_matches([' ', '\t']);
        let Some(rest) = rest.strip_prefix(':') else {
            continue;
        };
        let rest = rest.trim_start_matches([' ', '\t']);
        let Some(rest) = rest.strip_prefix('"') else {
            continue;
        };
        let raw = string_body(rest).unwrap_or(rest);
        let decoded = json_unescape(raw);
        let mut text = String::new();
        append_printable(&mut text, first_line(&decoded));
        return Some(text);
    }
    None
}

fn generic_tool_result(content: &str, is_error: bool, opts: Opts, out: &mut Body) {
    if is_error {
        if extract_field(content, "detail").is_some() || extract_field(content, "message").is_some()
        {
            let mut body = Body::new();
            error_body(content, opts, &mut body);
            for spans in body {
                let mut text = String::new();
                append_printable(&mut text, &crate::text::markdown::plain(&spans));
                line(out, &text, theme::danger());
            }
            return;
        }
        let mut text = String::new();
        readable(&mut text, content.trim());
        let first = first_line(&text);
        if first.is_empty() {
            return error_body(content, opts, out);
        }
        return line(out, first, theme::danger());
    }
    let mut text = String::new();
    readable(&mut text, content);
    folded_text(&text, opts, out);
}

fn readable(out: &mut String, content: &str) {
    let Ok(Value::Object(map)) = serde_json::from_str::<Value>(content) else {
        return append_printable(out, content);
    };
    for (key, value) in &map {
        if !out.is_empty() {
            out.push('\n');
        }
        append_printable(out, key);
        out.push_str(": ");
        match value {
            Value::String(s) => {
                let first = first_line(s);
                append_printable(out, first);
                if first.len() < s.len() {
                    out.push_str(" …");
                }
            }
            other => out.push_str(&json_text(other)),
        }
    }
}

fn json_tool_summary(name: &str, content: &str, opts: Opts, out: &mut Body) {
    let unavailable = || extract_raw(content, "kg_unavailable").is_some();
    let text = match name {
        "NotebookEdit" => format!(
            "{} {}",
            extract_json_string(content, "mode").unwrap_or("edit"),
            extract_json_string(content, "path").unwrap_or("notebook")
        ),
        "KillShell" => format!(
            "shell {}",
            extract_json_string(content, "status").unwrap_or("killed")
        ),
        "Monitor" => match extract_json_string(content, "description").filter(|d| !d.is_empty()) {
            Some(desc) => format!("monitoring: {desc}"),
            None => "monitor started".into(),
        },
        "CronCreate" => format!(
            "scheduled (recurring={})",
            extract_raw(content, "recurring").unwrap_or("false")
        ),
        "CronDelete" => format!(
            "deleted={}",
            extract_raw(content, "deleted").unwrap_or("false")
        ),
        "CronList" => format!(
            "{} scheduled job(s)",
            extract_raw(content, "count").unwrap_or("0")
        ),
        "EnterWorktree" => format!(
            "entered {}",
            extract_json_string(content, "worktree").unwrap_or("worktree")
        ),
        "ExitWorktree" => "exited worktree".into(),
        "PushNotification" => {
            if extract_raw(content, "sent").unwrap_or("true") == "true" {
                "notification sent".into()
            } else {
                "notification not sent".into()
            }
        }
        "ToolSearch" => format!(
            "activated {} tool(s)",
            content.matches("<function>").count()
        ),
        "ListMcpResourcesTool" | "ReadMcpResourceTool" => "MCP resource(s)".into(),
        "KgRemember" if unavailable() => "KG unavailable".into(),
        "KgRemember" => format!(
            "remembered #{} ({})",
            extract_raw(content, "node_id").unwrap_or("?"),
            extract_json_string(content, "kind").unwrap_or("memory")
        ),
        "KgRecall" if unavailable() => "KG unavailable".into(),
        "KgRecall" => format!(
            "recalled {} memory(ies)",
            extract_raw(content, "count").unwrap_or("0")
        ),
        "KgContext" if unavailable() => "KG unavailable".into(),
        "KgContext" => format!(
            "context #{} ({} graph node(s))",
            extract_raw(content, "node_id").unwrap_or("?"),
            extract_raw(content, "graph_node_count").unwrap_or("0")
        ),
        _ => "done".into(),
    };
    line(out, &text, theme::success());
    if opts.verbose || opts.transcript {
        generic_fold(content, opts, out);
    }
}

#[cfg(test)]
mod hidden_output_tests {
    use super::hidden_output_line;

    #[test]
    fn a_hidden_result_shows_one_line_with_the_exit_code() {
        let note = "Output hidden: this command read a stored password. Exit code 3. To use the password, pass it to the target program within the same command.";
        assert_eq!(
            hidden_output_line(note).as_deref(),
            Some("Output hidden: read a stored password (exit 3)")
        );
    }

    #[test]
    fn a_background_or_stopped_hidden_result_says_so() {
        let running = "Output hidden: this command read a stored password. It has not exited yet. To use the password, pass it to the target program within the same command.";
        assert_eq!(
            hidden_output_line(running).as_deref(),
            Some("Output hidden: read a stored password (running)")
        );
        let stopped = "Output hidden: this command read a stored password. It was stopped before it exited. To use the password, pass it to the target program within the same command.";
        assert_eq!(
            hidden_output_line(stopped).as_deref(),
            Some("Output hidden: read a stored password (stopped)")
        );
    }

    #[test]
    fn ordinary_output_is_not_taken_for_a_hidden_result() {
        assert_eq!(hidden_output_line("{\"stdout\":\"ok\"}"), None);
    }
}
