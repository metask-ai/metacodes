use std::collections::HashMap;

use metacodes_tui::app::login::Choice;
use metacodes_tui::app::login::LoginDialog;
use metacodes_tui::app::login::Method;
use metacodes_tui::app::login::Provider;
use metacodes_tui::app::login::Stage as LoginStage;
use metacodes_tui::app::metask::KeptBox;
use metacodes_tui::app::metask::MetaskArgs;
use metacodes_tui::app::metask::MetaskDialog;
use metacodes_tui::app::metask::Stage as MetaskStage;
use metacodes_tui::app::metask::Standing;
use metacodes_tui::app::reports::logout_report;
use metacodes_tui::app::sessions::Picker;
use metacodes_tui::app::sessions::SessionEntry;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::route;
use metacodes_tui::route::ReminderContext;
use metacodes_tui::route::Unbound;
use metacodes_tui::view;
use serde_json::json;
use unicode_width::UnicodeWidthStr;

fn chinese<T>(body: impl FnOnce() -> T) -> T {
    l10n::with(Lang::ZhCn, body)
}

fn is_han(c: char) -> bool {
    ('\u{4e00}'..='\u{9fff}').contains(&c)
}

fn render(lines: Vec<ratatui::text::Line<'static>>) -> String {
    lines
        .into_iter()
        .map(|l| l.to_string().trim_end().to_string())
        .collect::<Vec<_>>()
        .join("\n")
}

fn sample_provider(id: &str, label: &str, key_grant: bool) -> Provider {
    Provider {
        id: id.into(),
        label: label.into(),
        aliases: Vec::new(),
        methods: if key_grant {
            vec!["browser".into(), "device_code".into(), "api_key".into()]
        } else {
            vec!["api_key".into()]
        },
        key_grant,
        grant_origin: key_grant.then(|| "https://openrouter.ai".into()),
        manage_url: None,
        oauth: false,
        unofficial: false,
        note: None,
        default_page: None,
        pages: Vec::new(),
        has_key: false,
    }
}

#[test]
fn resume_list_aligns_time_and_source_columns_in_chinese() {
    chinese(|| {
        let now_ns = 1_766_800_000_000_000_000i128;
        let picker = Picker::new(
            vec![
                SessionEntry {
                    session_id: "s1".into(),
                    custom_title: "修复中文路径".into(),
                    model: "deepseek-v4-pro".into(),
                    message_count: 12,
                    byte_size: 4096,
                    last_modified_ns: now_ns,
                    writer_product: "metacodes".into(),
                    ..Default::default()
                },
                SessionEntry {
                    session_id: "s2".into(),
                    custom_title: "Fix API auth retry".into(),
                    model: "claude-opus-4-6".into(),
                    message_count: 3,
                    byte_size: 512,
                    last_modified_ns: now_ns - 86_400_000_000_000i128 * 2,
                    writer_product: "metawork".into(),
                    ..Default::default()
                },
            ],
            now_ns,
        );
        let text = render(view::sessions::lines(&picker, &HashMap::new(), 80, 24));
        assert!(
            text.contains("恢复会话"),
            "expected Chinese /resume title:\n{text}"
        );
        assert!(
            text.contains("全部") && text.contains("条消息"),
            "expected Chinese tabs and message counts:\n{text}"
        );
        let detail_cols: Vec<Vec<usize>> = text
            .lines()
            .filter(|l| l.contains("条消息"))
            .map(|l| {
                l.match_indices(" · ")
                    .map(|(idx, _)| l[..idx].width())
                    .collect()
            })
            .collect();
        assert_eq!(detail_cols.len(), 2, "expected 2 session rows:\n{text}");
        assert_eq!(
            &detail_cols[0][..2],
            &detail_cols[1][..2],
            "time/source columns are misaligned:\n{text}"
        );
        assert_eq!(
            detail_cols[0].last(),
            detail_cols[1].last(),
            "model column is misaligned:\n{text}"
        );
    });
}

#[test]
fn login_steps_render_chinese_with_consequences_and_keep_reasons() {
    chinese(|| {
        let choices = vec![
            Choice {
                provider: sample_provider("openrouter", "OpenRouter", true),
                method: Method::KeyGrant,
            },
            Choice {
                provider: sample_provider("zai-coding-plan", "Z.ai", false),
                method: Method::ApiKey,
            },
        ];
        let mut choose = LoginDialog::new(choices.clone(), true, None);
        choose.stage = LoginStage::Choose;
        let choose_text = render(view::login::lines(&choose, 80));
        assert!(
            choose_text.chars().any(is_han) && choose_text.contains("登录"),
            "expected Chinese login choose screen:\n{choose_text}"
        );
        assert!(
            choose_text.contains("OpenRouter"),
            "provider name must stay unchanged:\n{choose_text}"
        );

        let mut how = LoginDialog::new(choices.clone(), true, None);
        how.stage = LoginStage::How;
        let how_text = render(view::login::lines(&how, 80));
        assert!(
            how_text.contains("账单") || how_text.contains("额度"),
            "expected billing consequence in Chinese:\n{how_text}"
        );

        let mut failed = LoginDialog::new(choices, true, None);
        failed.stage = LoginStage::Failed;
        failed.failure = "provider rejected token: invalid_grant".into();
        let failed_text = render(view::login::lines(&failed, 80));
        assert!(
            failed_text.contains("provider rejected token: invalid_grant"),
            "login failure must preserve verbatim reason:\n{failed_text}"
        );
        let flat: String = failed_text.lines().map(str::trim).collect();
        assert!(
            flat.contains("无法连接") && flat.contains("未保存任何凭据"),
            "expected Chinese failure headline and consequence:\n{failed_text}"
        );

        let kept = KeptBox {
            standing: Standing::OnModel("deepseek-v4-pro".into()),
            sel: 0,
            args: MetaskArgs {
                open_browser: true,
                device_code: false,
                over_ssh: false,
                reauth: false,
            },
            others: String::new(),
        };
        let kept_text = render(view::metask::kept_lines(&kept, 80));
        assert!(
            kept_text.contains("结束") && kept_text.contains("/model"),
            "expected Metask re-login consequence in Chinese:\n{kept_text}"
        );

        let mut metask = MetaskDialog::new(
            MetaskArgs {
                open_browser: true,
                device_code: false,
                over_ssh: false,
                reauth: false,
            },
            String::new(),
        );
        metask.stage = MetaskStage::Failed;
        metask.failure = "timeout waiting for callback".into();
        let metask_failed = render(view::metask::lines(&metask, 80));
        assert!(
            metask_failed.contains("timeout waiting for callback")
                && metask_failed.contains("未保存"),
            "Metask failure must explain nothing was stored and keep reason:\n{metask_failed}"
        );
    });
}

#[test]
fn unbound_reasons_return_chinese_with_commands_and_keep_short_reason_intact() {
    chinese(|| {
        let ctx = ReminderContext {
            env_path: Some("/tmp/.env".into()),
            template: false,
            environment_keys: Vec::new(),
            unchosen_local: Vec::new(),
        };
        let cases = [
            (Unbound::NothingConfigured, "/login", None),
            (Unbound::MetaskLoginIncomplete, "/login", None),
            (Unbound::MetaskModelUnchosen, "/model", None),
            (Unbound::SignedOut, "/login", None),
            (
                Unbound::MissingCredential {
                    display_name: "DeepSeek".into(),
                    variables: vec!["DEEPSEEK_API_KEY".into()],
                    login_id: Some("deepseek".into()),
                    metask: false,
                },
                "/login deepseek",
                Some("DEEPSEEK_API_KEY"),
            ),
            (
                Unbound::DirectoryUnchosen {
                    directory: "/work/app".into(),
                    config_path: "config.json".into(),
                    presets: vec!["fast".into()],
                    unreadable: Some("permission denied".into()),
                },
                "/model",
                Some("permission denied"),
            ),
            (
                Unbound::PresetUnavailable {
                    name: "fast".into(),
                    config_path: "config.json".into(),
                    why: "preset missing".into(),
                },
                "/model",
                Some("preset missing"),
            ),
            (
                Unbound::DefaultModelIncompatible {
                    model: "gpt-6".into(),
                    route: Some("DeepSeek".into()),
                    pin: None,
                    why: "model 'gpt-6' is not available on deepseek".into(),
                    from_env: false,
                },
                "/model",
                Some("gpt-6"),
            ),
            (
                Unbound::DefaultModelIncompatible {
                    model: "gpt-6".into(),
                    route: Some("DeepSeek".into()),
                    pin: None,
                    why: "model 'gpt-6' is not available on deepseek".into(),
                    from_env: true,
                },
                if cfg!(windows) {
                    "Remove-Item Env:METACODES_MODEL"
                } else {
                    "unset METACODES_MODEL"
                },
                Some("启动配置"),
            ),
        ];
        for (reason, command, must_keep) in cases {
            let text = route::reminder(&reason, &ctx);
            assert!(
                text.chars().any(is_han),
                "expected Chinese reminder for {reason:?}:\n{text}"
            );
            assert!(
                text.contains(command),
                "expected {command} in reminder for {reason:?}:\n{text}"
            );
            if let Some(verbatim) = must_keep {
                assert!(
                    text.contains(verbatim),
                    "expected verbatim {verbatim} in reminder for {reason:?}:\n{text}"
                );
            }
            let short = route::short_reason(&reason);
            assert!(
                !short.starts_with("未配置模型：") && !short.starts_with("No model is set up: "),
                "short_reason must omit full prefix: {short}"
            );
            assert!(
                short.chars().any(is_han),
                "expected Chinese short_reason for {reason:?}: {short}"
            );
        }
    });
}

#[test]
fn logout_report_explains_consequences_in_chinese() {
    chinese(|| {
        let metask = json!({
            "provider": "metask",
            "removed": { "session": true, "auth_file": false, "key": false },
            "default_cleared": true,
            "api_key_env": true
        });
        let metask_report = logout_report(&metask);
        let text = metask_report.text();
        assert!(
            text.contains("已退出 Metask") && text.contains("METASK_API_KEY"),
            "expected Chinese Metask logout report:\n{text}"
        );

        let openrouter = json!({
            "provider": "openrouter",
            "label": "OpenRouter",
            "removed": { "sign_in": false, "key": true },
            "key_grant": true,
            "key_manage_url": "https://openrouter.ai/keys/abc123"
        });
        let or_report = logout_report(&openrouter);
        let or_text = or_report.text();
        assert!(
            or_text.contains("https://openrouter.ai/keys/abc123") && or_text.contains("仍然有效"),
            "expected consequence that remote key still works until deleted:\n{or_text}"
        );
    });
}

#[test]
fn batch5_chinese_snapshots_80x24_and_60x20() {
    chinese(|| {
        let now_ns = 1_766_800_000_000_000_000i128;
        let picker = Picker::new(
            vec![
                SessionEntry {
                    session_id: "s1".into(),
                    custom_title: "修复中文路径".into(),
                    model: "deepseek-v4-pro".into(),
                    message_count: 12,
                    byte_size: 4096,
                    last_modified_ns: now_ns,
                    writer_product: "metacodes".into(),
                    ..Default::default()
                },
                SessionEntry {
                    session_id: "s2".into(),
                    custom_title: "Fix API auth retry".into(),
                    model: "claude-opus-4-6".into(),
                    message_count: 3,
                    byte_size: 512,
                    last_modified_ns: now_ns - 86_400_000_000_000i128 * 2,
                    writer_product: "metawork".into(),
                    ..Default::default()
                },
            ],
            now_ns,
        );
        insta::assert_snapshot!(
            "resume_80x24",
            render(view::sessions::lines(&picker, &HashMap::new(), 80, 24))
        );

        let choices = vec![
            Choice {
                provider: sample_provider("openrouter", "OpenRouter", true),
                method: Method::KeyGrant,
            },
            Choice {
                provider: sample_provider("zai-coding-plan", "Z.ai", false),
                method: Method::ApiKey,
            },
        ];
        let choose = LoginDialog::new(choices, true, None);
        insta::assert_snapshot!(
            "login_choose_80x24",
            render(view::login::lines(&choose, 80))
        );

        let kept = KeptBox {
            standing: Standing::OnModel("deepseek-v4-pro".into()),
            sel: 0,
            args: MetaskArgs {
                open_browser: true,
                device_code: false,
                over_ssh: false,
                reauth: false,
            },
            others: String::new(),
        };
        insta::assert_snapshot!(
            "metask_kept_80x24",
            render(view::metask::kept_lines(&kept, 80))
        );
        insta::assert_snapshot!(
            "metask_kept_60x20",
            render(view::metask::kept_lines(&kept, 60))
        );
    });
}

#[test]
fn english_short_reason_matches_original_bytes_for_every_variant() {
    l10n::with(Lang::En, || {
        let cases = [
            (Unbound::NothingConfigured, "No model is set up"),
            (
                Unbound::MetaskLoginIncomplete,
                "the Metask sign-in has no API key and model chosen yet",
            ),
            (
                Unbound::MetaskModelUnchosen,
                "the Metask sign-in has no model chosen yet; /model chooses one",
            ),
            (Unbound::SignedOut, "you signed out of Metask"),
            (
                Unbound::MissingCredential {
                    display_name: "Metask".into(),
                    variables: Vec::new(),
                    login_id: None,
                    metask: true,
                },
                "Metask has no sign-in",
            ),
            (
                Unbound::MissingCredential {
                    display_name: "DeepSeek".into(),
                    variables: vec!["DEEPSEEK_API_KEY".into()],
                    login_id: Some("deepseek".into()),
                    metask: false,
                },
                "DeepSeek has no key",
            ),
            (
                Unbound::DirectoryUnchosen {
                    directory: "/work/app".into(),
                    config_path: "config.json".into(),
                    presets: vec!["fast".into()],
                    unreadable: Some("permission denied".into()),
                },
                "No model is chosen for this directory: config.json cannot be read (permission denied), so no preset can be looked up, and global_default is off",
            ),
            (
                Unbound::DirectoryUnchosen {
                    directory: "/work/app".into(),
                    config_path: "config.json".into(),
                    presets: vec!["fast".into()],
                    unreadable: None,
                },
                "No model is chosen for this directory: it remembers no preset, and global_default is off",
            ),
            (
                Unbound::PresetUnavailable {
                    name: "fast".into(),
                    config_path: "config.json".into(),
                    why: "preset missing".into(),
                },
                "the preset fast cannot be used (preset missing)",
            ),
        ];
        for (reason, expected) in cases {
            assert_eq!(route::short_reason(&reason), expected, "{reason:?}");
        }
    });
}

#[test]
fn unavailable_default_notice_matches_english_and_keeps_reason_in_chinese() {
    let en = l10n::with(Lang::En, || {
        route::unavailable_default_notice(
            "offer-1",
            "Metask's model list could not be fetched (timeout)",
            "config.json",
            None,
        )
    });
    assert_eq!(
        en,
        "The default model stored with /model (offer-1) is unavailable for now: Metask's model list could not be fetched (timeout); nothing else is set up. It stays the default in config.json and is used again once a model list has it; /model chooses another."
    );
    chinese(|| {
        let zh = route::unavailable_default_notice(
            "offer-1",
            "没能拉取 Metask 的模型列表（503 Service Unavailable）",
            "config.json",
            None,
        );
        assert!(zh.contains("offer-1") && zh.contains("503 Service Unavailable"));
        assert!(zh.contains("暂时不可用") && zh.contains("/model"));
    });
}

fn contains_wrapped(lines: &[ratatui::text::Line<'static>], needle: &str) -> bool {
    let raw = lines
        .iter()
        .map(|l| l.to_string().trim().to_string())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if needle.chars().any(is_han) {
        let compact: String = raw.chars().filter(|c| !c.is_whitespace()).collect();
        let want: String = needle.chars().filter(|c| !c.is_whitespace()).collect();
        compact.contains(&want)
    } else {
        let norm = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
        norm(&raw).contains(&norm(needle))
    }
}

#[test]
fn narrow_wrap_keeps_full_login_and_metask_sentences_at_20_and_40_cols() {
    let long_reason = "provider gateway returned 503 Service Unavailable while verifying account quota and session tokens";
    for lang in [Lang::En, Lang::ZhCn] {
        l10n::with(lang, || {
            for cols in [20u16, 40u16] {
                let mut key_grant = LoginDialog::new(
                    vec![Choice {
                        provider: sample_provider("openrouter", "OpenRouter", true),
                        method: Method::KeyGrant,
                    }],
                    true,
                    None,
                );
                key_grant.stage = LoginStage::Failed;
                key_grant.pasting = false;
                key_grant.failure = long_reason.into();
                let rendered = view::login::lines(&key_grant, cols);
                let expected = metacodes_tui::app::login::key_grant_failure_line(
                    long_reason,
                    "OpenRouter",
                    "/login openrouter",
                );
                assert!(
                    contains_wrapped(&rendered, &expected),
                    "lang={lang:?} cols={cols} key_grant missing full text:\n{}",
                    render(rendered)
                );

                let mut keyed = LoginDialog::new(
                    vec![Choice {
                        provider: sample_provider("zai-coding-plan", "Z.ai", false),
                        method: Method::ApiKey,
                    }],
                    true,
                    None,
                );
                keyed.stage = LoginStage::Failed;
                keyed.failure = long_reason.into();
                let rendered = view::login::lines(&keyed, cols);
                let expected = l10n::login_key_not_stored(&"Z.ai", &long_reason);
                assert!(
                    contains_wrapped(&rendered, &expected),
                    "lang={lang:?} cols={cols} keyed missing full text:\n{}",
                    render(rendered)
                );

                let mut oauth = LoginDialog::new(
                    vec![Choice {
                        provider: sample_provider("openrouter", "OpenRouter", true),
                        method: Method::Browser,
                    }],
                    true,
                    None,
                );
                oauth.stage = LoginStage::Failed;
                oauth.pasting = false;
                oauth.failure = long_reason.into();
                let rendered = view::login::lines(&oauth, cols);
                let expected = l10n::login_failed(&"OpenRouter", &long_reason);
                assert!(
                    contains_wrapped(&rendered, &expected),
                    "lang={lang:?} cols={cols} oauth missing full text:\n{}",
                    render(rendered)
                );

                for standing in [Standing::Refused, Standing::ModelUnchosen] {
                    let kept = KeptBox {
                        standing: standing.clone(),
                        sel: 0,
                        args: MetaskArgs {
                            open_browser: true,
                            device_code: false,
                            over_ssh: false,
                            reauth: false,
                        },
                        others: String::new(),
                    };
                    let rendered = view::metask::kept_lines(&kept, cols);
                    let expected = match standing {
                        Standing::Refused => l10n::metask_kept_refused(),
                        Standing::ModelUnchosen => l10n::metask_kept_unchosen(),
                        _ => unreachable!(),
                    };
                    assert!(
                        contains_wrapped(&rendered, expected),
                        "lang={lang:?} cols={cols} kept {standing:?} missing full text:\n{}",
                        render(rendered)
                    );
                }

                let mut metask_fail = MetaskDialog::new(
                    MetaskArgs {
                        open_browser: true,
                        device_code: false,
                        over_ssh: false,
                        reauth: false,
                    },
                    String::new(),
                );
                metask_fail.stage = MetaskStage::Failed;
                metask_fail.failure = long_reason.into();
                let rendered = view::metask::lines_for(&metask_fail, cols, true);
                let expected = l10n::metask_failed(&long_reason);
                assert!(
                    contains_wrapped(&rendered, &expected),
                    "lang={lang:?} cols={cols} metask_failed missing full text:\n{}",
                    render(rendered)
                );
            }
        });
    }
}

fn contains_url(lines: &[ratatui::text::Line<'static>], url: &str) -> bool {
    let joined: String = lines
        .iter()
        .map(|l| l.to_string().trim().to_string())
        .collect::<Vec<_>>()
        .join("");
    joined.contains(url)
}

fn state_at(cols: u16, rows: u16) -> metacodes_tui::app::UiState {
    metacodes_tui::app::UiState::new(metacodes_tui::kernel::SessionInfo::default(), cols, rows)
}

#[test]
fn short_narrow_20x10_keeps_footer_option_and_code_visible() {
    for lang in [Lang::En, Lang::ZhCn] {
        l10n::with(lang, || {
            let mut login_choose = LoginDialog::new(
                vec![
                    Choice {
                        provider: sample_provider("openrouter", "OpenRouter", true),
                        method: Method::KeyGrant,
                    },
                    Choice {
                        provider: sample_provider("zai-coding-plan", "Z.ai", false),
                        method: Method::ApiKey,
                    },
                ],
                true,
                None,
            );
            login_choose.sel = 1;
            let mut state = state_at(20, 10);
            state.login_dialog = Some(login_choose);
            let choose_20x10 = view::overlay_lines(&state, 20).unwrap();
            assert!(choose_20x10.len() <= 9);
            let choose_text = render(choose_20x10.clone());
            assert!(
                choose_20x10.iter().any(|l| {
                    let s = l.to_string();
                    s.contains("❯") && s.contains("2. ") && s.contains("Z.ai")
                }),
                "lang={lang:?} selected login provider missing at 20x10:\n{choose_text}"
            );
            assert!(
                contains_wrapped(&choose_20x10, l10n::login_footer_choose()),
                "lang={lang:?} full login choose footer missing at 20x10:\n{choose_text}"
            );

            let kept = KeptBox {
                standing: Standing::Refused,
                sel: 1,
                args: MetaskArgs {
                    open_browser: true,
                    device_code: false,
                    over_ssh: false,
                    reauth: false,
                },
                others: String::new(),
            };
            let mut state = state_at(20, 10);
            let expected_label = kept.shown_labels()[1];
            state.metask_kept = Some(kept);
            let kept_20x10 = view::overlay_lines(&state, 20).unwrap();
            assert!(kept_20x10.len() <= 9);
            let kept_text = render(kept_20x10.clone());
            let label_prefix: String = expected_label.chars().take(4).collect();
            assert!(
                kept_20x10.iter().any(|l| {
                    let s = l.to_string();
                    s.contains("❯") && s.contains("2. ") && s.contains(&label_prefix)
                }),
                "lang={lang:?} selected option line missing at 20x10:\n{kept_text}"
            );
            assert!(
                contains_wrapped(&kept_20x10, l10n::metask_footer_keep()),
                "lang={lang:?} full metask footer missing at 20x10:\n{kept_text}"
            );

            let mut metask_sign = MetaskDialog::new(
                MetaskArgs {
                    open_browser: false,
                    device_code: true,
                    over_ssh: false,
                    reauth: false,
                },
                String::new(),
            );
            metask_sign.stage = MetaskStage::SigningIn;
            metask_sign.transcript = "https://metask.example/device\nCode: ABCD-1234".into();
            let mut state = state_at(20, 10);
            state.metask_dialog = Some(metask_sign);
            let sign_20x10 = view::overlay_lines(&state, 20).unwrap();
            assert!(sign_20x10.len() <= 9);
            let sign_text = render(sign_20x10.clone());
            assert!(
                contains_wrapped(&sign_20x10, "ABCD-1234"),
                "lang={lang:?} device code missing at 20x10:\n{sign_text}"
            );
            assert!(
                contains_url(&sign_20x10, "https://metask.example/device"),
                "lang={lang:?} full url missing at 20x10:\n{sign_text}"
            );
            assert!(
                contains_wrapped(&sign_20x10, l10n::login_footer_cancel()),
                "lang={lang:?} full metask cancel footer missing at 20x10:\n{sign_text}"
            );

            let mut login_sign = LoginDialog::new(
                vec![Choice {
                    provider: sample_provider("openrouter", "OpenRouter", true),
                    method: Method::DeviceCode,
                }],
                false,
                None,
            );
            login_sign.stage = LoginStage::Starting;
            login_sign.transcript = "https://openrouter.ai/auth\nCode: WXYZ-9876".into();
            let mut state = state_at(20, 10);
            state.login_dialog = Some(login_sign);
            let login_20x10 = view::overlay_lines(&state, 20).unwrap();
            assert!(login_20x10.len() <= 9);
            let login_text = render(login_20x10.clone());
            assert!(
                contains_wrapped(&login_20x10, "WXYZ-9876"),
                "lang={lang:?} login code missing at 20x10:\n{login_text}"
            );
            assert!(
                contains_url(&login_20x10, "https://openrouter.ai/auth"),
                "lang={lang:?} full login url missing at 20x10:\n{login_text}"
            );
            assert!(
                contains_wrapped(&login_20x10, l10n::login_footer_cancel()),
                "lang={lang:?} full login cancel footer missing at 20x10:\n{login_text}"
            );

            let mut code_entry = LoginDialog::new(
                vec![Choice {
                    provider: sample_provider("openrouter", "OpenRouter", true),
                    method: Method::DeviceCode,
                }],
                false,
                None,
            );
            code_entry.stage = LoginStage::CodeEntry;
            code_entry.verification_uri = "https://openrouter.ai/auth".into();
            for ch in "123456".chars() {
                assert!(code_entry.secret.push(ch));
            }
            let mut state = state_at(20, 10);
            state.login_dialog = Some(code_entry);
            let code_20x10 = view::overlay_lines(&state, 20).unwrap();
            assert!(code_20x10.len() <= 9);
            let code_text = render(code_20x10.clone());
            assert!(
                contains_url(&code_20x10, "https://openrouter.ai/auth"),
                "lang={lang:?} code entry url missing at 20x10:\n{code_text}"
            );
            assert!(
                code_text.contains(l10n::login_label_code()),
                "lang={lang:?} code entry input line missing at 20x10:\n{code_text}"
            );
            assert!(
                contains_wrapped(&code_20x10, l10n::login_footer_finish()),
                "lang={lang:?} full code entry footer missing at 20x10:\n{code_text}"
            );

            let help = metacodes_tui::app::help::HelpDialog::new(0);
            let mut state = state_at(20, 10);
            state.help_dialog = Some(help);
            let help_general = view::overlay_lines(&state, 20).unwrap();
            assert!(help_general.len() <= 9);
            let help_gen_text = render(help_general.clone());
            assert!(
                contains_wrapped(&help_general, l10n::help_footer()),
                "lang={lang:?} full help general footer missing at 20x10:\n{help_gen_text}"
            );
            let first_shortcut =
                view::shortcut_lines(metacodes_tui::term::newline::Newline::ShiftEnter, 19)
                    .into_iter()
                    .find(|l| !l.trim().is_empty())
                    .unwrap();
            let first_token = first_shortcut.split_whitespace().next().unwrap();
            assert!(
                help_gen_text.contains(first_token),
                "lang={lang:?} help general shortcut missing at 20x10:\n{help_gen_text}"
            );

            let mut help_cmds = metacodes_tui::app::help::HelpDialog::new(0);
            help_cmds.tab = metacodes_tui::app::help::Tab::Commands;
            let cmd_names: Vec<_> = help_cmds.commands().map(|c| c.name).collect();
            assert!(cmd_names.len() >= 2);
            let mut state = state_at(20, 10);
            state.help_dialog = Some(help_cmds);
            let cmds_top0 = view::overlay_lines(&state, 20).unwrap();
            assert!(cmds_top0.len() <= 9);
            let cmds_top0_text = render(cmds_top0.clone());
            assert!(
                cmds_top0_text.contains(cmd_names[0]),
                "lang={lang:?} first command missing at 20x10:\n{cmds_top0_text}"
            );
            assert!(
                contains_wrapped(&cmds_top0, l10n::help_footer()),
                "lang={lang:?} full help commands footer missing at 20x10:\n{cmds_top0_text}"
            );

            help_cmds.key_for(
                crossterm::event::KeyEvent::new(
                    crossterm::event::KeyCode::Down,
                    crossterm::event::KeyModifiers::NONE,
                ),
                10,
                20,
            );
            assert_eq!(help_cmds.top, 1);
            let mut state = state_at(20, 10);
            state.help_dialog = Some(help_cmds);
            let cmds_top1 = view::overlay_lines(&state, 20).unwrap();
            assert!(cmds_top1.len() <= 9);
            let cmds_top1_text = render(cmds_top1.clone());
            assert!(
                cmds_top1_text.contains(cmd_names[1]),
                "lang={lang:?} second command missing after scroll at 20x10:\n{cmds_top1_text}"
            );
            assert!(
                contains_wrapped(&cmds_top1, l10n::help_footer()),
                "lang={lang:?} full help commands footer missing after scroll at 20x10:\n{cmds_top1_text}"
            );

            let down = crossterm::event::KeyEvent::new(
                crossterm::event::KeyCode::Down,
                crossterm::event::KeyModifiers::NONE,
            );
            for (cols, rows) in [(20u16, 10u16), (40, 10), (20, 24), (79, 24), (20, 6)] {
                let mut h = metacodes_tui::app::help::HelpDialog::new(0);
                h.tab = metacodes_tui::app::help::Tab::Commands;
                let mut state = state_at(cols, rows);
                state.help_dialog = Some(h);
                let first_frame = view::overlay_lines(&state, cols).unwrap();
                assert!(first_frame.len() <= (rows as usize).saturating_sub(1).max(1));
                let first_text = render(first_frame);
                assert!(
                    first_text.contains(cmd_names[0]),
                    "lang={lang:?} {cols}x{rows} top=0 command missing:\n{first_text}"
                );
                let mut steps = 0usize;
                while h.key_for(down, rows as usize, cols as usize)
                    == metacodes_tui::app::help::Step::Redraw
                {
                    steps += 1;
                    assert!(steps <= cmd_names.len());
                }
                assert_eq!(h.top, cmd_names.len() - 1);
                assert_eq!(
                    h.key_for(down, rows as usize, cols as usize),
                    metacodes_tui::app::help::Step::None
                );
                assert_eq!(h.top, cmd_names.len() - 1);
                let mut state = state_at(cols, rows);
                state.help_dialog = Some(h);
                let last_frame = view::overlay_lines(&state, cols).unwrap();
                assert!(last_frame.len() <= (rows as usize).saturating_sub(1).max(1));
                let last_text = render(last_frame);
                assert!(
                    last_text.contains(cmd_names[cmd_names.len() - 1]),
                    "lang={lang:?} {cols}x{rows} last command missing:\n{last_text}"
                );
            }

            assert_eq!(
                metacodes_tui::app::help::HelpDialog::visible_entries_for(24, 80),
                metacodes_tui::app::help::HelpDialog::visible_entries(24)
            );
        });
    }
}

#[test]
fn overlay_at_80x24_matches_unfitted_lines_even_for_long_errors() {
    let huge_reason = "service unavailable while verifying quota ".repeat(60);
    let mut login_fail = LoginDialog::new(
        vec![Choice {
            provider: sample_provider("openrouter", "OpenRouter", true),
            method: Method::Browser,
        }],
        true,
        None,
    );
    login_fail.stage = LoginStage::Failed;
    login_fail.pasting = true;
    login_fail.failure = huge_reason.clone();
    let expected_login = render(view::login::lines(&login_fail, 80));
    assert!(expected_login.lines().count() > 23);
    let mut state = state_at(80, 24);
    state.login_dialog = Some(login_fail);
    assert_eq!(
        render(view::overlay_lines(&state, 80).unwrap()),
        expected_login
    );

    let mut metask_fail = MetaskDialog::new(
        MetaskArgs {
            open_browser: true,
            device_code: false,
            over_ssh: false,
            reauth: false,
        },
        String::new(),
    );
    metask_fail.stage = MetaskStage::Failed;
    metask_fail.failure = huge_reason;
    let expected_metask = render(view::metask::lines_for(&metask_fail, 80, true));
    assert!(expected_metask.lines().count() > 23);
    let mut state = state_at(80, 24);
    state.metask_dialog = Some(metask_fail);
    assert_eq!(
        render(view::overlay_lines(&state, 80).unwrap()),
        expected_metask
    );

    let kept = KeptBox {
        standing: Standing::OnModel("deepseek-v4-pro".into()),
        sel: 0,
        args: MetaskArgs {
            open_browser: true,
            device_code: false,
            over_ssh: false,
            reauth: false,
        },
        others: String::new(),
    };
    let expected_kept = render(view::metask::kept_lines(&kept, 80));
    let mut state = state_at(80, 24);
    state.metask_kept = Some(kept);
    assert_eq!(
        render(view::overlay_lines(&state, 80).unwrap()),
        expected_kept
    );
}
