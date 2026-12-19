import json
import os
import shutil

from metask_mock import ACCESS_TOKEN, DEFAULT_MODELS, MODEL, MetaskMock
from pty_cli import IS_WINDOWS, SkipTest, case_tmpdir, cli, tui
from test_login_logout import _case, _cli_env

TUI_BIN_ENV = "METACODES_TEST_TUI_BIN"
BUNDLE_BIN_ENV = "METACODES_TEST_BUNDLE_BIN"
BUNDLE_TOOLS = ("rg", "metacodes-fs-helper")
PERMISSION = ["--permission", "bypassPermissions"]


def _install_with_tui(bin_path):
    built = os.environ.get(TUI_BIN_ENV)
    if not built:
        raise AssertionError(f"{TUI_BIN_ENV} names the metacodes-tui built with --features kernel from this tree "
                             "(scripts/ci_cli_pty.sh builds it)")
    if not os.path.isfile(built):
        raise AssertionError(f"{TUI_BIN_ENV}={built} is not a file")
    tools = os.environ.get(BUNDLE_BIN_ENV)
    if not tools:
        raise AssertionError(f"{BUNDLE_BIN_ENV} names the bin directory of the AgentCore bundle metacodes-tui was built "
                             "on, whose rg and metacodes-fs-helper an install keeps beside it (scripts/ci_cli_pty.sh sets it)")
    install = case_tmpdir("cc-cli-tui-bin-")
    launcher = os.path.join(install, "metacodes")
    shutil.copy2(os.path.abspath(bin_path), launcher)
    shutil.copy2(built, os.path.join(install, "metacodes-tui"))
    for tool in BUNDLE_TOOLS:
        source = os.path.join(tools, tool)
        if not os.path.isfile(source):
            raise AssertionError(f"{BUNDLE_BIN_ENV}={tools} has no {tool}")
        shutil.copy2(source, os.path.join(install, tool))
    return launcher


def test_the_first_start_after_a_cli_sign_in_asks_for_a_model_once_and_again_after_logout(bin_path):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    launcher = _install_with_tui(bin_path)
    with MetaskMock() as mock:
        home, state, env = _case(mock)
        work = case_tmpdir("cc-cli-first-choice-work-")
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "metask", "--no-browser"], _cli_env(env), [])
        text = out.decode("utf-8", "replace")
        assert code == 0, f"exit {code}:\n{text}"
        assert "Select model" not in text, text
        assert not os.path.exists(os.path.join(state, "auth.json")), "login stored a model choice"

        raw = tui(launcher, PERMISSION, env, [
            "wait:Search::30",
            "key:enter",
            "key:enter",
            "sleep:3",
        ], cwd=work)
        assert b"Search:" in raw, raw[-2000:]
        with open(os.path.join(state, "auth.json")) as f:
            assert json.load(f)["selected_model"] == MODEL, "the chosen model was not stored"

        again = tui(launcher, PERMISSION, env, ["ready"], cwd=work)
        assert b"Search:" not in again, again[-2000:]

        code, out = cli(os.path.abspath(bin_path), ["logout"], _cli_env(env), [])
        assert code == 0, out.decode("utf-8", "replace")
        assert not os.path.exists(os.path.join(state, "auth.json"))
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "metask", "--no-browser"], _cli_env(env), [])
        assert code == 0, out.decode("utf-8", "replace")

        asked = tui(launcher, PERMISSION, env, [
            "wait:Search::30",
            "key:esc",
            "ready",
        ], cwd=work)
        assert b"Search:" in asked, asked[-2000:]
        assert not os.path.exists(os.path.join(state, "auth.json")), "Esc stored a model choice"


CHAT_ONLY_MODEL = "GLM-5.3-Flash-Nice"
CHAT_ONLY_ENTRY = json.loads('{"id": "GLM-5.3-Flash-Nice", "object": "model", "created": 1756771200, "owned_by": "metask", "display_name": "GLM-5.3-Flash-Nice", "type": "model", "capabilities": {"audio_input": {"supported": false}, "audio_output": {"supported": false}, "endpoints": {"videos": {"supported": false}, "messages": {"supported": false}, "responses": {"supported": false}, "embeddings": {"supported": false}, "audio_speech": {"supported": false}, "chat_completions": {"supported": true}, "images_generations": {"supported": false}}, "image_input": {"supported": true}, "image_output": {"supported": false}, "input": {"pdf": {"supported": true}, "file": {"supported": true}, "text": {"supported": true}, "audio": {"supported": false}, "image": {"supported": true}, "video": {"supported": false}}, "limits": {"context_window": 204798, "max_output_tokens": 2048}, "output": {"text": {"supported": true}, "audio": {"supported": false}, "image": {"supported": false}, "video": {"supported": false}}, "pdf_input": {"supported": true}, "structured_outputs": {"supported": true}, "thinking": {"supported": false}, "video_input": {"supported": false}, "video_output": {"supported": false}}, "max_input_tokens": 204798, "max_tokens": 2048, "studio_enabled": true, "generation_limits": {"chatAdmission": {"maxInFlight": 16, "maxLongInFlight": 14, "maxRequestBytes": 16777216, "shortOutputTokens": 2048, "shortRequestBytes": 32768, "totalTimeoutSeconds": 1800}, "contextTokens": 204798, "maxOutputTokens": 2048}}')

BOTH_WIRES_MODEL = "glm-5.3-flash"
BOTH_WIRES_ENTRY = {"id": BOTH_WIRES_MODEL, "max_input_tokens": 200000, "max_tokens": 32000,
                    "capabilities": {"endpoints": {"messages": {"supported": True},
                                                   "chat_completions": {"supported": True}}}}


def _choose_at_first_start_then_restart(bin_path, model, search, moves=()):
    if IS_WINDOWS:
        raise SkipTest("the CLI's choices are answered over a POSIX pty here")
    launcher = _install_with_tui(bin_path)
    with MetaskMock(models=[CHAT_ONLY_ENTRY, BOTH_WIRES_ENTRY, DEFAULT_MODELS[1]]) as mock:
        home, state, env = _case(mock)
        work = case_tmpdir("cc-cli-chat-only-work-")
        code, out = cli(os.path.abspath(bin_path), ["login", "--provider", "metask", "--no-browser"], _cli_env(env), [])
        assert code == 0, out.decode("utf-8", "replace")

        chose = tui(launcher, PERMISSION, env, [
            "wait:Search::30",
            f"type:{search}",
            "sleep:1",
            *moves,
            "key:enter",
            "sleep:3",
        ], cwd=work)
        chose_text = chose.decode("utf-8", "replace")
        print(f"first start, {model}: exit screen tail:", chose_text[-600:])
        assert "Model not chosen" not in chose_text, chose_text[-2000:]
        with open(os.path.join(state, "auth.json")) as f:
            assert json.load(f)["selected_model"] == model, "the chosen model was not stored"
        assert mock.messages == [] and mock.chats == [], (mock.messages, mock.chats)

        cold = tui(launcher, PERMISSION, env, [
            "ready",
            "type:hi",
            "key:enter",
            f"wait:{mock.reply}:30",
            "sleep:1",
        ], cwd=work)
        print(f"mock requests, {model}:", [(method, path) for method, path, _ in mock.requests])
        return mock, cold


def test_a_chat_only_model_chosen_in_the_sign_in_chooser_goes_to_chat_completions_after_a_restart(bin_path):
    mock, cold = _choose_at_first_start_then_restart(bin_path, CHAT_ONLY_MODEL, "Flash-Nice")
    assert mock.messages == [], (mock.messages, cold.decode("utf-8", "replace")[-2000:])
    assert mock.chats == [(f"Bearer {ACCESS_TOKEN}", CHAT_ONLY_MODEL)], (mock.chats, cold.decode("utf-8", "replace")[-2000:])
    assert mock.reply.encode() in cold, cold[-2000:]


def test_a_model_served_on_both_wires_chosen_in_the_sign_in_chooser_stays_on_messages_after_a_restart(bin_path):
    mock, cold = _choose_at_first_start_then_restart(bin_path, BOTH_WIRES_MODEL, "glm-5.3-flash", ("key:down",))
    assert mock.chats == [], (mock.chats, cold.decode("utf-8", "replace")[-2000:])
    assert mock.messages == [(f"Bearer {ACCESS_TOKEN}", BOTH_WIRES_MODEL)], (mock.messages, cold.decode("utf-8", "replace")[-2000:])
    assert mock.reply.encode() in cold, cold[-2000:]
