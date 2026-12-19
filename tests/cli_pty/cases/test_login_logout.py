import hashlib
import http.client
import json
import os
import re
import struct
import subprocess
import time

from metask_mock import (
    ACCESS_TOKEN, ACCOUNT_NAME, DEFAULT_MODELS, DEVICE_CODE, KEY_SECRET, MODEL, REFRESH_TOKEN, USER_CODE, MetaskMock,
    session_tokens,
)
from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli

KEY_VARIABLES = (
    "METASK_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY",
    "ZAI_API_KEY", "GLM_API_KEY", "Z_AI_API_KEY", "DEEPSEEK_API_KEY",
    "KIMI_API_KEY", "MOONSHOT_API_KEY", "KIMI_CODE_API_KEY", "DASHSCOPE_API_KEY",
    "MINIMAX_API_KEY", "AWS_BEARER_TOKEN_BEDROCK", "OPENROUTER_API_KEY", "METACODES_PROVIDER",
    "METACODES_MODEL", "METACODES_PRESET", "METACODES_API_KEY_FD", "METACODES_AUTH_FILE",
)


_NO_BROWSER_STUB = "Windows opens the browser through rundll32, not $BROWSER: the stub cannot play the browser"


def _case(mock, extra=None):
    home = case_tmpdir("cc-cli-login-")
    state = os.path.join(home, ".metacodes")
    os.makedirs(state, exist_ok=True)
    env = {name: None for name in KEY_VARIABLES}
    env.update({"HOME": home, "METACODES_HOME": None, "METACODES_JEV_URL": "off", "HOUSE_RELAY_TOKEN": None,
                "SSH_CONNECTION": None, "SSH_TTY": None, "METACODES_LOGIN_CALLBACK_TIMEOUT_MS": None})
    env.update(mock.env(home))
    env.update(extra or {})
    return home, state, env


def _write_signed_in(state, model=MODEL, effort="low"):
    path = os.path.join(state, "auth.json")
    with open(path, "w") as f:
        json.dump({"api_key": KEY_SECRET,
                   "oauth": {"access_token": ACCESS_TOKEN, "refresh_token": REFRESH_TOKEN,
                             "token_type": "Bearer", "expires_at": int(time.time()) + 86400},
                   "selected_model": model, "reasoning_effort": effort}, f)
    os.chmod(path, 0o600)


def _metask_offer_id(model, endpoint="https://napi.metask-ai.com/v1/messages"):
    digest = hashlib.sha256(b"metacodes.offer.v1")
    for field in ("metask", "default", "anthropic_messages", endpoint, model, ""):
        raw = field.encode()
        digest.update(struct.pack("<I", len(raw)))
        digest.update(raw)
    return "offer-" + digest.digest()[:16].hex()


def _cli_login_asks_nothing(bin_path, env, args):
    code, out = cli(os.path.abspath(bin_path), args, _cli_env(env), [])
    text = out.decode("utf-8", "replace")
    assert code == 0, f"exit {code}:\n{text}"
    assert "Select model" not in text and "Select reasoning effort" not in text, text
    assert "No model is chosen yet: open metacodes once in a terminal to choose a default model." in text, text
    return text


def _write_choice(state, choice):
    with open(os.path.join(state, "auth.json"), "w") as f:
        json.dump(choice, f)


def _sent_by_a_plain_start(bin_path, env, mock):
    work = case_tmpdir("cc-cli-login-work-")
    proc = subprocess.run([os.path.abspath(bin_path), "-p", "hello"], stdin=subprocess.DEVNULL,
                          capture_output=True, env=_cli_env(env), cwd=work, timeout=60)
    said = (proc.stdout + proc.stderr).decode("utf-8", "replace")
    assert proc.returncode == 0, f"exit {proc.returncode}:\n{said}"
    assert "context blocking limit" not in said, said
    assert "METASK_MOCK_REPLY" in said, said
    return mock.message_bodies[-1]


def test_cli_login_in_the_browser_stores_the_sign_in_and_asks_for_no_model(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        config = os.path.join(state, "config.json")
        with open(config, "w") as f:
            json.dump({"global_selection": {
                "target": {"kind": "pinned_offer", "offer_id": _metask_offer_id("claude-sonnet-4-6"), "offer_revision": 1},
                "scope": "global"}}, f)
        code, out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert f"Signed in to Metask in the browser as {ACCOUNT_NAME}. Secrets were not printed." in text, text
        assert "Select model" not in text, text
        assert "No model is chosen yet: open metacodes once in a terminal to choose a default model." in text, text
        with open(config) as f:
            assert json.load(f).get("global_selection") is None
        assert not os.path.exists(os.path.join(state, "auth.json"))
        assert os.path.exists(os.path.join(state, "oauth", "metask.json"))
        for secret in (KEY_SECRET, ACCESS_TOKEN, REFRESH_TOKEN):
            assert secret.encode() not in out, f"{secret} reached the terminal"


def test_cli_device_login_at_a_terminal_asks_for_no_model(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "metask", "--no-browser"], _cli_env(env), [])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert f"METASK_USER_CODE={USER_CODE}" in text, text
        assert "Stored Metask OAuth session. No secret was printed." in text, text
        assert "Select model" not in text, text
        _expect_device_request(mock)
        assert not os.path.exists(os.path.join(state, "auth.json"))
        assert os.path.exists(os.path.join(state, "oauth", "metask.json"))
        for secret in (ACCESS_TOKEN, REFRESH_TOKEN, DEVICE_CODE):
            assert secret.encode() not in out, f"{secret} reached the terminal"


def _cli_env(env):
    cli_env = {k: v for k, v in os.environ.items() if k not in KEY_VARIABLES}
    for name, value in env.items():
        if value is None:
            cli_env.pop(name, None)
        else:
            cli_env[name] = value
    cli_env.pop("METACODES_NO_PROBE", None)
    cli_env.update({"METACODES_KG_AUTOSTART": "0", "TERM": "xterm-256color"})
    return cli_env


def _expect_device_request(mock):
    assert len(mock.device_requests) == 1, mock.device_requests
    assert json.loads(mock.device_requests[0]) == {"client_id": "metacodes", "scope": "read model:invoke"}, mock.device_requests


def test_cli_device_login_without_a_terminal_stores_the_session_and_says_no_model_was_chosen(bin_path):
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        proc = subprocess.run([os.path.abspath(bin_path), "login", "--provider", "metask", "--no-browser"],
                              stdin=subprocess.DEVNULL, capture_output=True, env=_cli_env(env), timeout=60)
        err = proc.stderr.decode("utf-8", "replace")
        assert proc.returncode == 0, f"exit {proc.returncode}:\n{err}"
        assert "Stored Metask OAuth session. No secret was printed." in err, err
        assert "No model is chosen yet: open metacodes once in a terminal to choose a default model." in err, err
        _expect_device_request(mock)
        assert os.path.exists(os.path.join(state, "oauth", "metask.json"))
        assert not os.path.exists(os.path.join(state, "auth.json"))
        for secret in (ACCESS_TOKEN, REFRESH_TOKEN, DEVICE_CODE):
            assert secret.encode() not in proc.stdout + proc.stderr, f"{secret} reached the output"


def test_cli_logout_signs_out_in_one_line_with_no_path_or_secret(bin_path):
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        _write_signed_in(state)
        proc = subprocess.run([os.path.abspath(bin_path), "logout"], stdin=subprocess.DEVNULL,
                              capture_output=True, env=_cli_env(env), timeout=60)
        err = proc.stderr.decode("utf-8", "replace")
        assert proc.returncode == 0, f"exit {proc.returncode}:\n{err}"
        assert err == "Logged out of Metask.\n", err
        assert not os.path.exists(os.path.join(state, "auth.json"))
        assert state not in err and home not in err, err
        for secret in (KEY_SECRET, ACCESS_TOKEN, REFRESH_TOKEN):
            assert secret.encode() not in proc.stdout + proc.stderr, f"{secret} reached the output"


def test_cli_logout_with_nothing_stored_says_not_signed_in(bin_path):
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        proc = subprocess.run([os.path.abspath(bin_path), "logout"], stdin=subprocess.DEVNULL,
                              capture_output=True, env=_cli_env(env), timeout=60)
        err = proc.stderr.decode("utf-8", "replace")
        assert proc.returncode == 0, f"exit {proc.returncode}:\n{err}"
        assert err == "Not signed in to Metask.\n", err


_GATEWAY_EFFORT_BLOCK = DEFAULT_MODELS[0]["capabilities"]["effort"]
_SWITCHED_THINKING = {"reasoning": {"supported": True, "efforts": [], "disable": {"supported": True}, "translated": True},
                      "thinking": {"types": {"enabled": {"supported": True}, "adaptive": {"supported": False}},
                                   "supported": True}}
_SWITCHED_MODELS = [
    {"id": "kimi-k3.1-pro", "max_input_tokens": 1048576, "max_tokens": 1048576,
     "capabilities": dict({"endpoints": {"messages": {"supported": True, "status": "supported"}},
                           "effort": _GATEWAY_EFFORT_BLOCK}, **_SWITCHED_THINKING)},
    {"id": "glm-5-air", "max_input_tokens": 128000, "max_tokens": 16000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "effort": _GATEWAY_EFFORT_BLOCK}},
]
_MISSING_EFFORTS_MODELS = [
    {"id": "kimi-k3.1-pro", "max_input_tokens": 1048576, "max_tokens": 1048576,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "reasoning": {"supported": True, "translated": True,
                                    "disable": {"supported": True}}}},
]
_NO_CHOICE_MODELS = [
    {"id": "mimo-v2.6-flash", "max_input_tokens": 256000, "max_tokens": 32000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "reasoning": {"supported": True, "translated": True, "efforts": [],
                                    "default_effort": "medium", "disable": {"supported": False}}}},
    {"id": "minimax-untranslated", "max_input_tokens": 256000, "max_tokens": 32000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "reasoning": {"supported": True, "translated": False, "efforts": ["low", "high"],
                                    "default_effort": "high", "disable": {"supported": True}}}},
    {"id": "gemini-3.8-flash", "max_input_tokens": 256000, "max_tokens": 32000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}}}},
    {"id": "glm-5-air", "max_input_tokens": 128000, "max_tokens": 16000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "effort": _GATEWAY_EFFORT_BLOCK}},
]


def test_cli_login_asks_no_effort_for_a_gateway_that_names_off_and_on(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock(models=_SWITCHED_MODELS) as mock:
        home, state, env = _case(mock)
        _cli_login_asks_nothing(bin_path, env, ["login", "--provider", "metask", "--no-browser"])
        assert not os.path.exists(os.path.join(state, "auth.json")), "the CLI stored a choice"
        _write_choice(state, {"selected_model": "kimi-k3.1-pro", "reasoning_effort": "medium"})
        sent = _sent_by_a_plain_start(bin_path, env, mock)
        sent = {k: sent.get(k) for k in ("model", "max_tokens", "thinking", "output_config")}
        assert sent == {"model": "kimi-k3.1-pro", "max_tokens": 524288, "thinking": {"type": "adaptive"},
                        "output_config": {"effort": "medium"}}, sent


def test_cli_login_asks_no_effort_where_efforts_is_omitted_and_a_plain_start_sends_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock(models=_MISSING_EFFORTS_MODELS) as mock:
        home, state, env = _case(mock)
        _cli_login_asks_nothing(bin_path, env, ["login", "--provider", "metask", "--no-browser"])
        assert not os.path.exists(os.path.join(state, "auth.json")), "the CLI stored a choice"
        _write_choice(state, {"selected_model": "kimi-k3.1-pro"})
        sent = _sent_by_a_plain_start(bin_path, env, mock)
        sent = {k: sent.get(k) for k in ("model", "max_tokens", "thinking", "output_config")}
        assert sent == {"model": "kimi-k3.1-pro", "max_tokens": 524288, "thinking": None,
                        "output_config": None}, sent
        _write_choice(state, {"selected_model": "kimi-k3.1-pro", "reasoning_effort": "none"})
        sent_off = _sent_by_a_plain_start(bin_path, env, mock)
        assert {k: sent_off.get(k) for k in ("model", "max_tokens", "thinking", "output_config")} == {
            "model": "kimi-k3.1-pro", "max_tokens": 524288, "thinking": {"type": "disabled"},
            "output_config": None}, sent_off


_SINGLE_CHOICE_MODELS = [
    {"id": "glm-5-air", "max_input_tokens": 128000, "max_tokens": 16000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "effort": _GATEWAY_EFFORT_BLOCK}},
    {"id": "single-level-model", "max_input_tokens": 128000, "max_tokens": 16000,
     "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                      "reasoning": {"supported": True, "translated": True, "efforts": ["high"],
                                    "disable": {"supported": False}}}},
]


def test_cli_login_asks_nothing_for_a_model_with_one_level(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock(models=_SINGLE_CHOICE_MODELS) as mock:
        home, state, env = _case(mock)
        _cli_login_asks_nothing(bin_path, env, ["login", "--provider", "metask", "--no-browser"])
        assert not os.path.exists(os.path.join(state, "auth.json")), "the CLI stored a choice"


def test_cli_login_asks_nothing_for_each_model_and_a_plain_start_omits_the_effort_it_has_none_for(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock(models=_NO_CHOICE_MODELS) as mock:
        home, state, env = _case(mock)
        for model_id, extra in [
            ("mimo-v2.6-flash", []),
            ("minimax-untranslated", ["--reauth"]),
            ("gemini-3.8-flash", ["--reauth"]),
            ("glm-5-air", ["--reauth"]),
        ]:
            _cli_login_asks_nothing(bin_path, env, ["login", "--provider", "metask", "--no-browser"] + extra)
            _write_choice(state, {"selected_model": model_id})
            request = _sent_by_a_plain_start(bin_path, env, mock)
            assert "thinking" not in request and "output_config" not in request and "reasoning_effort" not in request, request


def test_cli_api_key_login_with_no_effort_starts_next_session_and_sends_omit(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    models = [
        {"id": "mimo-v2.6-flash", "max_input_tokens": 256000, "max_tokens": 32000,
         "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                          "reasoning": {"supported": True, "translated": True, "efforts": [],
                                        "default_effort": "medium", "disable": {"supported": False}}}},
        {"id": "kimi-k3.1-pro", "max_input_tokens": 1048576, "max_tokens": 1048576,
         "capabilities": {"endpoints": {"messages": {"supported": True, "status": "supported"}},
                          "reasoning": {"supported": True, "translated": True,
                                        "disable": {"supported": True}}}},
    ]
    with MetaskMock(models=models) as mock:
        home, state, env = _case(mock, mock.key_route_env())
        work = case_tmpdir("cc-cli-key-login-work-")

        code, out = cli(os.path.abspath(bin_path), ["login", "--api-key", KEY_SECRET], _cli_env(env), [
            ("Select model:", "1\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Select reasoning effort:" not in text, text
        assert "Stored Metask API key. Model was selected. Token value was not printed." in text, text
        with open(os.path.join(state, "auth.json")) as f:
            stored = json.load(f)
        assert stored.get("selected_model") == "mimo-v2.6-flash" and "reasoning_effort" not in stored, stored

        proc = subprocess.run([os.path.abspath(bin_path), "-p", "hello"], stdin=subprocess.DEVNULL,
                              capture_output=True, env=_cli_env(env), cwd=work, timeout=60)
        said = (proc.stdout + proc.stderr).decode("utf-8", "replace")
        assert proc.returncode == 0, f"mimo-v2.6-flash -p exit {proc.returncode}:\n{said}"
        assert "METASK_MOCK_REPLY" in said, said
        request = mock.message_bodies[-1]
        assert "thinking" not in request and "output_config" not in request and "reasoning_effort" not in request, request

        code_c4, out_c4 = cli(os.path.abspath(bin_path), ["login", "--api-key", KEY_SECRET], _cli_env(env), [
            ("Select model:", "2\r"),
            ("Select reasoning effort:", "\r"),
        ])
        text_c4 = out_c4.decode("utf-8", "replace")
        assert code_c4 == 0, f"exit {code_c4}:\n{text_c4}"
        assert "1. default" in text_c4 and "2. off" in text_c4, text_c4
        assert "Stored Metask API key. Model was selected. Token value was not printed." in text_c4, text_c4
        with open(os.path.join(state, "auth.json")) as f:
            stored_c4 = json.load(f)
        assert stored_c4.get("selected_model") == "kimi-k3.1-pro" and "reasoning_effort" not in stored_c4, stored_c4

        proc_c4 = subprocess.run([os.path.abspath(bin_path), "-p", "hello"], stdin=subprocess.DEVNULL,
                                 capture_output=True, env=_cli_env(env), cwd=work, timeout=60)
        said_c4 = (proc_c4.stdout + proc_c4.stderr).decode("utf-8", "replace")
        assert proc_c4.returncode == 0, f"kimi-k3.1-pro -p exit {proc_c4.returncode}:\n{said_c4}"
        assert "METASK_MOCK_REPLY" in said_c4, said_c4
        request_c4 = mock.message_bodies[-1]
        assert "thinking" not in request_c4 and "output_config" not in request_c4 and "reasoning_effort" not in request_c4, request_c4



def _revocation_of(pair):
    return f"token={pair[1]}&token_type_hint=refresh_token&client_id=metacodes"


def _stored_refresh_token(state):
    with open(os.path.join(state, "oauth", "metask.json")) as f:
        return json.load(f)["refresh_token"]


def test_cli_signing_in_again_revokes_the_session_it_replaced_once_each_time(bin_path):
    if IS_WINDOWS:
        raise SkipTest(_NO_BROWSER_STUB)
    with MetaskMock(distinct_sessions=True) as mock:
        home, state, env = _case(mock)
        first, second, third = (session_tokens(n) for n in range(1, 4))
        code, first_out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [])
        text = first_out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Metask revoked the previous sign-in." not in text, text
        assert mock.revocations == [], mock.revocations
        assert _stored_refresh_token(state) == first[1]

        code, out = cli(os.path.abspath(bin_path), ["login", "--reauth"], _cli_env(env), [
            ("Select model:", "1\r"),
            ("Select reasoning effort:", "1\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert text.count("Metask revoked the previous sign-in.") == 1, text
        assert mock.revocations == [_revocation_of(first)], mock.revocations
        paths = [path for _, path, _ in mock.requests]
        grants = [i for i, path in enumerate(paths) if path.startswith("/api/oauth/token")]
        assert len(grants) == 2 and paths.index("/api/oauth/revoke") > grants[1], paths
        assert _stored_refresh_token(state) == second[1]

        code, device_out = cli(os.path.abspath(bin_path), ["login", "--provider", "metask", "--no-browser", "--reauth"], _cli_env(env), [
            ("Select model:", "1\r"),
            ("Select reasoning effort:", "1\r"),
        ])
        text = device_out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert text.count("Metask revoked the previous sign-in.") == 1, text
        assert mock.revocations == [_revocation_of(pair) for pair in (first, second)], mock.revocations
        assert _stored_refresh_token(state) == third[1]
        for secret in [token for pair in (first, second, third) for token in pair]:
            assert secret.encode() not in first_out + out + device_out, f"{secret} reached the terminal"


def _stored_files(state):
    stored = {}
    for name in ("oauth/metask.json", "auth.json", "config.json"):
        path = os.path.join(state, name)
        if os.path.exists(path):
            with open(path, "rb") as f:
                stored[name] = f.read()
    return stored


def test_cli_login_over_a_stored_sign_in_says_so_and_changes_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        mock.write_session(state)
        before = _stored_files(state)
        for args in (["login"], ["login", "--provider", "metask", "--no-browser"]):
            code, out = cli(os.path.abspath(bin_path), args, _cli_env(env), [])
            text = out.decode("utf-8", "replace")
            assert code == 0, f"{args}: exit {code}:\n{text}"
            assert "A Metask sign-in is already stored here;" in text, text
            assert "login --reauth` signs in again, also when the stored one no longer works" in text, text
        assert not os.path.exists(mock.browser_log)
        assert mock.requests == [], mock.requests
        assert _stored_files(state) == before


_SSH = {"SSH_CONNECTION": "192.0.2.10 50022 192.0.2.20 22", "SSH_TTY": "/dev/pts/7"}
_PASTE_LINE = "paste that page's address here and press Enter."
_CLI_SSH_LINE = "This looks like an SSH session: signing in with a code you confirm on any device. (--no-browser keeps the browser sign-in.)"


def _forward_line(text):
    found = re.search(r"Starting local login server on http://localhost:(\d+)\.", text)
    assert found, text[-2000:]
    port = found.group(1)
    return f"Over SSH? Forward the port first: ssh -L {port}:127.0.0.1:{port} <you>@<this machine>"


def _recorder(home):
    log = os.path.join(home, "browser-recorded.txt")
    stub = os.path.join(home, "browser-recorder")
    with open(stub, "w") as f:
        f.write(f"#!/bin/sh\nprintf '%s\\n' \"$1\" >> '{log}'\n")
    os.chmod(stub, 0o755)
    return stub, log


def _final_address(authorize_url, state=None):
    import urllib.parse
    query = urllib.parse.parse_qs(urllib.parse.urlparse(authorize_url).query)
    back = {"code": "tty-code-0001", "state": state or query["state"][0]}
    return query["redirect_uri"][0] + "?" + urllib.parse.urlencode(back)


def _recorded(log, timeout=15.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(log):
            with open(log) as f:
                lines = [line.strip() for line in f if line.strip()]
            if lines:
                return lines[-1]
        time.sleep(0.05)
    raise AssertionError("the browser was never handed the sign-in address")


def test_cli_login_takes_the_address_a_browser_on_another_computer_and_asks_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        stub, log = _recorder(home)
        env["BROWSER"] = stub
        code, out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [
            (_PASTE_LINE, lambda _: _final_address(_recorded(log), state="from-another-sign-in") + "\r"),
            ("That address is from another sign-in.", lambda _: _final_address(_recorded(log)) + "\r"),
        ])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Select model" not in text, text
        assert f"Signed in to Metask in the browser as {ACCOUNT_NAME}. Secrets were not printed." in text, text
        assert "No model is chosen yet: open metacodes once in a terminal to choose a default model." in text, text
        tokens = [path for _, path, _ in mock.requests if path.startswith("/api/oauth/token")]
        assert len(tokens) == 1, mock.requests
        assert not os.path.exists(os.path.join(state, "auth.json")), "the CLI stored a choice"


def test_cli_login_over_ssh_signs_in_with_the_device_code_and_asks_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock, _SSH)
        code, out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert _CLI_SSH_LINE in text, text
        assert f"METASK_USER_CODE={USER_CODE}" in text, text
        assert "Select model" not in text, text
        assert "Stored Metask OAuth session. No secret was printed." in text, text
        assert "No model is chosen yet: open metacodes once in a terminal to choose a default model." in text, text
        assert "Starting local login server" not in text, text
        _expect_device_request(mock)
        assert not os.path.exists(mock.browser_log), "no browser may be opened over SSH"
        assert not os.path.exists(os.path.join(state, "auth.json")), "the CLI stored a choice"


def test_cli_login_no_browser_over_ssh_names_the_forward_and_stops_waiting_after_the_bound(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock, dict(_SSH, METACODES_LOGIN_CALLBACK_TIMEOUT_MS="3000"))
        started = time.monotonic()
        code, out = cli(os.path.abspath(bin_path), ["login", "--no-browser"], _cli_env(env), [])
        elapsed = time.monotonic() - started
        text = out.decode("utf-8", "replace")
        assert code == 1, f"exit {code}:\n{text}"
        assert _forward_line(text) in text, text
        assert _CLI_SSH_LINE not in text, text
        assert "No answer from the browser in 3 seconds; nothing was stored." in text, text
        assert elapsed < 15, f"took {elapsed:.1f}s"
        assert mock.device_requests == [], mock.device_requests


def test_cli_login_stops_waiting_for_the_browser_after_the_bound_and_stores_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock, {"BROWSER": "true", "METACODES_LOGIN_CALLBACK_TIMEOUT_MS": "2000"})
        started = time.monotonic()
        code, out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [])
        elapsed = time.monotonic() - started
        text = out.decode("utf-8", "replace")
        assert code == 1, f"exit {code}:\n{text}"
        assert ("No answer from the browser in 2 seconds; nothing was stored. "
                "Signing in on another computer? Run `metacodes login --provider metask`.") in text, text
        assert "Over SSH?" not in text, text
        assert 1.5 < elapsed < 15, f"took {elapsed:.1f}s"
        assert not os.path.exists(os.path.join(state, "auth.json"))
        assert not os.path.exists(os.path.join(state, "oauth", "metask.json"))
        assert not any(path.startswith("/api/oauth/token") for _, path, _ in mock.requests), mock.requests


def _refuse(authorize_url):
    import urllib.parse
    query = urllib.parse.parse_qs(urllib.parse.urlparse(authorize_url).query)
    callback = urllib.parse.urlsplit(query["redirect_uri"][0])
    state = urllib.parse.quote(query["state"][0], safe="")
    conn = http.client.HTTPConnection("127.0.0.1", callback.port, timeout=5)
    try:
        conn.request("GET", f"{callback.path}?error=access_denied&error_description=The%20user%20said%20no&state={state}")
        conn.getresponse().read()
    finally:
        conn.close()
    return ""


def test_cli_login_ends_when_the_authorization_page_refuses_and_stores_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    with MetaskMock() as mock:
        home, state, env = _case(mock, {"METACODES_LOGIN_CALLBACK_TIMEOUT_MS": "8000"})
        stub, log = _recorder(home)
        env["BROWSER"] = stub
        started = time.monotonic()
        code, out = cli(os.path.abspath(bin_path), ["login"], _cli_env(env), [
            (_PASTE_LINE, lambda _: _refuse(_recorded(log))),
        ])
        elapsed = time.monotonic() - started
        text = out.decode("utf-8", "replace")
        assert code == 1, f"exit {code}:\n{text}"
        assert "The sign-in was refused: access_denied (The user said no)." in text, text
        assert "No answer from the browser" not in text, text
        assert elapsed < 6, f"took {elapsed:.1f}s"
        assert not os.path.exists(os.path.join(state, "auth.json"))
        assert not os.path.exists(os.path.join(state, "oauth", "metask.json"))
        assert not any(path.startswith("/api/oauth/token") for _, path, _ in mock.requests), mock.requests


def test_cli_reauth_drops_the_old_key_keeps_the_other_fields_and_asks_nothing(bin_path):
    if IS_WINDOWS:
        raise SkipTest("file-size failure injection uses POSIX resource limits")
    model = dict(DEFAULT_MODELS[0], id="m" * 3000)
    with MetaskMock(models=[model], distinct_sessions=True) as mock:
        home, state, env = _case(mock)
        mock.sessions.append(session_tokens(1))
        mock.write_session(state)
        auth_path = os.path.join(state, "auth.json")
        before_auth = b'{ "api_key": "old-key", "unknown": true }\n'
        with open(auth_path, "wb") as f:
            f.write(before_auth)
        os.chmod(auth_path, 0o600)
        text = _cli_login_asks_nothing(bin_path, env, ["login", "--provider", "metask", "--no-browser", "--reauth"])
        assert "Stored Metask OAuth session. No secret was printed." in text, text
        with open(auth_path) as f:
            after = json.load(f)
        assert "api_key" not in after, after
        assert after.get("unknown") is True, after
