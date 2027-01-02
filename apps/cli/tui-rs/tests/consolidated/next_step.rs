use metacodes_tui::app::next_step::Route;
use metacodes_tui::app::next_step::render;
use metacodes_tui::app::next_step::route_of;
use metacodes_tui::app::next_step::wait_text;

fn provider(name: &str) -> Route {
    Route {
        name: name.into(),
        key_variable: Some("DEEPSEEK_API_KEY".into()),
        ..Route::default()
    }
}

fn metask() -> Route {
    Route {
        metask: true,
        ..Route::default()
    }
}

#[test]
fn each_situation_reads_as_zig_writes_it() {
    let env = "/s/.env";
    assert_eq!(
        render("authentication", None, &provider("DeepSeek"), "", None).as_deref(),
        Some("DeepSeek rejected the API key. Check DEEPSEEK_API_KEY in your shell, then restart.")
    );
    let bare = Route {
        key_variable: None,
        ..provider("Acme")
    };
    assert_eq!(
        render("permission", None, &bare, env, None).as_deref(),
        Some("Acme rejected the API key. Check the key configured for it, then restart.")
    );
    let codex = Route {
        name: "ChatGPT (Codex)".into(),
        sign_in: Some("chatgpt-codex".into()),
        ..Route::default()
    };
    assert_eq!(
        render("authentication", None, &codex, env, None).as_deref(),
        Some(
            "Your ChatGPT (Codex) sign-in is no longer valid. Sign in again: /login chatgpt-codex"
        )
    );
    let router = Route {
        name: "OpenRouter".into(),
        sign_in: Some("openrouter".into()),
        key_grant: true,
        ..Route::default()
    };
    assert_eq!(
        render("authentication", None, &router, env, None).as_deref(),
        Some("OpenRouter no longer accepts this key. Sign in again: /login openrouter")
    );
    assert_eq!(render("permission", None, &router, env, None), None);
    assert_eq!(
        render("payment_required", None, &metask(), env, None).as_deref(),
        Some(
            "Your Metask balance has run out. Top up your Metask account, or switch provider: /model"
        )
    );
    assert_eq!(
        render(
            "permission",
            Some("account_suspended"),
            &metask(),
            env,
            None
        )
        .as_deref(),
        Some(
            "Your Metask account is suspended. See to it at https://www.metask-ai.com, or switch provider: /model"
        )
    );
    assert_eq!(
        render(
            "rate_limited",
            Some("usage_limit_reached"),
            &codex,
            env,
            Some(5_400_000)
        )
        .as_deref(),
        Some(
            "ChatGPT (Codex) reports the plan's usage limit is reached; it resets in about 1 h 30 min. Wait until then, or switch provider: /model"
        )
    );
    assert_eq!(
        render(
            "rate_limited",
            Some("usage_limit_reached"),
            &metask(),
            env,
            None
        )
        .as_deref(),
        Some(
            "Metask reports the plan's usage limit is reached. Wait for it to reset, or switch provider: /model"
        )
    );
    assert_eq!(
        render("permission", Some("usage_not_included"), &codex, env, None).as_deref(),
        Some("ChatGPT (Codex) reports that the plan does not include it. Switch provider: /model")
    );
    for category in [
        "rate_limited",
        "context_window",
        "server_error",
        "overloaded",
    ] {
        assert_eq!(
            render(category, None, &metask(), env, None),
            None,
            "{category}"
        );
    }
}

#[test]
fn a_wait_is_rounded_up_to_the_minute() {
    assert_eq!(wait_text(59), "in under a minute");
    assert_eq!(wait_text(61), "in about 2 min");
    assert_eq!(wait_text(3600), "in about 1 h");
    assert_eq!(wait_text(3601), "in about 1 h 1 min");
}

#[test]
fn the_route_names_the_first_accepted_kind_variable_and_who_signs_in() {
    let providers = r#"{"providers":[
{"id":"deepseek","display_name":"DeepSeek","credential_kinds":["api_key"],"key":{"env":[{"name":"DEEPSEEK_API_KEY","kind":"api_key"},{"name":"DS_KEY","kind":"api_key"}]}},
{"id":"openrouter","display_name":"OpenRouter","credential_kinds":["api_key"],"key":{"env":[{"name":"OPENROUTER_API_KEY","kind":"api_key"}]}},
{"id":"chatgpt-codex","display_name":"ChatGPT (Codex)","credential_kinds":["chatgpt_oauth"],"key":{"env":[]}}]}"#;
    let status = r#"{"providers":[
{"id":"openrouter","key_grant":{"origin":"https://openrouter.ai"},"methods":["browser","api_key"]},
{"id":"chatgpt-codex","key_grant":null,"methods":["browser"]}]}"#;
    assert_eq!(
        route_of("deepseek", providers, status),
        Some(Route {
            name: "DeepSeek".into(),
            key_variable: Some("DEEPSEEK_API_KEY".into()),
            ..Route::default()
        })
    );
    assert_eq!(
        route_of("openrouter", providers, status),
        Some(Route {
            name: "OpenRouter".into(),
            key_variable: Some("OPENROUTER_API_KEY".into()),
            sign_in: Some("openrouter".into()),
            key_grant: true,
            ..Route::default()
        })
    );
    assert_eq!(
        route_of("chatgpt-codex", providers, status),
        Some(Route {
            name: "ChatGPT (Codex)".into(),
            sign_in: Some("chatgpt-codex".into()),
            ..Route::default()
        })
    );
    assert_eq!(route_of("metask", "", ""), Some(metask()));
    assert_eq!(route_of("nobody", providers, status), None);
}
