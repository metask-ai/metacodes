use std::path::Path;

use crate::common::Driver;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use metacodes_tui::app::Event;
use metacodes_tui::l10n;
use metacodes_tui::l10n::Lang;
use metacodes_tui::transcript::CellKind;

fn send(d: &mut Driver, text: &str) {
    d.event(Event::Paste(text.into()));
    d.event(Event::Key(KeyEvent::new(
        KeyCode::Enter,
        KeyModifiers::NONE,
    )));
}

fn bound_driver(endpoint: &str, env: &[(&str, &str)]) -> Driver {
    let mut d = Driver::new(
        "await-input\nassistant first\nend\nawait-input\nassistant second\nend\n",
        100,
        30,
        Path::new("/work/project"),
    );
    d.state.route_provider = Some("Anthropic".into());
    d.state.route_endpoint = Some(endpoint.into());
    d.state.proxy_env_override = Some(
        env.iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect(),
    );
    d
}

fn warning_cells(d: &Driver) -> Vec<String> {
    d.state
        .transcript
        .cells()
        .iter()
        .filter(|c| c.kind == CellKind::Warning)
        .map(|c| c.text.clone())
        .collect()
}

#[test]
fn unsupported_proxy_warns_once_in_english_and_chinese_without_leaking_credentials() {
    for (lang, expected_socks, expected_generic) in [
        (
            Lang::En,
            "Unsupported socks5 proxy; connecting directly for this session.",
            "Unsupported proxy configuration; connecting directly for this session.",
        ),
        (
            Lang::ZhCn,
            "不支持 socks5 代理，这次直接连接。",
            "不支持当前代理配置，这次直接连接。",
        ),
    ] {
        l10n::with(lang, || {
            let mut d = bound_driver(
                "https://api.example.test/v1/messages",
                &[(
                    "HTTPS_PROXY",
                    "SOCKS5://proxyuser:proxysecret@proxy.example.com:1080",
                )],
            );
            assert!(warning_cells(&d).is_empty());

            send(&mut d, "/help");
            assert!(warning_cells(&d).is_empty());
            d.event(Event::Key(KeyEvent::new(KeyCode::Esc, KeyModifiers::NONE)));

            send(&mut d, "turn one");
            d.advance(10);
            assert_eq!(warning_cells(&d), vec![expected_socks.to_string()]);

            send(&mut d, "turn two");
            d.advance(10);
            assert_eq!(warning_cells(&d), vec![expected_socks.to_string()]);

            let rendered = d.screen_rows().join("\n");
            assert!(rendered.contains(expected_socks), "{rendered}");
            for secret in ["proxyuser", "proxysecret", "proxy.example.com", "1080"] {
                assert!(
                    !rendered.contains(secret),
                    "{secret} leaked in:\n{rendered}"
                );
            }

            let mut tainted = bound_driver(
                "https://api.example.test/v1/messages",
                &[(
                    "ALL_PROXY",
                    "proxyuser:proxysecret@proxy.example.com://1080",
                )],
            );
            send(&mut tainted, "turn one");
            tainted.advance(10);
            assert_eq!(warning_cells(&tainted), vec![expected_generic.to_string()]);
            let tainted_rendered = tainted.screen_rows().join("\n");
            for secret in ["proxyuser", "proxysecret", "proxy.example.com", "1080"] {
                assert!(
                    !tainted_rendered.contains(secret),
                    "{secret} leaked in:\n{tainted_rendered}"
                );
            }
        });
    }
}

#[test]
fn unsupported_proxy_stays_silent_when_bypassed_by_no_proxy_direct_host_unused_or_fallback() {
    for (endpoint, env) in [
        (
            "https://api.example.test/v1/messages",
            vec![
                (
                    "HTTPS_PROXY",
                    "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                ),
                ("NO_PROXY", ".example.test"),
            ],
        ),
        (
            "https://api.example.test:8443/v1/messages",
            vec![
                (
                    "HTTPS_PROXY",
                    "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                ),
                ("no_proxy", "api.example.test:8443"),
            ],
        ),
        (
            "http://203.0.113.42/v1/messages",
            vec![
                (
                    "HTTP_PROXY",
                    "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                ),
                ("NO_PROXY", "203.0.113.0/24"),
            ],
        ),
        (
            "https://api.example.test/v1/messages",
            vec![(
                "HTTP_PROXY",
                "socks5://proxyuser:proxysecret@proxy.example.com:1080",
            )],
        ),
        (
            "http://127.0.0.1:8080/v1/messages",
            vec![(
                "HTTP_PROXY",
                "socks5://proxyuser:proxysecret@proxy.example.com:1080",
            )],
        ),
        (
            "http://sub.localhost:8080/v1/messages",
            vec![(
                "ALL_PROXY",
                "socks5://proxyuser:proxysecret@proxy.example.com:1080",
            )],
        ),
        (
            "http://api.example.test/v1/messages",
            vec![
                (
                    "HTTP_PROXY",
                    "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                ),
                ("ALL_PROXY", "http://127.0.0.1:9000"),
            ],
        ),
        (
            "http://api.example.test/v1/messages",
            vec![
                ("HTTP_PROXY", "http://bad%ZZ@127.0.0.1:9000"),
                (
                    "ALL_PROXY",
                    "socks5://proxyuser:proxysecret@proxy.example.com:1080",
                ),
            ],
        ),
    ] {
        let mut d = bound_driver(endpoint, &env);
        send(&mut d, "hello");
        d.advance(10);
        assert!(
            warning_cells(&d).is_empty(),
            "unexpected warning for {endpoint} with {env:?}: {:?}",
            warning_cells(&d)
        );
    }

    let mut unbound = bound_driver(
        "https://api.example.test/v1/messages",
        &[(
            "HTTPS_PROXY",
            "socks5://proxyuser:proxysecret@proxy.example.com:1080",
        )],
    );
    unbound.kernel.unbound = Some("No model is set up.\n".into());
    unbound.state.info.unbound = Some("No model is set up.\n".into());
    send(&mut unbound, "cannot send yet");
    assert!(warning_cells(&unbound).is_empty());
}

#[test]
fn shared_http_proxy_vectors_match_kernel_decisions() {
    use metacodes_tui::app::proxy_notice::ProxyDecision;
    use metacodes_tui::app::proxy_notice::SelectedHttpProxy;
    use metacodes_tui::app::proxy_notice::UnsupportedProxy;
    use metacodes_tui::app::proxy_notice::decide_proxy_route;
    use metacodes_tui::app::proxy_notice::notice_message;
    use serde_json::Value;
    use std::collections::BTreeMap;

    let raw = include_str!("../../../../../tests/fixtures/http_proxy_vectors.json");
    let root: Value = serde_json::from_str(raw).expect("parse http_proxy_vectors.json");
    assert_eq!(root["schema"], "metacodes-http-proxy-vectors-v1");
    let vectors = root["vectors"].as_array().expect("vectors array");
    assert!(vectors.len() >= 70);

    let mut mismatches = Vec::new();
    for vec_val in vectors {
        let name = vec_val["name"].as_str().expect("name");
        let url = vec_val["url"].as_str().expect("url");
        let env_obj = vec_val["env"].as_object().expect("env object");
        let mut map = BTreeMap::new();
        for (k, v) in env_obj {
            if let Some(s) = v.as_str() {
                map.insert(k.clone(), s.to_string());
            }
        }
        let got = decide_proxy_route(url, |k| map.get(k).cloned());
        let expected = &vec_val["expected"];
        let outcome = expected["outcome"].as_str().expect("outcome");
        let want = match outcome {
            "proxy" => ProxyDecision::Proxy(SelectedHttpProxy {
                variable: match expected["selected_var"].as_str().expect("selected_var") {
                    "http_proxy" => "http_proxy",
                    "HTTP_PROXY" => "HTTP_PROXY",
                    "https_proxy" => "https_proxy",
                    "HTTPS_PROXY" => "HTTPS_PROXY",
                    "all_proxy" => "all_proxy",
                    "ALL_PROXY" => "ALL_PROXY",
                    other => panic!("{name}: unexpected selected_var {other}"),
                },
                host: expected["proxy_host"]
                    .as_str()
                    .expect("proxy_host")
                    .to_string(),
                port: expected["proxy_port"].as_u64().expect("proxy_port") as u16,
                has_auth: expected["has_auth"].as_bool().expect("has_auth"),
            }),
            "direct" => ProxyDecision::Direct,
            "direct_with_notice" => {
                let variable = match expected["selected_var"].as_str().expect("selected_var") {
                    "http_proxy" => "http_proxy",
                    "HTTP_PROXY" => "HTTP_PROXY",
                    "https_proxy" => "https_proxy",
                    "HTTPS_PROXY" => "HTTPS_PROXY",
                    "all_proxy" => "all_proxy",
                    "ALL_PROXY" => "ALL_PROXY",
                    other => panic!("{name}: unexpected selected_var {other}"),
                };
                let unsupported = match &expected["notice_scheme"] {
                    Value::Null => UnsupportedProxy::Generic,
                    Value::String(s) => UnsupportedProxy::Scheme(s.clone()),
                    other => panic!("{name}: unexpected notice_scheme {other:?}"),
                };
                for lang in [Lang::En, Lang::ZhCn] {
                    l10n::with(lang, || {
                        let rendered = notice_message(&unsupported);
                        for secret in ["proxyuser", "proxysecret", "proxy.example.com", "1080"] {
                            assert!(
                                !rendered.contains(secret),
                                "{name} ({lang:?}) leaked {secret} in {rendered}"
                            );
                        }
                    });
                }
                ProxyDecision::DirectWithNotice {
                    variable,
                    unsupported,
                }
            }
            "invalid_proxy" => ProxyDecision::Invalid {
                variable: match expected["selected_var"].as_str().expect("selected_var") {
                    "http_proxy" => "http_proxy",
                    "HTTP_PROXY" => "HTTP_PROXY",
                    "https_proxy" => "https_proxy",
                    "HTTPS_PROXY" => "HTTPS_PROXY",
                    "all_proxy" => "all_proxy",
                    "ALL_PROXY" => "ALL_PROXY",
                    other => panic!("{name}: unexpected selected_var {other}"),
                },
            },
            other => panic!("{name}: unknown expected outcome {other}"),
        };
        if got != want {
            mismatches.push(format!("{name}: got {got:?}, expected {want:?}"));
        }
    }
    assert!(
        mismatches.is_empty(),
        "shared vector mismatches ({}):\n{}",
        mismatches.len(),
        mismatches.join("\n")
    );
}
