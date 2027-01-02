mod common;

use std::path::Path;
use std::time::Duration;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::dialog::Dialog;
use metacodes_tui::app::dialog::PermissionDialog;
use metacodes_tui::app::startup;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::event::ModelError;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::kernel::event::PermissionRequest;
use metacodes_tui::kernel::event::PermissionTool;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::view;
use serde_json::json;
use unicode_width::UnicodeWidthStr;

fn chinese<T>(body: impl FnOnce() -> T) -> T {
    l10n::with(Lang::ZhCn, body)
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn driver(cols: u16, rows: u16) -> Driver {
    Driver::new("", cols, rows, Path::new("/work/project"))
}

fn type_and_enter(d: &mut Driver, text: &str) {
    let fx = metacodes_tui::app::submit(&mut d.state, text.to_string());
    d.apply_effects(fx);
    d.drain();
}

fn transcript_text(d: &Driver) -> String {
    d.state
        .transcript
        .cells()
        .iter()
        .map(|cell| cell.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

fn screen_text(d: &Driver) -> String {
    d.screen_rows().join("\n")
}

fn is_han(c: char) -> bool {
    ('\u{4e00}'..='\u{9fff}').contains(&c)
}

fn is_command_or_path(token: &str) -> bool {
    token.starts_with('/')
        || token.starts_with("--")
        || token.starts_with("./")
        || token.starts_with("../")
        || token.starts_with("~/")
        || token.starts_with("http://")
        || token.starts_with("https://")
        || token.contains('/')
        || token.contains('\\')
        || token.contains('.')
        || token.contains('`')
}

fn unexpected_english_run(line: &str) -> Option<String> {
    if line.trim_start().starts_with("原文：") || !line.chars().any(is_han) {
        return None;
    }
    let mut run: Vec<&str> = Vec::new();
    for raw in line.split_whitespace() {
        let token = raw.trim_matches(|c: char| {
            matches!(
                c,
                '(' | ')' | ',' | '.' | ';' | ':' | '!' | '?' | '[' | ']' | '·'
            )
        });
        let is_word = !token.is_empty()
            && !is_command_or_path(raw)
            && token.chars().all(|c| c.is_ascii_alphabetic() || c == '\'');
        if is_word {
            run.push(token);
            if run.len() >= 3 {
                return Some(run.join(" "));
            }
        } else {
            run.clear();
        }
    }
    None
}

const ALLOWED_ENGLISH_TOKENS: &[&str] = &[
    "metacodes",
    "Metask",
    "DeepSeek",
    "Claude",
    "OpenRouter",
    "Anthropic",
    "OpenAI",
    "Gemini",
    "API",
    "Key",
    "MCP",
    "OK",
    "Bash",
    "Read",
    "Write",
    "Edit",
    "Glob",
    "Grep",
    "WebSearch",
    "WebFetch",
    "TinyKG",
    "Lean",
    "CLAUDE",
    "md",
    "SKILL",
    "tokens",
    "token",
    "K",
    "M",
    "B",
    "s",
    "ms",
    "env",
    "json",
    "config",
    "settings",
    "HOME",
    "EDITOR",
    "tmux",
    "extended",
    "keys",
    "on",
    "off",
    "default",
    "low",
    "medium",
    "high",
    "max",
    "shift",
    "tab",
    "ctrl",
    "enter",
    "esc",
    "return",
    "pgup",
    "pgdn",
    "Tab",
    "Enter",
    "Esc",
    "Ctrl",
    "Shift",
    "Terminal",
    "English",
    "Language",
    "http",
    "https",
    "messages",
    "chat",
    "completions",
    "responses",
    "openai",
    "anthropic",
    "metask",
    "deepseek",
    "openrouter",
    "unknown",
    "preview",
    "teamwork",
    "macOS",
    "Linux",
    "Windows",
    "git",
    "diff",
    "status",
    "commit",
    "review",
    "init",
    "retry",
    "compact",
    "exit",
    "help",
    "mode",
    "model",
    "login",
    "logout",
    "resume",
    "skills",
    "memory",
    "hooks",
    "agents",
    "goal",
    "mcp",
    "permissions",
    "feedback",
    "bug",
    "clear",
    "effort",
    "add",
    "dir",
    "rewind",
    "release",
    "transcript",
    "terminal",
    "setup",
    "language",
    "mock",
    "fake",
    "scripted",
    "kernel",
    "ls",
    "command",
];

fn unexpected_english_words(text: &str) -> Vec<String> {
    let mut bad = Vec::new();
    for line in text.lines() {
        let trimmed = line.trim_start();
        if trimmed.starts_with("原文：")
            || trimmed == metacodes_tui::app::feedback::ASK_ERROR_SESSION
        {
            continue;
        }
        for raw in trimmed.split_whitespace() {
            if is_command_or_path(raw) || raw.starts_with('`') || raw.contains('=') {
                continue;
            }
            for piece in raw.split(|c: char| !c.is_ascii_alphabetic()) {
                if piece.len() < 2 {
                    continue;
                }
                if !ALLOWED_ENGLISH_TOKENS
                    .iter()
                    .any(|allowed| allowed.eq_ignore_ascii_case(piece))
                {
                    bad.push(format!("{piece} (in: {trimmed})"));
                }
            }
        }
    }
    bad
}

const API_CATEGORIES: [&str; 14] = [
    "authentication",
    "permission",
    "payment_required",
    "not_found",
    "invalid_request",
    "context_window",
    "rate_limited",
    "overloaded",
    "server_error",
    "timeout",
    "connection",
    "stream_interrupted",
    "output_limit",
    "unknown",
];

fn model_error(category: &str, message: &str) -> ModelError {
    ModelError {
        category: category.to_string(),
        message: message.to_string(),
        code: None,
        retry_after_ms: None,
        retry: None,
        http_status: None,
        request_id: None,
        attempts: None,
        synthetic_message: false,
        elapsed_ms: 0,
    }
}

struct RestoreLang(Lang);

impl Drop for RestoreLang {
    fn drop(&mut self) {
        l10n::set(self.0);
    }
}

#[test]
fn language_command_switches_and_persists_without_touching_other_settings() {
    let dir = tempfile::tempdir().expect("tempdir");
    let config_path = dir.path().join("config.json");
    std::fs::write(
        &config_path,
        serde_json::to_string_pretty(&json!({
            "model": "mock-model",
            "custom_flag": true,
            "theme_note": "keep"
        }))
        .expect("json"),
    )
    .expect("write config");

    let _restore = RestoreLang(l10n::current());

    let mut d = driver(80, 24);
    d.state.state_root = Some(dir.path().to_path_buf());
    type_and_enter(&mut d, "/language");
    let listed = transcript_text(&d);
    assert!(listed.contains("English"), "missing English: {listed}");
    assert!(listed.contains("中文"), "missing 中文: {listed}");

    type_and_enter(&mut d, "/language zh");
    assert_eq!(l10n::current(), Lang::ZhCn);
    let zh_screen = screen_text(&d);
    assert!(
        zh_screen.contains("快捷键") || zh_screen.contains("切换") || zh_screen.contains("已切换"),
        "screen did not switch to Chinese:\n{zh_screen}"
    );
    let saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&config_path).expect("read")).expect("json");
    assert_eq!(saved["language"], "zh-CN");
    assert_eq!(saved["custom_flag"], true);
    assert_eq!(saved["theme_note"], "keep");
    assert_eq!(saved["model"], "mock-model");

    let chosen = l10n::chosen(Some(dir.path()));
    assert_eq!(chosen.lang, Lang::ZhCn);
    assert_eq!(chosen.refused, None);
    let mut restarted = driver(80, 24);
    restarted.state.state_root = Some(dir.path().to_path_buf());
    l10n::set(chosen.lang);
    let restarted_screen = screen_text(&restarted);
    assert!(
        restarted_screen.chars().any(is_han),
        "restarted screen is not Chinese:\n{restarted_screen}"
    );

    type_and_enter(&mut restarted, "/language en");
    assert_eq!(l10n::current(), Lang::En);
    let en_saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&config_path).expect("read")).expect("json");
    assert_eq!(en_saved["language"], "en");
    assert_eq!(en_saved["custom_flag"], true);
    assert_eq!(en_saved["theme_note"], "keep");
    assert_eq!(en_saved["model"], "mock-model");
}

#[test]
fn daily_walkthrough_shows_only_allowed_english() {
    chinese(|| {
        let mut d = driver(80, 24);
        d.state.info.permission_mode = "dontAsk".to_string();
        let footer = view::footer_line(&d.state).to_string();
        assert!(
            footer.contains("只按允许规则"),
            "expected default mode title in Chinese footer: {footer}"
        );

        let mut samples = vec![
            footer,
            startup::shown_not_set_line().to_string(),
            l10n::hint_placeholder().to_string(),
            l10n::hint_new_content().to_string(),
        ];

        d.state.start_generating();
        d.state.clock += Duration::from_secs(3);
        d.state.usage.output_tokens = 1234;
        if let Some(spinner) = view::spinner_line(&d.state) {
            samples.push(spinner.to_string());
        }
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
            StopReason::Aborted,
            1,
            0,
        ))));

        let dlg = PermissionDialog::new(
            PermissionRequest {
                request_id: "perm-1".into(),
                tool_call_id: "call-1".into(),
                hard_to_undo: false,
                tool: PermissionTool {
                    namespace: String::new(),
                    name: "Bash".into(),
                    binding: String::new(),
                    server: None,
                },
                policy_generation: 1,
                arguments_json: r#"{"command":"ls"}"#.into(),
                responses: vec![PermissionChoice::AllowOnce, PermissionChoice::DenyOnce],
                candidate: None,
                reason: None,
            },
            true,
        );
        d.state.dialog = Some(Dialog::Permission(Box::new(dlg)));
        if let Some(lines) = view::overlay_lines(&d.state, 80) {
            for line in lines {
                samples.push(line.to_string());
            }
        }
        d.state.dialog = None;

        type_and_enter(&mut d, "/status");
        type_and_enter(&mut d, "/exit");
        samples.push(transcript_text(&d));

        for category in API_CATEGORIES {
            let mut err_d = driver(80, 24);
            err_d.state.model_error = Some(model_error(category, "Upstream provider returned 503"));
            err_d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
                StopReason::ApiError,
                1,
                0,
            ))));
            let text = transcript_text(&err_d);
            assert!(
                text.contains("原文：Upstream provider returned 503"),
                "category {category} dropped verbatim reason:\n{text}"
            );
            samples.push(text);
        }

        let all = samples.join("\n");
        let unexpected = unexpected_english_words(&all);
        assert!(
            unexpected.is_empty(),
            "unexpected English in Chinese walkthrough:\n{}",
            unexpected.join("\n")
        );
    });
}

#[test]
fn mixed_chinese_and_three_english_words_is_rejected() {
    assert!(unexpected_english_run("正在思考 API request failed now").is_some());
    assert!(unexpected_english_run("已读取 file.rs").is_none());
    assert!(unexpected_english_run("/status 查看当前状态").is_none());
    assert!(unexpected_english_run("原文：Service is temporarily overloaded").is_none());

    chinese(|| {
        let mut d = driver(80, 24);
        d.state.info.permission_mode = "acceptEdits".to_string();
        let mut lines = vec![view::footer_line(&d.state).to_string()];

        type_and_enter(&mut d, "/status");
        type_and_enter(&mut d, "/help");
        type_and_enter(&mut d, "/exit");
        lines.extend(transcript_text(&d).lines().map(str::to_string));

        for category in API_CATEGORIES {
            let mut err_d = driver(80, 24);
            err_d.state.model_error =
                Some(model_error(category, "Service is temporarily overloaded"));
            err_d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
                StopReason::ApiError,
                1,
                0,
            ))));
            lines.extend(transcript_text(&err_d).lines().map(str::to_string));
        }

        for line in lines {
            assert_eq!(
                unexpected_english_run(&line),
                None,
                "mixed Chinese and 3+ English words: {line}"
            );
        }
    });
}

#[test]
fn slash_menu_descriptions_align_at_60_columns_in_chinese() {
    chinese(|| {
        let mut d = driver(60, 24);
        d.event(key(KeyCode::Char('/')));
        d.state.clock += Duration::from_millis(40);
        d.event(Event::Tick);

        let menu = view::menu_lines(&d.state, 60);
        assert!(!menu.is_empty(), "slash menu should be open");
        let mut desc_cols = Vec::new();
        for line in &menu {
            let text = line.to_string();
            assert!(
                text.width() <= 60,
                "slash menu row wider than 60 columns ({}): {text}",
                text.width()
            );
            if text.contains("Language / 语言") {
                if let Some(byte_at) = text.find("Language / 语言") {
                    desc_cols.push(text[..byte_at].width());
                }
                continue;
            }
            let Some(byte_at) = text
                .char_indices()
                .find(|(_, c)| is_han(*c))
                .map(|(i, _)| i)
            else {
                panic!("expected Chinese description in slash menu row: {text}");
            };
            desc_cols.push(text[..byte_at].width());
        }
        let first = desc_cols[0];
        assert!(
            desc_cols.iter().all(|&col| col == first),
            "slash menu descriptions are misaligned: {desc_cols:?}\n{}",
            menu.iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join("\n")
        );
    });
}

#[test]
fn main_screen_chinese_snapshots_80x24_and_60x20() {
    chinese(|| {
        for (cols, rows, name) in [(80, 24, "main_80x24"), (60, 20, "main_60x20")] {
            let mut d = driver(cols, rows);
            d.state.info.permission_mode = "dontAsk".to_string();
            type_and_enter(&mut d, "/status");
            let rendered = screen_text(&d);
            insta::assert_snapshot!(name, rendered);
        }
    });
}
