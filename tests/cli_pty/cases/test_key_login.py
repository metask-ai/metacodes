import http.server
import json
import os
import socketserver
import stat
import threading
import time

from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli


GOOD_KEY = "plan-key-7c1e93"
GLOBAL_PERSONAL = "https://z.ai/manage-apikey/apikey-list"


class _KeyCheck(http.server.BaseHTTPRequestHandler):
    seen = None

    def log_message(self, fmt, *args):  # noqa: D401
        return

    def do_GET(self):  # noqa: N802
        self.server.seen.append((self.path, self.headers.get("authorization")))
        if not self.path.endswith("/models"):
            self.send_error(404)
            return
        ok = self.headers.get("authorization") == f"Bearer {GOOD_KEY}"
        body = json.dumps({"object": "list", "data": [{"id": "glm-5.3"}]} if ok
                          else {"error": {"code": "1000", "message": "unauthorized"}}).encode("utf-8")
        self.send_response(200 if ok else 401)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.send_header("connection", "close")
        self.end_headers()
        self.wfile.write(body)


class _Case:

    def __enter__(self):
        self.home = case_tmpdir("cc-cli-keylogin-")
        class _LoopbackHTTPServer(http.server.ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                host, port = self.server_address[:2]
                self.server_name = str(host)
                self.server_port = int(port)

        self.server = _LoopbackHTTPServer(("127.0.0.1", 0), _KeyCheck)
        self.server.seen = []
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.opened = os.path.join(self.home, "opened.txt")
        self.browser = os.path.join(self.home, "record-browser")
        with open(self.browser, "w") as f:
            f.write(f"#!/bin/sh\nprintf '%s\\n' \"$1\" >> '{self.opened}'\n")
        os.chmod(self.browser, 0o755)
        return self

    def __exit__(self, *exc):
        self.server.shutdown()
        self.server.server_close()

    def env(self):
        return {
            "HOME": self.home,
            "ZAI_API_KEY": None,
            "GLM_API_KEY": None,
            "Z_AI_API_KEY": None,
            "BROWSER": self.browser,
            "METACODES_KEY_CHECK_URL": f"http://127.0.0.1:{self.server.server_port}/api/coding/paas/v4/models",
            "SSH_CONNECTION": None,
            "SSH_TTY": None,
        }

    def key_file(self):
        return os.path.join(self.home, ".metacodes", "keys", "zai-coding-plan.json")

    def opened_urls(self, expect=0):
        deadline = time.monotonic() + (15.0 if expect else 0.0)
        while True:
            urls = []
            if os.path.exists(self.opened):
                with open(self.opened) as f:
                    urls = [line.strip() for line in f if line.strip()]
            if len(urls) >= expect or time.monotonic() >= deadline:
                return urls
            time.sleep(0.05)

    def checks(self):
        return [auth for path, auth in self.server.seen if path.endswith("/models")]

    def assert_stored(self, key, kind="zai_coding_plan_api_key"):
        path = self.key_file()
        assert os.path.exists(path), f"no key file at {path}"
        with open(path) as f:
            document = json.load(f)
        assert document["key"] == key and document["kind"] == kind, document.get("kind")
        if not IS_WINDOWS:
            mode = stat.S_IMODE(os.stat(path).st_mode)
            assert mode == 0o600, f"key file mode {oct(mode)}, expected 0o600"
        config = os.path.join(self.home, ".metacodes", "config.json")
        if os.path.exists(config):
            with open(config) as f:
                assert key not in f.read(), "the key leaked into config.json"


def test_cli_login_reads_the_key_without_echo(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI paste prompt is driven over a POSIX pty here")
    with _Case() as case:
        env = dict(os.environ)
        env.update({k: v for k, v in case.env().items() if v is not None})
        for name in ("ZAI_API_KEY", "GLM_API_KEY", "Z_AI_API_KEY", "CODEX_HOME"):
            env.pop(name, None)
        env["METACODES_KG_AUTOSTART"] = "0"
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "zai-coding-plan"], env, [
            ("Choose [1-4] (Enter = 1): ", "3\r"),
            ("Paste the key (it is not shown) and press Enter: ", GOOD_KEY + "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Which plan is the key for?" in text and "Global · Personal Coding Plan" in text, text
        assert GLOBAL_PERSONAL in text, text
        assert "Stored the key for Z.AI GLM Coding Plan." in text, text
        assert GOOD_KEY not in text, "the pasted key was echoed to the terminal"
        assert case.opened_urls(1) == [GLOBAL_PERSONAL], case.opened_urls()
        assert case.checks() == [f"Bearer {GOOD_KEY}"], case.checks()
        case.assert_stored(GOOD_KEY)


OPENAI_KEYS = "https://platform.openai.com/api-keys"


class _OpenAICase(_Case):
    def env(self):
        env = super().env()
        env.update({"OPENAI_API_KEY": None,
                    "METACODES_KEY_CHECK_URL": f"http://127.0.0.1:{self.server.server_port}/v1/models"})
        return env

    def key_file(self):
        return os.path.join(self.home, ".metacodes", "keys", "openai.json")


def test_cli_login_takes_a_pasted_openai_key_while_no_oauth_client_is_configured(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI paste prompt is driven over a POSIX pty here")
    with _OpenAICase() as case:
        env = dict(os.environ)
        env.update({k: v for k, v in case.env().items() if v is not None})
        for name in ("OPENAI_API_KEY", "CODEX_HOME"):
            env.pop(name, None)
        env["METACODES_KG_AUTOSTART"] = "0"
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "openai"], env, [
            ("Paste the key (it is not shown) and press Enter: ", GOOD_KEY + "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Create an API key for OpenAI." in text, text
        assert "not to a ChatGPT Plus or Pro plan" in text, text
        assert OPENAI_KEYS in text, text
        assert "client id" not in text, text
        assert "Stored the key for OpenAI." in text, text
        assert GOOD_KEY not in text, "the pasted key was echoed to the terminal"
        assert case.opened_urls(1) == [OPENAI_KEYS], case.opened_urls()
        assert case.checks() == [f"Bearer {GOOD_KEY}"], case.checks()
        case.assert_stored(GOOD_KEY, kind="api_key")
