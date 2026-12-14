"""Local `/command` results and the `/skills` dialog, aligned with Claude Code
2.1.278 (recorded in the workspace's ui_compare/cc2.1.278):

  ❯ /cost
    ⎿  Total cost:  $0.0000
       Usage:       0 input, …

  - a local command's result hangs off `⎿` under its echo;
  - an unknown command is reported in place of its echo, with a suggestion;
  - `/skills` is a searchable pane of each Skill's `skillOverrides` state;
    Enter or Space cycles on → name-only → user-only → off, Esc saves the
    changes to `.claude/settings.local.json` and leaves `⎿  Updated 2 skill
    overrides` (or `⎿  No changes`); `/name` of an "off" Skill is refused in
    place of its echo, and it leaves the `/` menu.
"""
import json
import os

from tty_driver import run, submit, READY, wait_for, case_tmpdir
from asserts import TTYAssert


def _home_with_skills():
    home = case_tmpdir("cc-tty-skills-home-")
    for name, desc in (("alpha-skill", "Alpha does release notes"), ("beta-skill", "Beta reviews diffs")):
        path = os.path.join(home, ".claude", "skills", name)
        os.makedirs(path)
        with open(os.path.join(path, "SKILL.md"), "w") as f:
            f.write(f"---\nname: {name}\ndescription: {desc}\n---\nDo it.\n")
    return home


def test_local_command_result_hangs_off_the_gutter(bin_path):
    raw = run(bin_path, submit("/cost", "Total cost:"))
    a = TTYAssert(raw)
    echo = a.final.find_row("❯ /cost")
    if echo is None:
        a._fail("the /cost echo is missing")
    a.assert_line_contains(echo + 1, "  ⎿  Total cost:")
    a.assert_line_contains(echo + 2, "     Usage:")
    a.assert_box_present()
    a.assert_box_at_bottom()


def test_unknown_command_replaces_its_echo_with_a_suggestion(bin_path):
    raw = run(bin_path, submit("/hlep", "Unknown command"))
    a = TTYAssert(raw)
    row = a.final.find_row("Unknown command: /hlep. Did you mean /help?")
    if row is None:
        a._fail("the unknown-command report with its suggestion is missing")
    if a.final.find_row("❯ /hlep") is not None:
        a._fail("an unknown command is reported in place of its echo")


def test_vim_is_an_unknown_command_in_the_tui(bin_path):
    raw = run(bin_path, submit("/vim", "Unknown command"))
    a = TTYAssert(raw)
    row = a.final.find_row("Unknown command: /vim")
    if row is None:
        a._fail("/vim should be reported as an unknown command")
    if "Did you mean /vim" in a.final.line_text(row):
        a._fail("the suggestion must not offer /vim")
    if a.final.find_row("Editor mode") is not None:
        a._fail("/vim must not switch the editor mode")
    a.assert_input_echo("")
    a.assert_box_present()


def test_exit_says_goodbye_under_the_echo(bin_path):
    raw = run(bin_path, submit("/exit", "Goodbye"))
    a = TTYAssert(raw)
    echo = a.final.find_row("❯ /exit")
    if echo is None:
        a._fail("the /exit echo is missing")
    a.assert_line_contains(echo + 1, "⎿  Goodbye!")
    a.assert_clean_exit()


def test_teamwork_status_reads_a_saved_run_from_a_new_session(bin_path):
    state = case_tmpdir("cc-tty-teamwork-state-")
    run_dir = os.path.join(state, "teamwork", "approved1")
    os.makedirs(os.path.join(run_dir, "seats"))
    with open(os.path.join(run_dir, "run.json"), "w", encoding="utf-8") as f:
        json.dump({"state": "approved", "detail": None, "repo": "fixture",
                   "dispatched": {}, "audits": 0, "last_audit": None, "merge_conflicts": 0}, f)
    with open(os.path.join(run_dir, "approved-config.json"), "w", encoding="utf-8") as f:
        json.dump({"enabled": True, "budget_usd": 2}, f)
    raw = run(bin_path, submit("/teamwork status approved1", '"run_id":"approved1"'),
              env={"METACODES_HOME": state}, term_size=(30, 160))
    screen = TTYAssert(raw, rows=30, cols=160)
    screen.assert_prose_contains('"run_id":"approved1"')
    screen.assert_prose_contains('"state":"approved"')
    screen.assert_prose_contains('"remaining_usd":2')


def _project_dir():
    """A repository of its own: `/skills` writes its `.claude/settings.local.json`."""
    project = case_tmpdir("cc-tty-skills-proj-")
    os.makedirs(os.path.join(project, ".git"))
    return project


def test_skills_dialog_lists_states_and_filters(bin_path):
    home = _home_with_skills()
    raw = run(bin_path, [READY, "type:/skills", "key:enter", wait_for("Search skills", 10),
                         "type:beta", wait_for("type to filter", 10), "strictsleep:0.3",
                         "key:esc", "strictsleep:0.3", "key:esc", wait_for("to cycle", 10),
                         "key:esc", wait_for("No changes", 10)],
              env={"HOME": home}, cwd=_project_dir())
    a = TTYAssert(raw)
    if not a.screens_with("2 skills · enter/space to cycle, / to search, Esc to close"):
        a._fail("the Skills pane header should count the skills and name the keys")
    if not a.screens_with("✔ on         alpha-skill · user · < 20 tok"):
        a._fail("each row should show the Skill's state, source and listing cost")
    filtered = [sc for sc in a.screens_with("1/2 skills · type to filter") if sc.find_row("alpha-skill · user") is None]
    if not filtered:
        a._fail("typing should search and filter the list")
    echo = a.final.find_row("❯ /skills")
    if echo is None:
        a._fail("the /skills echo is missing")
    a.assert_line_contains(echo + 1, "⎿  No changes")
    a.assert_box_present()


def test_skills_dialog_cycles_saves_and_gates_the_skill(bin_path):
    home = _home_with_skills()
    project = _project_dir()
    raw = run(bin_path, [READY, "type:/skills", "key:enter", wait_for("Search skills", 10),
                         "key:enter", wait_for("name-only  alpha-skill", 10),
                         "type: ", wait_for("user-only  alpha-skill", 10),
                         "key:down", "strictsleep:0.3",
                         "key:enter", "strictsleep:0.3", "key:enter", "strictsleep:0.3", "key:enter",
                         wait_for("off        beta-skill", 10),
                         "key:esc", wait_for("Updated 2 skill overrides", 10),
                         "type:/beta-skill", "strictsleep:0.5", "key:enter",
                         wait_for("disabled via skillOverrides", 10), "strictsleep:0.3",
                         "type:/beta", "strictsleep:0.8"],
              env={"HOME": home}, cwd=project)
    a = TTYAssert(raw)
    echo = a.final.find_row("❯ /skills")
    if echo is None:
        a._fail("the /skills echo is missing")
    a.assert_line_contains(echo + 1, "⎿  Updated 2 skill overrides")

    with open(os.path.join(project, ".claude", "settings.local.json")) as f:
        saved = json.load(f)["skillOverrides"]
    if saved != {"alpha-skill": "user-invocable-only", "beta-skill": "off"}:
        a._fail(f"the overrides should be saved to the project's local settings, got {saved}")

    refused = a.final.find_row('Skill "beta-skill" is disabled via skillOverrides.')
    if refused is None:
        a._fail("an off Skill's /name should be refused in Claude Code's words")
    if a.final.find_row("❯ /beta-skill") is not None:
        a._fail("the refusal replaces the /name echo")
    # An off Skill leaves the `/` menu.
    if a.final.find_row("/beta-skill  ") is not None or a.final.find_row("Beta reviews diffs") is not None:
        a._fail("an off Skill should not be offered in the / menu")


def test_clear_restarts_the_screen_at_the_banner(bin_path):
    raw = run(bin_path, submit("/cost", "Total cost:") + [READY, "type:/clear", "key:enter", "strictsleep:1.5"])
    a = TTYAssert(raw)
    if a.final.find_row("Total cost:") is not None:
        a._fail("/clear should clear the screen")
    banner = a.final.find_row("metacodes v")
    echo = a.final.find_row("❯ /clear")
    if banner is None or echo is None or echo < banner:
        a._fail("/clear should redraw the banner with the command under it")
    a.assert_box_present()


def test_btw_answers_from_the_saved_conversation_without_adding_to_it(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    with SlowMockServer([text_turn("FIRST-ANSWER"), text_turn("SIDE-ANSWER"), text_turn("NEXT-ANSWER")]) as srv:
        raw = run(bin_path, [READY, "type:hello", "key:enter", wait_for("FIRST-ANSWER", 15),
                             "type:/btw what did you say", "key:enter", wait_for("SIDE-ANSWER", 15),
                             "type:again", "key:enter", wait_for("NEXT-ANSWER", 15)],
                  base_url=srv.url, term_size=(30, 110))
        requests = [r.decode("utf-8", "replace") for r in srv.requests]
    a = TTYAssert(raw, rows=30, cols=110)
    side = [r for r in requests if "Side question" in r]
    if len(side) != 1:
        a._fail(f"/btw should send one side request, saw {len(side)}")
    if "FIRST-ANSWER" not in side[0] or "what did you say" not in side[0]:
        a._fail("/btw should ask with the saved conversation and the question")
    if "SIDE-ANSWER" in requests[-1] or "Side question" in requests[-1]:
        a._fail("/btw must not enter the main conversation")


def test_retry_sends_the_last_request_again_and_says_when_there_is_nothing_to_retry(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    with SlowMockServer([text_turn("FIRST-ANSWER"), text_turn("RETRIED-ANSWER")]) as srv:
        raw = run(bin_path, [READY, "type:/retry", "key:enter", wait_for("No user message to retry", 10),
                             "type:hello", "key:enter", wait_for("FIRST-ANSWER", 15),
                             "type:/retry", "key:enter", wait_for("RETRIED-ANSWER", 15)],
                  base_url=srv.url, term_size=(30, 110))
        requests = list(srv.requests)
    a = TTYAssert(raw, rows=30, cols=110)
    if len(requests) != 2:
        a._fail(f"expected the turn and its retry, got {len(requests)} requests")
    if requests[0] != requests[1]:
        first, second = requests
        at = next((i for i, (x, y) in enumerate(zip(first, second)) if x != y), min(len(first), len(second)))
        a._fail("/retry should send the dropped answer's request byte for byte; "
                f"lengths {len(first)} and {len(second)}, first difference at byte {at}: "
                f"{first[max(0, at - 120):at + 120]!r} against {second[max(0, at - 120):at + 120]!r}")
    a.assert_prose_contains("No user message to retry")
    a.assert_prose_contains("RETRIED-ANSWER")


def test_request_flags_reach_the_request_the_session_sends(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    with SlowMockServer([text_turn("FLAGGED-ANSWER")]) as srv:
        run(bin_path, [READY, "type:hello", "key:enter", wait_for("FLAGGED-ANSWER", 15)],
            base_url=srv.url, extra_args=["--max-tokens", "1234"])
        requests = list(srv.requests)
    assert requests, "the turn should reach the model"
    assert b'"max_tokens":1234' in requests[0], requests[0][:400]


def test_a_skill_turned_off_mid_session_leaves_the_next_request(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    home = _home_with_skills()
    project = _project_dir()
    with SlowMockServer([text_turn("BEFORE-ANSWER"), text_turn("AFTER-ANSWER")]) as srv:
        run(bin_path, [READY, "type:hello", "key:enter", wait_for("BEFORE-ANSWER", 15),
                       "type:/skills", "key:enter", wait_for("Search skills", 10),
                       "key:down", "strictsleep:0.3",
                       "key:enter", "strictsleep:0.3", "key:enter", "strictsleep:0.3", "key:enter",
                       wait_for("off        beta-skill", 10),
                       "key:esc", wait_for("Updated 1 skill override", 10),
                       "type:again", "key:enter", wait_for("AFTER-ANSWER", 15)],
            env={"HOME": home}, cwd=project, base_url=srv.url)
        requests = list(srv.requests)
    assert len(requests) == 2, f"expected two turns, got {len(requests)}"
    assert b"beta-skill" in requests[0], "the first request should offer beta-skill"
    assert b"beta-skill" not in requests[1], "a Skill turned off in /skills is still offered to the model"
    assert b"alpha-skill" in requests[1], "the Skill left on should still be offered"


def test_skill_override_states_reach_the_model_and_a_user_only_skill_still_runs(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    home = _home_with_skills()
    project = _project_dir()
    os.makedirs(os.path.join(project, ".claude"), exist_ok=True)
    with open(os.path.join(project, ".claude", "settings.local.json"), "w") as f:
        json.dump({"skillOverrides": {"alpha-skill": "user-invocable-only", "beta-skill": "name-only"}}, f)
    with SlowMockServer([text_turn("SKILL-DONE")]) as srv:
        run(bin_path, [READY, "type:/alpha-skill one", "key:enter", wait_for("SKILL-DONE", 15)],
            env={"HOME": home}, cwd=project, base_url=srv.url)
        requests = list(srv.requests)
    assert len(requests) == 1, f"a user-invocable-only Skill should run for the user, got {len(requests)} requests"
    body = json.loads(requests[0])
    offered = json.dumps(body.get("tools", [])) + json.dumps(body.get("system", ""))
    assert "alpha-skill" not in offered, "a user-invocable-only Skill is offered to the model"
    assert "beta-skill" in offered, "a name-only Skill should still be offered by name"
    assert "Beta reviews diffs" not in offered, "a name-only Skill is offered with its description"
    sent = json.dumps(body["messages"])
    assert "Do it." in sent, "the Skill body never reached the model"
    assert "Base directory for this skill: " in sent, "the Skill body lacks its base directory line"


def test_a_plugin_skill_keeps_its_namespace_beside_a_same_named_skill(bin_path):
    from slow_mock_server import SlowMockServer, text_turn
    home = _home_with_skills()
    os.makedirs(os.path.join(home, ".claude", "skills", "review"))
    with open(os.path.join(home, ".claude", "skills", "review", "SKILL.md"), "w") as f:
        f.write("---\nname: review\ndescription: HOME_REVIEW_DESCRIPTION\n---\nHOME_REVIEW_BODY\n")
    plugin = case_tmpdir("cc-tty-skills-plugin-")
    os.makedirs(os.path.join(plugin, ".metacodes-plugin"))
    with open(os.path.join(plugin, ".metacodes-plugin", "plugin.json"), "w") as f:
        json.dump({"schema_version": 1, "id": "acme.review", "version": "1.0.0", "capabilities": ["skill_bundle"]}, f)
    os.makedirs(os.path.join(plugin, "skills", "review"))
    with open(os.path.join(plugin, "skills", "review", "SKILL.md"), "w") as f:
        f.write("---\nname: review\ndescription: PLUGIN_REVIEW_DESCRIPTION\n---\nPLUGIN_REVIEW_BODY\n")
    with SlowMockServer([text_turn("PLUGIN-SKILL-DONE")]) as srv:
        run(bin_path, [READY, "type:/acme_dreview:review", "key:enter", wait_for("PLUGIN-SKILL-DONE", 15)],
            env={"HOME": home}, cwd=_project_dir(), base_url=srv.url, extra_args=["--plugin-dir", plugin])
        requests = list(srv.requests)
    assert len(requests) == 1, f"the plugin Skill should run by its namespaced name, got {len(requests)} requests"
    body = json.loads(requests[0])
    offered = json.dumps(body.get("tools", [])) + json.dumps(body.get("system", ""))
    assert "acme_dreview:review" in offered and "PLUGIN_REVIEW_DESCRIPTION" in offered, "the plugin Skill is not offered under its namespace"
    assert "HOME_REVIEW_DESCRIPTION" in offered, "the same-named Skill outside the plugin was dropped"
    sent = json.dumps(body["messages"])
    assert "PLUGIN_REVIEW_BODY" in sent and "HOME_REVIEW_BODY" not in sent, "the namespaced name ran another Skill"


def test_a_skill_call_reads_as_the_line_the_user_typed_in_edit_ctrl_o_and_resume(bin_path):
    import re
    from slow_mock_server import SlowMockServer, text_turn
    home = _home_with_skills()
    project = _project_dir()
    with SlowMockServer([text_turn("SKILL-DONE")]) as srv:
        raw = run(bin_path, [READY, "type:/alpha-skill one two", "key:enter", wait_for("SKILL-DONE", 15),
                             "type:/edit ", "key:enter", wait_for("1  /alpha-skill one two", 10), "strictsleep:0.3",
                             "key:ctrl_x", "key:ctrl_o", wait_for("Showing detailed transcript", 10), "strictsleep:0.3",
                             "key:ctrl_o", "strictsleep:0.5",
                             "type:/clear", "key:enter", "strictsleep:1.0",
                             "type:/resume 1", "key:enter", wait_for("SKILL-DONE", 10), "strictsleep:0.5"],
                  env={"HOME": home}, cwd=project, base_url=srv.url, term_size=(40, 120))
    text = re.sub(rb"\x1b\[[0-9;?>]*[A-Za-z]", b"", raw).decode("utf-8", "replace")
    assert "metask.skill-invocation" not in text, "a Skill call record is shown as JSON"
    assert "# Skill:" not in text, "the Skill body is shown as if the user typed it"
    viewer = text[text.index("Showing detailed transcript") - 400:text.index("Showing detailed transcript")]
    assert "❯ /alpha-skill one two" in viewer, "Ctrl+O should show the Skill call as the line the user typed"
    assert text.count("/alpha-skill one two") >= 4, "the /edit list and the resumed replay should show the Skill call as typed"


def test_a_skill_added_mid_session_is_offered_on_the_next_turn(bin_path):
    import threading
    from slow_mock_server import SlowMockServer, text_turn
    home = _home_with_skills()
    project = _project_dir()

    def add_skill():
        path = os.path.join(home, ".claude", "skills", "gamma-skill")
        os.makedirs(path)
        with open(os.path.join(path, "SKILL.md"), "w") as f:
            f.write("---\nname: gamma-skill\ndescription: Gamma arrived mid-session\n---\nDo it.\n")

    stop = threading.Event()

    def add_skill_after_the_first_request(srv):
        while not stop.is_set():
            if srv.requests:
                add_skill()
                return
            stop.wait(0.05)

    with SlowMockServer([text_turn("FIRST-ANSWER"), text_turn("SECOND-ANSWER")]) as srv:
        watcher = threading.Thread(target=add_skill_after_the_first_request, args=(srv,))
        watcher.start()
        try:
            run(bin_path, [READY, "type:hello", "key:enter", wait_for("FIRST-ANSWER", 15),
                           "strictsleep:5", "type:again", "key:enter", wait_for("SECOND-ANSWER", 15)],
                env={"HOME": home}, cwd=project, base_url=srv.url)
        finally:
            stop.set()
            watcher.join()
        requests = list(srv.requests)
    assert len(requests) == 2, f"expected two turns, got {len(requests)}"
    assert b"gamma-skill" not in requests[0], "gamma-skill did not exist yet"
    assert b"gamma-skill" in requests[1], "a Skill added mid-session is not offered on the next turn"
