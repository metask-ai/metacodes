import json
import os
import subprocess

from tty_driver import READY, case_tmpdir, run, wait_for
from asserts import TTYAssert
from slow_mock_server import SlowMockServer, slow_text_then_end, slow_text_then_tooluse

CSI_U_ESC = "raw:\\x1b[27u"
CSI_U_CTRL_C = "raw:\\x1b[99;5u"
CAPS_LOCK_DOWN = "raw:\\x1b[1;65B"

QUESTION = json.dumps({
    "questions": [{
        "question": "Which colour?",
        "header": "Colour",
        "multiSelect": False,
        "options": [
            {"label": "Teal", "description": "the first"},
            {"label": "Amber", "description": "the second"},
        ],
    }],
})


def _tool_result(request_body):
    for message in json.loads(request_body)["messages"]:
        content = message.get("content")
        if isinstance(content, list):
            for block in content:
                if block.get("type") == "tool_result" and block.get("tool_use_id") == "t1":
                    return block
    return None


def _result_text(result):
    content = result.get("content")
    if isinstance(content, list):
        return "".join(part.get("text", "") for part in content if isinstance(part, dict))
    return str(content)


def _repository(prefix):
    path = case_tmpdir(prefix)
    subprocess.run(["git", "init", "-q", path], check=True)
    return path


def _answer_dialog(bin_path, tool, tool_input, marker, keys, cwd=None, env=None, resizes=None):
    turns = [
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool=tool, tool_input=tool_input),
        slow_text_then_end(n_chunks=1, delay=0.1),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(
            bin_path,
            [READY, "type:go", "key:enter", wait_for(marker, 15), "strictsleep:0.5"] + keys + ["sleep:2.5"],
            env=env,
            base_url=srv.url,
            permission="default",
            cwd=cwd or _repository("cc-tty-dialog-keys-project-"),
            startup_drain=0.8,
            per_key_drain=0.05,
            resizes=resizes,
        )
        requests = list(srv.requests)
    a = TTYAssert(raw, resizes=resizes)
    if marker.encode() not in raw:
        a._fail(f"the dialog never showed {marker!r}")
    result = _tool_result(requests[1]) if len(requests) >= 2 else None
    return a, result


def _write(bin_path, keys):
    target = os.path.join(case_tmpdir("cc-tty-dialog-keys-write-"), "answer.txt")
    a, result = _answer_dialog(
        bin_path, "Write", json.dumps({"file_path": target, "content": "x"}), "Permission required", keys)
    if result is None:
        a._fail(f"{keys}: the permission dialog never answered, no tool_result reached the model")
    return a, result, os.path.exists(target)


def _expect_refused(bin_path, keys):
    a, result, written = _write(bin_path, keys)
    text = _result_text(result)
    if written or not result.get("is_error") or "declined" not in text:
        a._fail(f"{keys}: expected the write refused, written={written} tool_result={text!r}")


def _question(bin_path, keys):
    a, result = _answer_dialog(bin_path, "AskUserQuestion", QUESTION, "Which colour?", keys)
    if result is None:
        a._fail(f"{keys}: the question dialog never closed, no tool_result reached the model")
    return a, _result_text(result)


def _expect_cancelled(bin_path, keys):
    a, text = _question(bin_path, keys)
    if "InputAborted" not in text or "Teal" in text or "Amber" in text:
        a._fail(f"{keys}: expected the question cancelled, tool_result={text!r}")


def _expect_answer(bin_path, keys, answer):
    a, text = _question(bin_path, keys)
    if json.loads(text) != {"answers": [answer]}:
        a._fail(f"{keys}: expected the answer {answer!r}, tool_result={text!r}")


def test_permission_dialog_refuses_on_ctrl_c_sent_as_csi_u(bin_path):
    _expect_refused(bin_path, [CSI_U_CTRL_C])


def test_permission_dialog_down_down_enter_still_picks_no(bin_path):
    _expect_refused(bin_path, ["key:down", "key:down", "key:enter"])


def test_permission_arguments_can_be_paged_to_the_end_before_answering(bin_path):
    project = _repository("cc-tty-dialog-pages-")
    target = os.path.join(project, "answer.txt")
    content = "".join(f"ARG{i:03d}".ljust(64, ".") for i in range(25)) + "ARGUMENT-TAIL"
    resizes = []
    a, result = _answer_dialog(
        bin_path, "Write", json.dumps({"content": content, "file_path": target}), "Permission required",
        ["key:down", "key:down", "key:tab", "key:right", "key:right", wait_for("ARGUMENT-TAIL", 5),
         "resize:2x80", wait_for("Resize to read arguments", 5), "type:y", "strictsleep:0.5",
         "resize:25x80", "strictsleep:0.5", "raw:\\x1b[5~", "raw:\\x1b[5~", wait_for("ARG000", 5), "resize:24x80",
         "key:tab", "key:enter"], cwd=project, env={"TERM": "xterm-256color"}, resizes=resizes)
    for i, rows, marker in ((1, 24, "ARGUMENT-TAIL"), (3, 25, "ARG000")):
        offset = resizes[i][0]
        screen = TTYAssert(a.raw[:offset], rows=rows, cols=80, resizes=resizes[:i]).final
        if any(screen.find_row(s) is None for s in (marker, "Permission required", "[y] Yes, once", "[d] No")):
            a._fail(f"the open permission dialog did not show {marker!r} with its answers:\n{screen.render_ascii()}")
    tiny = TTYAssert(a.raw[:resizes[2][0]], rows=2, cols=80, resizes=resizes[:2]).final
    if tiny.find_row("Resize to read arguments") is None:
        a._fail(f"the terminal could not fit the argument reader:\n{tiny.render_ascii()}")
    if os.path.exists(target) or result is None or not result.get("is_error") or "declined" not in _result_text(result):
        a._fail(f"paging or resizing changed the selected No answer: tool_result={result!r}")


def test_permission_dialog_down_down_enter_with_caps_lock_on_picks_no(bin_path):
    _expect_refused(bin_path, [CAPS_LOCK_DOWN, CAPS_LOCK_DOWN, "key:enter"])


def test_permission_dialog_does_not_answer_from_pasted_text(bin_path):
    _expect_refused(bin_path, ["raw:\\x1b[200~yes\\x1b[201~", "strictsleep:0.6", "type:n"])


def test_permission_dialog_does_not_answer_from_a_paste_without_markers(bin_path):
    _expect_refused(bin_path, ["raw:yes\\r", "strictsleep:0.6", "type:n"])


def test_typing_on_while_the_permission_dialog_opens_does_not_answer_it(bin_path):
    target = os.path.join(case_tmpdir("cc-tty-dialog-keys-typing-"), "answer.txt")
    turns = [
        slow_text_then_tooluse(n_chunks=3, delay=0.3, tool="Write",
                               tool_input=json.dumps({"file_path": target, "content": "x"})),
        slow_text_then_end(n_chunks=1, delay=0.1),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(
            bin_path,
            [READY, "type:go", "key:enter", wait_for("esc to interrupt", 15),
             "type:find the node index then print it out", "strictsleep:0.6", "type:y", "sleep:2.5"],
            base_url=srv.url,
            permission="default",
            cwd=case_tmpdir("cc-tty-dialog-keys-project-"),
            startup_drain=0.8,
            per_key_drain=0.05,
        )
        requests = list(srv.requests)
    a = TTYAssert(raw)
    if b"Permission required" not in raw:
        a._fail("the permission dialog never opened while the draft was typed")
    result = _tool_result(requests[1]) if len(requests) >= 2 else None
    if result is None or result.get("is_error") or not os.path.exists(target):
        a._fail(f"a key typed on into the dialog answered it before the deliberate y: tool_result={result!r}")


def test_question_dialog_cancels_on_esc_sent_as_csi_u(bin_path):
    _expect_cancelled(bin_path, [CSI_U_ESC])


def test_question_dialog_cancels_on_ctrl_c_sent_as_csi_u(bin_path):
    _expect_cancelled(bin_path, [CSI_U_CTRL_C])


def test_question_dialog_down_enter_still_picks_the_second_option(bin_path):
    _expect_answer(bin_path, ["key:down", "key:enter"], "Amber")


def test_question_dialog_down_enter_with_caps_lock_on_picks_the_second_option(bin_path):
    _expect_answer(bin_path, [CAPS_LOCK_DOWN, "key:enter"], "Amber")


def test_question_dialog_keeps_every_character_written_to_other_at_once(bin_path):
    _expect_answer(bin_path, ["key:down", "key:down", "raw:abc", "key:enter"], "abc")


def test_question_dialog_takes_a_paste_into_other_with_its_line_breaks_as_spaces(bin_path):
    _expect_answer(bin_path, ["key:down", "key:down", "raw:\\x1b[200~ab\\rcd\\x1b[201~", "key:enter"], "ab cd")


def test_question_dialog_does_not_pick_an_option_from_pasted_text(bin_path):
    _expect_answer(bin_path, ["raw:\\x1b[200~2\\x1b[201~", "strictsleep:0.6", "key:enter"], "Teal")


def test_a_command_that_is_hard_to_undo_offers_no_always_and_enter_refuses_it(bin_path):
    target = os.path.join(case_tmpdir("cc-tty-dialog-keys-rm-"), "keep.txt")
    with open(target, "w") as f:
        f.write("keep")
    a, result = _answer_dialog(bin_path, "Bash", json.dumps({"command": f"rm {target}"}), "Permission required", ["key:enter"])
    if result is None:
        a._fail("the permission dialog never answered, no tool_result reached the model")
    if not os.path.exists(target) or not result.get("is_error") or "declined" not in _result_text(result):
        a._fail(f"Enter on rm should have refused it: tool_result={_result_text(result)!r}")
    asked = [sc for sc in a.screens_with("Permission required")]
    if any(sc.find_row("[a]") is not None for sc in asked):
        a._fail("rm was offered an always answer")
    if a.final.find_row("Did not run 1 shell command") is None:
        a._fail("the refused command is not shown as not run")


def _call_without_dialog(bin_path, tool, tool_input, cwd):
    turns = [
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool=tool, tool_input=tool_input),
        slow_text_then_end(n_chunks=1, delay=0.1),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(
            bin_path,
            [READY, "type:go", "key:enter", wait_for("esc to interrupt", 15), "sleep:3"],
            base_url=srv.url,
            permission="default",
            cwd=cwd,
            startup_drain=0.8,
            per_key_drain=0.05,
        )
        requests = list(srv.requests)
    result = _tool_result(requests[1]) if len(requests) >= 2 else None
    return TTYAssert(raw), result


def test_always_in_a_repository_is_written_where_the_next_start_reads_it(bin_path):
    project = _repository("cc-tty-dialog-keys-always-")
    first = os.path.join(project, "first.txt")
    a, result = _answer_dialog(
        bin_path, "Write", json.dumps({"file_path": first, "content": "x"}), "Permission required", ["type:a"], cwd=project)
    asked = a.screens_with("Permission required")
    for label in ("[a] Yes, and allow Write in this project from now on",
                  "[d] No, and deny Write for the rest of this session"):
        if not any(sc.find_row(label) is not None for sc in asked):
            a._fail(f"the dialog does not show {label!r}")
    if result is None or result.get("is_error") or not os.path.exists(first):
        a._fail(f"a did not allow the write: tool_result={result!r}")
    settings = os.path.join(project, ".claude", "settings.local.json")
    if not os.path.exists(settings):
        a._fail(f"a wrote no rule to {settings}")
    with open(settings) as f:
        allowed = json.load(f).get("permissions", {}).get("allow", [])
    if "Write" not in allowed:
        a._fail(f"{settings} does not allow Write: {allowed!r}")

    second = os.path.join(project, "second.txt")
    a, result = _call_without_dialog(bin_path, "Write", json.dumps({"file_path": second, "content": "x"}), project)
    if b"Permission required" in a.raw:
        a._fail("the next start in the same repository asked again")
    if result is None or result.get("is_error") or not os.path.exists(second):
        a._fail(f"the next start did not run the allowed write: tool_result={result!r}")


def test_outside_a_repository_the_dialog_offers_no_always(bin_path):
    cwd = case_tmpdir("cc-tty-dialog-keys-no-repository-")
    target = os.path.join(cwd, "answer.txt")
    a, result = _answer_dialog(
        bin_path, "Write", json.dumps({"file_path": target, "content": "x"}), "Permission required",
        ["type:a", "strictsleep:0.6", "type:n"], cwd=cwd)
    asked = a.screens_with("Permission required")
    if any(sc.find_row("[a]") is not None for sc in asked):
        a._fail("outside a repository the dialog offered an always answer")
    if not any(sc.find_row("[d] No, and deny Write for the rest of this session") is not None for sc in asked):
        a._fail("the dialog does not show its [d] answer")
    if result is None or not result.get("is_error") or os.path.exists(target):
        a._fail(f"a should not have answered and n should have refused: tool_result={result!r}")
    if os.path.exists(os.path.join(cwd, ".claude", "settings.local.json")):
        a._fail("a rule was written into the working directory")


def test_started_in_the_home_directory_the_dialog_offers_no_always_and_writes_no_settings(bin_path):
    home = case_tmpdir("cc-tty-dialog-keys-home-")
    target = os.path.join(home, "answer.txt")
    a, result = _answer_dialog(
        bin_path, "Write", json.dumps({"file_path": target, "content": "x"}), "Permission required",
        ["type:a", "strictsleep:0.6", "type:n"], cwd=home, env={"HOME": home})
    asked = a.screens_with("Permission required")
    if not asked:
        a._fail("the permission dialog never opened")
    if any(sc.find_row("[a]") is not None for sc in asked):
        a._fail("started in the home directory, the dialog offered an always answer")
    if result is None or not result.get("is_error") or os.path.exists(target):
        a._fail(f"a should not have answered and n should have refused: tool_result={result!r}")
    for name in ("settings.local.json", "settings.json"):
        written = os.path.join(home, ".claude", name)
        if os.path.exists(written):
            a._fail(f"a settings file was written: {written}")


def _last_tool_result(request_body):
    for message in reversed(json.loads(request_body)["messages"]):
        content = message.get("content")
        if isinstance(content, list):
            for block in content:
                if block.get("type") == "tool_result":
                    return block
    return None


def test_deny_for_the_rest_of_the_session_covers_later_calls_and_a_looser_mode(bin_path):
    workspace = os.path.realpath(_repository("cc-tty-dialog-keys-deny-session-"))
    paths = [os.path.join(workspace, name) for name in ("first.txt", "second.txt", "third.txt")]
    turns = [
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool="Write", tool_input=json.dumps({"file_path": paths[0], "content": "x"})),
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool="Write", tool_input=json.dumps({"file_path": paths[1], "content": "x"})),
        slow_text_then_end(n_chunks=1, delay=0.1),
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool="Write", tool_input=json.dumps({"file_path": paths[2], "content": "x"})),
        slow_text_then_end(n_chunks=1, delay=0.1),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(
            bin_path,
            [READY, "type:go", "key:enter", wait_for("Permission required", 15), "strictsleep:0.5", "type:d", "sleep:3",
             "key:shift_tab", wait_for("accept edits on", 5), "type:again", "key:enter", "sleep:3"],
            base_url=srv.url,
            permission="default",
            cwd=workspace,
            startup_drain=0.8,
            per_key_drain=0.05,
        )
        requests = list(srv.requests)
    a = TTYAssert(raw)
    if a.final.find_row("accept edits on") is None:
        a._fail("the mode did not change to accept edits")
    if len(requests) < 5:
        a._fail(f"expected five model requests, got {len(requests)}")
    asked = raw.decode("utf-8", "replace").count("No, and deny Write for the rest of this session")
    for index, path in ((2, paths[1]), (4, paths[2])):
        result = _last_tool_result(requests[index])
        if os.path.exists(path) or result is None or not result.get("is_error"):
            a._fail(f"the Write denied for the session ran again: {path} tool_result={result!r}")
    if asked == 0:
        a._fail("the permission dialog never offered the session denial")
    if b"Permission required" in raw[raw.rfind(b"again"):]:
        a._fail("the Write denied for the session asked again after the mode change")


def test_always_allows_the_next_call_of_the_tool_in_the_same_turn(bin_path):
    workspace = os.path.realpath(_repository("cc-tty-dialog-keys-allow-tool-"))
    paths = [os.path.join(workspace, name) for name in ("first.txt", "second.txt")]
    turns = [
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool="Write", tool_input=json.dumps({"file_path": paths[0], "content": "x"})),
        slow_text_then_tooluse(n_chunks=1, delay=0.1, tool="Write", tool_input=json.dumps({"file_path": paths[1], "content": "x"})),
        slow_text_then_end(n_chunks=1, delay=0.1),
    ]
    with SlowMockServer(turns) as srv:
        raw = run(
            bin_path,
            [READY, "type:go", "key:enter", wait_for("Permission required", 15), "strictsleep:0.5", "type:a", "sleep:3"],
            base_url=srv.url,
            permission="default",
            cwd=workspace,
            startup_drain=0.8,
            per_key_drain=0.05,
        )
        requests = list(srv.requests)
    a = TTYAssert(raw)
    if len(requests) < 3:
        a._fail(f"expected three model requests, got {len(requests)}")
    for path in paths:
        if not os.path.exists(path):
            a._fail(f"the Write allowed from now on did not run: {path}")
    if raw.count(b"Permission required") == 0:
        a._fail("the permission dialog never opened")
    asked = raw[raw.find(b"first.txt"):]
    if b"second.txt" in asked and b"Permission required" in asked[asked.find(b"second.txt"):]:
        a._fail("the second Write in the same turn asked again")
