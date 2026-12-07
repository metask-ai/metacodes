use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Span;
use unicode_width::UnicodeWidthChar;
use unicode_width::UnicodeWidthStr;

use crate::view::color::DIM;
use crate::view::color::Syntax;
use crate::view::hyperlink;

pub type Spans = Vec<Span<'static>>;

#[derive(Debug, Clone, PartialEq)]
pub struct MdLine {
    pub spans: Spans,
    pub wrap: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LangKind {
    CLike,
    Zig,
    Python,
    JsTs,
    Rust,
    Go,
    Shell,
    Json,
    Generic,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HlState {
    in_block_comment: bool,
    in_multiline_str: bool,
}

#[derive(Debug, Clone, Default)]
pub struct StreamState {
    in_code_block: bool,
    code_lang: String,
    hl: HlState,
}

const MAX_LANG_LEN: usize = 32;
pub const TABLE_BATCH_WIDTH: usize = 80;
const MIN_COL: usize = 3;

pub fn plain(spans: &[Span<'_>]) -> String {
    spans.iter().map(|s| s.content.as_ref()).collect()
}

fn push(out: &mut Spans, text: &str, style: Style) {
    if text.is_empty() {
        return;
    }
    if let Some(last) = out.last_mut()
        && last.style == style
    {
        last.content.to_mut().push_str(text);
        return;
    }
    out.push(Span::styled(text.to_string(), style));
}

pub fn render_line_streaming(line: &str, st: &mut StreamState, syn: &Syntax) -> Spans {
    let mut out = Spans::new();
    if st.in_code_block {
        if line.starts_with("```") {
            st.in_code_block = false;
        } else {
            highlight_code_line(line, &st.code_lang, &mut st.hl, syn.code, &mut out, syn);
        }
    } else if let Some(rest) = line.strip_prefix("```") {
        let lang = rest.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
        st.code_lang = if lang.len() > MAX_LANG_LEN {
            String::new()
        } else {
            lang.to_string()
        };
        st.hl = HlState::default();
        st.in_code_block = true;
    } else if let Some(h) = heading_level(line) {
        let style = syn
            .heading
            .patch(Style::default().add_modifier(Modifier::BOLD));
        render_inline(&line[h + 1..], style, syn, &mut out);
    } else if let Some(prefix) = list_item(line) {
        push(&mut out, "  • ", Style::default());
        render_inline(&line[prefix..], Style::default(), syn, &mut out);
    } else {
        render_inline(line, Style::default(), syn, &mut out);
    }
    out
}

fn heading_level(line: &str) -> Option<usize> {
    let b = line.as_bytes();
    let mut i = 0;
    while i < b.len() && i < 5 && b[i] == b'#' {
        i += 1;
    }
    if i == 0 || i > 4 || i >= b.len() || b[i] != b' ' {
        return None;
    }
    Some(i)
}

fn list_item(line: &str) -> Option<usize> {
    let b = line.as_bytes();
    if b.len() >= 2 && (b[0] == b'-' || b[0] == b'*') && b[1] == b' ' {
        Some(2)
    } else {
        None
    }
}

fn render_inline(text: &str, base: Style, syn: &Syntax, out: &mut Spans) {
    let mut base = base;
    let b = text.as_bytes();
    let mut i = 0;
    let mut plain_start = 0;
    macro_rules! flush_plain {
        ($end:expr) => {
            push(out, &text[plain_start..$end], base);
        };
    }
    while i < b.len() {
        if b[i] == b'['
            && let Some((label, target, end)) = parse_markdown_link(text, i)
            && markdown_link_target(target)
        {
            flush_plain!(i);
            let mut style = syn
                .link
                .patch(Style::default().add_modifier(Modifier::UNDERLINED));
            if let Some(url) = link_url(target) {
                style = style.underline_color(hyperlink::marker(&url));
            }
            push(out, label, style);
            base = Style::default();
            i = end;
            plain_start = i;
            continue;
        }
        if b[i] == b'`'
            && let Some(close) = text[i + 1..].find('`').map(|p| p + i + 1)
        {
            flush_plain!(i);
            let code = &text[i + 1..close];
            let style = match code_span_url(code) {
                Some(url) => DIM.underline_color(hyperlink::marker(&url)),
                None => DIM,
            };
            push(out, code, style);
            base = Style::default();
            i = close + 1;
            plain_start = i;
            continue;
        }
        if i + 1 < b.len()
            && b[i] == b'*'
            && b[i + 1] == b'*'
            && let Some(close) = text[i + 2..].find("**").map(|p| p + i + 2)
        {
            flush_plain!(i);
            push(
                out,
                &text[i + 2..close],
                Style::default().add_modifier(Modifier::BOLD),
            );
            base = Style::default();
            i = close + 2;
            plain_start = i;
            continue;
        }
        if b[i] == b'*'
            && (i + 1 >= b.len() || b[i + 1] != b'*')
            && let Some(close) = text[i + 1..].find('*').map(|p| p + i + 1)
            && (close + 1 >= b.len() || b[close + 1] != b'*')
        {
            flush_plain!(i);
            push(
                out,
                &text[i + 1..close],
                Style::default().add_modifier(Modifier::ITALIC),
            );
            base = Style::default();
            i = close + 1;
            plain_start = i;
            continue;
        }
        i += 1;
        while i < b.len() && !text.is_char_boundary(i) {
            i += 1;
        }
    }
    flush_plain!(b.len());
}

fn closing_paren(text: &str, start: usize) -> Option<usize> {
    let mut depth = 0usize;
    for (i, c) in text.bytes().enumerate().skip(start) {
        if c == b'(' {
            depth += 1;
        } else if c == b')' {
            if depth == 0 {
                return Some(i);
            }
            depth -= 1;
        }
    }
    None
}

fn parse_markdown_link(text: &str, open: usize) -> Option<(&str, &str, usize)> {
    let label_end = text[open + 1..].find(']')? + open + 1;
    let b = text.as_bytes();
    if label_end + 1 >= b.len() || b[label_end + 1] != b'(' {
        return None;
    }
    let target_end = closing_paren(text, label_end + 2)?;
    let label = &text[open + 1..label_end];
    if label.is_empty() {
        return None;
    }
    let label = if label.len() >= 2 && label.starts_with('`') && label.ends_with('`') {
        &label[1..label.len() - 1]
    } else {
        label
    };
    Some((label, &text[label_end + 2..target_end], target_end + 1))
}

fn is_line_spec(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b[0].is_ascii_digit()
        && b.iter()
            .all(|c| c.is_ascii_digit() || *c == b'-' || *c == b':')
}

fn is_drive_letter_path(p: &str) -> bool {
    let b = p.as_bytes();
    b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && (b[2] == b'/' || b[2] == b'\\')
}

fn strip_location(target: &str) -> &str {
    let mut path = target;
    while let Some(colon) = path.rfind(':') {
        if !is_line_spec(&path[colon + 1..]) {
            break;
        }
        path = &path[..colon];
    }
    path
}

fn markdown_link_target(target: &str) -> bool {
    if target.is_empty() || target.bytes().any(|c| c <= b' ' || c == 0x7f) {
        return false;
    }
    if target.starts_with("https://") || target.starts_with("http://") {
        return true;
    }
    if target.starts_with('#') || target.starts_with('~') {
        return false;
    }
    if let Some(colon) = target.find(':')
        && !is_drive_letter_path(target)
        && !is_line_spec(&target[colon + 1..])
    {
        return false;
    }
    !strip_location(target).is_empty()
}

fn is_web_url(s: &str) -> bool {
    s.starts_with("https://") || s.starts_with("http://")
}

fn is_absolute_path(path: &str) -> bool {
    path.starts_with('/') || path.starts_with('\\') || is_drive_letter_path(path)
}

fn is_path_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || !c.is_ascii() || "._-/\\:+@~".contains(c)
}

fn push_file_url_path(path: &str, out: &mut String) {
    if is_drive_letter_path(path) {
        out.push('/');
    }
    for &c in path.as_bytes() {
        if c == b'\\' {
            out.push('/');
        } else if c.is_ascii_alphanumeric() || b"-._~/:".contains(&c) {
            out.push(c as char);
        } else {
            out.push_str(&format!("%{c:02X}"));
        }
    }
}

static LINK_HOST: std::sync::OnceLock<Option<String>> = std::sync::OnceLock::new();

pub fn set_link_host(host: Option<String>) {
    let _ = LINK_HOST.set(host);
}

fn file_url(path: &str) -> Option<String> {
    file_url_on(LINK_HOST.get().and_then(Option::as_deref), path)
}

pub fn file_url_on(host: Option<&str>, path: &str) -> Option<String> {
    let mut out = String::from("file://");
    if let Some(host) = host {
        out.push_str(host);
    }
    if is_absolute_path(path) {
        push_file_url_path(path, &mut out);
        return Some(out);
    }
    let cwd = std::env::current_dir().ok()?;
    let base = cwd.to_str()?;
    push_file_url_path(base, &mut out);
    if !base.ends_with('/') && !base.ends_with('\\') {
        out.push('/');
    }
    let mut relative = path;
    while let Some(rest) = relative.strip_prefix("./") {
        relative = rest;
    }
    push_file_url_path(relative, &mut out);
    Some(out)
}

pub fn link_url(target: &str) -> Option<String> {
    if !markdown_link_target(target) {
        return None;
    }
    if is_web_url(target) {
        return Some(target.to_string());
    }
    file_url(strip_location(target))
}

pub fn code_span_url(code: &str) -> Option<String> {
    if code.is_empty() || !code.chars().all(is_path_char) {
        return None;
    }
    if is_web_url(code) {
        return Some(code.to_string());
    }
    if code.starts_with('-') || code.starts_with('~') {
        return None;
    }
    let path = strip_location(code);
    if path.is_empty() || path.contains("://") {
        return None;
    }
    if path.contains(':') && !is_drive_letter_path(path) {
        return None;
    }
    let separator = path.rfind(['/', '\\']);
    if separator.is_none() && path.len() == code.len() {
        return None;
    }
    let base = match separator {
        Some(sep) => &path[sep + 1..],
        None => path,
    };
    if !is_absolute_path(path) && !base.contains('.') {
        return None;
    }
    file_url(path)
}

fn classify_lang(lang: &str) -> LangKind {
    let l = lang.to_ascii_lowercase();
    match l.as_str() {
        "zig" => LangKind::Zig,
        "py" | "python" | "python3" => LangKind::Python,
        "js" | "ts" | "jsx" | "tsx" | "javascript" | "typescript" => LangKind::JsTs,
        "rust" | "rs" => LangKind::Rust,
        "go" | "golang" => LangKind::Go,
        "sh" | "bash" | "shell" | "zsh" => LangKind::Shell,
        "json" => LangKind::Json,
        "c" | "h" | "cpp" | "cc" | "c++" | "hpp" | "java" => LangKind::CLike,
        _ => LangKind::Generic,
    }
}

fn keywords_for(kind: LangKind) -> &'static [&'static str] {
    match kind {
        LangKind::Zig => &[
            "const",
            "var",
            "fn",
            "pub",
            "struct",
            "enum",
            "union",
            "error",
            "comptime",
            "inline",
            "defer",
            "errdefer",
            "try",
            "catch",
            "return",
            "if",
            "else",
            "switch",
            "while",
            "for",
            "break",
            "continue",
            "and",
            "or",
            "orelse",
            "unreachable",
            "test",
            "extern",
            "export",
            "usingnamespace",
            "async",
            "await",
            "suspend",
            "resume",
            "anytype",
            "void",
            "bool",
            "true",
            "false",
            "null",
            "undefined",
            "u8",
            "u16",
            "u32",
            "u64",
            "usize",
            "i8",
            "i16",
            "i32",
            "i64",
            "isize",
            "f32",
            "f64",
            "type",
        ],
        LangKind::Python => &[
            "def", "class", "return", "if", "elif", "else", "for", "while", "break", "continue",
            "import", "from", "as", "with", "try", "except", "finally", "raise", "lambda", "yield",
            "async", "await", "pass", "global", "nonlocal", "and", "or", "not", "in", "is", "None",
            "True", "False", "self", "del", "assert",
        ],
        LangKind::JsTs => &[
            "const",
            "let",
            "var",
            "function",
            "return",
            "if",
            "else",
            "for",
            "while",
            "switch",
            "case",
            "break",
            "continue",
            "class",
            "extends",
            "new",
            "this",
            "super",
            "import",
            "export",
            "from",
            "default",
            "async",
            "await",
            "yield",
            "try",
            "catch",
            "finally",
            "throw",
            "typeof",
            "instanceof",
            "in",
            "of",
            "void",
            "null",
            "undefined",
            "true",
            "false",
            "interface",
            "type",
            "enum",
            "implements",
            "public",
            "private",
            "protected",
            "readonly",
            "string",
            "number",
            "boolean",
            "any",
        ],
        LangKind::Rust => &[
            "fn", "let", "mut", "const", "static", "struct", "enum", "trait", "impl", "pub", "use",
            "mod", "return", "if", "else", "match", "for", "while", "loop", "break", "continue",
            "where", "self", "Self", "super", "crate", "as", "ref", "move", "async", "await",
            "dyn", "unsafe", "extern", "true", "false", "Some", "None", "Ok", "Err", "i32", "u32",
            "i64", "u64", "usize", "isize", "f32", "f64", "bool", "str", "String", "Vec",
        ],
        LangKind::Go => &[
            "func",
            "var",
            "const",
            "type",
            "struct",
            "interface",
            "map",
            "chan",
            "package",
            "import",
            "return",
            "if",
            "else",
            "for",
            "range",
            "switch",
            "case",
            "default",
            "break",
            "continue",
            "go",
            "defer",
            "select",
            "fallthrough",
            "nil",
            "true",
            "false",
            "int",
            "int32",
            "int64",
            "uint",
            "string",
            "bool",
            "byte",
            "rune",
            "error",
            "make",
            "new",
        ],
        LangKind::Shell => &[
            "if", "then", "else", "elif", "fi", "for", "while", "do", "done", "case", "esac",
            "function", "return", "export", "local", "readonly", "in", "echo", "cd", "set",
            "unset", "source",
        ],
        LangKind::Json => &["true", "false", "null"],
        LangKind::CLike => &[
            "int",
            "char",
            "void",
            "float",
            "double",
            "long",
            "short",
            "unsigned",
            "signed",
            "const",
            "static",
            "struct",
            "enum",
            "union",
            "typedef",
            "return",
            "if",
            "else",
            "for",
            "while",
            "switch",
            "case",
            "default",
            "break",
            "continue",
            "goto",
            "sizeof",
            "extern",
            "inline",
            "class",
            "public",
            "private",
            "protected",
            "virtual",
            "template",
            "namespace",
            "using",
            "new",
            "delete",
            "this",
            "true",
            "false",
            "nullptr",
            "bool",
            "auto",
        ],
        LangKind::Generic => &[
            "if",
            "else",
            "for",
            "while",
            "switch",
            "case",
            "default",
            "break",
            "continue",
            "return",
            "match",
            "loop",
            "do",
            "try",
            "catch",
            "finally",
            "throw",
            "defer",
            "const",
            "var",
            "let",
            "fn",
            "func",
            "function",
            "def",
            "class",
            "struct",
            "enum",
            "union",
            "interface",
            "type",
            "trait",
            "impl",
            "pub",
            "static",
            "import",
            "export",
            "from",
            "use",
            "package",
            "mod",
            "extern",
            "comptime",
            "inline",
            "async",
            "await",
            "new",
            "void",
            "true",
            "false",
            "null",
            "nil",
            "self",
            "this",
            "int",
            "bool",
            "string",
            "and",
            "or",
            "not",
            "in",
        ],
    }
}

fn comment_style(base: Style, syn: &Syntax) -> Style {
    match syn.comment {
        Some(c) => base.patch(c),
        None => base.patch(DIM),
    }
}

pub fn highlight_code_line(
    line: &str,
    lang: &str,
    state: &mut HlState,
    base: Style,
    out: &mut Spans,
    syn: &Syntax,
) {
    let kind = classify_lang(lang);
    let kws = keywords_for(kind);
    if state.in_block_comment {
        match line.find("*/") {
            Some(close) => {
                let end = close + 2;
                push(out, &line[..end], comment_style(base, syn));
                state.in_block_comment = false;
                highlight_rest(&line[end..], kind, kws, state, base, out, syn);
            }
            None => push(out, line, comment_style(base, syn)),
        }
        return;
    }
    if state.in_multiline_str {
        let close = if kind == LangKind::Python {
            line.find("\"\"\"")
        } else {
            None
        };
        match close {
            Some(close) => {
                let end = close + 3;
                push(out, &line[..end], base.patch(syn.string));
                state.in_multiline_str = false;
                highlight_rest(&line[end..], kind, kws, state, base, out, syn);
            }
            None => push(out, line, base.patch(syn.string)),
        }
        return;
    }
    highlight_rest(line, kind, kws, state, base, out, syn);
}

fn highlight_rest(
    line: &str,
    kind: LangKind,
    kws: &[&str],
    state: &mut HlState,
    base: Style,
    out: &mut Spans,
    syn: &Syntax,
) {
    let b = line.as_bytes();
    let hash_comment = matches!(kind, LangKind::Python | LangKind::Shell | LangKind::Generic);
    let mut i = 0;
    let mut plain_start = 0;
    while i < b.len() {
        let c = b[i];
        if c == b'/'
            && i + 1 < b.len()
            && b[i + 1] == b'*'
            && matches!(
                kind,
                LangKind::CLike | LangKind::JsTs | LangKind::Rust | LangKind::Generic
            )
        {
            push(out, &line[plain_start..i], base);
            match line[i..].find("*/") {
                Some(rel) => {
                    let end = i + rel + 2;
                    push(out, &line[i..end], comment_style(base, syn));
                    i = end;
                    plain_start = i;
                    continue;
                }
                None => {
                    push(out, &line[i..], comment_style(base, syn));
                    state.in_block_comment = true;
                    return;
                }
            }
        }
        let slash = c == b'/' && i + 1 < b.len() && b[i + 1] == b'/';
        if slash || (c == b'#' && hash_comment) {
            push(out, &line[plain_start..i], base);
            push(out, &line[i..], comment_style(base, syn));
            return;
        }
        if kind == LangKind::Python
            && c == b'"'
            && i + 2 < b.len()
            && b[i + 1] == b'"'
            && b[i + 2] == b'"'
        {
            push(out, &line[plain_start..i], base);
            match line[i + 3..].find("\"\"\"") {
                Some(rel) => {
                    let end = i + 3 + rel + 3;
                    push(out, &line[i..end], base.patch(syn.string));
                    i = end;
                    plain_start = i;
                    continue;
                }
                None => {
                    push(out, &line[i..], base.patch(syn.string));
                    state.in_multiline_str = true;
                    return;
                }
            }
        }
        if c == b'"' || c == b'\'' {
            push(out, &line[plain_start..i], base);
            let mut j = i + 1;
            while j < b.len() {
                if b[j] == b'\\' {
                    j += 2;
                    continue;
                }
                if b[j] == c {
                    break;
                }
                j += 1;
            }
            let mut end = if j < b.len() { j + 1 } else { b.len() };
            while !line.is_char_boundary(end) {
                end += 1;
            }
            push(out, &line[i..end], base.patch(syn.string));
            i = end;
            plain_start = i;
            continue;
        }
        if c.is_ascii_digit() {
            push(out, &line[plain_start..i], base);
            let mut j = i;
            while j < b.len() && (b[j].is_ascii_alphanumeric() || b[j] == b'.' || b[j] == b'_') {
                j += 1;
            }
            push(out, &line[i..j], base.patch(syn.number));
            i = j;
            plain_start = i;
            continue;
        }
        if c.is_ascii_alphabetic() || c == b'_' {
            let mut j = i;
            while j < b.len() && (b[j].is_ascii_alphanumeric() || b[j] == b'_') {
                j += 1;
            }
            let word = &line[i..j];
            if kws.contains(&word) {
                push(out, &line[plain_start..i], base);
                push(out, word, base.patch(syn.keyword));
                plain_start = j;
            }
            i = j;
            continue;
        }
        i += 1;
        while i < b.len() && !line.is_char_boundary(i) {
            i += 1;
        }
    }
    push(out, &line[plain_start..], base);
}

pub fn is_table_separator(line: &str) -> bool {
    let t = line.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
    if t.is_empty() {
        return false;
    }
    let body = t.strip_prefix('|').unwrap_or(t);
    let body = body.strip_suffix('|').unwrap_or(body);
    if body.is_empty() {
        return false;
    }
    for cell in body.split('|') {
        let c = cell.trim_matches(|c| c == ' ' || c == '\t');
        if c.is_empty() || !c.contains('-') {
            return false;
        }
        if c.chars().any(|ch| !matches!(ch, '-' | ':' | ' ')) {
            return false;
        }
    }
    true
}

pub fn line_has_pipe(line: &str) -> bool {
    line.contains('|')
}

fn split_table_row(line: &str) -> Vec<&str> {
    let t = line.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
    let body = t.strip_prefix('|').unwrap_or(t);
    let body = body.strip_suffix('|').unwrap_or(body);
    body.split('|')
        .map(|c| c.trim_matches(|c| c == ' ' || c == '\t'))
        .collect()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Align {
    Left,
    Center,
    Right,
}

fn parse_align(cell: &str) -> Align {
    let c = cell.trim_matches(|c| c == ' ' || c == '\t');
    if c.is_empty() {
        return Align::Left;
    }
    match (c.starts_with(':'), c.ends_with(':')) {
        (true, true) => Align::Center,
        (_, true) => Align::Right,
        _ => Align::Left,
    }
}

fn spans_width(spans: &[Span<'_>]) -> usize {
    spans.iter().map(|s| s.content.width()).sum()
}

fn wrap_cell(cell: &Spans, width: usize) -> Vec<Spans> {
    if width == 0 {
        return vec![Spans::new()];
    }
    let mut lines: Vec<Spans> = Vec::new();
    let mut cur = Spans::new();
    let mut cur_w = 0usize;
    let mut word = Spans::new();
    let mut word_w = 0usize;
    for span in cell {
        for ch in span.content.chars() {
            let cw = ch.width().unwrap_or(0);
            if ch == ' ' {
                if word_w > 0 {
                    if cur_w + word_w > width && cur_w > 0 {
                        lines.push(std::mem::take(&mut cur));
                        cur_w = 0;
                    }
                    cur.append(&mut word);
                    cur_w += word_w;
                    word_w = 0;
                }
                if cur_w > 0 && cur_w < width {
                    push(&mut cur, " ", span.style);
                    cur_w += 1;
                } else if cur_w + 1 > width {
                    lines.push(std::mem::take(&mut cur));
                    cur_w = 0;
                }
                continue;
            }
            if word_w + cw > width {
                if cur_w + word_w > width && cur_w > 0 {
                    lines.push(std::mem::take(&mut cur));
                    cur_w = 0;
                }
                cur.append(&mut word);
                cur_w += word_w;
                word_w = 0;
                if cur_w + cw > width && cur_w > 0 {
                    lines.push(std::mem::take(&mut cur));
                    cur_w = 0;
                }
            }
            let mut buf = [0u8; 4];
            push(&mut word, ch.encode_utf8(&mut buf), span.style);
            word_w += cw;
        }
    }
    if !word.is_empty() {
        if word_w > 0 && cur_w + word_w > width && cur_w > 0 {
            lines.push(std::mem::take(&mut cur));
        }
        cur.append(&mut word);
    }
    if !cur.is_empty() || lines.is_empty() {
        lines.push(cur);
    }
    lines
}

fn border(cols: &[usize], left: &str, mid: &str, right: &str) -> Spans {
    let mut s = String::from(left);
    for (c, w) in cols.iter().enumerate() {
        if c > 0 {
            s.push_str(mid);
        }
        s.push_str(&"─".repeat(w + 2));
    }
    s.push_str(right);
    vec![Span::raw(s)]
}

pub fn render_table(rows: &[&str], avail: usize, syn: &Syntax) -> Vec<Spans> {
    if rows.len() < 2 || !is_table_separator(rows[1]) {
        return rows
            .iter()
            .map(|r| {
                let mut out = Spans::new();
                render_inline(r, Style::default(), syn, &mut out);
                out
            })
            .collect();
    }
    let header = split_table_row(rows[0]);
    let n = header.len();
    if n == 0 {
        return Vec::new();
    }
    let sep = split_table_row(rows[1]);
    let aligns: Vec<Align> = (0..n)
        .map(|c| sep.get(c).map_or(Align::Left, |s| parse_align(s)))
        .collect();
    let mut content: Vec<Vec<Spans>> = Vec::new();
    let render_cell = |text: &str| {
        let mut out = Spans::new();
        render_inline(text, Style::default(), syn, &mut out);
        out
    };
    content.push(
        (0..n)
            .map(|c| render_cell(header.get(c).copied().unwrap_or("")))
            .collect(),
    );
    for row in &rows[2..] {
        let raw = split_table_row(row);
        content.push(
            (0..n)
                .map(|c| render_cell(raw.get(c).copied().unwrap_or("")))
                .collect(),
        );
    }
    let mut nat = vec![0usize; n];
    for row in &content {
        for (c, cell) in row.iter().enumerate() {
            nat[c] = nat[c].max(spans_width(cell));
        }
    }
    let chrome = 3 * n + 1;
    let budget = avail.saturating_sub(chrome);
    let nat_total: usize = nat.iter().sum();
    let mut col = vec![0usize; n];
    if nat_total <= budget || budget == 0 {
        for c in 0..n {
            col[c] = nat[c].max(1);
        }
    } else {
        for c in 0..n {
            let scaled = (nat[c] * budget).checked_div(nat_total).unwrap_or(0);
            col[c] = scaled.max(MIN_COL);
        }
        let mut sum: usize = col.iter().sum();
        if budget >= n * MIN_COL {
            while sum < budget {
                let mut best = 0;
                let mut best_gap = 0;
                for c in 0..n {
                    let gap = nat[c].saturating_sub(col[c]);
                    if gap >= best_gap {
                        best_gap = gap;
                        best = c;
                    }
                }
                col[best] += 1;
                sum += 1;
            }
            while sum > budget {
                let mut best = None;
                let mut best_w = 0;
                for (c, &w) in col.iter().enumerate() {
                    if w > MIN_COL && w >= best_w {
                        best_w = w;
                        best = Some(c);
                    }
                }
                let Some(best) = best else { break };
                col[best] -= 1;
                sum -= 1;
            }
        }
    }
    let mut out = vec![border(&col, "┌", "┬", "┐")];
    for (ri, row) in content.iter().enumerate() {
        let is_header = ri == 0;
        let subs: Vec<Vec<Spans>> = row
            .iter()
            .enumerate()
            .map(|(c, cell)| wrap_cell(cell, col[c]))
            .collect();
        let height = subs.iter().map(Vec::len).max().unwrap_or(1).max(1);
        for k in 0..height {
            let mut line = Spans::new();
            push(&mut line, "│", Style::default());
            for (c, w) in col.iter().enumerate() {
                push(&mut line, " ", Style::default());
                let sub = subs[c].get(k).cloned().unwrap_or_default();
                let vis = spans_width(&sub);
                let pad = w.saturating_sub(vis);
                let lead = match aligns[c] {
                    Align::Left => 0,
                    Align::Right => pad,
                    Align::Center => pad / 2,
                };
                push(&mut line, &" ".repeat(lead), Style::default());
                for span in sub {
                    let style = if is_header {
                        span.style.add_modifier(Modifier::BOLD)
                    } else {
                        span.style
                    };
                    push(&mut line, &span.content, style);
                }
                push(&mut line, &" ".repeat(pad - lead), Style::default());
                push(&mut line, " │", Style::default());
            }
            out.push(line);
        }
        if is_header {
            out.push(border(&col, "├", "┼", "┤"));
        }
    }
    out.push(border(&col, "└", "┴", "┘"));
    out
}

#[derive(Default)]
struct Streamer {
    st: StreamState,
    table: Vec<String>,
    in_table: bool,
    unconfirmed: bool,
    out: Vec<MdLine>,
}

impl Streamer {
    fn emit(&mut self, line: &str, syn: &Syntax) {
        let spans = render_line_streaming(line, &mut self.st, syn);
        self.out.push(MdLine { spans, wrap: true });
    }

    fn reset_table(&mut self) {
        self.table.clear();
        self.in_table = false;
        self.unconfirmed = false;
    }

    fn flush_table(&mut self, avail: usize, syn: &Syntax) {
        if self.table.is_empty() {
            self.reset_table();
            return;
        }
        let rows = std::mem::take(&mut self.table);
        if self.unconfirmed || avail == 0 {
            for r in &rows {
                self.emit(r, syn);
            }
        } else {
            let refs: Vec<&str> = rows.iter().map(String::as_str).collect();
            for spans in render_table(&refs, avail, syn) {
                self.out.push(MdLine { spans, wrap: false });
            }
        }
        self.reset_table();
    }

    fn line(&mut self, line: &str, avail: usize, syn: &Syntax) {
        if self.in_table {
            if self.unconfirmed {
                if is_table_separator(line) {
                    self.table.push(line.to_string());
                    self.unconfirmed = false;
                    return;
                }
                let header = self.table[0].clone();
                self.emit(&header, syn);
                self.reset_table();
            } else {
                let trimmed = line.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
                if !trimmed.is_empty() && line_has_pipe(line) {
                    self.table.push(line.to_string());
                    return;
                }
                self.flush_table(avail, syn);
            }
        }
        if !self.st.in_code_block && !self.in_table && line_has_pipe(line) {
            let trimmed = line.trim_matches(|c| matches!(c, ' ' | '\t' | '\r'));
            if !trimmed.is_empty() {
                self.table.push(line.to_string());
                self.in_table = true;
                self.unconfirmed = true;
                return;
            }
        }
        self.emit(line, syn);
    }
}

pub fn render_assistant(text: &str, avail: usize, open: bool, syn: &Syntax) -> Vec<MdLine> {
    let mut s = Streamer::default();
    let (complete, partial) = match text.rfind('\n') {
        Some(nl) => (&text[..nl], &text[nl + 1..]),
        None => ("", text),
    };
    if text.contains('\n') {
        for line in complete.split('\n') {
            s.line(line, avail, syn);
        }
    }
    if open {
        if !s.in_table && !partial.is_empty() {
            let mut st = s.st.clone();
            let spans = render_line_streaming(partial, &mut st, syn);
            s.out.push(MdLine { spans, wrap: true });
        }
    } else {
        if !partial.is_empty() {
            s.line(partial, avail, syn);
        }
        if s.in_table {
            s.flush_table(avail, syn);
        }
    }
    s.out
}
