mod common;

use std::num::NonZeroUsize;
use std::path::Path;

use common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::fit_notice;
use metacodes_tui::app::gateway_list;
use metacodes_tui::app::next_step;
use metacodes_tui::app::next_step::Route;
use metacodes_tui::kernel::UiResponse;
use metacodes_tui::kernel::event::PermissionChoice;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::term::clipboard::CopyNotice;
use metacodes_tui::text::markdown;
use metacodes_tui::transcript::tool_card;
use metacodes_tui::view;
use unicode_width::UnicodeWidthStr;

fn chinese<T>(body: impl FnOnce() -> T) -> T {
    l10n::with(Lang::ZhCn, body)
}

fn key(code: KeyCode) -> Event {
    Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
}

fn driver(script: &str, cols: u16, rows: u16) -> Driver {
    Driver::new(script, cols, rows, Path::new("/work/project"))
}

fn overlay(d: &Driver) -> String {
    view::overlay_lines(&d.state, d.state.width)
        .expect("an overlay")
        .iter()
        .map(|line| line.to_string().trim_end().to_string())
        .collect::<Vec<_>>()
        .join("\n")
}

fn is_han(c: char) -> bool {
    ('\u{4e00}'..='\u{9fff}').contains(&c)
}

fn english_run(line: &str) -> usize {
    let mut most = 0;
    let mut run = 0;
    for word in line.split_whitespace() {
        let plain = word.trim_matches(|c: char| !c.is_alphanumeric());
        let english = plain.len() > 1
            && plain == word.trim_end_matches([',', '.', ';', ':', '?', '!'])
            && plain.chars().all(|c| c.is_ascii_lowercase());
        run = if english { run + 1 } else { 0 };
        most = most.max(run);
    }
    most
}

fn assert_not_mixed(screen: &str) {
    for line in screen.lines() {
        assert!(
            !line.chars().any(is_han) || english_run(line) < 3,
            "English inside a Chinese line: {line}\n{screen}"
        );
    }
}

fn opts() -> tool_card::Opts {
    tool_card::Opts {
        cols: 80,
        verbose: false,
        transcript: false,
    }
}

fn done(name: &str, input: &str, content: &str, is_error: bool) -> Vec<String> {
    tool_card::live_done_lines(name, input, content, is_error, 10, opts())
        .into_iter()
        .map(|l| format!("{}{}", l.first_prefix, l.text()))
        .collect()
}

fn result(name: &str, content: &str, is_error: bool, elapsed_ms: u64) -> Vec<String> {
    tool_card::result_lines(name, "{}", content, is_error, elapsed_ms, opts())
        .into_iter()
        .map(|l| format!("{}{}", l.first_prefix, l.text()))
        .collect()
}

#[test]
fn a_mixed_line_is_told_from_a_chinese_one_with_names_in_it() {
    assert_eq!(english_run("a line that is English"), 3);
    assert!(english_run("允许 Bash · Enter 选择 · 按 tab 查看") < 3);
    assert!(english_run("请检查 ~/.metacodes/.env 里的 DEEPSEEK_API_KEY") < 3);
}

const PERMISSION: &str = "user q\npermission Bash {\"command\":\"ls\"}\nend\n";
const LONG_PERMISSION: &str = "user q\npermission Bash {\"command\":\"line 1\\nline 2\\nline 3\\nline 4\\nline 5\\nline 6\\nline 7\\nline 8\\nline 9\\nline 10\\nline 11\\nline 12\\nline 13\\nline 14\\nline 15\\nline 16\\nline 17\\nline 18\\nline 19\\nline 20\\nline 21\\nline 22\\nline 23\\nline 24\\nline 25\\nline 26\\nline 27\\nline 28\\nline 29\\nline 30\\nline 31\\nline 32\\nline 33\\nline 34\\nline 35\\nline 36\\nline 37\\nline 38\\nline 39\\nline 40 and some more words to make it longer\"}\nend\n";
const WIDE_PERMISSION: &str = "user q\npermission Bash {\"command\":\"echo exporting-monthly-department-summary-report-with-extra-flags --output=/work/project/reports/summary.csv\\nline 2\\nline 3\\nline 4\\nline 5\\nline 6\\nline 7\\nline 8\\nline 9\\nline 10\\nline 11\\nline 12\"}\nend\n";

#[test]
fn the_permission_window_is_chinese_and_y_still_allows() {
    chinese(|| {
        let mut d = driver(PERMISSION, 80, 24);
        d.advance(2);
        let shown = overlay(&d);
        for text in ["需要你授权", "Bash", "[y] 允许这一次", "[n] 不允许"] {
            assert!(shown.contains(text), "{text}\n{shown}");
        }
        assert!(
            shown.contains("[d] 不允许，这次会话里都不再允许 Bash"),
            "{shown}"
        );
        assert_not_mixed(&shown);
        let widths: Vec<usize> = shown.lines().map(UnicodeWidthStr::width).collect();
        assert!(
            widths.iter().all(|w| *w == widths[0]),
            "{widths:?}\n{shown}"
        );
        d.event(key(KeyCode::Char('y')));
        assert!(matches!(
            d.kernel.answers.last(),
            Some(UiResponse::Permission {
                choice: PermissionChoice::AllowOnce,
                ..
            })
        ));
    });
}

#[test]
fn the_permission_window_folds_and_turns_pages_in_chinese() {
    chinese(|| {
        for (cols, rows) in [(80, 24), (60, 20)] {
            let mut d = driver(LONG_PERMISSION, cols, rows);
            d.advance(2);
            let folded = overlay(&d);
            assert!(
                folded.contains("按 tab 看全部") || folded.contains("按 tab 查看"),
                "{folded}"
            );
            d.event(key(KeyCode::Tab));
            let open = overlay(&d);
            assert!(
                open.contains("tab 收起") || open.contains("tab 返回"),
                "{open}"
            );
            for screen in [&folded, &open] {
                assert!(screen.lines().count() <= usize::from(rows), "{screen}");
                assert!(
                    screen.lines().all(|l| l.width() <= usize::from(cols)),
                    "{screen}"
                );
                assert_not_mixed(screen);
            }
        }
    });
}

const ASK: &str = r#"ask [{"question":"用哪种布局？","header":"布局","multi":false,"options":[{"label":"网格","description":"两列","preview":"a\nb\nc\nd\ne\nf\ng\nh"},{"label":"列表","description":"","preview":""}]},{"question":"用哪种颜色？","header":"颜色","multi":false,"options":[{"label":"红","description":"","preview":""},{"label":"绿","description":"","preview":""}]}]"#;

#[test]
fn a_question_and_its_last_page_are_chinese() {
    chinese(|| {
        let mut d = driver(&format!("user q\n{ASK}\nend\n"), 80, 24);
        d.advance(2);
        let first = overlay(&d);
        for text in [
            "✔ 提交",
            "自己输入",
            "先聊聊这个问题",
            "备注：按 n 添加",
            "还有 2 行没显示",
            "Enter 选择 · ↑/↓ 移动 · n 加备注 · Esc 取消",
        ] {
            assert!(first.contains(text), "{text}\n{first}");
        }
        assert_not_mixed(&first);
        d.event(key(KeyCode::Right));
        d.event(key(KeyCode::Right));
        let last = overlay(&d);
        for text in [
            "看一下你的回答",
            "⚠ 还有问题没回答",
            "现在提交吗？",
            "1. 提交",
            "2. 取消",
        ] {
            assert!(last.contains(text), "{text}\n{last}");
        }
        assert_not_mixed(&last);
    });
}

#[test]
fn a_note_on_an_option_goes_to_the_model_in_english() {
    let answers = |lang| {
        l10n::with(lang, || {
            let one = format!(
                "{}]",
                &ASK[..ASK.find(",{\"question\":\"用哪种颜色").unwrap()]
            );
            let mut d = driver(&format!("user q\n{one}\nend\n"), 80, 24);
            d.advance(2);
            d.event(key(KeyCode::Char('n')));
            d.event(Event::Paste("wider".into()));
            d.event(key(KeyCode::Esc));
            d.event(key(KeyCode::Enter));
            d.kernel.answers.last().cloned()
        })
    };
    let english = answers(Lang::En);
    assert_eq!(
        english,
        Some(UiResponse::Answers(vec![vec!["网格\nNotes: wider".into()]]))
    );
    assert_eq!(answers(Lang::ZhCn), english);
}

#[test]
fn tool_cards_say_what_happened_in_chinese() {
    chinese(|| {
        let live = |name: &str, input: &str| {
            markdown::plain(&tool_card::live_card_lines(name, input, None, 80)[0])
        };
        assert_eq!(live("Bash", "{}"), "⏺ 正在运行命令…");
        assert_eq!(live("Read", "{}"), "⏺ 正在读取文件…");
        assert_eq!(live("Grep", "{}"), "⏺ 正在搜索内容…");
        assert_eq!(live("Glob", "{}"), "⏺ 正在查找文件…");
        let ls = r#"{"command":"ls -la"}"#;
        assert_eq!(
            done("Bash", ls, "a\nb", false),
            ["⏺ 已运行 1 条命令", "  ⎿  $ ls -la"]
        );
        assert_eq!(
            done("Bash", ls, r#"{"code":"permission_denied"}"#, true)[0],
            "⏺ 没有运行这条命令"
        );
        assert_eq!(
            done("Bash", ls, r#"{"code":"Aborted"}"#, true)[0],
            "⏺ 命令没有运行完"
        );
        assert_eq!(
            done(
                "Bash",
                ls,
                r#"{"status":"backgrounded","job_id":"7"}"#,
                false
            )[1],
            "  ⎿  ▶ 后台任务 7"
        );
        for (name, content, want) in [
            ("Read", "a\nb\n", "  ⎿  读了 2 行"),
            ("Grep", "a\n", "  ⎿  找到 1 条结果"),
            (
                "Bash",
                r#"{"stdout":"","stderr":"","exit_code":0}"#,
                "  ⎿  （没有输出）",
            ),
            (
                "Bash",
                r#"{"stdout":"","stderr":"","exit_code":3}"#,
                "  ⎿  退出码 3",
            ),
            (
                "ApplyPatch",
                r#"{"added":1,"modified":2,"deleted":0}"#,
                "  ⎿  已修改文件：新增 1 个，改动 2 个，删除 0 个",
            ),
            (
                "BashOutput",
                r#"{"job_id":"7","status":"exited","exit_code":1,"stdout":"ab"}"#,
                "  ⎿  后台任务 7 · 已结束（退出码 1） · 新输出 2 B",
            ),
            (
                "TaskCreate",
                r#"{"id":"3","subject":"写测试"}"#,
                "  ⎿  ✓ 已新建任务 #3：写测试",
            ),
            (
                "Agent",
                r#"{"final_text":"x","tool_calls":12,"tokens":34500}"#,
                "  ⎿  完成（用了 12 次工具 · 34.5k tokens · 48 秒）",
            ),
        ] {
            assert_eq!(result(name, content, false, 48_000)[0], want, "{name}");
        }
        assert_eq!(
            result("Edit", r#"{"code":"Aborted"}"#, true, 0),
            ["  ⎿  已中断 · 接下来想让 metacodes 做什么？"]
        );
        assert_eq!(
            tool_card::hidden_output_line(
                "Output hidden: this command read a stored password. Exit code 0. More."
            )
            .as_deref(),
            Some("输出已隐藏：这条命令读取了保存的密码（退出码 0）")
        );
    });
}

#[test]
fn what_a_tool_answered_stays_as_it_was() {
    let refused = r#"{"error":{"code":"not_read","detail":"file was not read first"}}"#;
    assert_eq!(
        chinese(|| result("Edit", refused, true, 0)),
        result("Edit", refused, true, 0)
    );
}

#[test]
fn a_subagent_tree_is_chinese() {
    let script = r#"user q
event {"agent_lifecycle":{"spawned":{"id":"a1","agent_type":"Explore","desc":"找配置","foreground":true}}}
event {"agent_lifecycle":{"spawned":{"id":"a2","agent_type":"Explore","desc":"读文档","foreground":true}}}
event {"agent_lifecycle":{"status":{"id":"a1","state":"running","turns":1,"tool_calls":2}}}
event {"agent_lifecycle":{"done":{"id":"a2","state":"done","turns":2,"tool_calls":3,"tokens":17300}}}
end
"#;
    chinese(|| {
        let mut d = driver(script, 80, 24);
        d.advance(5);
        let shown: Vec<String> = view::activity_lines(&d.state, 80)
            .iter()
            .map(|l| l.to_string())
            .collect();
        assert_eq!(
            shown[1..],
            [
                "⏺ 正在运行 1 个 Explore 子代理…",
                "   ├ 找配置 · 用了 2 次工具",
                "   │  ⎿ 正在进行…",
                "   └ 读文档 · 用了 3 次工具 · 17.3k tokens",
                "      ⎿ 完成",
            ]
        );
    });
}

const EFFORT: &str = r#"[{"id":"reasoning_effort","label":"Reasoning effort","kind":"enumeration","values":["low","high","max"]}]"#;

fn offers() -> String {
    let offer = |id: &str, provider: &str, name: &str, controls: &str| {
        format!(
            r#"{{"offer_id":"{id}","offer_revision":1,"provider":"{provider}","channel":"default","model":"{id}","display_name":"{name}","protocol":"openai_chat","region":null,"limits":{{"context_window":200000}},"controls":{controls}}}"#
        )
    };
    format!(
        r#"{{"offers":[{},{},{}]}}"#,
        offer("m1", "metask", "Claude Opus 4.6", "[]"),
        offer("d1", "deepseek", "DeepSeek V4 Pro", EFFORT),
        offer("d2", "deepseek", "DeepSeek V4.1 Flash", EFFORT),
    )
}

fn picker(cols: u16, rows: u16, in_use: &str) -> Driver {
    let mut d = driver("", cols, rows);
    d.kernel.offers = Some(offers());
    d.kernel.offer_in_use = Some(in_use.into());
    d.state.offer_in_use = Some(in_use.into());
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Char('o'),
        KeyModifiers::CONTROL,
    )));
    d
}

#[test]
fn the_model_picker_is_chinese_at_every_width() {
    chinese(|| {
        for (cols, rows) in [(120, 40), (80, 24), (60, 20), (40, 24)] {
            let d = picker(cols, rows, "d1");
            let shown = overlay(&d);
            for text in ["选择模型", "搜索：", "推理强度", "esc 取消", "enter"] {
                assert!(shown.contains(text), "{cols}: {text}\n{shown}");
            }
            assert!(
                shown.lines().all(|l| l.width() < usize::from(cols)),
                "{cols}\n{shown}"
            );
            assert!(shown.lines().count() <= usize::from(rows), "{shown}");
            assert_not_mixed(&shown);
        }
        let plain = overlay(&picker(80, 24, "m1"));
        assert!(plain.contains("  推理强度  不能调"), "{plain}");
    });
}

#[test]
fn the_model_picker_answers_a_search_in_chinese() {
    chinese(|| {
        let mut d = picker(80, 24, "d1");
        d.event(Event::Paste("flash".into()));
        let found = overlay(&d);
        assert!(found.contains("1 个结果"), "{found}");
        assert!(found.contains("esc 清空"), "{found}");
        d.event(Event::Paste("zzz".into()));
        let none = overlay(&d);
        assert!(none.contains("没有匹配的模型"), "{none}");
        assert_not_mixed(&none);
    });
}

#[test]
fn a_list_the_gateway_did_not_answer_keeps_its_reason_in_chinese() {
    assert_eq!(
        gateway_list::unread_text("rate limited"),
        "ctrl+r retries · Metask's model list could not be read (rate limited)"
    );
    chinese(|| {
        assert_eq!(
            gateway_list::unread_text("rate limited"),
            "没能读取 Metask 的模型列表（rate limited）· ctrl+r 重试"
        );
        assert_eq!(
            gateway_list::unlisted_text(gateway_list::NOT_SIGNED_IN),
            "Metask 没有返回模型列表：还没有登录"
        );
        assert_eq!(
            gateway_list::unlisted_text("rate limited"),
            "Metask 没有返回模型列表：rate limited"
        );
    });
}

#[test]
fn advice_after_a_failed_request_is_one_chinese_line_with_its_command() {
    let deepseek = Route {
        name: "DeepSeek".into(),
        key_variable: Some("DEEPSEEK_API_KEY".into()),
        ..Route::default()
    };
    let metask = Route {
        metask: true,
        ..Route::default()
    };
    chinese(|| {
        let advice = |category: &str, code, route: &Route, wait| {
            let text = next_step::render(category, code, route, "/s/.env", wait).unwrap();
            assert_not_mixed(&text);
            text
        };
        assert_eq!(
            advice("payment_required", None, &metask, None),
            "Metask 余额已用完。请充值，或换一个模型服务：/model"
        );
        assert_eq!(
            advice("payment_required", None, &deepseek, None),
            "DeepSeek 的余额或额度已用完。请到 DeepSeek 充值，或换一个模型服务：/model"
        );
        assert_eq!(
            advice("authentication", None, &metask, None),
            "Metask 登录已失效，请重新登录：/login"
        );
        assert_eq!(
            advice("authentication", None, &deepseek, None),
            "DeepSeek 不接受这个 API Key。请检查 /s/.env 或终端环境变量里的 DEEPSEEK_API_KEY，然后重新启动。"
        );
        assert_eq!(
            advice(
                "rate_limited",
                Some("usage_limit_reached"),
                &deepseek,
                Some(12_000_000)
            ),
            "DeepSeek 套餐的用量已到上限，约 3 小时 20 分钟后重置。到时再试，或换一个模型服务：/model"
        );
    });
}

#[test]
fn a_copy_notice_takes_the_longest_chinese_form_that_fits() {
    let chars = NonZeroUsize::new(1234).unwrap();
    chinese(|| {
        let fits = |notice: CopyNotice, width| fit_notice(notice.forms(), width);
        let copied = CopyNotice::SystemClipboard { chars };
        assert_eq!(fits(copied, 80), "✓ 已复制 1,234 个字符");
        assert_eq!(fits(copied, 20), "✓ 1,234 个字符");
        let sent = CopyNotice::TerminalClipboard { chars };
        assert_eq!(fits(sent, 80), "✓ 已把 1,234 个字符交给终端复制");
        assert_eq!(fits(sent, 28), "✓ 已交给终端 1,234 个字符");
        assert_eq!(fits(CopyNotice::TimedOut { chars }, 20), "! 复制超时");
        assert_eq!(fits(CopyNotice::TmuxDropped, 20), "! set-clipboard on");
        for notice in [
            copied,
            sent,
            CopyNotice::TmuxDropped,
            CopyNotice::TimedOut { chars },
        ] {
            let widths: Vec<usize> = notice.forms().iter().map(|f| f.width()).collect();
            assert!(widths.is_sorted_by(|a, b| a > b), "{widths:?}");
        }
    });
}

#[test]
fn the_mode_menu_explains_each_mode_in_chinese_and_keeps_what_is_typed() {
    chinese(|| {
        let mut d = driver("", 100, 30);
        for c in "/mode ".chars() {
            d.event(key(KeyCode::Char(c)));
            d.state.clock += std::time::Duration::from_millis(40);
            d.event(Event::Tick);
        }
        let menu: Vec<String> = view::menu_lines(&d.state, 100)
            .iter()
            .map(|l| l.to_string())
            .collect();
        let row = |name: &str| {
            menu.iter()
                .find(|l| l.contains(name))
                .unwrap_or_else(|| panic!("{name}\n{menu:#?}"))
        };
        assert!(row("/mode accept edits").contains("但改工作目录里的普通文件不再问你"));
        assert!(row("/mode allow rules only").contains("只做允许规则写明的操作"));
        let columns: Vec<usize> = menu
            .iter()
            .filter_map(|l| Some(l[..l.find(is_han)?].width()))
            .collect();
        assert_eq!(columns.len(), 5, "{menu:#?}");
        assert!(columns.iter().all(|c| *c == columns[0]), "{menu:#?}");
    });
}

#[test]
fn the_daily_windows_look_like_this() {
    chinese(|| {
        for (cols, rows) in [(80, 24), (60, 20)] {
            let mut permission = driver(WIDE_PERMISSION, cols, rows);
            permission.advance(2);
            insta::assert_snapshot!(format!("permission_{cols}x{rows}"), overlay(&permission));
            let mut question = driver(&format!("user q\n{ASK}\nend\n"), cols, rows);
            question.advance(2);
            insta::assert_snapshot!(format!("question_{cols}x{rows}"), overlay(&question));
        }
        for (cols, rows) in [(120, 40), (80, 24)] {
            insta::assert_snapshot!(
                format!("picker_{cols}x{rows}"),
                overlay(&picker(cols, rows, "d1"))
            );
        }
    });
}

#[test]
fn error_messages_keep_their_reason_verbatim_in_chinese() {
    let reason = "timeout after 15s";
    chinese(|| {
        for (shown, label) in [
            (
                metacodes_tui::l10n::gateway_unlisted(&"Metask", &reason),
                "gateway.unlisted",
            ),
            (
                metacodes_tui::l10n::gateway_unread(&"Metask", &reason),
                "gateway.unread",
            ),
            (
                metacodes_tui::l10n::gateway_unread_built_in(&"Metask", &reason),
                "gateway.unread_built_in",
            ),
            (
                metacodes_tui::l10n::gateway_unread_last(&"Metask", &reason),
                "gateway.unread_last",
            ),
            (
                metacodes_tui::l10n::openrouter_not_downloaded(&"OpenRouter", &reason),
                "openrouter.not_downloaded",
            ),
            (
                metacodes_tui::l10n::picker_keys_unknown(&reason),
                "picker.keys_unknown",
            ),
        ] {
            assert!(shown.contains(reason), "{label}: {shown}");
        }
    });
}
