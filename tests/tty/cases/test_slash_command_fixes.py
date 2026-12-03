import json
import os

from tty_driver import READY, case_tmpdir, run, submit, wait_for
from asserts import TTYAssert
from slow_mock_server import SlowMockServer, simple_text, text_then_tool


def _btw_and_recap(bin_path, permission):
    cwd = case_tmpdir("cc-tty-btw-")
    marker = os.path.join(cwd, "BTW_MARKER")
    call = json.dumps({"command": "touch '%s'" % marker, "description": "side effect"})
    turns = [simple_text("FIRST_REPLY"), text_then_tool("", "Bash", call), text_then_tool("", "Bash", call)]
    with SlowMockServer(turns) as srv:
        raw = run(bin_path, [READY, "type:hello", "key:enter", wait_for("FIRST_REPLY", 10),
                             READY, "type:/btw please run a command", "key:enter", wait_for("─── btw ───", 10),
                             READY, "type:/recap", "key:enter", wait_for("↻", 10), "strictsleep:1"],
                  base_url=srv.url, cwd=cwd, permission=permission)
        requests = list(srv.requests)
    a = TTYAssert(raw)
    if len(requests) != 3:
        a._fail(f"expected the turn, /btw and /recap to send one request each, got {len(requests)}")
    for request in requests[1:]:
        if b'"tools":' in request:
            a._fail("/btw and /recap must not offer the model any tool")
        if b"No tools are available in this request" not in request:
            a._fail("/btw and /recap must tell the model it has no tools")
    if os.path.exists(marker):
        a._fail("the Bash call in a /btw or /recap answer must not run")
    if b"Allow? [y/N]" in raw:
        a._fail("a /btw or /recap answer must not ask to run a tool")
    a.assert_box_present()


def test_btw_and_recap_offer_no_tools_under_bypass_permissions(bin_path):
    _btw_and_recap(bin_path, "bypassPermissions")


def test_btw_and_recap_offer_no_tools_under_default_permissions(bin_path):
    _btw_and_recap(bin_path, "default")


def test_test_commands_are_unknown_without_the_test_hooks(bin_path):
    raw = run(bin_path, submit("/md-test", "Unknown command"), env={"METACODES_TEST_HOOKS": None})
    a = TTYAssert(raw)
    if a.final.find_row("Unknown command: /md-test") is None:
        a._fail("without METACODES_TEST_HOOKS, /md-test should be reported as an unknown command")
    if a.final.find_row("[md-test]") is not None:
        a._fail("without METACODES_TEST_HOOKS, /md-test must not inject a conversation")
    a.assert_box_present()


def test_a_skill_named_like_a_test_command_runs_without_the_test_hooks(bin_path):
    home = case_tmpdir("cc-tty-md-test-skill-")
    skill = os.path.join(home, ".claude", "skills", "md-test")
    os.makedirs(skill)
    with open(os.path.join(skill, "SKILL.md"), "w") as f:
        f.write("---\nname: md-test\ndescription: A Skill named like a test command\n---\nRun the md-test skill steps.\n")
    with SlowMockServer([simple_text("SKILL_REPLY")]) as srv:
        raw = run(bin_path, submit("/md-test", "SKILL_REPLY"), base_url=srv.url,
                  env={"HOME": home, "METACODES_TEST_HOOKS": None})
        requests = list(srv.requests)
    a = TTYAssert(raw)
    if len(requests) != 1 or b"Run the md-test skill steps." not in requests[0]:
        a._fail("/md-test should run the user Skill of that name")
    if a.final.find_row("[md-test]") is not None:
        a._fail("the test command must not run without METACODES_TEST_HOOKS")


def test_btw_without_a_question_prints_its_usage(bin_path):
    raw = run(bin_path, [READY, "type:/btw", "key:enter", "strictsleep:0.5", "key:enter",
                         wait_for("usage: /btw", 10), "strictsleep:0.5"])
    a = TTYAssert(raw)
    if a.final.find_row("usage: /btw <question>") is None:
        a._fail("/btw without a question should print its usage")
    if a.final.find_row("Unknown command") is not None:
        a._fail("/btw without a question is not an unknown command")
    a.assert_box_present()


def test_a_builtin_given_an_argument_says_it_takes_none(bin_path):
    raw = run(bin_path, submit("/status now", "/status takes no arguments")
              + submit("/tools all", "/tools takes no arguments") + ["strictsleep:0.5"])
    a = TTYAssert(raw)
    for command, head in (("/status now", "/status"), ("/tools all", "/tools")):
        echo = a.final.find_row("❯ " + command)
        if echo is None:
            a._fail(f"the {command} echo is missing")
        a.assert_line_contains(echo + 1, f"⎿  {head} takes no arguments")
    if a.final.find_row("Unknown command") is not None or a.final.find_row("Did you mean") is not None:
        a._fail("a built-in given an argument is not an unknown command and gets no suggestion")
    a.assert_box_present()


def test_commands_match_whole_words_not_prefixes(bin_path):
    keys = []
    for command in ("/themes", "/configx", "/resumex", "/add-directory"):
        keys += submit(command, "Unknown command: " + command)
    raw = run(bin_path, keys + ["strictsleep:0.5"])
    a = TTYAssert(raw)
    if a.final.find_row("Unknown command: /themes. Did you mean /theme?") is None:
        a._fail("/themes should be an unknown command that suggests /theme")
    for command in ("/configx", "/resumex", "/add-directory"):
        if a.final.find_row("Unknown command: " + command) is None:
            a._fail(f"{command} should be an unknown command")
    for leaked in ("Unknown theme", "Usage: /config", "No session matching", "Added working directory"):
        if a.final.find_row(leaked) is not None:
            a._fail(f"a longer name must not run the shorter command ({leaked!r} is on screen)")
    a.assert_box_present()


def test_add_dir_refuses_a_missing_path(bin_path):
    raw = run(bin_path, submit("/add-dir no-such-dir", "FileNotFound") + ["strictsleep:0.5"],
              cwd=case_tmpdir("cc-tty-add-dir-"))
    a = TTYAssert(raw)
    if a.final.find_row("Could not add no-such-dir: FileNotFound") is None:
        a._fail("/add-dir should refuse a path that does not exist")
    if a.final.find_row("Added working directory") is not None:
        a._fail("/add-dir must not add a path that does not exist")
    a.assert_box_present()


def test_memory_edit_without_an_editor_creates_no_file(bin_path):
    cwd = case_tmpdir("cc-tty-memory-edit-")
    raw = run(bin_path, submit("/memory edit project", "not set") + ["strictsleep:0.5"],
              cwd=cwd, env={"VISUAL": None, "EDITOR": None})
    a = TTYAssert(raw)
    if a.final.find_row("$VISUAL/$EDITOR not set") is None:
        a._fail("/memory edit without an editor should say that none is set")
    if os.path.exists(os.path.join(cwd, "CLAUDE.md")):
        a._fail("/memory edit without an editor must not create CLAUDE.md")
    a.assert_box_present()


def test_a_bare_mode_reports_the_mode_and_changes_nothing(bin_path):
    keys = (submit("/mode", "permission mode: default")
            + submit("/mode", "permission mode: default")
            + submit("/mode accept-edits", "permission mode → acceptEdits")
            + submit("/mode", "permission mode: acceptEdits")
            + ["strictsleep:0.5"])
    raw = run(bin_path, keys, term_size=(40, 100), permission="default")
    a = TTYAssert(raw)
    lines = a.final.lines()
    if sum("permission mode: default" in line for line in lines) != 2:
        a._fail("each bare /mode should report default and leave it in force")
    if any("accept_edits" in line for line in lines):
        a._fail("the TUI should spell the mode acceptEdits, as /status does")
    a.assert_box_present()
