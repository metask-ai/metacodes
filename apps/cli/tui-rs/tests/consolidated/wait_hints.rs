use std::path::Path;
use std::time::Duration;

use crate::common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::app::sessions;
use metacodes_tui::app::stopping;
use metacodes_tui::kernel::CoreEvent;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::StopReason;
use metacodes_tui::kernel::UiRequest;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::transcript::CellKind;
use metacodes_tui::view;
use ratatui::Terminal;
use ratatui::backend::TestBackend;
use unicode_width::UnicodeWidthStr;

fn emit(d: &mut Driver, json: &str) {
    let ev = CoreEvent::decode(json).expect("decode core event");
    d.event(Event::Kernel(KernelMsg::Event(ev)));
}

fn tick_later(d: &mut Driver, ms: u64) {
    d.state.clock += Duration::from_millis(ms);
    d.event(Event::Tick);
}

fn spinner(d: &Driver) -> String {
    view::spinner_line(&d.state)
        .expect("spinner line")
        .to_string()
}

fn start_turn(width: u16) -> Driver {
    let mut d = Driver::new("user hi\nstuck\n", width, 30, Path::new("/work/project"));
    d.advance(2);
    assert!(d.state.is_generating());
    d
}

fn render_screen(d: &Driver) -> Vec<String> {
    let mut term = Terminal::new(TestBackend::new(d.state.width, d.state.height)).unwrap();
    term.draw(|f| view::render(&d.state, f)).unwrap();
    let buf = term.backend().buffer();
    (0..buf.area.height)
        .map(|y| {
            let mut row = String::new();
            let mut skip = false;
            for x in 0..buf.area.width {
                if skip {
                    skip = false;
                    continue;
                }
                let sym = buf[(x, y)].symbol();
                if UnicodeWidthStr::width(sym) == 2 {
                    skip = true;
                }
                row.push_str(sym);
            }
            row.trim_end().to_string()
        })
        .collect()
}

#[test]
fn wait_hints_render_all_six_spinner_states_verbatim() {
    let mut d = start_turn(120);

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":1,"active":true,"kind":"waiting_head","elapsed_ms":35000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert!(
        spinner(&d).ends_with(" Still waiting for a response · 35s · esc to stop"),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":2,"active":true,"kind":"retrying_head_timeout","elapsed_ms":120000,"remaining_delay_ms":0,"attempt":2,"max":3,"reason":"head_timeout","leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert!(
        spinner(&d).ends_with(" No response after 2m · trying again (2 of 3) · esc to stop"),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":3,"active":true,"kind":"waiting_body","elapsed_ms":75000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert!(
        spinner(&d).ends_with(" No new content for 1m 15s · esc to stop"),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":4,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
    );
    assert!(
        spinner(&d).ends_with(
            " Can't reach the model service · offline 1m 20s · next try in 6s · esc to stop"
        ),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":5,"active":true,"kind":"connection_dropped","elapsed_ms":3000,"remaining_delay_ms":3000,"attempt":2,"max":3,"reason":"stream_interrupted","leave_recovery_note":false,"outage_elapsed_ms":3000}}"#,
    );
    assert!(
        spinner(&d).ends_with(" Connection dropped · next try in 3s · esc to stop"),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":6,"active":true,"kind":"service_busy","elapsed_ms":5000,"remaining_delay_ms":8000,"attempt":3,"max":10,"reason":"rate_limited","leave_recovery_note":false,"outage_elapsed_ms":5000}}"#,
    );
    assert!(
        spinner(&d).ends_with(" The service is busy · next try in 8s (3 of 10) · esc to stop"),
        "{}",
        spinner(&d)
    );
}

#[test]
fn narrow_window_drops_next_try_then_duration_and_keeps_reason_and_esc() {
    let mut d = start_turn(100);
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":1,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
    );
    assert!(
        spinner(&d).contains("offline 1m 20s · next try in 6s · esc to stop"),
        "{}",
        spinner(&d)
    );

    d.state.width = 65;
    let mid = spinner(&d);
    assert!(
        mid.ends_with(" Can't reach the model service · offline 1m 20s · esc to stop"),
        "{mid}"
    );
    assert!(!mid.contains("next try in"), "{mid}");

    d.state.width = 48;
    let tight = spinner(&d);
    assert!(
        tight.ends_with(" Can't reach the model service · esc to stop"),
        "{tight}"
    );
    assert!(!tight.contains("offline"), "{tight}");
    assert!(!tight.contains("next try in"), "{tight}");
}

#[test]
fn local_tick_advances_wait_numbers_and_clamps_sleep_jumps() {
    let mut d = start_turn(120);
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":1,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
    );

    tick_later(&mut d, 1_000);
    assert!(
        spinner(&d).ends_with(
            " Can't reach the model service · offline 1m 21s · next try in 5s · esc to stop"
        ),
        "{}",
        spinner(&d)
    );

    tick_later(&mut d, 7_200_000);
    let after_sleep = spinner(&d);
    assert!(
        after_sleep.ends_with(
            " Can't reach the model service · offline 1m 22s · next try in 4s · esc to stop"
        ),
        "{after_sleep}"
    );
}

#[test]
fn twenty_retries_do_not_spam_transcript_and_thirty_second_recovery_leaves_one_notice() {
    let mut d = start_turn(120);
    for attempt in 1..=20u32 {
        emit(
            &mut d,
            &format!(
                r#"{{"retry_notice":{{"attempt":{attempt},"max":64,"delay_ms":1000,"next_attempt":{},"outage_elapsed_ms":{},"retracted_visible_output":false,"reason":"connection_failed"}}}}"#,
                attempt + 1,
                attempt as u64 * 1000
            ),
        );
    }
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert!(notices.is_empty(), "unexpected retry spam: {notices:?}");

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":1,"active":true,"kind":"unreachable","elapsed_ms":192000,"remaining_delay_ms":0,"attempt":21,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":192000}}"#,
    );
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":2,"active":false,"kind":"unreachable","elapsed_ms":0,"remaining_delay_ms":0,"attempt":0,"max":0,"reason":null,"leave_recovery_note":true,"outage_elapsed_ms":192000}}"#,
    );
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert_eq!(notices, vec!["Offline for 3m 12s, then continued."]);
    assert!(
        !spinner(&d).contains("Can't reach"),
        "wait hint should clear on recovery: {}",
        spinner(&d)
    );
}

#[test]
fn cut_off_notice_appears_only_when_visible_output_was_retracted() {
    let mut d = start_turn(120);
    emit(
        &mut d,
        r#"{"output_segment_end":{"index":0,"turn":1,"group":0,"disposition":"discarded","bytes":0}}"#,
    );
    emit(
        &mut d,
        r#"{"retry_notice":{"attempt":1,"max":3,"delay_ms":1000,"next_attempt":2,"outage_elapsed_ms":1000,"retracted_visible_output":false,"reason":"stream_interrupted"}}"#,
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| c.kind != CellKind::Notice),
        "{:?}",
        d.state.transcript.cells()
    );

    emit(
        &mut d,
        r#"{"retry_notice":{"attempt":2,"max":3,"delay_ms":3000,"next_attempt":3,"outage_elapsed_ms":4000,"retracted_visible_output":true,"reason":"stream_interrupted"}}"#,
    );
    let notices: Vec<&str> = d
        .state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Notice)
        .map(|c| c.text.as_str())
        .collect();
    assert_eq!(
        notices,
        vec!["The reply above was cut off. Starting it again."]
    );
}

#[test]
fn wait_status_clears_on_content_tool_and_esc() {
    let mut d = start_turn(120);
    let wait_ev = r#"{"wait_notice":{"seq":1,"active":true,"kind":"waiting_head","elapsed_ms":25000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#;

    emit(&mut d, wait_ev);
    assert!(spinner(&d).contains("Still waiting for a response"));
    emit(&mut d, r#"{"text_chunk":"hello"}"#);
    assert!(!spinner(&d).contains("Still waiting for a response"));

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":2,"active":true,"kind":"waiting_body","elapsed_ms":65000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert!(spinner(&d).contains("No new content for 1m 5s"));
    emit(&mut d, r#"{"thinking_chunk":"hmm"}"#);
    assert!(!spinner(&d).contains("No new content"));

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":3,"active":true,"kind":"waiting_body","elapsed_ms":65000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert!(spinner(&d).contains("No new content"));
    emit(
        &mut d,
        r#"{"tool_start":{"id":"t1","name":"Read","input":"{}"}}"#,
    );
    assert!(!spinner(&d).contains("No new content"));

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":4,"active":true,"kind":"unreachable","elapsed_ms":10000,"remaining_delay_ms":4000,"attempt":3,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":10000}}"#,
    );
    assert!(spinner(&d).contains("Can't reach the model service"));
    d.event(Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));
    assert!(!spinner(&d).contains("Can't reach the model service"));
}

#[test]
fn terminal_failure_messages_match_wait_hints_with_indented_technical_error() {
    let cases = [
        (
            r#"{"model_error":{"category":"connection","message":"The model request failed: ConnectionRefused.","attempts":53,"synthetic_message":true,"elapsed_ms":601700}}"#,
            "Could not reach the model service for 10 minutes. Check your network, then send again.\n  The model request failed: ConnectionRefused.",
        ),
        (
            r#"{"model_error":{"category":"timeout","code":"response_head_timeout","message":"No response header received after 120s.","attempts":3,"synthetic_message":true,"elapsed_ms":362700}}"#,
            "The model service did not respond (3 tries, 6 minutes). Try again later or switch models with /model.\n  No response header received after 120s.",
        ),
        (
            r#"{"model_error":{"category":"unexpected_html","code":"html_response","message":"Received an HTML web page instead of a model response. Check whether Wi-Fi sign-in is required or a proxy intercepted the connection.","attempts":1,"synthetic_message":true,"elapsed_ms":150}}"#,
            "Received a web page instead of a model reply. You may need to sign in to this Wi-Fi, or a proxy is in the way.\n  Received an HTML web page instead of a model response. Check whether Wi-Fi sign-in is required or a proxy intercepted the connection.",
        ),
    ];

    for (raw_error, expected) in cases {
        let mut d = start_turn(120);
        emit(&mut d, raw_error);
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
            StopReason::ApiError,
            1,
            0,
        ))));
        let err = d
            .state
            .transcript
            .cells()
            .iter()
            .rev()
            .find(|c| c.kind == CellKind::Error)
            .expect("error cell");
        assert_eq!(err.text, expected);
    }
}

#[test]
fn forty_column_narrow_window_preserves_esc_to_stop_and_truncated_reason_within_width() {
    let mut d = start_turn(40);
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":1,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
    );
    let unreachable_40 = spinner(&d);
    assert!(
        unreachable_40.ends_with(" Can't reach the model s… · esc to stop"),
        "{unreachable_40}"
    );
    assert!(
        unreachable_40.ends_with(" · esc to stop"),
        "{unreachable_40}"
    );
    assert!(
        UnicodeWidthStr::width(unreachable_40.as_str()) <= 40,
        "{unreachable_40} (width={})",
        UnicodeWidthStr::width(unreachable_40.as_str())
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":2,"active":true,"kind":"waiting_head","elapsed_ms":35000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    let head_40 = spinner(&d);
    assert!(
        head_40.ends_with(" Still waiting for a res… · esc to stop"),
        "{head_40}"
    );
    assert!(
        UnicodeWidthStr::width(head_40.as_str()) <= 40,
        "{head_40} (width={})",
        UnicodeWidthStr::width(head_40.as_str())
    );

    d.state.width = 14;
    let esc_only = spinner(&d);
    assert!(esc_only.ends_with(" esc to stop"), "{esc_only}");
    assert!(
        UnicodeWidthStr::width(esc_only.as_str()) <= 14,
        "{esc_only} (width={})",
        UnicodeWidthStr::width(esc_only.as_str())
    );

    d.state.width = 10;
    let extreme = spinner(&d);
    assert!(
        UnicodeWidthStr::width(extreme.as_str()) <= 10,
        "{extreme} (width={})",
        UnicodeWidthStr::width(extreme.as_str())
    );
}

#[test]
fn terminal_failure_formats_custom_attempt_and_duration_values() {
    let cases = [
        (
            r#"{"model_error":{"category":"connection","message":"The model request failed: ConnectionRefused.","attempts":2,"synthetic_message":true,"elapsed_ms":45000}}"#,
            "Could not reach the model service for 45 seconds. Check your network, then send again.\n  The model request failed: ConnectionRefused.",
        ),
        (
            r#"{"model_error":{"category":"timeout","code":"response_head_timeout","message":"No response header received after 45s.","attempts":2,"synthetic_message":true,"elapsed_ms":45000}}"#,
            "The model service did not respond (2 tries, 45 seconds). Try again later or switch models with /model.\n  No response header received after 45s.",
        ),
        (
            r#"{"model_error":{"category":"timeout","code":"response_head_timeout","message":"No response header received after 120s.","attempts":1,"synthetic_message":true,"elapsed_ms":120000}}"#,
            "The model service did not respond (1 try, 2 minutes). Try again later or switch models with /model.\n  No response header received after 120s.",
        ),
        (
            r#"{"model_error":{"category":"connection","message":"The model request failed: ConnectionRefused.","attempts":2,"synthetic_message":true,"elapsed_ms":60000}}"#,
            "Could not reach the model service for 1 minute. Check your network, then send again.\n  The model request failed: ConnectionRefused.",
        ),
    ];

    for (raw_error, expected) in cases {
        let mut d = start_turn(120);
        emit(&mut d, raw_error);
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
            StopReason::ApiError,
            1,
            0,
        ))));
        let err = d
            .state
            .transcript
            .cells()
            .iter()
            .rev()
            .find(|c| c.kind == CellKind::Error)
            .expect("error cell");
        assert_eq!(err.text, expected);
    }
}

#[test]
fn out_of_order_wait_notice_seq_is_ignored_without_regression() {
    let mut d = start_turn(120);
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":5,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
    );
    assert_eq!(d.state.last_wait_seq, 5);
    assert!(
        spinner(&d).ends_with(
            " Can't reach the model service · offline 1m 20s · next try in 6s · esc to stop"
        ),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":3,"active":true,"kind":"waiting_head","elapsed_ms":25000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert_eq!(d.state.last_wait_seq, 5);
    assert!(
        spinner(&d).ends_with(
            " Can't reach the model service · offline 1m 20s · next try in 6s · esc to stop"
        ),
        "{}",
        spinner(&d)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":4,"active":false,"kind":"unreachable","elapsed_ms":0,"remaining_delay_ms":0,"attempt":0,"max":0,"reason":null,"leave_recovery_note":true,"outage_elapsed_ms":40000}}"#,
    );
    assert_eq!(d.state.last_wait_seq, 5);
    assert!(
        spinner(&d).contains("Can't reach the model service"),
        "{}",
        spinner(&d)
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| c.kind != CellKind::Notice)
    );

    emit(
        &mut d,
        r#"{"wait_notice":{"seq":6,"active":false,"kind":"unreachable","elapsed_ms":0,"remaining_delay_ms":0,"attempt":0,"max":0,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert_eq!(d.state.last_wait_seq, 6);
    assert!(!spinner(&d).contains("Can't reach"), "{}", spinner(&d));
}

#[test]
fn chinese_wait_hints_render_all_six_states_recovery_retraction_stopping_and_errors() {
    l10n::with(Lang::ZhCn, || {
        let mut d = start_turn(120);

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":1,"active":true,"kind":"waiting_head","elapsed_ms":35000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
        );
        assert!(
            spinner(&d).ends_with(" 正在等待服务响应 · 已等待 35 秒 · esc 停止"),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":2,"active":true,"kind":"retrying_head_timeout","elapsed_ms":120000,"remaining_delay_ms":0,"attempt":2,"max":3,"reason":"head_timeout","leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
        );
        assert!(
            spinner(&d)
                .ends_with(" 已等待 2 分钟，仍未收到响应 · 正在重试（第 2/3 次） · esc 停止"),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":3,"active":true,"kind":"waiting_body","elapsed_ms":75000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
        );
        assert!(
            spinner(&d).ends_with(" 已等待 1 分 15 秒，暂无新内容 · esc 停止"),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":4,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
        );
        assert!(
            spinner(&d).ends_with(
                " 无法连接模型服务，网络连接中断 · 已中断 1 分 20 秒 · 6 秒后重试 · esc 停止"
            ),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":5,"active":true,"kind":"connection_dropped","elapsed_ms":3000,"remaining_delay_ms":3000,"attempt":2,"max":3,"reason":"stream_interrupted","leave_recovery_note":false,"outage_elapsed_ms":3000}}"#,
        );
        assert!(
            spinner(&d).ends_with(" 网络连接中断，正在重试 · 3 秒后重试 · esc 停止"),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":6,"active":true,"kind":"service_busy","elapsed_ms":5000,"remaining_delay_ms":8000,"attempt":3,"max":10,"reason":"rate_limited","leave_recovery_note":false,"outage_elapsed_ms":5000}}"#,
        );
        assert!(
            spinner(&d).ends_with(" 模型服务繁忙 · 8 秒后重试（第 3/10 次） · esc 停止"),
            "{}",
            spinner(&d)
        );

        emit(
            &mut d,
            r#"{"wait_notice":{"seq":7,"active":false,"kind":"unreachable","elapsed_ms":0,"remaining_delay_ms":0,"attempt":0,"max":0,"reason":null,"leave_recovery_note":true,"outage_elapsed_ms":192000}}"#,
        );
        assert!(
            spinner(&d).ends_with(" 正在思考…"),
            "after recovery Chinese spinner should fall back to localized thinking verb: {}",
            spinner(&d)
        );
        emit(
            &mut d,
            r#"{"retry_notice":{"attempt":1,"max":3,"delay_ms":1000,"next_attempt":2,"outage_elapsed_ms":1000,"retracted_visible_output":true,"reason":"stream_interrupted"}}"#,
        );
        let notices: Vec<&str> = d
            .state
            .transcript
            .cells()
            .iter()
            .filter(|c| c.kind == CellKind::Notice)
            .map(|c| c.text.as_str())
            .collect();
        assert_eq!(
            notices,
            vec![
                "网络已恢复（此前中断 3 分 12 秒），继续生成回复。",
                "上面的回复传输中断，正在重新生成。",
            ]
        );

        d.event(Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));
        assert_eq!(stopping::hint(&d.state).as_deref(), Some("正在停止…"));

        let error_cases = [
            (
                r#"{"model_error":{"category":"connection","message":"ConnectionRefused","attempts":10,"synthetic_message":true,"elapsed_ms":600000}}"#,
                "无法连接模型服务（已持续 10 分钟）。请检查网络连接后重新发送。\n原文：ConnectionRefused",
            ),
            (
                r#"{"model_error":{"category":"timeout","code":"response_head_timeout","message":"No response header received after 120s.","attempts":3,"synthetic_message":true,"elapsed_ms":360000}}"#,
                "模型服务未响应（尝试 3 次，共 6 分钟）。请稍后重试，或用 /model 切换模型。\n原文：No response header received after 120s.",
            ),
            (
                r#"{"model_error":{"category":"unexpected_html","code":"html_response","message":"HTML body detected","attempts":1,"synthetic_message":true,"elapsed_ms":150}}"#,
                "收到的是网页而不是模型回复。当前网络可能需要在浏览器完成登录认证，或连接被代理拦截。\n原文：HTML body detected",
            ),
        ];
        for (raw_error, expected) in error_cases {
            let mut err_d = start_turn(120);
            emit(&mut err_d, raw_error);
            err_d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
                StopReason::ApiError,
                1,
                0,
            ))));
            let err = err_d
                .state
                .transcript
                .cells()
                .iter()
                .rev()
                .find(|c| c.kind == CellKind::Error)
                .expect("error cell");
            assert_eq!(err.text, expected);
        }
    });
}

#[test]
fn chinese_narrow_window_truncates_by_display_width_and_preserves_localized_esc_suffix() {
    l10n::with(Lang::ZhCn, || {
        let mut d = start_turn(100);
        emit(
            &mut d,
            r#"{"wait_notice":{"seq":1,"active":true,"kind":"unreachable","elapsed_ms":80000,"remaining_delay_ms":6000,"attempt":11,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":80000}}"#,
        );
        let wide = spinner(&d);
        assert!(
            wide.ends_with(
                " 无法连接模型服务，网络连接中断 · 已中断 1 分 20 秒 · 6 秒后重试 · esc 停止"
            ),
            "{wide}"
        );

        d.state.width = 65;
        let mid = spinner(&d);
        assert!(
            mid.ends_with(" 无法连接模型服务，网络连接中断 · 已中断 1 分 20 秒 · esc 停止"),
            "{mid}"
        );
        assert!(UnicodeWidthStr::width(mid.as_str()) <= 65, "{mid}");

        d.state.width = 48;
        let short = spinner(&d);
        assert!(
            short.ends_with(" 无法连接模型服务，网络连接中断 · esc 停止"),
            "{short}"
        );
        assert!(UnicodeWidthStr::width(short.as_str()) <= 48, "{short}");

        d.state.width = 40;
        let narrow_40 = spinner(&d);
        assert!(
            narrow_40.ends_with(" 无法连接模型服务，网络连接… · esc 停止"),
            "{narrow_40}"
        );
        assert!(
            narrow_40.len() > 40,
            "UTF-8 byte length must exceed 40 while display width fits 40: {narrow_40}"
        );
        assert_eq!(
            UnicodeWidthStr::width(narrow_40.as_str()),
            40,
            "{narrow_40}"
        );

        for cols in [36u16, 30, 24, 18, 14, 10, 7] {
            d.state.width = cols;
            let line = spinner(&d);
            let w = UnicodeWidthStr::width(line.as_str());
            assert!(
                w <= usize::from(cols),
                "cols={cols} width={w} line={line:?}"
            );
            assert!(!line.contains('\u{FFFD}'), "{line:?}");
        }
    });
}

#[test]
fn legacy_kernel_events_without_abi_40_fields_remain_backward_compatible() {
    let mut d = start_turn(100);
    emit(
        &mut d,
        r#"{"retry_notice":{"attempt":3,"max":4,"delay_ms":2000}}"#,
    );
    assert!(
        d.state
            .transcript
            .cells()
            .iter()
            .all(|c| c.kind != CellKind::Notice)
    );
    emit(
        &mut d,
        r#"{"model_error":{"category":"invalid_request","message":"legacy bad request"}}"#,
    );
    let err = d.state.model_error.as_ref().expect("decoded model_error");
    assert!(!err.synthetic_message);
    assert_eq!(err.elapsed_ms, 0);
}

#[test]
fn session_clear_resume_model_error_and_permission_request_reset_wait_state_without_occluding_ui() {
    let mut d = start_turn(40);
    d.state.height = 20;
    d.event(Event::Paste("draft-input-keep".into()));
    emit(
        &mut d,
        r#"{"wait_notice":{"seq":9,"active":true,"kind":"unreachable","elapsed_ms":45000,"remaining_delay_ms":5000,"attempt":6,"max":64,"reason":"connection_failed","leave_recovery_note":false,"outage_elapsed_ms":45000}}"#,
    );
    assert!(d.state.wait_status.is_some());
    let rows_waiting = render_screen(&d).join("\n");
    assert!(rows_waiting.contains("esc to stop"), "{rows_waiting}");
    assert!(rows_waiting.contains("draft-input-keep"), "{rows_waiting}");

    let perm_req = UiRequest::decode(
        r#"{"type":"permission","request_id":"req-1","tool_call_id":"tc-1","tool":{"name":"Bash"},"arguments_json":"{\"command\":\"ls\"}","responses":["allow_once","deny_once"]}"#,
    )
    .expect("permission request");
    d.event(Event::Kernel(KernelMsg::UiRequest(perm_req)));
    assert!(d.state.wait_status.is_none());
    let rows_dialog = render_screen(&d).join("\n");
    assert!(rows_dialog.contains("Permission required"), "{rows_dialog}");
    assert!(!rows_dialog.contains("esc to stop"), "{rows_dialog}");

    let mut d2 = start_turn(80);
    emit(
        &mut d2,
        r#"{"wait_notice":{"seq":12,"active":true,"kind":"waiting_head","elapsed_ms":25000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    assert_eq!(d2.state.last_wait_seq, 12);
    emit(
        &mut d2,
        r#"{"model_error":{"category":"connection","message":"ConnectionRefused","attempts":2,"synthetic_message":true,"elapsed_ms":30000}}"#,
    );
    assert!(d2.state.wait_status.is_none());

    let mut d3 = start_turn(80);
    emit(
        &mut d3,
        r#"{"wait_notice":{"seq":7,"active":true,"kind":"waiting_head","elapsed_ms":25000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    d3.event(Event::SessionCleared(Ok(())));
    assert!(d3.state.wait_status.is_none());
    assert_eq!(d3.state.last_wait_seq, 0);

    let mut d4 = start_turn(80);
    emit(
        &mut d4,
        r#"{"wait_notice":{"seq":8,"active":true,"kind":"waiting_body","elapsed_ms":65000,"remaining_delay_ms":0,"attempt":1,"max":3,"reason":null,"leave_recovery_note":false,"outage_elapsed_ms":0}}"#,
    );
    let _ = sessions::resumed(&mut d4.state, "/resume prev", &[], true);
    assert!(d4.state.wait_status.is_none());
    assert_eq!(d4.state.last_wait_seq, 0);
}

#[test]
fn structured_connection_url_tls_and_proxy_codes_render_clear_bilingual_notices_preserving_outage_duration_and_redaction()
 {
    let cases = [
        (
            r#"{"model_error":{"category":"connection","code":"dns_lookup_failed","message":"Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.",
            "无法解析模型服务的域名（DNS 查询失败）；请先检查网络连接或 DNS 设置，再核对端点地址。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"dns_lookup_failed","message":"Could not resolve the model endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.","attempts":53,"synthetic_message":true,"elapsed_ms":601700}}"#,
            "Could not reach the model service for 10 minutes: could not resolve the endpoint domain name (DNS lookup failed); check your network connection, DNS settings, or endpoint URL.",
            "无法连接模型服务（已持续 10 分钟）：无法解析域名（DNS 查询失败）；请先检查网络连接或 DNS 设置，再核对端点地址。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"connection_refused","message":"Could not connect to the model endpoint because the target address or port refused the connection; check that the service is running and the endpoint address and port are valid.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not connect to the model endpoint because the target address or port refused the connection; check that the service is running and the endpoint address and port are valid.",
            "无法连接模型服务，目标地址或端口拒绝了连接；请确认服务已启动，并检查端点地址和端口配置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"connection_refused","message":"Could not connect to the model endpoint because the target address or port refused the connection; check that the service is running and the endpoint address and port are valid.","attempts":53,"synthetic_message":true,"elapsed_ms":601700}}"#,
            "Could not reach the model service for 10 minutes: the target address or port refused the connection; check that the service is running, or check your network connection and endpoint address and port.",
            "无法连接模型服务（已持续 10 分钟）：目标地址或端口拒绝了连接；请确认服务已启动，或检查网络连接及端点地址和端口配置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"endpoint_unreachable","message":"Could not reach the model endpoint; check your network connection, then verify the endpoint address and port.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not reach the model endpoint; check your network connection, then verify the endpoint address and port.",
            "无法连接模型服务端点；请先检查网络连接，再核对端点地址和端口设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"endpoint_unreachable","message":"Could not reach the model endpoint; check your network connection, then verify the endpoint address and port.","attempts":53,"synthetic_message":true,"elapsed_ms":601700}}"#,
            "Could not reach the model service for 10 minutes: the model endpoint was unreachable; check your network connection, then verify the endpoint address and port.",
            "无法连接模型服务（已持续 10 分钟）：无法到达模型服务端点；请先检查网络连接，再核对端点地址和端口设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"connection_interrupted","message":"The connection to the model endpoint was interrupted after connecting; check your network or proxy stability and try again.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "The connection to the model endpoint was interrupted after connecting; check your network or proxy stability and try again.",
            "与模型服务建立连接后传输中断；请检查网络或代理稳定性后重试。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"connection_interrupted","message":"The connection to the model endpoint was interrupted after connecting; check your network or proxy stability and try again.","attempts":10,"synthetic_message":true,"elapsed_ms":120000}}"#,
            "The connection to the model service kept dropping after connecting (for 2 minutes); check your network or proxy stability and try again.",
            "与模型服务建立连接后传输持续中断（已持续 2 分钟）；请检查网络或代理稳定性后重试。",
        ),
        (
            r#"{"model_error":{"category":"invalid_request","code":"invalid_endpoint_url","message":"The model endpoint URL format is invalid; check --base-url or your endpoint configuration and use a complete http:// or https:// address.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "The model endpoint URL format is invalid; check --base-url or your endpoint configuration and use a complete HTTP or HTTPS address.",
            "模型服务地址格式不正确；请检查 --base-url 或端点配置，填写完整的 HTTP 或 HTTPS 地址。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"tls_handshake_dropped","message":"The encrypted connection disconnected while being established, most likely due to the network or a proxy; check your network connection or proxy stability and try again.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "The encrypted connection disconnected while being established, most likely due to the network or a proxy; check your network connection or proxy stability and try again.",
            "建立加密连接时连接中断，多半是网络或代理不稳定；请检查网络连接或代理状态后重试。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"tls_handshake_dropped","message":"The encrypted connection disconnected while being established, most likely due to the network or a proxy; check your network connection or proxy stability and try again.","attempts":12,"synthetic_message":true,"elapsed_ms":180000}}"#,
            "Could not reach the model service for 3 minutes: the encrypted connection kept disconnecting while being established, most likely due to the network or a proxy; check your network connection or proxy stability and try again.",
            "无法连接模型服务（已持续 3 分钟）：建立加密连接时连接中断，多半是网络或代理不稳定；请检查网络连接或代理状态后重试。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"tls_handshake_failed","message":"Could not establish a TLS connection with the model endpoint: a network or proxy issue may have interrupted the handshake, or the server's TLS certificate failed verification (expired, untrusted, or for a different host); check your network or proxy settings first, then verify the endpoint URL, certificate, and system clock.","attempts":3,"synthetic_message":true,"elapsed_ms":900}}"#,
            "Could not establish a TLS connection with the model endpoint: a network or proxy issue may have interrupted the handshake, or the server's TLS certificate failed verification (expired, untrusted, or for a different host); check your network or proxy settings first, then verify the endpoint URL, certificate, and system clock.",
            "无法与模型服务建立加密连接：可能是网络或代理干扰了握手，也可能是服务端 TLS 证书校验未通过（过期、不受信任或与域名不匹配）；请先检查网络或代理设置，再核对端点地址、证书状态和系统时间。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"tls_certificate_failed","message":"TLS certificate verification failed while loading or checking trusted certificates; check your system CA bundle, SSL_CERT_FILE setting, or system clock.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "TLS certificate verification failed while loading or checking trusted certificates; check your system CA bundle, SSL_CERT_FILE setting, or system clock.",
            "TLS 证书校验失败（无法加载或验证受信任的证书库）；请检查系统证书库、SSL_CERT_FILE 配置或系统时间。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"proxy_unreachable","message":"Could not connect to the proxy configured in HTTPS_PROXY; check that the proxy service is running and HTTPS_PROXY is set properly.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not connect to the proxy configured in HTTPS_PROXY; check that the proxy service is running and HTTPS_PROXY is set properly.",
            "无法连接环境变量 HTTPS_PROXY 配置的代理服务；请确认代理已启动并检查 HTTPS_PROXY 设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"proxy_unreachable","message":"Could not connect to the proxy configured in HTTPS_PROXY; check that the proxy service is running and HTTPS_PROXY is set properly.","attempts":8,"synthetic_message":true,"elapsed_ms":60000}}"#,
            "Could not reach the model service for 1 minute: could not connect to the proxy configured in HTTPS_PROXY; check that the proxy service is running and HTTPS_PROXY is set properly.",
            "无法连接模型服务（已持续 1 分钟）：无法连接环境变量 HTTPS_PROXY 配置的代理服务；请确认代理已启动并检查 HTTPS_PROXY 设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"invalid_proxy_url","message":"The proxy address configured in HTTPS_PROXY has an invalid format; check HTTPS_PROXY and use a valid HTTP proxy address.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "The proxy address configured in HTTPS_PROXY has an invalid format; check HTTPS_PROXY and use a valid HTTP proxy address.",
            "环境变量 HTTPS_PROXY 中的代理地址格式不正确；请检查 HTTPS_PROXY 并填写有效的 HTTP 代理地址。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"proxy_unreachable","message":"Could not connect to the proxy configured in http://proxyuser:secretpass@127.0.0.1:8888; check that the proxy service is running.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not connect to the configured proxy; check that the proxy service is running and your proxy settings are valid.",
            "无法连接配置的代理服务；请确认代理已启动并检查代理设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"connection_blocked","message":"Outbound connection to the model endpoint was blocked by OS permissions, a local firewall, or sandbox rules; check your firewall or network permission settings.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Outbound connection to the model endpoint was blocked by OS permissions, a local firewall, or sandbox rules; check your firewall or network permission settings.",
            "连接模型服务被系统权限、本地防火墙或沙箱规则拦截；请检查防火墙或网络权限设置。",
        ),
        (
            r#"{"model_error":{"category":"connection","code":"network_resources_exhausted","message":"Could not open a network connection because local file descriptors or socket resources are exhausted; close unused connections or raise the open-file limit and try again.","attempts":1,"synthetic_message":true,"elapsed_ms":5}}"#,
            "Could not open a network connection because local file descriptors or socket resources are exhausted; close unused connections or raise the open-file limit and try again.",
            "无法建立网络连接，本地文件描述符或套接字资源不足；请关闭闲置连接或调高打开文件数限制后重试。",
        ),
    ];

    for (raw_json, expected_en, expected_zh) in cases {
        l10n::with(Lang::En, || {
            let mut d = start_turn(120);
            emit(&mut d, raw_json);
            d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
                StopReason::ApiError,
                1,
                0,
            ))));
            let err = d
                .state
                .transcript
                .cells()
                .iter()
                .rev()
                .find(|c| c.kind == CellKind::Error)
                .expect("english error cell");
            assert_eq!(err.text, expected_en);
            assert!(
                !err.text.contains('\n'),
                "must be one sentence without raw origin line: {}",
                err.text
            );
            assert!(
                !err.text.contains("proxyuser")
                    && !err.text.contains("secretpass")
                    && !err.text.contains("8888")
            );
            if raw_json.contains("connection_interrupted") {
                assert!(
                    !err.text.contains("Could not connect"),
                    "post-connect drop must not say Could not connect: {}",
                    err.text
                );
            }
        });

        l10n::with(Lang::ZhCn, || {
            let mut d = start_turn(120);
            emit(&mut d, raw_json);
            d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
                StopReason::ApiError,
                1,
                0,
            ))));
            let err = d
                .state
                .transcript
                .cells()
                .iter()
                .rev()
                .find(|c| c.kind == CellKind::Error)
                .expect("chinese error cell");
            assert_eq!(err.text, expected_zh);
            assert!(
                !err.text.contains('\n'),
                "must be one sentence without 原文 line: {}",
                err.text
            );
            assert!(
                !err.text.contains("原文："),
                "must not append raw English origin: {}",
                err.text
            );
            assert!(
                !err.text.contains("proxyuser")
                    && !err.text.contains("secretpass")
                    && !err.text.contains("8888")
            );
            if raw_json.contains("connection_interrupted") {
                assert!(
                    !err.text.contains("无法连接"),
                    "post-connect drop must not say 无法连接: {}",
                    err.text
                );
            }
        });
    }

    let ctx_json = r#"{"model_error":{"category":"context_window","code":"model_length","message":"The model stopped before completing an answer (model_length).","attempts":1,"synthetic_message":true,"elapsed_ms":500}}"#;
    l10n::with(Lang::En, || {
        let mut d = start_turn(120);
        emit(&mut d, ctx_json);
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
            StopReason::ApiError,
            1,
            0,
        ))));
        let err = d
            .state
            .transcript
            .cells()
            .iter()
            .rev()
            .find(|c| c.kind == CellKind::Error)
            .expect("context window english error cell");
        assert!(
            !err.text.contains("Could not reach the model service"),
            "{err:?}"
        );
        assert!(!err.text.contains("DNS lookup failed"), "{err:?}");
    });
    l10n::with(Lang::ZhCn, || {
        let mut d = start_turn(120);
        emit(&mut d, ctx_json);
        d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::stopped(
            StopReason::ApiError,
            1,
            0,
        ))));
        let err = d
            .state
            .transcript
            .cells()
            .iter()
            .rev()
            .find(|c| c.kind == CellKind::Error)
            .expect("context window chinese error cell");
        assert!(!err.text.contains("无法连接模型服务"), "{err:?}");
        assert!(!err.text.contains("DNS 查询失败"), "{err:?}");
    });
}
