"""T08/T10/T11:shift+tab 切模式 / 提交本地命令 / 退出清理。"""
from tty_driver import run, submit, READY, wait_for
from asserts import AssertError, TTYAssert

# /help opens Claude Code's Help pane (tabs General / Commands / Custom
# commands); Esc closes it and leaves `⎿  Help dialog dismissed` under the echo.
HELP_PANE = "Esc to close"


def test_T08_shift_tab_cycle(bin_path):
    # 起始 bypassPermissions(--permission bypassPermissions)。shift+tab 循环按
    # App.nextPermMode:default/prompt→acceptEdits→default;非循环模式(bypass)→default。
    # 按一次:bypass→default;再按:default→acceptEdits。
    # 对齐 cc(2026-06-05 改):mode 区分在 footer mode part(`⏵⏵ accept edits on` + 着色),
    # 边框色恒为 accent 不随 mode 变(cc getBorderColor 恒 promptBorder,仅 bash 例外)。
    raw = run(bin_path, ["sleep:0.8", "key:shift_tab", "sleep:0.2",
                         "key:shift_tab", "sleep:0.3"])
    a = TTYAssert(raw)
    a.assert_footer_mode("accept edits")    # footer 显示 cc 风格 title "accept edits on"
    a.assert_border_class("accent")          # 边框不随 mode 变(对齐 cc,撤销旧 plan→warn)


def test_T08b_shift_tab_cycle_returns_to_default_after_bypass(bin_path):
    raw = run(bin_path, ["sleep:0.8", "key:shift_tab", "sleep:0.2",
                         "key:shift_tab", "sleep:0.2", "key:shift_tab", "sleep:0.2",
                         "key:shift_tab", "sleep:0.3"])
    a = TTYAssert(raw)
    fr = a.footer_row()
    if fr is None:
        a._fail("无 footer 行")
    if "? for shortcuts" not in a.final.line_text(fr):
        a._fail(f"四下 Shift+Tab 后应回到 default,实际 '{a.final.line_text(fr)}'")


SHIFT_TABS = ("shift_tab", "shift_tab_csi_u", "shift_tab_modify_other_keys")


def test_T08c_each_shift_tab_encoding_cycles_once_at_the_prompt(bin_path):
    for key in SHIFT_TABS:
        raw = run(bin_path, [READY, "type:ab", f"key:{key}", "sleep:0.3"], permission="default")
        a = TTYAssert(raw)
        if a.final.find_last_row("accept edits on") is None:
            a._fail(f"{key}: the mode did not move from default to accept edits")
        try:
            a.assert_input_echo("ab")
        except AssertError as e:
            raise AssertError(f"{key}: {e}") from e


def test_permissions_matches_the_mode_selected_with_shift_tab(bin_path):
    raw = run(bin_path, [READY, "key:shift_tab", wait_for("accept edits on", 10),
                         "type:/permissions", "key:enter", wait_for("Permission mode:", 10)],
              permission="default")
    a = TTYAssert(raw)
    a.assert_footer_mode("accept edits")
    a.assert_prose_contains("Permission mode: acceptEdits")


def test_permissions_matches_bypass_reached_with_shift_tab(bin_path):
    raw = run(bin_path, [READY, "key:shift_tab", wait_for("accept edits on", 10),
                         "key:shift_tab", wait_for("bypass permissions on", 10),
                         "type:/permissions", "key:enter", wait_for("Permission mode:", 10)],
              permission="default")
    a = TTYAssert(raw)
    a.assert_footer_mode("bypass permissions")
    a.assert_prose_contains("Permission mode: bypassPermissions")


def test_T08e_mode_set_on_the_session_carries_into_a_cleared_session(bin_path):
    raw = run(bin_path, ["sleep:0.8", "key:shift_tab", "sleep:0.2", "key:shift_tab", "sleep:0.3",
                         "type:/clear", "key:enter", "sleep:1.0",
                         "type:/config", "key:enter", wait_for("Permissions:", 10)])
    a = TTYAssert(raw)
    a.assert_footer_mode("accept edits")
    a.assert_prose_contains("Permissions: acceptEdits")


def test_T10_submit_local_command(bin_path):
    # 提交 /help(本地命令,不打模型):帮助面板出现 → Esc 关闭 → 结果进 scrollback → 新框回底部
    raw = run(bin_path, [READY, "type:/help", "key:enter", wait_for(HELP_PANE, 10),
                         "key:esc", wait_for("Help dialog dismissed", 10)])
    a = TTYAssert(raw)
    a.assert_box_present()                 # 新输入框重新出现
    a.assert_box_at_bottom()
    shown = a.screens_with("! for shell mode")
    if not shown:
        a._fail("/help should show the shortcuts on its General tab")
    if a.final.find_row("! for shell mode") is not None:
        a._fail("the Help pane should be erased after Esc")


def test_T11_exit_clean(bin_path):
    raw = run(bin_path, submit("/exit", "Goodbye"))
    a = TTYAssert(raw)
    a.assert_clean_exit()
    a.assert_prose_contains("Goodbye")


def test_T13_commit_echoes_user_input(bin_path):
    # 提交后用户输入应回显到 scrollback(❯ 行),结果挂在 ⎿ 下(对齐 cc)。
    raw = run(bin_path, [READY, "type:/help", "key:enter", wait_for(HELP_PANE, 10),
                         "key:esc", wait_for("Help dialog dismissed", 10)])
    a = TTYAssert(raw)
    echo = a.final.find_row("❯ /help")
    if echo is None:
        a._fail("the /help echo is missing from the scrollback")
    a.assert_line_contains(echo + 1, "⎿  Help dialog dismissed")


def test_a_disallowed_tool_is_refused_even_in_bypass_mode(bin_path):
    import json
    import os
    from tty_driver import case_tmpdir
    from slow_mock_server import SlowMockServer, text_then_tool, text_turn
    work = case_tmpdir("cc-tty-deny-")
    marker = os.path.join(work, "ran.txt")
    command = json.dumps({"command": f"touch {marker}"})
    with SlowMockServer([text_then_tool("running it", "Bash", command), text_turn("DENY-DONE")]) as srv:
        raw = run(bin_path, [READY, "type:go", "key:enter", wait_for("DENY-DONE", 15)],
                  base_url=srv.url, cwd=work, extra_args=["--disallowedTools", "Bash"])
        requests = [r.decode("utf-8", "replace") for r in srv.requests]
    a = TTYAssert(raw)
    if os.path.exists(marker):
        a._fail("a Bash call denied by --disallowedTools ran in bypass mode")
    if len(requests) < 2 or "tool_result" not in requests[-1]:
        a._fail("the model should get a tool result for the refused call")


def test_a_mode_chosen_during_compact_is_in_force_once_it_ends(bin_path):
    import os
    from tty_driver import case_tmpdir
    from slow_mock_server import SlowMockServer, slow_text_then_end
    home = case_tmpdir("cc-tty-compact-mode-")
    os.makedirs(os.path.join(home, ".metacodes"))
    with open(os.path.join(home, ".metacodes", "models.toml"), "w") as f:
        f.write('[models]\n"claude-sonnet-4-20250514" = 60000\n')
    with SlowMockServer([slow_text_then_end(n_chunks=10, delay=0.3)]) as srv:
        raw = run(bin_path, submit("/compact-stress-test", "[compact-stress-test] injected") + [
            "type:/compact", "key:enter", wait_for("Compacting", 10),
            "key:shift_tab", wait_for("once this turn ends", 5),
            wait_for("Compacted the conversation", 15), "sleep:0.5"],
            base_url=srv.url, env={"METACODES_TEST_HOOKS": "1", "HOME": home})
    a = TTYAssert(raw)
    a.assert_prose_contains("Compacted the conversation")
    if not a.screens_with("bypass permissions → default once this turn ends"):
        a._fail("during /compact the footer should show the mode in force and the one waiting")
    if a.final.find_row("once this turn ends") is not None or a.final.find_row("bypass permissions on") is not None:
        a._fail("the mode chosen during /compact is not in force after it ended")


def test_a_mode_chosen_before_ctrl_b_governs_the_backgrounded_turn(bin_path):
    import json
    import os
    import time
    from tty_driver import case_tmpdir
    from slow_mock_server import SlowMockServer, slow_text_then_tooluse, text_then_tool, text_turn
    work = case_tmpdir("cc-tty-bg-mode-")
    readable = os.path.join(work, "read.txt")
    with open(readable, "w") as f:
        f.write("hi\n")
    marker = os.path.join(work, "ran.txt")
    turns = [
        slow_text_then_tooluse(n_chunks=12, delay=0.4, tool_input=json.dumps({"file_path": readable})),
        text_then_tool("in the background", "Bash", json.dumps({"command": f"touch {marker}"})),
        text_turn("BACKGROUND-DONE"),
    ]

    def events():
        yield from [READY, "type:do it", "key:enter", wait_for("esc to interrupt"),
                    "key:shift_tab", "sleep:0.5", "raw:\\x02",
                    wait_for("Running in the background", 30)]
        deadline = time.monotonic() + 10
        while len(srv.requests) < 3 and time.monotonic() < deadline:
            yield "strictsleep:0.1"

    with SlowMockServer(turns) as srv:
        run(bin_path, events(), base_url=srv.url, cwd=work, startup_drain=0.8, per_key_drain=0.15)
        requests = len(srv.requests)
    assert requests >= 3, f"the backgrounded turn should reach its Bash call ({requests} requests)"
    assert not os.path.exists(marker), "the backgrounded turn ran Bash in the mode the user left"
    blocks = json.loads(srv.requests[2])["messages"][-1]["content"]
    result = next((block for block in blocks if block["type"] == "tool_result"), None)
    assert result and result.get("is_error"), "the model should receive a refusal for the background Bash call"
    assert json.loads(result["content"])["error"]["code"] == "permission_denied"


def test_a_mode_chosen_during_a_turn_governs_its_next_tool_call(bin_path):
    import json
    import os
    from tty_driver import case_tmpdir
    from slow_mock_server import SlowMockServer, slow_text_then_tooluse, text_turn
    work = case_tmpdir("cc-tty-run-mode-")
    marker = os.path.join(work, "ran.txt")
    turns = [
        slow_text_then_tooluse(n_chunks=8, delay=0.4, tool="Bash", tool_input=json.dumps({"command": f"touch {marker}"})),
        text_turn("RUN-MODE-DONE"),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(bin_path, [READY, "type:do it", "key:enter", wait_for("esc to interrupt"),
                             "key:shift_tab", "sleep:0.3", wait_for("Permission required", 20), "sleep:0.5"],
                  base_url=srv.url, cwd=work, startup_drain=0.8, per_key_drain=0.15)
    a = TTYAssert(raw)
    if a.screens_with("once this turn ends"):
        a._fail("a mode chosen during a turn should be in force at once, not wait for the turn to end")
    if os.path.exists(marker):
        a._fail("the Bash call after the switch to default ran without asking")
