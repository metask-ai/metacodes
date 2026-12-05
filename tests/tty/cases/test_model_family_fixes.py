import http.server
import json
import re
import threading

from tty_driver import READY, run, submit, wait_for
from asserts import TTYAssert, split_frames


ROWS, COLS = 30, 110


GATEWAY_MODELS = [{"id": "claude-gateway-sonnet-20260702", "max_tokens": 8192, "max_input_tokens": 200000}]
LEVELLED_MODELS = [
    {"id": "glm-5.3-flash", "display_name": "glm-5.3-flash", "max_input_tokens": 1048576, "max_tokens": 131072,
     "capabilities": {"endpoints": {"messages": {"supported": True}},
                      "reasoning": {"disable": {"supported": False}, "efforts": ["low", "high", "max"],
                                    "supported": True, "translated": True},
                      "thinking": {"types": {"enabled": {"supported": True}, "adaptive": {"supported": False}},
                                   "supported": True}}},
    {"id": "kimi-k3", "display_name": "Kimi K3", "max_input_tokens": 262144, "max_tokens": 32768},
]

SELECTOR_MODELS = [
    {"id": "claude-gateway-sonnet-20260702", "max_tokens": 8192, "max_input_tokens": 200000},
    {"id": "claude-gateway-haiku-20260702", "max_tokens": 8192, "max_input_tokens": 200000},
]


def _serve_gateway(keys_listed, models=GATEWAY_MODELS):
    class Gateway(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            return

        def _send_json(self, payload):
            body = json.dumps(payload).encode("utf-8")
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.path.startswith("/api/v1/keys"):
                keys_listed.append(self.path)
                self._send_json({"code": 0, "message": "success", "data": {"items": [
                    {"id": 1, "name": "Alpha key", "key": "KEY_ALPHA_1111", "status": "active",
                     "group": {"name": "Alpha"}},
                ]}})
                return
            if self.path == "/v1/models":
                self._send_json({"data": models})
                return
            self.send_error(404)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Gateway)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def _on_key_route(bin_path, events):
    keys_listed = []
    server = _serve_gateway(keys_listed)
    base_url = f"http://127.0.0.1:{server.server_port}/v1/messages"
    keys_url = base_url.replace("/v1/messages", "/api/v1/keys?page=1&page_size=100")
    try:
        raw = run(
            bin_path,
            events,
            term_size=(ROWS, COLS),
            base_url=base_url,
            env={"METACODES_NO_PROBE": None, "METACODE_API_KEYS_URL": keys_url},
            startup_drain=1.2,
            per_key_drain=0.08,
        )
    finally:
        server.shutdown()
    return TTYAssert(raw, rows=ROWS, cols=COLS), keys_listed


def _screen_text(screen):
    return "\n".join(screen.line_text(r) for r in range(screen.rows))


def _command_rows(screen):
    rows = []
    for r in range(screen.rows):
        text = screen.line_text(r)
        if text.strip().startswith("/"):
            col = text.index("/")
            rows.append((text.strip().split()[0], screen.grid[r][col].border_class))
    return rows


TYPED_MODEL_THEN_DOWN = [READY, "type:/model", wait_for("/models"), "sleep:0.3", "key:down", "sleep:0.6"]


def test_typed_model_draws_the_command_menu_not_the_key_menu(bin_path):
    a, keys_listed = _on_key_route(bin_path, TYPED_MODEL_THEN_DOWN)
    if "API keys for this account" in _screen_text(a.final):
        a._fail("a typed /model drew the /models key menu")
    rows = _command_rows(a.final)
    if [name for name, _ in rows][:2] != ["/model", "/models"]:
        a._fail(f"a typed /model should list /model and /models as commands: {rows}")
    highlighted = [name for name, cls in rows if cls == "accent"]
    if highlighted != ["/models"]:
        a._fail(f"after Down only /models should be highlighted: {highlighted}, {rows}")
    if keys_listed:
        raise AssertionError(f"a typed /model asked for the account key list: {keys_listed!r}")


def test_typed_model_down_enter_submits_the_highlighted_row(bin_path):
    a, _ = _on_key_route(bin_path, TYPED_MODEL_THEN_DOWN + ["key:enter", wait_for("❯ /models")])
    if a.final.find_row("❯ /models") is None:
        a._fail("Enter did not submit the highlighted /models row")


def _offline(bin_path, events):
    raw = run(bin_path, events, term_size=(ROWS, COLS))
    return TTYAssert(raw, rows=ROWS, cols=COLS)


def _flat_text(screen):
    return " ".join(screen.line_text(r).strip() for r in range(screen.rows) if screen.line_text(r).strip())


def test_models_is_not_in_the_command_menu_without_an_account_key_list(bin_path):
    a = _offline(bin_path, [READY, "type:/mo", wait_for("/model"), "sleep:0.6"])
    names = [name for name, _ in _command_rows(a.final)]
    if "/model" not in names:
        a._fail(f"/mo should list /model: {names}")
    if "/models" in names:
        a._fail(f"/models should not be listed without an account key list: {names}")


def test_submitted_models_without_an_account_key_list_says_what_it_is_for(bin_path):
    a = _offline(bin_path, [READY, "type:/models", "sleep:0.8", "key:enter", wait_for("/models chooses one of")])
    if any(sc.find_row("API keys for this account") is not None for sc in a.frame_screens):
        a._fail("/models drew the key menu without an account key list")
    text = _flat_text(a.final)
    if "/models chooses one of" not in text or "Use /model (or Ctrl+O)" not in text:
        a._fail("a submitted /models should say what it is for and point to /model")


def test_models_on_a_route_with_an_account_key_list_opens_the_key_menu(bin_path):
    a, keys_listed = _on_key_route(bin_path, [READY, "type:/models", wait_for("Alpha key")])
    if a.final.find_row("API keys for this account (1)") is None or a.final.find_row("Alpha key") is None:
        a._fail("/models on a key route should list the account's keys")
    if len(keys_listed) != 1:
        raise AssertionError(f"the key list should be asked once: {keys_listed!r}")


def _on_gateway(bin_path, events, models, extra_args=()):
    server = _serve_gateway([], models)
    try:
        raw = run(
            bin_path,
            events,
            term_size=(ROWS, COLS),
            base_url=f"http://127.0.0.1:{server.server_port}/v1/messages",
            env={"METACODES_NO_PROBE": None},
            extra_args=list(extra_args),
            startup_drain=1.2,
            per_key_drain=0.08,
        )
    finally:
        server.shutdown()
    return TTYAssert(raw, rows=ROWS, cols=COLS)


def _on_levelled_gateway(bin_path, events, model):
    return _on_gateway(bin_path, events, LEVELLED_MODELS, ["--model", model])


def test_effort_lists_and_takes_only_the_levels_the_route_declares(bin_path):
    a = _on_levelled_gateway(
        bin_path,
        submit("/effort", "Usage: /effort <low|high|max>")
        + submit("/effort medium", "does not take this reasoning level")
        + submit("/effort max", "reasoning effort set to max"),
        "glm-5.3-flash",
    )
    text = _flat_text(a.final)
    if "Current reasoning effort: not set (the route's default)" not in text:
        a._fail("an unset level should read as the route's default")
    if "/effort failed: the current model does not take this reasoning level" not in text:
        a._fail("/effort medium should be refused on a route that declares low, high and max")
    if "reasoning effort set to medium" in text:
        a._fail("/effort medium was applied")


def test_effort_on_a_model_that_takes_no_level_is_refused(bin_path):
    a = _on_levelled_gateway(
        bin_path,
        submit("/effort", "takes no reasoning level to choose") + submit("/effort high", "/effort failed"),
        "kimi-k3",
    )
    text = _flat_text(a.final)
    if "/effort failed: the current model takes no reasoning level to choose" not in text:
        a._fail("/effort high should be refused on a model that takes no level")
    if "reasoning effort set to high" in text:
        a._fail("/effort high was applied")


def test_effort_without_a_catalog_entry_lists_every_level_and_takes_max(bin_path):
    a = _offline(bin_path, submit("/effort", "Usage: /effort") + submit("/effort max", "reasoning effort set to max"))
    text = _flat_text(a.final)
    if "Current reasoning effort: not set (the route's default)" not in text:
        a._fail("an unset level should read as the route's default")
    if "Usage: /effort <none|minimal|low|medium|high|xhigh|max>" not in text:
        a._fail("without a catalog entry the usage should list every level, max included")


def _prose_text(a):
    prose = b"".join(chunk for kind, chunk in split_frames(a.raw) if kind == "prose")
    return re.sub(rb"\x1b\[[0-9;?>]*[A-Za-z]", b"", prose).decode("utf-8", "replace")


def test_model_list_group_and_capability_are_gone_and_a_model_id_still_switches(bin_path):
    a = _on_gateway(
        bin_path,
        submit("/model list", "unknown /model selector: list")
        + submit("/model group anthropic", "unknown /model selector: group anthropic")
        + submit("/model capability thinking", "unknown /model selector: capability thinking")
        + submit("/model use claude-gateway-haiku-20260702", "switched to claude-gateway-haiku-20260702")
        + submit("/model claude-gateway-sonnet-20260702", "switched to claude-gateway-sonnet-20260702"),
        SELECTOR_MODELS,
    )
    prose = _prose_text(a)
    for answer in ("unknown /model selector: list", "unknown /model selector: group anthropic",
                   "unknown /model selector: capability thinking", "/model use <model-id|offer-id>",
                   "switched to claude-gateway-haiku-20260702", "switched to claude-gateway-sonnet-20260702"):
        if answer not in prose:
            a._fail(f"expected {answer!r} in the command output")
    for gone in ("/model group <", "/model capability <", "filter group:", "filter capability:",
                 "claude-opus-4-1-20250805", "claude-3-5-haiku-20241022"):
        if gone in prose:
            a._fail(f"a removed selector still answers: {gone!r} was printed")
