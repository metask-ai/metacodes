import http.server
import json
import os
import re
import socketserver
import subprocess
import threading

from tty_driver import READY, case_tmpdir, run, wait_for
from e2e_helpers import SkipTest

ROWS, COLS = 40, 110
MARK = "PROCESS-TEAMMATE-ROUTE-MARK"
_TOOL_IDS = [0]


def _sse(blocks):
    out = ['data: {"type":"message_start","message":{"id":"m","role":"assistant","model":"x",'
           '"usage":{"input_tokens":1,"output_tokens":1}}}\n\n']
    stop_reason = "end_turn"
    for i, (kind, value) in enumerate(blocks):
        if kind == "text":
            out.append('data: {"type":"content_block_start","index":%d,"content_block":{"type":"text","text":""}}\n\n' % i)
            out.append('data: {"type":"content_block_delta","index":%d,"delta":{"type":"text_delta","text":%s}}\n\n'
                       % (i, json.dumps(value)))
        else:
            name, args = value
            _TOOL_IDS[0] += 1
            out.append('data: {"type":"content_block_start","index":%d,"content_block":{"type":"tool_use",'
                       '"id":"toolu_route_%04d","name":"%s","input":{}}}\n\n' % (i, _TOOL_IDS[0], name))
            out.append('data: {"type":"content_block_delta","index":%d,"delta":{"type":"input_json_delta",'
                       '"partial_json":%s}}\n\n' % (i, json.dumps(json.dumps(args))))
            stop_reason = "tool_use"
        out.append('data: {"type":"content_block_stop","index":%d}\n\n' % i)
    out.append('data: {"type":"message_delta","delta":{"stop_reason":"%s"},"usage":{"output_tokens":5}}\n\n' % stop_reason)
    out.append('data: {"type":"message_stop"}\n\n')
    return "".join(out).encode()


LEAD_TURNS = [
    _sse([("text", "making team"), ("tool", ("TeamCreate", {"name": "route-team", "description": "tty"}))]),
    _sse([("text", "spawning"), ("tool", ("Task", {"name": "worker", "description": "w", "prompt": MARK + " reply briefly"}))]),
    _sse([("text", "telling"), ("tool", ("SendMessage", {"to": "worker", "message": MARK + " please answer"}))]),
    _sse([("text", "LEAD-TURN-ENDED")]),
    _sse([("text", "LEAD-SAW-TEAMMATE")]),
]
LEAD_TURNS_WITHOUT_A_MESSAGE = [LEAD_TURNS[0], LEAD_TURNS[1], LEAD_TURNS[3], LEAD_TURNS[4]]
LEAD_TURNS_NAMING_A_MODEL = [
    LEAD_TURNS[0],
    _sse([("text", "spawning"), ("tool", ("Task", {"name": "worker", "description": "w",
                                                    "prompt": MARK + " reply briefly", "model": "a-model-2"}))]),
    LEAD_TURNS[3],
    LEAD_TURNS[4],
]
TEAMMATE_TURN = _sse([("text", "TEAMMATE-REPLY")])


def _from_teammate(messages):
    return bool(messages) and MARK in json.dumps(messages[0])


class _Providers:
    def __init__(self, lead_turns=LEAD_TURNS, teammate_turns=(TEAMMATE_TURN,)):
        self.lead_turns = lead_turns
        self.teammate_turns = list(teammate_turns)
        self.lead = []
        self.teammate = []
        self.teammate_bodies = []
        self.lead_bodies = []
        self.first_teammate_messages = None
        self.lock = threading.Lock()

    def __enter__(self):
        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                self.send_response(404)
                self.end_headers()

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))))
                seen = {"path": self.path, "model": body.get("model"), "thinking": body.get("thinking"),
                        "output_config": body.get("output_config"),
                        "headers": {name.lower(): value for name, value in self.headers.items()}}
                with outer.lock:
                    if _from_teammate(body.get("messages", [])):
                        if outer.first_teammate_messages is None:
                            outer.first_teammate_messages = body.get("messages", [])
                        outer.teammate.append(seen)
                        outer.teammate_bodies.append(body)
                        reply = outer.teammate_turns[min(len(outer.teammate), len(outer.teammate_turns)) - 1]
                    else:
                        outer.lead.append(seen)
                        outer.lead_bodies.append(body)
                        reply = outer.lead_turns[min(len(outer.lead), len(outer.lead_turns)) - 1]
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.end_headers()
                self.wfile.write(reply)
                self.wfile.flush()

        socketserver.ThreadingTCPServer.allow_reuse_address = True
        self._server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self._server.serve_forever, daemon=True).start()
        return self

    @property
    def origin(self):
        return "http://127.0.0.1:%d" % self._server.server_address[1]

    def __exit__(self, *exc):
        self._server.shutdown()
        self._server.server_close()


def _provider(letter, origin):
    return {"display_name": "Prov " + letter.upper(), "credential_kinds": ["api_key"],
            "env_aliases": [{"name": "PROV_%s_TOKEN" % letter.upper(), "kind": "api_key", "canonical": True}],
            "channels": [{"id": "primary", "base_url": "%s/%s" % (origin, letter), "protocol": "anthropic_messages"}],
            "models": [{"request_model_id": letter + "-model", "display_name": letter.upper() + " model"},
                       {"request_model_id": letter + "-model-2", "display_name": letter.upper() + " model 2"}]}


def _workspace(origin, global_default, auth=None):
    home = case_tmpdir("cc-tty-teammate-route-home-")
    state = os.path.join(home, ".metacodes")
    os.makedirs(state, exist_ok=True)
    config = {
        "custom_providers": {"prov-%s" % letter: dict(_provider(letter, origin), **({"auth": auth} if auth else {}))
                             for letter in "abc"},
        "presets": {"a": {"target": {"kind": "auto_route", "selector": "a-model"},
                          "controls": {"reasoning_effort": {"text": "high"}}},
                    "b": {"target": {"kind": "auto_route", "selector": "b-model"}},
                    "c": {"target": {"kind": "auto_route", "selector": "c-model"}}},
    }
    if not global_default:
        config["global_default"] = False
    with open(os.path.join(state, "config.json"), "w") as f:
        json.dump(config, f)
    with open(os.path.join(state, ".env"), "w") as f:
        f.write("METACODES_PRESET=c\n")
    project = case_tmpdir("cc-tty-teammate-route-project-")
    subprocess.run(["git", "init", "-q", project], check=True)
    with open(os.path.join(project, "README"), "w") as f:
        f.write("route\n")
    subprocess.run(["git", "-C", project, "add", "README"], check=True)
    subprocess.run(["git", "-C", project, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    "commit", "-q", "-m", "init"], check=True)
    env = {"HOME": home, "PROV_A_TOKEN": "sk-a", "PROV_B_TOKEN": "sk-b", "PROV_C_TOKEN": "sk-c", "METACODES_JEV_URL": "off"}
    return env, project


def _run_team(bin_path, global_default, before=(), lead_turns=LEAD_TURNS, providers_out=None):
    if os.name == "nt":
        raise SkipTest("process teammates are POSIX-only")
    with _Providers(lead_turns) as providers:
        if providers_out is not None:
            providers_out.append(providers)
        env, project = _workspace(providers.origin, global_default)
        run(bin_path, [READY] + list(before) + ["type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                                                wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams", "--teammate-mode", "process"])
        return list(providers.lead), list(providers.teammate)


def _assert_teammate_on_the_leads_route(lead, teammate, letter):
    assert lead, "the lead sent nothing"
    assert all(seen["path"] == "/%s/v1/messages" % letter and seen["model"] == letter + "-model" for seen in lead), lead
    assert teammate, "the process teammate sent no request"
    for seen in teammate:
        assert seen["path"] == "/%s/v1/messages" % letter, "the teammate went to another provider: %r" % seen
        assert seen["model"] == letter + "-model", "the teammate asked for another model: %r" % seen
        assert seen["thinking"] == lead[0]["thinking"] and seen["output_config"] == lead[0]["output_config"], (
            "the teammate's reasoning differs from the lead's: %r vs %r" % (seen, lead[0]))


def test_a_process_teammate_runs_on_the_route_the_lead_was_started_on(bin_path):
    lead, teammate = _run_team(bin_path, global_default=True)
    _assert_teammate_on_the_leads_route(lead, teammate, "a")


def test_a_process_teammate_starts_on_the_leads_route_when_global_default_is_off(bin_path):
    lead, teammate = _run_team(bin_path, global_default=False)
    _assert_teammate_on_the_leads_route(lead, teammate, "a")


def test_a_process_teammate_follows_the_route_the_lead_moved_to_with_model(bin_path):
    lead, teammate = _run_team(bin_path, global_default=True,
                               before=["type:/model use b-model", "key:enter", wait_for("switched to", 10), "sleep:0.5"])
    _assert_teammate_on_the_leads_route(lead, teammate, "b")


def test_a_process_teammate_starts_on_its_task_prompt_without_a_message_from_the_lead(bin_path):
    seen = []
    lead, teammate = _run_team(bin_path, global_default=True, lead_turns=LEAD_TURNS_WITHOUT_A_MESSAGE, providers_out=seen)
    assert teammate, "the teammate never started on the Task prompt"
    first = json.dumps(seen[0].first_teammate_messages[0])
    assert MARK + " reply briefly" in first, "the teammate's first turn is not its Task prompt: %s" % first
    assert len(lead) >= 4, "the lead was not woken by the teammate's report: %d requests" % len(lead)


def test_a_process_teammate_asks_for_the_model_its_task_names_without_the_leads_effort(bin_path):
    lead, teammate = _run_team(bin_path, global_default=True, lead_turns=LEAD_TURNS_NAMING_A_MODEL)
    assert lead and lead[0]["output_config"], "the lead should run at the preset's reasoning effort: %r" % lead
    assert teammate, "the process teammate sent no request"
    for seen in teammate:
        assert seen["path"] == "/a/v1/messages", "the teammate went to another provider: %r" % seen
        assert seen["model"] == "a-model-2", "the teammate did not ask for the model its Task named: %r" % seen
        assert seen["output_config"] is None, "a model the Task names runs at its own default effort: %r" % seen


def test_a_process_teammate_works_in_its_own_worktree_that_leaving_removes(bin_path):
    if os.name == "nt":
        raise SkipTest("process teammates are POSIX-only")
    writes = _sse([("text", "writing"), ("tool", ("Write", {"file_path": "member.txt", "content": "from the member"}))])
    with _Providers(LEAD_TURNS_WITHOUT_A_MESSAGE, (writes, TEAMMATE_TURN)) as providers:
        env, project = _workspace(providers.origin, True)
        run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                       wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams", "--teammate-mode", "process"])
        bodies = list(providers.teammate_bodies)
    assert len(bodies) >= 2, "the teammate never ran its Write: %d requests" % len(bodies)
    results = [block for message in bodies[1]["messages"] if isinstance(message.get("content"), list)
               for block in message["content"] if block.get("type") == "tool_result"]
    assert results and not results[-1].get("is_error"), "the teammate's Write failed: %r" % results
    written = json.dumps(results[-1])
    assert re.search(r"/worktrees/route-team-worker-[0-9a-f]{8}/member\.txt", written), "the teammate wrote outside its worktree: %s" % written
    assert not os.path.exists(os.path.join(project, "member.txt")), "the teammate wrote into the lead's working tree"
    _assert_worktree_gone(env, project)


def _worktree_run(bin_path, env, project, providers):
    run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                   wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5"],
        term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
        extra_args=["--preset", "a", "--agent-teams", "--teammate-mode", "process"])


def test_a_process_teammate_starts_again_under_the_same_name_in_the_same_repository(bin_path):
    if os.name == "nt":
        raise SkipTest("process teammates are POSIX-only")
    writes = _sse([("text", "writing"), ("tool", ("Write", {"file_path": "member.txt", "content": "again"}))])
    with _Providers(LEAD_TURNS_WITHOUT_A_MESSAGE, (writes, TEAMMATE_TURN)) as first:
        env, project = _workspace(first.origin, True)
        _worktree_run(bin_path, env, project, first)
        assert first.teammate, "the first teammate never ran"
        first_bodies = list(first.teammate_bodies)
    first_path = re.search(r"/worktrees/route-team-worker-[0-9a-f]{8}/", json.dumps(first_bodies[1]["messages"])).group(0)
    with open(os.path.join(project, "fresh.txt"), "w") as f:
        f.write("FRESH-AT-HEAD\n")
    subprocess.run(["git", "-C", project, "add", "fresh.txt"], check=True)
    subprocess.run(["git", "-C", project, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    "commit", "-q", "-m", "after the first teammate"], check=True)
    reads = _sse([("text", "reading"), ("tool", ("Read", {"file_path": "fresh.txt"}))])
    with open(os.path.join(env["HOME"], ".metacodes", "config.json")) as f:
        config = json.load(f)
    with _Providers(LEAD_TURNS_WITHOUT_A_MESSAGE, (writes, reads, TEAMMATE_TURN)) as second:
        for provider in config["custom_providers"].values():
            for channel in provider["channels"]:
                channel["base_url"] = second.origin + channel["base_url"][channel["base_url"].rindex("/"):]
        with open(os.path.join(env["HOME"], ".metacodes", "config.json"), "w") as f:
            json.dump(config, f)
        _worktree_run(bin_path, env, project, second)
        bodies = list(second.teammate_bodies)
    assert len(bodies) >= 2, "the teammate did not start again under the same name: %d requests" % len(bodies)
    results = [block for message in bodies[1]["messages"] if isinstance(message.get("content"), list)
               for block in message["content"] if block.get("type") == "tool_result"]
    written = re.search(r"/worktrees/route-team-worker-[0-9a-f]{8}/", json.dumps(results[-1]) if results else "")
    assert written, results
    assert written.group(0) != first_path, "the second teammate reused the first one's worktree"
    assert len(bodies) >= 3, "the second teammate never read the new commit: %d requests" % len(bodies)
    read = [block for message in bodies[2]["messages"] if isinstance(message.get("content"), list)
            for block in message["content"] if block.get("type") == "tool_result"]
    assert read and "FRESH-AT-HEAD" in json.dumps(read[-1]), "the second teammate's worktree is not at the current HEAD: %r" % read
    _assert_worktree_gone(env, project)


def test_a_teammate_sends_the_auth_header_its_lead_route_uses(bin_path):
    auth = {"kind": "custom_header", "header": "X-Relay-Token", "value_prefix": "Token "}
    with _Providers(LEAD_TURNS_WITHOUT_A_MESSAGE) as providers:
        env, project = _workspace(providers.origin, True, auth)
        run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                       wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams"])
        lead, teammate = list(providers.lead), list(providers.teammate)
    assert lead and lead[0]["headers"].get("x-relay-token") == "Token sk-a", lead[0]["headers"]
    assert teammate, "the teammate sent no request"
    for seen in teammate:
        assert seen["headers"].get("x-relay-token") == "Token sk-a", "the teammate lost its lead's auth header: %r" % seen["headers"]
        assert "authorization" not in seen["headers"], "the teammate sent a bearer token: %r" % seen["headers"]


def _assert_worktree_gone(env, project):
    worktrees = os.path.join(env["HOME"], ".metacodes", "worktrees")
    left = [name for name in (os.listdir(worktrees) if os.path.isdir(worktrees) else []) if name.startswith("route-team-worker")]
    assert not left, "leaving kept the teammate's worktree: %r" % left
    listed = subprocess.run(["git", "-C", project, "worktree", "list"], capture_output=True, text=True, check=True).stdout
    assert "route-team-worker" not in listed, "git still lists the teammate's worktree: %s" % listed
    branches = subprocess.run(["git", "-C", project, "branch", "--list", "teammate-worker*"], capture_output=True, text=True, check=True).stdout
    assert not branches.strip(), "leaving kept the teammate's empty branch: %s" % branches


def test_a_teammate_that_cannot_start_is_reported_to_the_lead_with_the_reason(bin_path):
    if os.name == "nt":
        raise SkipTest("process teammates are POSIX-only")
    with _Providers(LEAD_TURNS_WITHOUT_A_MESSAGE) as providers:
        env, project = _workspace(providers.origin, True)
        with open(os.path.join(env["HOME"], ".metacodes", "worktrees"), "w") as f:
            f.write("not a directory")
        raw = run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                             wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5"],
                  term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
                  extra_args=["--preset", "a", "--agent-teams", "--teammate-mode", "process"])
        bodies = list(providers.lead_bodies)
        teammate = list(providers.teammate)
    assert not teammate, "a teammate whose worktree failed ran anyway: %r" % teammate
    screen = raw.decode("utf-8", "replace")
    assert "Teammate worker was not started:" in screen, "the screen does not say the teammate did not start"
    told = json.dumps(bodies[-1]["messages"][-1])
    assert 'state=\\"failed\\"' in told and "teammate was not started" in told, "the lead was not told: %s" % told
    assert "worktrees" in told, "the lead was not told why: %s" % told


def test_a_teammate_of_a_cleared_session_is_not_reused_by_the_next_lead(bin_path):
    cycle = [LEAD_TURNS[0], LEAD_TURNS[1], LEAD_TURNS[3], LEAD_TURNS[4]]
    second = [_sse([("text", "making team"), ("tool", ("TeamCreate", {"name": "route-team", "description": "tty"}))]),
              LEAD_TURNS[1], _sse([("text", "SECOND-LEAD-ENDED")]), _sse([("text", "SECOND-LEAD-SAW")])]
    with _Providers(cycle + second) as providers:
        env, project = _workspace(providers.origin, True)
        run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                       wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:0.5",
                       "type:/clear", "key:enter", "sleep:1.0",
                       "type:again", "key:enter", wait_for("SECOND-LEAD-ENDED", 30), "sleep:0.5",
                       wait_for("SECOND-LEAD-SAW", 30), "sleep:0.5"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams"])
        bodies = list(providers.teammate_bodies)
        lead = list(providers.lead)
    assert len(bodies) == 2, "expected one teammate request per lead session, got %d" % len(bodies)
    assert len(bodies[1]["messages"]) == 1, "the second lead's teammate kept the first one's history"
    assert len(lead) >= 8, "the second lead was not woken by its own teammate: %d requests" % len(lead)


def _tool_results(body):
    return [block for message in body["messages"] if isinstance(message.get("content"), list)
            for block in message["content"] if block.get("type") == "tool_result"]


def test_a_message_the_lead_sends_in_the_turn_that_asks_for_a_teammate_reaches_it(bin_path):
    with _Providers(LEAD_TURNS) as providers:
        env, project = _workspace(providers.origin, True)
        run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                       wait_for("LEAD-SAW-TEAMMATE", 30), "sleep:3"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams"])
        lead_bodies = list(providers.lead_bodies)
        teammate_bodies = list(providers.teammate_bodies)
    sent = [result for body in lead_bodies for result in _tool_results(body) if "SendMessage" in json.dumps(result) or "delivered" in json.dumps(result)]
    assert sent and not any(result.get("is_error") for result in sent), "the lead's SendMessage failed: %r" % sent
    assert len(teammate_bodies) >= 2, "the teammate never took the lead's message: %d requests" % len(teammate_bodies)
    assert "please answer" in json.dumps(teammate_bodies[-1]["messages"]), "the teammate's next request lacks the message"


def test_a_message_the_lead_sends_after_the_teammate_reported_starts_its_next_turn(bin_path):
    asks = _sse([("text", "asking again"), ("tool", ("SendMessage", {"to": "worker", "message": "SECOND-QUESTION"}))])
    turns = [LEAD_TURNS[0], LEAD_TURNS[1], LEAD_TURNS[3], asks, _sse([("text", "LEAD-ASKED-AGAIN")]),
             _sse([("text", "LEAD-SAW-SECOND")])]
    with _Providers(turns) as providers:
        env, project = _workspace(providers.origin, True)
        run(bin_path, [READY, "type:go", "key:enter", wait_for("LEAD-TURN-ENDED", 30), "sleep:0.5",
                       wait_for("LEAD-ASKED-AGAIN", 30), "sleep:0.5", wait_for("LEAD-SAW-SECOND", 30), "sleep:0.5"],
            term_size=(ROWS, COLS), env=env, base_url=None, cwd=project, per_key_drain=0.05,
            extra_args=["--preset", "a", "--agent-teams"])
        teammate_bodies = list(providers.teammate_bodies)
        lead = list(providers.lead)
    assert len(teammate_bodies) >= 2, "the teammate did not run again: %d requests" % len(teammate_bodies)
    assert "SECOND-QUESTION" not in json.dumps(teammate_bodies[0]["messages"])
    assert "SECOND-QUESTION" in json.dumps(teammate_bodies[-1]["messages"]), "the teammate's next request lacks the later message"
    assert len(lead) >= 6, "the lead was not woken by the second report: %d requests" % len(lead)


def test_a_process_teammate_in_its_worktree_has_the_leads_skills_but_not_the_mcp_servers_started_in_the_leads_checkout(bin_path):
    if os.name == "nt":
        raise SkipTest("process teammates are POSIX-only")
    mock_mcp = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))),
                            "zig-out", "bin", "mock_mcp_server")
    if not os.path.exists(mock_mcp):
        raise SkipTest("no mock_mcp_server (zig build test:harness first)")
    with _Providers(LEAD_TURNS) as providers:
        env, project = _workspace(providers.origin, True)
        config_path = os.path.join(env["HOME"], ".metacodes", "config.json")
        with open(config_path) as f:
            config = json.load(f)
        config["mcpServers"] = {"wt": {"command": mock_mcp}}
        with open(config_path, "w") as f:
            json.dump(config, f)
        skill = os.path.join(project, ".claude", "skills", "lead-only-skill")
        os.makedirs(skill)
        with open(os.path.join(skill, "SKILL.md"), "w") as f:
            f.write("---\nname: lead-only-skill\ndescription: LEAD_ONLY_SKILL_DESCRIPTION\n---\nDo it.\n")
        _worktree_run(bin_path, env, project, providers)
        bodies = list(providers.teammate_bodies)
    assert bodies, "the process teammate sent no request"
    first = json.dumps(bodies[0])
    assert "mcp__wt__echo" not in first, "the teammate in its worktree was given MCP servers that run in the lead's checkout"
    assert "LEAD_ONLY_SKILL_DESCRIPTION" in first, "the teammate in its worktree does not see the lead's skills"
    _assert_worktree_gone(env, project)
