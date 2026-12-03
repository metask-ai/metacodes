import json
import os

from tty_driver import READY, case_tmpdir, run, wait_for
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
