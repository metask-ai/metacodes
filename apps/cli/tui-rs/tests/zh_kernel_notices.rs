mod common;

use std::path::Path;

use common::Driver;
use metacodes_tui::app::Event;
use metacodes_tui::kernel::KernelMsg;
use metacodes_tui::kernel::RunEnd;
use metacodes_tui::kernel::RunOutcome;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::transcript::CellKind;

fn repo_file(rel: &str) -> String {
    let path = common::repo_root().join(rel);
    std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
}

fn driver(script: &str) -> Driver {
    Driver::new(script, 100, 24, Path::new("/work/project"))
}

fn fill_zig_template(template: &str, args: &[&str]) -> String {
    let mut out = String::with_capacity(template.len() + 64);
    let mut rest = template;
    let mut index = 0;
    while let Some(at) = rest.find('{') {
        out.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        let end = after.find('}').expect("closing brace in zig template");
        let spec = &after[..end];
        assert!(
            spec == "d" || spec == "s",
            "unexpected placeholder {{{spec}}} in template {template:?}"
        );
        let value = args
            .get(index)
            .unwrap_or_else(|| panic!("missing arg {index} for template {template:?}"));
        out.push_str(value);
        index += 1;
        rest = &after[end + 1..];
    }
    assert_eq!(
        index,
        args.len(),
        "unused args for template {template:?}: expected {index}, got {}",
        args.len()
    );
    out.push_str(rest);
    out
}

fn emit_unsent_override(message: &str) -> String {
    let raw = serde_json::json!({
        "request_overrides_unsent": {
            "fields": ["temperature", "response_format"],
            "protocol": "bedrock_converse",
            "message": message,
        }
    });
    let mut d = driver(&format!("user q\nevent {raw}\nassistant ok\nend\n"));
    d.advance(2);
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Warning);
    cell.text.clone()
}

fn emit_notification(message: &str) -> String {
    let raw = serde_json::json!({
        "notification": {
            "message": message,
        }
    });
    let mut d = driver(&format!("user q\nevent {raw}\nassistant ok\nend\n"));
    d.advance(2);
    let cell = d.state.transcript.cells().last().unwrap();
    assert_eq!(cell.kind, CellKind::Warning);
    cell.text.clone()
}

fn emit_run_error(error: &str) -> String {
    let mut d = driver("user q\nend\n");
    d.event(Event::Kernel(KernelMsg::RunEnded(RunEnd::new(
        RunOutcome::Failed,
        Some(error.to_string()),
    ))));
    let cell = d
        .state
        .transcript
        .cells()
        .iter()
        .rev()
        .find(|c| c.kind == CellKind::Error)
        .expect("error cell");
    cell.text.clone()
}

fn is_han(c: char) -> bool {
    ('\u{4e00}'..='\u{9fff}').contains(&c)
}

#[test]
fn unsent_overrides_match_zig_producers_and_localize_only_in_chinese() {
    let run_controls = repo_file("packages/agentcore/run_controls.zig");
    let template = "Not sent on {s}: {s}.";
    assert!(
        run_controls.contains(&format!("\"{template}\"")),
        "run_controls.zig changed unsent-overrides template"
    );
    let routes = [
        "Anthropic Messages",
        "OpenAI Chat Completions",
        "OpenAI Responses",
        "Gemini",
        "Bedrock Converse",
    ];
    for route in routes {
        assert!(
            run_controls.contains(&format!("label = \"{route}\"")),
            "run_controls.zig missing route label {route:?}"
        );
        let msg = fill_zig_template(template, &[route, "temperature, response_format"]);
        let en = l10n::with(Lang::En, || emit_unsent_override(&msg));
        assert_eq!(en, msg);
        let zh = l10n::with(Lang::ZhCn, || emit_unsent_override(&msg));
        assert_ne!(zh, msg, "zh-CN fell back to English for {msg:?}");
        assert!(zh.chars().any(is_han), "zh-CN missing Chinese: {zh:?}");
        assert!(zh.contains(route), "route label lost: {zh:?}");
        assert!(
            zh.contains("temperature, response_format"),
            "fields lost: {zh:?}"
        );
    }

    let subagent_prefix = "subagent request overrides not sent on this provider/model: ";
    for rel in [
        "packages/coding/src/tools/agent.zig",
        "packages/coding/src/core/subagent.zig",
    ] {
        let src = repo_file(rel);
        assert!(
            src.contains(&format!("\"{subagent_prefix}\"")),
            "{rel} changed subagent unsent-overrides prefix"
        );
    }
    let subagent_msg = format!("{subagent_prefix}top_p, temperature");
    assert_eq!(
        l10n::with(Lang::En, || emit_notification(&subagent_msg)),
        subagent_msg
    );
    let subagent_zh = l10n::with(Lang::ZhCn, || emit_notification(&subagent_msg));
    assert_ne!(subagent_zh, subagent_msg);
    assert!(subagent_zh.chars().any(is_han));
    assert!(subagent_zh.contains("top_p, temperature"));

    let unknown_unsent = "Not sent\u{1b}[2J\u{7}.";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_unsent_override(unknown_unsent)),
        "Not sent\u{FFFD}[2J\u{FFFD}."
    );
    let unknown_subagent = "subagent request overrides not sent on this provider/model: ";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_notification(unknown_subagent)),
        unknown_subagent
    );
}

#[test]
fn image_limit_and_request_aborted_notices_match_zig_and_localize_only_in_chinese() {
    let agent_loop = repo_file("packages/coding/src/core/agent_loop.zig");
    let omitted_count = agent_loop.matches("\"image limit: omitted ").count();
    let replaced_count = agent_loop.matches("\"image limit: replaced ").count();
    assert_eq!(
        omitted_count, 6,
        "agent_loop.zig changed number of image limit omitted literals"
    );
    assert_eq!(
        agent_loop.matches("\"image limit:").count(),
        omitted_count + replaced_count,
        "agent_loop.zig added an unexpected image limit literal"
    );
    assert_eq!(
        agent_loop.matches("\"request aborted:").count(),
        2,
        "agent_loop.zig changed number of request aborted literals"
    );

    let cases: [(&str, &[&str], &[&str]); 7] = [
        (
            "image limit: omitted image {d} of {d} (tool_use_id={s}, {s}, {d} bytes); exceeded remaining image budget of {d} bytes (request cap {d} bytes)",
            &[
                "2",
                "5",
                "toolu_01abc",
                "image/png",
                "4500000",
                "4063232",
                "4194304",
            ],
            &[
                "2",
                "5",
                "toolu_01abc",
                "image/png",
                "4500000",
                "4063232",
                "4194304",
            ],
        ),
        (
            "image limit: omitted image {d} of {d} ({s}, {d} bytes); exceeded remaining image budget of {d} bytes (request cap {d} bytes)",
            &["1", "1", "image/webp", "2048000", "1048576", "2097152"],
            &["1", "1", "image/webp", "2048000", "1048576", "2097152"],
        ),
        (
            "image limit: omitted 1 image exceeding the request cap",
            &[],
            &["1"],
        ),
        (
            "image limit: omitted {d} of {d} new images ({d} bytes total, first omitted: image {d} {s}); exceeded remaining image budget of {d} bytes (request cap {d} bytes)",
            &["3", "4", "9100000", "2", "image/jpeg", "4063232", "4194304"],
            &["3", "4", "9100000", "2", "image/jpeg", "4063232", "4194304"],
        ),
        (
            "image limit: omitted images exceeding the request cap",
            &[],
            &[],
        ),
        (
            "request aborted: message history still exceeds request cap after clearing images ({d} bytes > {d} bytes)",
            &["5242880", "4194304"],
            &["5242880", "4194304"],
        ),
        (
            "request aborted: message history still exceeds request cap after clearing images",
            &[],
            &[],
        ),
    ];

    for (template, args, keep) in cases {
        assert!(
            agent_loop.contains(&format!("\"{template}\"")),
            "agent_loop.zig missing template {template:?}"
        );
        let msg = fill_zig_template(template, args);
        let en = l10n::with(Lang::En, || emit_notification(&msg));
        assert_eq!(en, msg);
        let zh = l10n::with(Lang::ZhCn, || emit_notification(&msg));
        assert_ne!(zh, msg, "zh-CN fell back to English for {msg:?}");
        assert!(zh.chars().any(is_han), "zh-CN missing Chinese: {zh:?}");
        if template.starts_with("image limit:") {
            assert!(zh.contains("没有发送"), "expected 没有发送 in {zh:?}");
            assert!(!zh.contains("省略"), "unexpected 省略 in {zh:?}");
        }
        if template.contains("new images") {
            assert!(
                zh.contains("4 张新图片里有 3 张没有发送"),
                "reordered total/omitted bound wrong in {zh:?}"
            );
        }
        for token in keep {
            assert!(zh.contains(token), "token {token:?} lost in {zh:?}");
        }
    }

    let projection = repo_file("packages/coding/src/core/result_projection.zig");
    for placeholder in [
        "[image omitted]",
        "[image omitted: exceeds request cap]",
        "[image {d} of {d} (tool_use_id={s}, {s}, {d} bytes) omitted: exceeds remaining image budget of {d} bytes (request cap {d} bytes)]",
        "[image {d} of {d} ({s}, {d} bytes) omitted: exceeds remaining image budget of {d} bytes (request cap {d} bytes)]",
    ] {
        assert!(
            projection.contains(&format!("\"{placeholder}\"")),
            "result_projection.zig changed model-facing placeholder {placeholder:?}"
        );
    }

    let near_miss = "image limit: something else happened (42 bytes)";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_notification(near_miss)),
        near_miss
    );
    let near_miss_abort = "request aborted: provider closed stream";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_notification(near_miss_abort)),
        near_miss_abort
    );
}

#[test]
fn project_rule_lean_refusals_match_zig_and_localize_only_in_chinese() {
    let session = repo_file("packages/session/src/core/agent_session.zig");
    assert_eq!(
        session
            .matches("\"project rule activation refused for {s}:")
            .count(),
        2,
        "agent_session.zig changed number of project rule activation refusal templates"
    );

    let repair_template = "project rule activation refused for {s}: {s}; run metacodes doctor, then metacodes lean install if the Lean component needs repair";
    let doctor_template = "project rule activation refused for {s}: {s}; run metacodes doctor";
    for template in [repair_template, doctor_template] {
        assert!(
            session.contains(&format!("\"{template}\"")),
            "agent_session.zig missing template {template:?}"
        );
    }

    let repair_reasons = [
        "the Lean component digest does not match the active rules or this installation",
        "Lean could not confirm the saved rule check",
        "the Lean component is missing",
        "the Lean component configuration is invalid",
    ];
    let rules_dir = "/tmp/ws/project-rules";
    for reason in repair_reasons {
        assert!(
            session.contains(&format!("\"{reason}\"")),
            "agent_session.zig missing reason {reason:?}"
        );
        let detail = fill_zig_template(repair_template, &[rules_dir, reason]);
        for err in [detail.clone(), format!("CoreError: {detail}")] {
            let en = l10n::with(Lang::En, || emit_run_error(&err));
            assert_eq!(en, format!("Error: {err}"));
            let zh = l10n::with(Lang::ZhCn, || emit_run_error(&err));
            assert_ne!(
                zh,
                format!("出错：{err}"),
                "zh-CN fell back to English for {err:?}"
            );
            assert!(zh.contains(rules_dir), "rules_dir lost in {zh:?}");
            assert!(
                zh.contains("metacodes doctor"),
                "doctor command lost in {zh:?}"
            );
            assert!(
                zh.contains("metacodes lean install"),
                "lean install command lost in {zh:?}"
            );
            assert!(
                !zh.contains(reason),
                "English reason left untranslated in {zh:?}"
            );
            if err.starts_with("CoreError: ") {
                assert!(zh.contains("CoreError: "), "status prefix lost in {zh:?}");
            }
        }
    }

    let lean_trigger = repo_file("packages/coding/src/formal/lean_trigger.zig");
    let lean_installer = repo_file("packages/coding/src/formal/lean_installer.zig");
    let install_hint = "metacodes lean install --from <path>";
    assert!(lean_installer.contains(&format!("install_from_hint = \"{install_hint}\"")));

    let trigger_reasons = [
        "Lean component is not installed and auto_download is disabled; run {s}",
        "lean_kernel configuration in config.json is invalid; fix it or run {s}",
    ];
    for template in trigger_reasons {
        assert!(
            lean_trigger.contains(&format!("\"{template}\"")),
            "lean_trigger.zig missing template {template:?}"
        );
        let reason = fill_zig_template(template, &[install_hint]);
        let detail = fill_zig_template(doctor_template, &[rules_dir, &reason]);
        let zh = l10n::with(Lang::ZhCn, || {
            emit_run_error(&format!("CoreError: {detail}"))
        });
        assert!(zh.contains("CoreError: "));
        assert!(zh.contains(rules_dir));
        assert!(zh.contains(install_hint));
        assert!(!zh.contains(&reason));
    }

    let plain_trigger_reasons = [
        "METACODES_LEAN_KERNEL_PATH/SHA256/TIMEOUT_MS is invalid; fix the environment override or run metacodes lean install",
        "this metacodes process is older than the install it runs from; restart it to use the installed Lean component",
        "Lean component download timed out; retry or run metacodes lean install",
        "Lean component download was cancelled; retry or run metacodes lean install",
    ];
    for reason in plain_trigger_reasons {
        assert!(
            lean_trigger.contains(&format!("\"{reason}\"")),
            "lean_trigger.zig missing reason {reason:?}"
        );
        let detail = fill_zig_template(doctor_template, &[rules_dir, reason]);
        let zh = l10n::with(Lang::ZhCn, || emit_run_error(&detail));
        assert!(zh.contains(rules_dir));
        assert!(!zh.contains(reason));
    }

    let installer_reasons = [
        (
            "this build has no Lean archive pin; run ",
            " with an unpacked directory or set METACODES_LEAN_KERNEL_PATH and METACODES_LEAN_KERNEL_SHA256",
        ),
        (
            "archive format does not match any archive pin in this build; pass the pinned archive format or an unpacked directory to ",
            "",
        ),
        (
            "unsupported source format; pass an unpacked directory or a pinned .tar.xz/.tar.gz/.zip archive to ",
            "",
        ),
        ("source path does not exist; check --from <path>", ""),
        ("symlinks are refused for Lean binaries and archives", ""),
        ("failed to remove the Lean component files", ""),
        (
            "neither the install's libexec/metacodes nor the state directory's components/lean-kernel can be written; make one of them writable or run ",
            " as a user who can",
        ),
        ("curl is unavailable; install curl or run ", ""),
        (
            "invalid Lean archive pin; check build configuration or run ",
            "",
        ),
        (
            "invalid Lean download base URL; only https:// (or loopback http:// for tests) without credentials is allowed",
            "",
        ),
        (
            "downloaded Lean component failed integrity verification and was discarded; retry or run ",
            "",
        ),
        (
            "Lean archive extraction failed and temporary files were discarded; retry or run ",
            "",
        ),
        ("Lean component installation failed; retry or run ", ""),
    ];
    for (head, tail) in installer_reasons {
        let full = if head.ends_with(' ') {
            format!("{head}{install_hint}{tail}")
        } else {
            head.to_string()
        };
        assert!(
            lean_installer.contains(&format!("\"{head}\"")),
            "lean_installer.zig missing head {head:?}"
        );
        if !tail.is_empty() {
            assert!(
                lean_installer.contains(&format!("\"{tail}\"")),
                "lean_installer.zig missing tail {tail:?}"
            );
        }
        let detail = fill_zig_template(doctor_template, &[rules_dir, &full]);
        let zh = l10n::with(Lang::ZhCn, || emit_run_error(&detail));
        assert!(zh.contains(rules_dir));
        assert!(!zh.contains(&full), "reason not translated: {zh:?}");
        if full.contains("archive pin") {
            assert!(
                zh.contains("压缩包校验值"),
                "expected 压缩包校验值 in {zh:?}"
            );
            assert!(
                !zh.contains("归档校验项"),
                "unexpected 归档校验项 in {zh:?}"
            );
        }
    }

    let dynamic_reason = "this development build's Lean archive is not published; run: metacodes lean install --from /opt/lean";
    let dynamic_detail = fill_zig_template(doctor_template, &[rules_dir, dynamic_reason]);
    let dynamic_zh = l10n::with(Lang::ZhCn, || emit_run_error(&dynamic_detail));
    assert!(dynamic_zh.contains("已拒绝为"));
    assert!(dynamic_zh.contains(rules_dir));
    assert!(dynamic_zh.contains(dynamic_reason));

    let unknown_error = "CoreError: something unrelated happened";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_run_error(unknown_error)),
        format!("出错：{unknown_error}")
    );
}

#[test]
fn replaced_earlier_image_notices_localize_only_in_chinese() {
    let cases: [(&str, &[&str]); 4] = [
        (
            "image limit: replaced 1 earlier image in conversation history with a placeholder (4096 bytes) to fit the 4224-byte image budget",
            &["1", "4096", "4224"],
        ),
        (
            "image limit: replaced 1 earlier image in conversation history with a placeholder to fit the image budget",
            &["1"],
        ),
        (
            "image limit: replaced 3 earlier images in conversation history with placeholders (123456 bytes total) to fit the 16777216-byte image budget",
            &["3", "123456", "16777216"],
        ),
        (
            "image limit: replaced earlier images in conversation history with placeholders to fit the image budget",
            &[],
        ),
    ];

    for (msg, keep) in cases {
        let en = l10n::with(Lang::En, || emit_notification(msg));
        assert_eq!(en, msg);
        let zh = l10n::with(Lang::ZhCn, || emit_notification(msg));
        assert_ne!(zh, msg, "zh-CN fell back to English for {msg:?}");
        assert!(zh.chars().any(is_han), "zh-CN missing Chinese: {zh:?}");
        assert!(
            zh.contains("替换为占位文本"),
            "missing expected phrasing: {zh:?}"
        );
        for token in keep {
            assert!(zh.contains(token), "token {token:?} lost in {zh:?}");
        }
    }

    let near_miss = "image limit: replaced 2 earlier images with something else (500 bytes)";
    assert_eq!(
        l10n::with(Lang::ZhCn, || emit_notification(near_miss)),
        near_miss
    );
}

#[test]
fn oversized_assistant_reply_truncation_notices_match_zig_and_localize_only_in_chinese() {
    let agent_loop = repo_file("packages/coding/src/core/agent_loop.zig");
    let template = "Truncated oversized assistant reply ({d} of {d} bytes omitted) to fit the context window; full reply saved to {s}/tool-results/sha256/{s}.blob (artifact_id: sha256:{s}).";
    assert_eq!(
        agent_loop.matches(&format!("\"{template}\"")).count(),
        1,
        "agent_loop.zig changed oversized assistant reply notification template"
    );

    let sha = "a1b2c3d4e5f60718293a4b5c6d7e8f90123456789abcdef0fedcba9876543210";
    for root in [
        "/tmp/ws/sessions/000001a2d4c1c3",
        "/tmp/dir (artifact_id: fake) to fit/sess",
    ] {
        let msg = fill_zig_template(template, &["1998848", "2097152", root, sha, sha]);
        let expected_path = format!("{root}/tool-results/sha256/{sha}.blob");
        let expected_artifact = format!("artifact_id: sha256:{sha}");

        let en = l10n::with(Lang::En, || emit_notification(&msg));
        assert_eq!(en, msg);

        let zh = l10n::with(Lang::ZhCn, || emit_notification(&msg));
        assert_ne!(zh, msg, "zh-CN fell back to English for {msg:?}");
        assert!(zh.chars().any(is_han), "zh-CN missing Chinese: {zh:?}");
        assert!(
            !zh.contains("Truncated oversized assistant reply"),
            "English lead left untranslated in {zh:?}"
        );
        assert!(zh.contains("1998848"), "omitted bytes lost in {zh:?}");
        assert!(zh.contains("2097152"), "total bytes lost in {zh:?}");
        assert!(zh.contains(&expected_path), "blob path lost in {zh:?}");
        assert!(
            zh.contains(&expected_artifact),
            "artifact_id lost in {zh:?}"
        );
        assert_eq!(
            zh,
            format!(
                "回复太长，为放进上下文已截短（共 2097152 字节，已截去 1998848 字节）；完整回复已保存在 {expected_path}（{expected_artifact}）。"
            )
        );
    }

    for near_miss in [
        format!(
            "Truncated oversized assistant reply (abc of 2097152 bytes omitted) to fit the context window; full reply saved to /tmp/s/tool-results/sha256/{sha}.blob (artifact_id: sha256:{sha})."
        ),
        "Truncated oversized assistant reply (100 of 200 bytes omitted) to fit the context window; full reply saved to /tmp/s/tool-results/sha256/short.blob (artifact_id: sha256:short).".to_string(),
        format!(
            "Truncated oversized assistant reply (100 of 200 bytes omitted) to fit the context window; full reply saved to /tmp/s/other/{sha}.blob (artifact_id: sha256:{sha})."
        ),
    ] {
        assert_eq!(
            l10n::with(Lang::ZhCn, || emit_notification(&near_miss)),
            near_miss
        );
    }
}
