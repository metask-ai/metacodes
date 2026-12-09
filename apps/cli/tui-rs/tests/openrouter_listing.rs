use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::net::TcpListener;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use listing::Failure;
use listing::Fault;
use listing::Kept;
use metacodes_tui::route::openrouter_listing as listing;

const URL: &str = "https://openrouter.ai/api/v1/models/user";

#[track_caller]
fn assert_fails<T: std::fmt::Debug>(result: Result<T, Fault>, expected: Failure) {
    match &result {
        Err(fault) if fault.failure() == expected => {}
        _ => panic!("expected {expected:?}, got {result:?}"),
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[test]
fn sha256_matches_the_published_vectors() {
    assert_eq!(
        hex(&listing::sha256(b"")),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        hex(&listing::sha256(b"abc")),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(
        hex(&listing::sha256(
            b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        )),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    assert_eq!(
        hex(&listing::sha256(&[b'a'; 200])),
        "c2a908d98f5df987ade41b5fce213067efbcc21ef2240212a41e54b5e7c28ae5"
    );
}

#[test]
fn the_kept_copy_is_where_zig_keeps_it() {
    let root = Path::new("/state");
    assert_eq!(
        listing::cache_path(root, URL),
        root.join("cache/models/e199c6fa9cd0e219a3954c2d54c59420.json")
    );
    assert_eq!(
        listing::cache_path(root, "http://127.0.0.1:8080/api/v1/models/user"),
        root.join("cache/models/ae72dd85663547ad323f55f2ec6783f5.json")
    );
}

#[test]
fn only_https_or_plain_http_to_loopback_moves_the_origin() {
    for good in [
        "https://openrouter.example",
        "https://openrouter.example:8443",
        "http://127.0.0.1",
        "http://127.0.0.1:9000",
        "http://localhost:9000",
        "http://[::1]:9000",
        "http://[::1]",
    ] {
        assert!(listing::origin_accepted(good), "{good}");
    }
    for bad in [
        "",
        "https://",
        "ftp://x",
        "openrouter.ai",
        "http://example.com",
        "http://127.0.0.1.evil.example",
        "http://localhostx:9000",
        "http://[::1]x",
        "https://x/path",
        "https://x?q",
        "https://x#f",
        "https://user@x",
    ] {
        assert!(!listing::origin_accepted(bad), "{bad}");
    }
    assert_eq!(listing::listing_url_from(None), URL);
    assert_eq!(
        listing::listing_url_from(Some("http://127.0.0.1:9000/")),
        "http://127.0.0.1:9000/api/v1/models/user"
    );
    assert_eq!(listing::listing_url_from(Some("http://evil.example")), URL);
}

const LISTING: &str = r#"{"data":[
{"id":"a/free:free","name":"A free","context_length":131072,"pricing":{"prompt":"0","completion":"0"},"supported_parameters":["tools","temperature"],"top_provider":{"max_completion_tokens":8192,"is_moderated":false},"architecture":{"input_modalities":["text","image"],"tokenizer":"x"},"description":"dropped","endpoints":["/api/v1/chat/completions","/api/v1/completions"]},
{"id":"b/no-tools","supported_parameters":["temperature"]},
{"id":"c/batch","supported_parameters":["tools"],"endpoints":["/api/v1/embeddings"]},
{"id":42,"supported_parameters":["tools"]},
"not an object",
{"id":"d/paid","supported_parameters":["tools"],"top_provider":"odd"}
]}"#;

#[test]
fn trim_keeps_the_tool_models_served_over_chat_with_the_fields_a_route_reads() {
    let (body, count) = listing::trim(LISTING.as_bytes()).expect("a usable list");
    assert_eq!(count, 2);
    assert_eq!(
        body,
        concat!(
            r#"{"data":[{"id":"a/free:free","name":"A free","context_length":131072,"#,
            r#""pricing":{"completion":"0","prompt":"0"},"supported_parameters":["tools","temperature"],"#,
            r#""top_provider":{"max_completion_tokens":8192},"architecture":{"input_modalities":["text","image"]}},"#,
            r#"{"id":"d/paid","supported_parameters":["tools"]}]}"#
        )
    );
}

#[test]
fn trim_refuses_what_is_not_a_usable_list() {
    for body in [
        "",
        "not json",
        "[]",
        r#"{"models":[]}"#,
        r#"{"data":{}}"#,
        r#"{"data":[]}"#,
        r#"{"data":[{"id":"x","supported_parameters":["temperature"]}]}"#,
    ] {
        assert_eq!(
            listing::trim(body.as_bytes()),
            Err(Failure::NotAList),
            "{body}"
        );
    }
}

#[test]
fn a_kept_copy_is_fresh_for_a_day_and_stale_after_but_still_read() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    assert_eq!(listing::kept(root, URL, 1_000), Kept::None);
    listing::store(root, URL, r#"{"data":[]}"#, 1_000).expect("kept");
    assert_eq!(listing::kept(root, URL, 1_000), Kept::Fresh);
    assert_eq!(
        listing::kept(root, URL, 1_000 + listing::STALE_SECONDS),
        Kept::Fresh
    );
    assert_eq!(
        listing::kept(root, URL, 1_001 + listing::STALE_SECONDS),
        Kept::Stale
    );
    assert_eq!(
        listing::kept_listing(root, URL, 1_000 + 10 * listing::STALE_SECONDS).as_deref(),
        Some(r#"{"data":[]}"#)
    );
    assert_eq!(listing::kept(root, URL, 999), Kept::None);
    assert_eq!(
        listing::kept(root, "http://127.0.0.1:1/api/v1/models/user", 1_000),
        Kept::None
    );
    let path = listing::cache_path(root, URL);
    let envelope: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(
        envelope,
        serde_json::json!({"schema_version":1,"fetched_at":1000,"base_url":URL,"body":"{\"data\":[]}"})
    );
    let names: Vec<String> = std::fs::read_dir(path.parent().unwrap())
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    assert_eq!(names, vec!["e199c6fa9cd0e219a3954c2d54c59420.json"]);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    let mut other = envelope.clone();
    other["schema_version"] = 2.into();
    std::fs::write(&path, other.to_string()).unwrap();
    assert_eq!(listing::kept(root, URL, 1_000), Kept::None);
}

#[test]
fn the_status_line_curl_writes_last_decides_the_answer() {
    assert_eq!(
        listing::read_answer(b"{\"data\":1}\n200"),
        Ok(&b"{\"data\":1}"[..])
    );
    assert_eq!(listing::read_answer(b"\n204"), Ok(&b""[..]));
    assert_eq!(listing::read_answer(b"no\n401"), Err(Failure::Refused));
    assert_eq!(listing::read_answer(b"no\n403"), Err(Failure::Refused));
    assert_eq!(listing::read_answer(b"slow\n429"), Err(Failure::Busy));
    assert_eq!(
        listing::read_answer(b"oops\n500"),
        Err(Failure::ServerError)
    );
    assert_eq!(
        listing::read_answer(b"moved\n302"),
        Err(Failure::ServerError)
    );
    assert_eq!(listing::read_answer(b"\n000"), Err(Failure::Connection));
    assert_eq!(listing::read_answer(b"200"), Err(Failure::Other));
    assert_eq!(listing::read_answer(b"x\nabc"), Err(Failure::Other));
}

#[test]
fn every_failure_reads_as_zig_writes_it() {
    let texts: Vec<&str> = [
        Failure::Connection,
        Failure::Interrupted,
        Failure::Refused,
        Failure::Busy,
        Failure::ServerError,
        Failure::NotAList,
        Failure::TooLarge,
        Failure::Stalled,
        Failure::Other,
    ]
    .iter()
    .map(|f| f.text())
    .collect();
    assert_eq!(
        texts,
        vec![
            "no connection",
            "answer cut off",
            "key refused",
            "rate limited",
            "server error",
            "not a model list",
            "list too large",
            "no data for 60 s",
            "unexpected error",
        ]
    );
    assert_eq!(Failure::of_curl_exit(7), Failure::Connection);
    assert_eq!(Failure::of_curl_exit(6), Failure::Connection);
    assert_eq!(Failure::of_curl_exit(28), Failure::Stalled);
    assert_eq!(Failure::of_curl_exit(18), Failure::Interrupted);
    assert_eq!(Failure::of_curl_exit(56), Failure::Interrupted);
    assert_eq!(Failure::of_curl_exit(2), Failure::Other);
}

#[test]
fn a_fault_is_shown_as_the_failure_it_belongs_to() {
    let pipe = || std::io::Error::from(std::io::ErrorKind::BrokenPipe);
    assert_eq!(Fault::Spawn(pipe()).failure(), Failure::Other);
    assert_eq!(Fault::Config(pipe()).failure(), Failure::Other);
    assert_eq!(Fault::Wait(pipe()).failure(), Failure::Other);
    assert_eq!(Fault::Read(pipe()).failure(), Failure::Interrupted);
    assert_eq!(Fault::TooLarge.failure(), Failure::TooLarge);
    assert_eq!(Fault::Answer(Failure::Busy).failure(), Failure::Busy);
    assert_eq!(
        Fault::Answer(Failure::NotAList).failure(),
        Failure::NotAList
    );
}

#[test]
fn a_curl_that_cannot_start_says_why() {
    let dir = tempfile::tempdir().unwrap();
    let absent = dir.path().join("absent").display().to_string();
    let fault = listing::fetch_once(Command::spawn, &absent, URL, "k").expect_err("no program");
    assert_eq!(fault.failure(), Failure::Other);
    match fault {
        Fault::Spawn(err) => assert_eq!(err.kind(), std::io::ErrorKind::NotFound),
        other => panic!("{other:?}"),
    }
}

#[test]
fn the_key_reaches_curl_on_its_standard_input_not_its_arguments() {
    let config = listing::curl_config(URL, "sk-or-v1-abc\"\\x");
    assert_eq!(
        config,
        "url = \"https://openrouter.ai/api/v1/models/user\"\nheader = \"Authorization: Bearer sk-or-v1-abc\\\"\\\\x\"\nwrite-out = \"\\\\n%{http_code}\"\n"
    );
}

#[cfg(unix)]
mod fake_curl {
    use super::*;

    const STUB: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_curl/curl.sh");

    pub fn script(dir: &Path, body: &str) -> String {
        let path = dir.join("curl");
        std::fs::write(dir.join("curl.body"), format!("{body}\n")).unwrap();
        if std::fs::symlink_metadata(&path).is_err() {
            std::os::unix::fs::symlink(STUB, &path).unwrap();
        }
        path.display().to_string()
    }

    #[test]
    fn a_fetch_passes_no_secret_on_the_command_line_and_keeps_the_trimmed_list() {
        let dir = tempfile::tempdir().unwrap();
        let log = dir.path().join("log");
        std::fs::write(dir.path().join("answer"), format!("{LISTING}\n200")).unwrap();
        let program = script(
            dir.path(),
            &format!(
                "printf '%s\\n' \"$@\" > '{log}.args'\ncat > '{log}.stdin'\ncat '{answer}'",
                log = log.display(),
                answer = dir.path().join("answer").display()
            ),
        );
        let state = dir.path().join("state");
        let count = listing::refresh(
            Command::spawn,
            &program,
            &state,
            URL,
            "sk-or-secret",
            Duration::ZERO,
            || 77,
        )
        .expect("listed");
        assert_eq!(count, 2);
        let args = std::fs::read_to_string(format!("{}.args", log.display())).unwrap();
        assert!(!args.contains("sk-or-secret"), "{args}");
        assert!(args.contains("--config\n-\n"), "{args}");
        assert!(!args.contains("--location"), "{args}");
        let stdin = std::fs::read_to_string(format!("{}.stdin", log.display())).unwrap();
        assert!(
            stdin.contains("header = \"Authorization: Bearer sk-or-secret\""),
            "{stdin}"
        );
        assert_eq!(listing::kept(&state, URL, 77), Kept::Fresh);
        let kept = listing::kept_listing(&state, URL, 77).unwrap();
        assert_eq!(kept, listing::trim(LISTING.as_bytes()).unwrap().0);
    }

    #[test]
    fn a_dropped_connection_is_tried_once_more_and_nothing_is_kept_on_failure() {
        let dir = tempfile::tempdir().unwrap();
        let count = dir.path().join("count");
        let answer = dir.path().join("answer");
        std::fs::write(&answer, format!("{LISTING}\n200")).unwrap();
        let program = script(
            dir.path(),
            &format!(
                "cat > /dev/null\necho x >> '{count}'\nif [ \"$(wc -l < '{count}')\" -lt 2 ]; then exit 7; fi\ncat '{answer}'",
                count = count.display(),
                answer = answer.display()
            ),
        );
        let state = dir.path().join("state");
        let listed = listing::refresh(
            Command::spawn,
            &program,
            &state,
            URL,
            "k",
            Duration::ZERO,
            || 5,
        )
        .expect("listed on the second try");
        assert_eq!(listed, 2);
        assert_eq!(std::fs::read_to_string(&count).unwrap().lines().count(), 2);

        let refused = script(dir.path(), "cat > /dev/null\nprintf 'no\\n401'");
        let empty = dir.path().join("empty");
        assert_fails(
            listing::refresh(
                Command::spawn,
                &refused,
                &empty,
                URL,
                "k",
                Duration::ZERO,
                || 5,
            ),
            Failure::Refused,
        );
        assert_eq!(listing::kept(&empty, URL, 5), Kept::None);

        std::fs::write(&count, "").unwrap();
        let down = script(
            dir.path(),
            &format!("cat > /dev/null\necho x >> '{}'\nexit 7", count.display()),
        );
        assert_fails(
            listing::refresh(
                Command::spawn,
                &down,
                &empty,
                URL,
                "k",
                Duration::ZERO,
                || 5,
            ),
            Failure::Connection,
        );
        assert_eq!(std::fs::read_to_string(&count).unwrap().lines().count(), 2);

        std::fs::write(&count, "").unwrap();
        let stalled = script(
            dir.path(),
            &format!("cat > /dev/null\necho x >> '{}'\nexit 28", count.display()),
        );
        assert_fails(
            listing::refresh(
                Command::spawn,
                &stalled,
                &empty,
                URL,
                "k",
                Duration::ZERO,
                || 5,
            ),
            Failure::Stalled,
        );
        assert_eq!(std::fs::read_to_string(&count).unwrap().lines().count(), 1);
    }

    #[test]
    fn a_script_starts_while_every_file_the_test_wrote_is_open_for_writing() {
        let dir = tempfile::tempdir().unwrap();
        let program = script(dir.path(), "cat > /dev/null\nprintf 'ok\\n200'");
        let held: Vec<std::fs::File> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap())
            .filter(|entry| entry.file_type().unwrap().is_file())
            .map(|entry| {
                std::fs::OpenOptions::new()
                    .append(true)
                    .open(entry.path())
                    .unwrap()
            })
            .collect();
        assert!(!held.is_empty());
        let body = listing::fetch_once(Command::spawn, &program, URL, "k").expect("started");
        assert_eq!(body, b"ok");
        drop(held);
    }

    #[test]
    fn an_unexpected_end_keeps_what_curl_did() {
        use std::os::unix::process::ExitStatusExt;
        let dir = tempfile::tempdir().unwrap();

        let odd = script(dir.path(), "cat > /dev/null\nexit 2");
        let fault = listing::fetch_once(Command::spawn, &odd, URL, "k").expect_err("exit 2");
        assert_eq!(fault.failure(), Failure::Other);
        match fault {
            Fault::Exit(status) => assert_eq!(status.code(), Some(2)),
            other => panic!("{other:?}"),
        }

        let killed = script(dir.path(), "cat > /dev/null\nkill -KILL $$");
        let fault = listing::fetch_once(Command::spawn, &killed, URL, "k").expect_err("killed");
        assert_eq!(fault.failure(), Failure::Other);
        match fault {
            Fault::Exit(status) => assert_eq!(status.signal(), Some(9)),
            other => panic!("{other:?}"),
        }

        let bare = script(dir.path(), "cat > /dev/null\nprintf 200");
        let fault = listing::fetch_once(Command::spawn, &bare, URL, "k").expect_err("no body");
        assert!(matches!(fault, Fault::Answer(Failure::Other)), "{fault:?}");

        let dropped = std::process::ExitStatus::from_raw(7 << 8);
        assert_eq!(Fault::Exit(dropped).failure(), Failure::Connection);
    }

    #[test]
    fn an_answer_past_eight_mib_is_too_large() {
        let dir = tempfile::tempdir().unwrap();
        let program = script(dir.path(), "cat > /dev/null\nhead -c 9000000 /dev/zero");
        assert_fails(
            listing::fetch_once(Command::spawn, &program, URL, "k"),
            Failure::TooLarge,
        );
    }
}

fn serve_once(answer: String) -> (String, std::thread::JoinHandle<Vec<String>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let handle = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut head = Vec::new();
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap() == 0 {
                break;
            }
            let line = line.trim_end().to_string();
            if line.is_empty() {
                break;
            }
            head.push(line);
        }
        let mut stream = stream;
        stream.write_all(answer.as_bytes()).unwrap();
        head
    });
    (origin, handle)
}

fn answer(status: &str, body: &str) -> String {
    format!(
        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
        body.len()
    )
}

#[test]
fn the_system_curl_sends_the_key_as_a_bearer_and_reads_the_list() {
    if std::process::Command::new(listing::CURL)
        .arg("--version")
        .output()
        .is_err()
    {
        eprintln!("skipped: no curl on this machine");
        return;
    }
    let (origin, server) = serve_once(answer("200 OK", LISTING));
    let url = listing::listing_url_from(Some(&origin));
    let body =
        listing::fetch_once(Command::spawn, listing::CURL, &url, "sk-or-local").expect("fetched");
    assert_eq!(body, LISTING.as_bytes());
    let head = server.join().unwrap();
    assert_eq!(head[0], "GET /api/v1/models/user HTTP/1.1");
    assert!(
        head.iter()
            .any(|h| h.eq_ignore_ascii_case("authorization: Bearer sk-or-local")),
        "{head:?}"
    );

    let (origin, server) = serve_once(answer("401 Unauthorized", "{}"));
    let url = listing::listing_url_from(Some(&origin));
    assert_fails(
        listing::fetch_once(Command::spawn, listing::CURL, &url, "sk-or-local"),
        Failure::Refused,
    );
    server.join().unwrap();

    let (origin, server) = serve_once(
        "HTTP/1.1 302 Found\r\nlocation: http://127.0.0.1:1/elsewhere\r\ncontent-length: 0\r\nconnection: close\r\n\r\n".into(),
    );
    let url = listing::listing_url_from(Some(&origin));
    assert_fails(
        listing::fetch_once(Command::spawn, listing::CURL, &url, "sk-or-local"),
        Failure::ServerError,
    );
    server.join().unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let closed = format!("http://{}", listener.local_addr().unwrap());
    drop(listener);
    assert_fails(
        listing::fetch_once(
            Command::spawn,
            listing::CURL,
            &listing::listing_url_from(Some(&closed)),
            "k",
        ),
        Failure::Connection,
    );
}
