import http.server
import json
import os
import socketserver
import stat
import threading

from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli


GOOD_KEY = "sk-relay-7c1e93"
MODELS = {"object": "list", "data": [
    {"id": "glm-4.6", "max_input_tokens": 200000, "max_tokens": 128000},
    {"id": "kimi-k2", "name": "Kimi K2"},
    {"id": "qwen3-coder-plus"},
]}
CHAT_SSE = (
    'data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"KEYLESS_REPLY"},"finish_reason":null}]}\n\n'
    'data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":1,"completion_tokens":1}}\n\n'
    'data: [DONE]\n\n'
).encode()


class _Relay(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # noqa: D401
        return

    def do_GET(self):  # noqa: N802
        self.server.seen.append((self.path, self.headers.get("authorization")))
        if not self.path.startswith("/v1/models"):
            self.send_error(404)
            return
        ok = self.server.keyless or self.headers.get("authorization") == f"Bearer {GOOD_KEY}"
        body = json.dumps(MODELS if ok else {"error": {"message": "invalid key"}}).encode("utf-8")
        self.send_response(200 if ok else 401)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):  # noqa: N802
        length = int(self.headers.get("content-length") or 0)
        self.rfile.read(length)
        self.server.seen.append((self.path, self.headers.get("authorization")))
        if not (self.server.keyless and self.path.startswith("/v1/chat/completions")):
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("content-length", str(len(CHAT_SSE)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(CHAT_SSE)


class _Case:

    def __enter__(self):
        self.home = case_tmpdir("cc-cli-custom-")
        self.state = os.path.join(self.home, ".metacodes")
        os.makedirs(self.state, exist_ok=True)
        class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = str(host)
                self.server_port = int(port)

        self.server = _LoopbackHTTPServer(("127.0.0.1", 0), _Relay)
        self.server.seen = []
        self.server.keyless = False
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()

    def base(self):
        return f"http://127.0.0.1:{self.server.server_port}/v1"

    def define(self):
        with open(os.path.join(self.state, "config.json"), "w") as f:
            json.dump({"custom_providers": {"relay": {
                "display_name": "House relay",
                "channels": [{"id": "openai", "base_url": self.base(), "protocol": "openai_chat"}],
                "models": [{"request_model_id": "glm-4.6"}],
            }}}, f)

    def definition(self):
        with open(os.path.join(self.state, "config.json")) as f:
            return json.load(f)["custom_providers"]["relay"]

    def checks(self):
        return [auth for path, auth in self.server.seen if path.startswith("/v1/models")]

    def assert_stored(self, key):
        path = os.path.join(self.state, "keys", "relay.json")
        assert os.path.exists(path), f"no key file at {path}"
        with open(path) as f:
            document = json.load(f)
        assert document["key"] == key and document["kind"] == "api_key", document.get("kind")
        assert "page" not in document, "a pasted key names no page"
        if not IS_WINDOWS:
            mode = stat.S_IMODE(os.stat(path).st_mode)
            assert mode == 0o600, f"key file mode {oct(mode)}, expected 0o600"
        with open(os.path.join(self.state, "config.json")) as f:
            assert key not in f.read(), "the key leaked into config.json"

    def assert_placeholder_stored(self):
        path = os.path.join(self.state, "keys", "relay.json")
        assert os.path.exists(path), f"no key file at {path}"
        with open(path) as f:
            document = json.load(f)
        assert document["key"] == "none" and document["kind"] == "api_key", document
        assert "page" not in document, "the placeholder names no page"

    def chats(self):
        return [auth for path, auth in self.server.seen if path.startswith("/v1/chat/completions")]

    def env(self):
        env = {k: v for k, v in os.environ.items() if not k.endswith("_API_KEY")}
        env.update({"HOME": self.home, "METACODES_KG_AUTOSTART": "0", "METACODES_JEV_URL": "off",
                    "METACODES_NO_PROBE": "1", "BROWSER": "true"})
        for name in ("METACODES_HOME", "METACODES_CONFIG_FILE", "METACODES_KEY_CHECK_URL", "METACODES_PROVIDER", "CODEX_HOME"):
            env.pop(name, None)
        return env


def test_add_asks_for_each_part_then_probes_and_stores_the_pasted_key(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI prompts are driven over a POSIX pty here")
    with _Case() as case:
        code, out = cli(os.path.abspath(bin_path), ["--state-dir", case.state, "providers", "add"], case.env(), [
            ("Id (lowercase, e.g. my-relay): ", "relay\r"),
            ("Display name (Enter: relay): ", "House relay\r"),
            ("Base URL (https://", case.base() + "\r"),
            ("Choose (several: 1,3): ", "1\r"),
            ("Choose [1-3]: ", "1\r"),
            ("Paste the API key (it is not shown) and press Enter: ", GOOD_KEY + "\r"),
            ("Ask the endpoint which models it serves? [Y/n]: ", "\r"),
            ("Add which?", "1,3\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "glm-4.6" in text and "Kimi K2" in text, text
        assert "Added relay in " in text and "This takes effect at the next start" in text, text
        assert GOOD_KEY not in text, "the pasted key was echoed to the terminal"
        assert case.checks() == [f"Bearer {GOOD_KEY}"], case.checks()
        relay = case.definition()
        assert relay["display_name"] == "House relay", relay
        assert [m["request_model_id"] for m in relay["models"]] == ["glm-4.6", "qwen3-coder-plus"], relay["models"]
        assert relay["models"][0]["limits"] == {"context_window": 200000, "max_output_tokens": 128000}, relay["models"][0]
        case.assert_stored(GOOD_KEY)


def test_add_with_probe_at_a_terminal_takes_the_key_and_the_pick(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI prompts are driven over a POSIX pty here")
    with _Case() as case:
        code, out = cli(os.path.abspath(bin_path), [
            "--state-dir", case.state, "providers", "add", "relay",
            "--base-url", case.base(), "--protocol", "openai_chat", "--probe",
        ], case.env(), [
            ("Enter if it needs none): ", GOOD_KEY + "\r"),
            ("Add which?", "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert GOOD_KEY not in text, "the pasted key was echoed to the terminal"
        assert [m["request_model_id"] for m in case.definition()["models"]] == ["glm-4.6", "kimi-k2", "qwen3-coder-plus"]
        case.assert_stored(GOOD_KEY)


def test_add_for_a_server_that_needs_no_key_stores_the_placeholder_and_the_provider_starts(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI prompts are driven over a POSIX pty here")
    with _Case() as case:
        case.server.keyless = True
        code, out = cli(os.path.abspath(bin_path), ["--state-dir", case.state, "providers", "add"], case.env(), [
            ("Id (lowercase, e.g. my-relay): ", "relay\r"),
            ("Display name (Enter: relay): ", "House relay\r"),
            ("Base URL (https://", case.base() + "\r"),
            ("Choose (several: 1,3): ", "1\r"),
            ("Choose [1-3]: ", "3\r"),
            ("Ask the endpoint which models it serves? [Y/n]: ", "\r"),
            ("Add which?", "1\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Stored the placeholder `none` as its key" in text, text
        assert "It has no key yet" not in text, text
        assert case.checks() == ["Bearer none"], case.checks()
        case.assert_placeholder_stored()
        code, out = cli(os.path.abspath(bin_path), [
            "--state-dir", case.state, "--provider", "relay", "--model", "glm-4.6", "-p", "hi",
        ], case.env(), [])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "KEYLESS_REPLY" in text, text
        assert case.chats() == ["Bearer none"], case.server.seen


def test_enter_at_the_probe_key_prompt_sends_and_stores_the_placeholder(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI prompts are driven over a POSIX pty here")
    with _Case() as case:
        case.server.keyless = True
        code, out = cli(os.path.abspath(bin_path), [
            "--state-dir", case.state, "providers", "add", "relay",
            "--base-url", case.base(), "--protocol", "openai_chat", "--probe",
        ], case.env(), [
            ("Enter if it needs none): ", "\r"),
            ("Add which?", "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "the placeholder `none` stands in for one" in text, text
        assert case.checks() == ["Bearer none"], case.checks()
        case.assert_placeholder_stored()


def test_a_relay_that_wants_a_key_refuses_the_placeholder_and_nothing_is_written(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI prompts are driven over a POSIX pty here")
    with _Case() as case:
        code, out = cli(os.path.abspath(bin_path), [
            "--state-dir", case.state, "providers", "add", "relay",
            "--base-url", case.base(), "--protocol", "openai_chat", "--probe",
        ], case.env(), [
            ("Enter if it needs none): ", "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 1, f"exit {code}:\n{text}"
        assert "it wants a real key (it refused the placeholder `none`); nothing was written" in text, text
        assert case.checks() == ["Bearer none"], case.checks()
        assert not os.path.exists(os.path.join(case.state, "keys", "relay.json")), "a refused placeholder was stored"
        config = os.path.join(case.state, "config.json")
        if os.path.exists(config):
            with open(config) as f:
                assert "relay" not in json.load(f).get("custom_providers", {}), "a refused add wrote its definition"


def test_cli_login_takes_a_pasted_key_for_a_provider_of_ones_own(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI paste prompt is driven over a POSIX pty here")
    with _Case() as case:
        case.define()
        code, out = cli(os.path.abspath(bin_path), ["--state-dir", case.state, "login", "--provider", "relay"], case.env(), [
            ("Paste the API key for House relay (it is not shown) and press Enter: ", GOOD_KEY + "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Open this page" not in text and "Create an API key" not in text, text
        assert "Stored the key for House relay." in text, text
        assert GOOD_KEY not in text, "the pasted key was echoed to the terminal"
        assert case.checks() == [f"Bearer {GOOD_KEY}"], case.checks()
        case.assert_stored(GOOD_KEY)
