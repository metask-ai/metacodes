from tty_driver import IDLE, run, submit
from asserts import TTYAssert
from slow_mock_server import SlowMockServer, text_turn


def _menu(raw):
    a = TTYAssert(raw)
    bottom = a.box_bottom_row()
    footer = a.footer_row()
    if bottom is None or footer is None:
        a._fail("the input box or its footer is missing")
    rows = [a.final.line_text(r) for r in range(bottom + 1, footer)]
    return a, "\n".join(row for row in rows if row.strip())


def test_hidden_commands_are_listed_only_once_typed_in_full(bin_path):
    pairs = (("/too", "/tools"), ("/provi", "/providers"), ("/alia", "/alias"), ("/conf", "/config"), ("/loo", "/loop"))
    for partial, full in pairs:
        a, menu = _menu(run(bin_path, ["sleep:0.8", f"type:{partial}"], per_key_drain=0.05))
        if full in menu:
            a._fail(f"`{partial}` lists the hidden {full}:\n{menu}")
        a, menu = _menu(run(bin_path, ["sleep:0.8", f"type:{full}"], per_key_drain=0.05))
        if full not in menu:
            a._fail(f"`{full}` typed in full is not listed:\n{menu}")


def test_a_hidden_command_is_never_the_suggestion(bin_path):
    raw = run(bin_path, submit("/toolz", "Unknown command"))
    a = TTYAssert(raw)
    row = a.final.find_row("Unknown command: /toolz")
    if row is None:
        a._fail("the unknown-command report is missing")
    if "Did you mean" in a.final.line_text(row):
        a._fail(f"a hidden command was suggested: {a.final.line_text(row)!r}")


def test_teamwork_is_listed_only_with_its_preview(bin_path):
    for extra_args, listed in (([], False), (["--preview=teamwork"], True), (["--preview=execute_code"], False)):
        raw = run(bin_path, ["sleep:0.8", "type:/team"], per_key_drain=0.05, extra_args=extra_args)
        a, menu = _menu(raw)
        if ("/teamwork" in menu) != listed:
            a._fail(f"with {extra_args or 'no preview'} the menu should {'' if listed else 'not '}list /teamwork:\n{menu}")


STATUS_LINES = ("Status", "Permissions:", "Skills:", "MCP servers:", "Config file:")


def _screen(raw):
    a = TTYAssert(raw, rows=40, cols=180)
    return a, "\n".join(a.final.line_text(r) for r in range(a.final.rows))


def test_status_shows_permissions_skills_mcp_and_the_config_file(bin_path):
    a, screen = _screen(run(bin_path, submit("/status", "Config file:"), term_size=(40, 180)))
    for line in STATUS_LINES:
        if line not in screen:
            a._fail(f"/status has no {line!r}:\n{screen}")


def test_config_prints_the_status_and_config_path_still_works(bin_path):
    a, screen = _screen(run(bin_path, submit("/config", "Config file:"), term_size=(40, 180)))
    for line in STATUS_LINES:
        if line not in screen:
            a._fail(f"/config does not print the status ({line!r} missing):\n{screen}")
    if "Theme:" in screen or "Verbose output:" in screen:
        a._fail(f"/config still prints its own summary:\n{screen}")
    a, screen = _screen(run(bin_path, submit("/config path", "config.json"), term_size=(40, 180)))
    row = a.final.find_row("config.json")
    if row is None or "Config file:" in a.final.line_text(row):
        a._fail(f"/config path does not print the path alone:\n{screen}")
    if "Permissions:" in screen:
        a._fail(f"/config path printed the status:\n{screen}")


def test_doctor_no_longer_repeats_the_status(bin_path):
    a, screen = _screen(run(bin_path, submit("/doctor", "metacodes doctor"), term_size=(40, 180)))
    for line in ("Transcript:", "Background jobs:", "Permission rules:", "Config problems:", "Keyboard:", "Working dir:"):
        if line not in screen:
            a._fail(f"/doctor has no {line!r}:\n{screen}")
    for line in ("Permission mode:", "Credential:", "Skills:"):
        if line in screen:
            a._fail(f"/doctor still repeats /status ({line!r}):\n{screen}")


def test_goal_run_continues_toward_the_goal_and_goal_stop_ends_it(bin_path):
    with SlowMockServer([text_turn("done")]) as srv:
        raw = run(bin_path, submit("/goal run 2", "Set a goal first")
                  + submit("/goal set continue tty work", "Goal set.")
                  + submit("/goal run 2", "limit reached", 30) + [IDLE]
                  + submit("/goal stop", "Loop continuation stopped."), base_url=srv.url)
        sent = len(srv.requests)
    a = TTYAssert(raw)
    a.assert_prose_contains("Set a goal first")
    a.assert_prose_contains("Loop continuation: on (2 remaining)")
    a.assert_prose_contains("[loop continuation stopped: limit reached]")
    a.assert_prose_contains("Loop continuation stopped.")
    if sent == 0:
        a._fail("/goal run sent no continuation turn")


def test_history_and_overrides_are_unknown_commands(bin_path):
    for command in ("/history", "/overrides"):
        a = TTYAssert(run(bin_path, submit(command, "Unknown command")))
        if a.final.find_row(f"Unknown command: {command}") is None:
            a._fail(f"{command} should be reported as an unknown command")


def test_agents_ends_with_a_line_for_people(bin_path):
    a, screen = _screen(run(bin_path, submit("/agents", "through its `Task` tool"), term_size=(40, 180)))
    if "The model calls these agents through its `Task` tool." not in screen:
        a._fail(f"/agents does not end by saying the model calls them through Task:\n{screen}")
    if "subagent_type=" in screen:
        a._fail(f"/agents still prints the call written for the model:\n{screen}")


def test_compact_below_its_threshold_says_how_full_the_context_is(bin_path):
    raw = run(bin_path, submit("/compact-stress-test", "[compact-stress-test] injected")
              + submit("/compact", "keeps a summary"), env={"METACODES_TEST_HOOKS": "1"}, term_size=(40, 180))
    a, screen = _screen(raw)
    if "Nothing to compact: 12 messages use about 36.0K of" not in screen:
        a._fail(f"/compact does not say how full the context is:\n{screen}")
    if "and /compact acts past" not in screen:
        a._fail(f"/compact does not say where it starts to act:\n{screen}")
