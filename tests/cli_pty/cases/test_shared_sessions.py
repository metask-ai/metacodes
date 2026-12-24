import glob
import json
import os
import time

from pty_cli import IS_WINDOWS, TUI_KEYS, TUI_MARKS_ENV, TUI_QUIET_S, WAIT_S, SkipTest, _Tui, case_tmpdir, isolated_env
from slow_mock_server import SlowMockServer, simple_text
from test_first_model_choice import PERMISSION, _install_with_tui

SIZE = (30, 110)
CARD_SETTLE_S = 0.8
OTHER_WINDOW = "In use in another MetaCodes window"
CONTINUED_THERE = "Continued in another MetaCodes window"
CONTINUED_HERE = "Continued here. The other window is now read-only."


class Window:
    def __init__(self, launcher, base_url, env, cwd):
        args = PERMISSION + ["--provider", "anthropic", "--base-url", base_url, "--model", "mock-model", "--api-key", "test-key"]
        self.tui = _Tui([launcher] + args, isolated_env(base_url, dict(env, **{TUI_MARKS_ENV: "1"})), cwd, SIZE)
        self.tui.settle(TUI_QUIET_S, TUI_QUIET_S)
        self.tui.wait_ready(WAIT_S)

    def sees(self, text, others=()):
        end = time.monotonic() + WAIT_S
        while not self.tui.screen_has(text):
            assert self.tui.open and time.monotonic() < end, f"{text!r} not shown:\n{self.tui.shown()}"
            self.tui.pump(0.05)
            for other in others:
                other.tui.pump(0.01)

    def types(self, text):
        self.tui.write(text.encode())

    def enters(self, text):
        self.types(text)
        self.tui.write(TUI_KEYS["enter"])

    def presses(self, key):
        self.tui.settle(CARD_SETTLE_S, CARD_SETTLE_S)
        self.tui.write(key)

    def last_lines(self):
        return [line.rstrip() for line in self.tui.shown().split("\n") if line.strip()][-8:]


def _asked(request):
    texts = []
    for message in json.loads(request)["messages"]:
        content = message["content"]
        blocks = [{"text": content}] if isinstance(content, str) else content
        texts += [block["text"] for block in blocks if "text" in block]
    return "\n".join(texts)


def test_a_session_goes_to_a_second_terminal_and_back_with_every_turn_and_the_draft(bin_path):
    if IS_WINDOWS:
        raise SkipTest("two windows are driven over POSIX ptys here")
    launcher = _install_with_tui(bin_path)
    home = case_tmpdir("cc-cli-share-home-")
    state = os.path.join(home, ".metacodes")
    work = case_tmpdir("cc-cli-share-work-")
    env = {"HOME": home, "METACODES_HOME": state, "METACODES_SESSIONS_DIR": None, "METASK_HOME": None}
    windows = []
    with SlowMockServer([simple_text("first answer"), simple_text("second answer"), simple_text("third answer")]) as server:
        try:
            first = Window(launcher, server.url, env, work)
            windows.append(first)
            first.enters("first question")
            first.sees("first answer")
            first.tui.wait_ready(WAIT_S)
            first.types("third question")

            second = Window(launcher, server.url, env, work)
            windows.append(second)
            second.enters("/resume")
            second.sees("open in another MetaCodes window", [first])
            second.presses(TUI_KEYS["enter"])
            second.sees(OTHER_WINDOW, [first])
            second.presses(b"c")
            second.sees(CONTINUED_HERE, [first])
            first.sees(CONTINUED_THERE, [second])
            first.sees('Draft kept: "third question"', [second])
            assert any("continue here" in line for line in first.last_lines()), first.last_lines()
            assert not any("continue here" in line for line in second.last_lines()), second.last_lines()

            second.enters("second question")
            second.sees("second answer", [first])
            first.sees("second answer", [second])
            first.presses(b"c")
            first.sees(CONTINUED_HERE, [second])
            second.sees(CONTINUED_THERE, [first])
            assert any("third question" in line for line in first.last_lines()), first.last_lines()
            assert any("continue here" in line for line in second.last_lines()), second.last_lines()
            first.presses(TUI_KEYS["enter"])
            first.sees("third answer", [second])
            second.sees("third answer", [first])

            asked = _asked(server.requests[-1])
            for text in ("first question", "first answer", "second question", "second answer", "third question"):
                assert text in asked, asked
        finally:
            left = [window.tui.hang_up() for window in windows]
    assert left == [True, True], "a window still ran after its terminal closed"
    saved = glob.glob(os.path.join(state, "projects", "*", "*", "transcript.jsonl"))
    assert len(saved) == 1, f"one conversation, {len(saved)} saved: {saved}"
