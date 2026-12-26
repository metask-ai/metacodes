# AgentCore SDK

This directory contains source-free host bindings for the experimental AgentCore
C ABI v1 revision 39.

The negotiated Session Control table is 192 bytes. Its optional `initialize` slot takes a
separate 48-byte SessionInitializeConfigV1 referencing exactly one existing
create/restore config. It can copy the full public Goal document without changing
identity or usage. `restore_transcript: 1` binds a checkpoint's committed history
to the existing recording/paging service. Recording restore accepts complete history from `export_state` (schema 2) or
`export_increment` (schema 3). For incremental saves, pass the last committed
digest and retain the returned prefix length of the previous message stream.
The original discovery profile retains its 144-byte Control table. Probe the tail
before calling it. Python and Node creation accept a canonical document string as
`initial_goal_json` and `initialGoalJson`; empty uses their existing creation path.
Product files are read and converted by the host. See the normative ABI's
"State initialization and restored recording" for validation, ownership and I/O.

Scheduled `jobs.list` / `describe` / `cancel` JSON includes `dynamic_wakeup`:
true for a dynamic wakeup, false for ordinary one-shot and recurring tasks.
Use the existing cancel slot with that ID. Older libraries omit the field;
retain unknown rather than defaulting to false. Zig provides
`protocol.decodeScheduledJob` with `?bool`. Rust raw JSON consumers should use
`Option<bool>`; Python `row.get("dynamic_wakeup")` retains `None`, and Node
`row.dynamic_wakeup` retains `undefined`. No ABI layout or table slot changes.

Agent job JSON likewise includes `current_tool` and `current_tool_input`, the
existing bounded UTF-8 snapshots. Empty strings mean a known empty action;
missing fields from an old library remain unknown. Zig's `decodeAgentJob`
uses optional strings; Rust raw JSON uses `Option<String>`, Python uses
`row.get(...)`, and Node preserves `undefined`. Finished jobs keep their last
action, so renderers check status before displaying activity. The input is a
96-byte preview and may be truncated JSON.

The Session task ledger is available through `jobs.list_tasks` (Zig
`api.jobs().listTasks()`, Rust `api.jobs().list_tasks()`, Python
`session.list_tasks()`, Node `session.listTasks()`). It returns an owned
`{"tasks":[...]}` snapshot, including progress and completion metadata, and can
be read during a Run or from a callback.

`jobs.stop_all` stops and joins a Session's background work while keeping its
history, task ledger and job records readable until `session.destroy`. Zig
exposes `api.jobs().stopAll()`, Rust `api.jobs().stop_all()`, Python
`session.stop_background_work()` and Node `session.stopBackgroundWork()`.
Call it after synchronous work returns; a concurrent Run returns `BUSY`.

Session callbacks append a zero-defaulted `flags` word: diagnostics and other
extended events can be enabled independently. Python uses `diagnostic_events`
and `extended_events`, Node `diagnosticEvents` and `extendedEvents`.
`CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` lets background sub-agents call Host
tools (Python `background_host_tools` and Node `backgroundHostTools` default to
on). Pump
`session_control.poll_events` while idle for completed agents and coalesced
task changes. These events have a null RunContext; mode changes arrive during
the mode mutation. Python exposes `session.poll_events()`, Node
`session.pollEvents()`, and the Zig/Rust Session Control bindings expose the slot.
Session listeners receive idle observations; Run listeners receive only that
Run’s events, including when Node delivers a queued idle observation after the
next Run starts.

With the teamwork preview enabled, the Session listener also receives
`teamwork_snapshot` (the initial board) and `teamwork_event` (a change and
the resulting board). Interview observations arrive during the driving ABI
call. After approval, poll while idle to receive the initial board followed
by worker changes. In Zig switch on the two `protocol.CoreEvent` tags. Rust
hosts reading the callback JSON can match the same keys. Python listeners
can select `event["teamwork_snapshot"]` or `event["teamwork_event"]["snapshot"]`;
Node listeners can select `event.teamwork_snapshot ?? event.teamwork_event?.snapshot`.
See the [four source-free examples](fixtures/agentcore-teamwork-events-v1.jsonl).

Hosts can cancel a blocking interview by run ID using `teamwork.abort_interview`. Read `jobs.list.teamwork` for the pending proposal and the liveness of workers started by this Session.

For mixed interactive input, append text or ordered text/image parts with
`session_control.append_input`, then run `RUN_INPUT_CONTINUE_HISTORY` (5) once.
Python provides `append_input`/`continue_history`, Node
`appendInput`/`continueHistory`. This adds no placeholder user record.
Optional synchronous `has_pending_input` (Python) / `hasPendingInput` (Node)
callbacks peek at Host input during the background-job wait, carry the current
Session/Run IDs, and return a bool. They must leave commands queued for the
Host. Enable that wait through `set_run_policy`/`setRunPolicy` with
`background_job_notifications: true`; the probe defaults to unset.

- `metask/agentcore.h` — normative C11/C++17 layout declarations;
- `zig/` — typed Zig consumer bindings;
- `rust/` — Rust sys bindings and build integration;
- `python/` — the `metacodes` Python package: a ctypes binding over the shared
  library with a high-level Runtime/Session API, Python tools, events and
  permission handling ([python/README.md](python/README.md));
- `node/` — the `metacodes` Node package: a Node-API addon over the shared
  library with the same API shape for JavaScript ([node/README.md](node/README.md));
- `VERSION` — AgentCore's own SemVer version, distinct from the main project's
  and from the ABI revision. Every package carries it; AgentCore is released on
  its own under `agentcore-vX.Y.Z` tags, and `agentcore-releases.json` maps each
  release to its ABI revision and to the tag that built it
  ([doc/RELEASE_AUTOMATION_DESIGN.md](../doc/RELEASE_AUTOMATION_DESIGN.md) §2a);
- `CHANGELOG.md` — AgentCore's changes and migration steps. A change a Host can
  see adds a fragment file under `sdk/changelog.d/`.

Do not copy individual files into a release. Consume the complete generated bundle
including `bin/metacodes-runner[.exe]`, the headless runner built from the
bundle's source commit with the release layout. The existing build graph
stages its pinned TinyKG client and daemon with their provenance receipts in
`vendor/tinykg/`, alongside the filesystem helper and ripgrep in `bin/`.
Linux and Windows also carry the existing pinned BusyBox in `bin/`.
Redistribute the licenses in `licenses/` and the complete relative layout;
every shipped file is covered by the manifest and archive hash. The Lean
governance checkers remain separate optional executables for AgentCore hosts.
The runner reports the main-project version from that commit; `sdk/VERSION`
continues to identify the AgentCore bundle.
A release also has a separate `agentcore-runner-<version>-<target>` archive for
testing and evaluation
([doc/HEADLESS_RUNNER.md](../doc/HEADLESS_RUNNER.md#the-separate-runner-archive)).

Validate the bundle's manifest, hashes, target, ABI version, exact 144-byte root, all
fifteen mandatory typed tables, function slots, and reserved fields. Pin the bundle
in a lock entry, per platform: a formal release by its version, any commit of
`main` or of a `release/X.Y` maintenance branch by its commit, whose development
bundle `.github/workflows/agentcore-dev.yml` publishes for 90 days.
`python3 scripts/agentcore_release.py lock --commit <commit> --target <target>`
prints the entry; `fetch-bundle --lock <file> --out <dir>` downloads the bundle,
accepts it only at the locked SHA-256, ABI revision, target and commit or
version, and unpacks it. A patch version keeps the ABI revision, a minor may
move it with migration notes, and while ABI v1 is experimental the match is
exact ([doc/RELEASE_AUTOMATION_DESIGN.md](../doc/RELEASE_AUTOMATION_DESIGN.md)
§2b, §4). Revision 33 is
the Agent Runtime surface; it does not expose an independent Completion client.
`RuntimeConfigV1.settings` (Revision 30) hands the library the process settings
a Host resolves at startup: log level, module filter, log file and whether the
library may write its log to stderr, the state root, the model price table, the
install layout and the SIGPIPE policy. They are process-wide: the first create
that passes them applies them, and a later create may only repeat them.
The Runtime table's `lock_process_spawn` and `unlock_process_spawn` are the
library's process-wide child-process serial lock: a Host that creates child
processes itself holds it from creating a child's pipes or inheritable handles
until it has closed its copies of the child's ends.
`RuntimeConfigV1.preview` is one `PREVIEW_*` bit per preview feature. The header
names the spellings of each permission mode, and every SDK parses them the same
way (Zig `PermissionMode.parseName`, Python `permission_mode_code`, Node
`permissionModeCode`, Rust `permission_mode_code`).
`SessionCreateConfigV1.new_session_id` selects a fresh Session's id. The Python
and Node constructors accept it as `new_session_id` and `newSessionId`,
respectively. An empty string uses a generated id; an id already open in the
same Runtime is `LOGICAL_SESSION_CONFLICT`. These constructors keep their
existing non-persistent behavior.
`SessionCreateConfigV1.prompt_profile` edits the named system-prompt sections
(replace the identity, add Host sections; governance sections stay locked) and
is frozen into the Session and its checkpoints; `session_control->set_prompt_profile`
replaces it while idle. `RunOptionsV1.context_blocks` adds volatile Host facts to
one Run as user-role context instead of system-prompt text, for a Text,
Multimodal or Skill invocation Run alike.

All four SDKs admit `ListMcpResourcesTool` and `ReadMcpResourceTool` through
their existing `builtin_tools` and `allowed_tools` lists. With a Host MCP
connector, select a tool from each server whose resources the Session may
read; other Runtime servers remain inaccessible. Results use the shared CLI
tool implementation. Remote errors retain the connection's profile: typed
diagnostics for catalog connections, existing CLI handling for configured clients.
There is no new layout or SDK method.
The same lists admit `EnterWorktree` and `ExitWorktree`; their stack and
working root belong to the Session, and they leave the process cwd unchanged.
`mcp->connect_configured` explicitly loads the CLI configuration: Zig
`McpApi.connectConfigured`, Rust `McpApi::connect_configured`, Node
`Runtime.connectConfigured`, Python `Runtime.connect_configured`. Repeated calls
retry unconnected or changed servers; `server` selects a forced reconnect,
and a pending connect returns `BUSY`. Enable `configured_mcp` on Sessions of
that workspace, with no catalog MCP selection. Runs and background agents
retain their connection snapshots across reconnects.

Background and `TaskBatch` agents deny calls requiring Host approval; allowed
calls and `jobs` cancellation remain available. A Teamwork interview must
return before its Session can be released and cannot currently be cancelled
through the ABI. Configuration MCP state is shared by Sessions in one Runtime.

`session_control->update_permission_mode` changes an existing Session's
permission mode in place while idle: same handle and Conversation, a new policy
generation, every Session grant revoked; `describe` reports `permission_mode`.
`session_control->rewind_to_user_message` (Revision 27) edits and reruns while
idle: it drops the user message at a 1-based position (the numbering of
`describe`'s `conversation.message_count`) and everything after it, and the
next Run's input takes its place; a position it cannot rerun from is refused
with `MESSAGE_POSITION_OUT_OF_RANGE`, `NOT_USER_MESSAGE` or
`MESSAGE_POSITION_COMPACTED` and changes nothing. Only the Conversation
changes, and a checkpoint exported afterwards holds the edited one.
`session->update_credential` replaces a Session's provider credential in place,
idle or during a Run, from any thread or callback: every request sent afterwards
(later turns, retries, compaction, Skills, tool providers, requests still
waiting for a connection) carries it, a request already sent keeps the old one, and provider,
scheme, `base_url` and model stay; refusals keep the previous credential.
`session->submit_input` hands the active Run more user text from any thread or
callback; the Run appends it at its next turn boundary and reports each
adoption as `input_adopted`, and `RunResultV1.input_accepted_count` /
`input_adopted_count` reconcile every submitted input on every return.
A Run that stops with `STOP_API_ERROR` delivers one `model_error` event before
its terminal `run_state`: category, the upstream's code and type passed through
verbatim, a redacted displayable message, HTTP status, request id and retry
guidance (`unknown` when it cannot be determined). The SDKs do not interpret the
code; deciding "ask for funds" or "reauthenticate" from it is the Host's.
A Run whose Session's route leaves out some of the `set_run_policy`
`request_overrides` (Anthropic Messages takes none of `temperature`, `top_p`,
`prompt_cache_key`, `parallel_tool_calls` and `response_format`; Bedrock
Converse has no `response_format`) delivers one `request_overrides_unsent`
event, `{"fields","protocol","message"}`, before its first request, and only
when that set changed since the Session last reported it.
Every model request is sent once more by itself when its stream broke off
without an answer (a stall, a dropped connection, a stream that ended before
its stop reason) and no tool call had started (#461);
`RunOptionsV1.stream_retry_budget` (Revision 29, 0 to
`MAX_STREAM_RETRY_BUDGET_V1` = 8, default 0) lets a Run send such a request
again more times, after a started tool call too. A server's error and a local
decode failure are never re-sent. Each re-issue of an attempt that showed
output tells the Host what to take back: the attempt's segment closes
`discarded`, `thinking_discarded` names the thinking it showed (by that
segment's `index`), and `retry_notice` announces the next attempt, which
follows a short backoff that an abort ends.
`skill->resolve_catalog` merges the default `.agents/skills` sources with up to
64 Host-registered sources. Their source priorities (`SkillSourceV1.priority`,
`SkillCatalogQueryV1.default_user_source_priority` and
`default_workspace_source_priority`, all 0 by default) rank same-scope sources
that define one Skill name: the higher one wins instead of both becoming a
`source_conflict`. Workspace still beats User, and a tie at the top still
conflicts.
`session_run_input` accepts text, typed Skill, and multimodal inputs; a
`RUN_INPUT_MULTIMODAL` Run submits an ordered `RunInputPartV1` array of text and
base64 image parts, preflighted against the Session model's image capability.
Every Run's context leads with today's date and time zone unless the Host
supplies its own `currentDate` block or sets `RunOptionsV1.time_context_code`
to `TIME_CONTEXT_OFF`; `TIME_CONTEXT_UTC_OFFSET` dates the Run in
`utc_offset_minutes` instead of the process's zone.
`SessionHostConfigV1.model_capabilities` lets the Host declare which of its
models take image input and, through `ModelCapabilityV1.profile`
(`ModelProfileV1`, Revision 32), each model's input window and output limit; a
declaration outranks the built-in model-family table, its limits outrank
`<state root>/models.toml` and the provider's listing, it holds across
`set_model`, `set_route` and restore, and `describe` reports the answer with
its source and the limits in effect. An image Run for a model nothing covers is refused as
`IMAGE_INPUT_CAPABILITY_UNKNOWN` (29), distinct from `IMAGE_INPUT_UNSUPPORTED`
(28).
`session_control->set_route` takes an optional `web_search` object, the
search backend the built-in `WebSearch` tool sends its request to (an
Anthropic Messages endpoint, with its own model and key unless it is on the
route's origin); with it every provider offers `WebSearch`, and `describe`
reports it without the key. The Node `webSearch` and Python `web_search`
Session options and the Zig `SetRouteRequest` write it.
The `goal` table gives a Session one objective with an optional token budget:
`get` writes it as JSON, `set` replaces it, `update` changes objective, budget
and status together or not at all, and `clear` removes it. A
`RUN_INPUT_GOAL_CONTINUATION` Run, whose input the runtime writes from the
goal, works toward it; every Run that begins on an active goal is charged to
it, `goal_updated` events report the budget running out and each Run's
settlement, and checkpoints carry the goal. Refusals are `GOAL_CONFLICT` (30).
The `team` table gives a Session its host-scheduled team (issue #277): with
`RuntimeConfigV1.enable_teams` the team tools (`TeamCreate`, `TeamDelete`,
`SendMessage`, `SpawnTeammate`) enter the catalog and a lead or member Session
carries a `SessionHostConfigV1.team`. `describe` writes the roster and pending
spawn requests as JSON; `poll` takes the lead's next queued input, marked read.
AgentCore runs no teammate threads — the Host creates the member Sessions a
lead's pending spawns name.
`SessionHostConfigV1.protocol_kind_code` is provider-scoped: zero preserves the
provider default, while OpenAI may explicitly select
`OPENAI_PROTOCOL_RESPONSES`. Pair it with `provider_kind_code`, the full endpoint
override in `base_url`, and the Session model; no URL/model inference occurs,
and a `base_url` ending in another protocol's endpoint path (`OPENAI_PROTOCOL_RESPONSES`
with `…/chat/completions`, Anthropic with `…/responses`) is refused as
`INVALID_ARGUMENT` by create, restore and `set_route`.
Hosts that load a library at run time (Python `ctypes`, Node FFI, JNA, .NET
P/Invoke) use the bundle's shared library (`lib/libmetask_agentcore.so`,
`.dylib`, or `metask_agentcore.dll`) and resolve `metask_agentcore_get_api`;
`shared_library` in `manifest.json` records its digest-pinned path, load name
and needed system libraries.
Build and exercise a native bundle with:

```sh
zig build agentcore:gate -Dtarget=<native-target> -Doptimize=ReleaseSafe
```

Normative semantics and the support matrix are in
[`doc/AGENTCORE_BINARY_ABI.md`](../doc/AGENTCORE_BINARY_ABI.md).

## Per-Run host policy

Revision 30's optional `session.run_input_constrained` tail accepts an owned
policy overlay and request gate without changing the 40-byte RunOptions or
88-byte callbacks. Missing fields inherit; nullable policy fields clear with
null; explicit false disables boolean flags. `allowed_tools` only narrows the
existing tool/permission policy. Session policy and checkpoint state stay intact.

Python: `session.run("task", constraints={"allowed_tools": ["Read"]},
request_gate=lambda bound: bound["max_input_tokens"] < remaining)`.
Node: `session.run('task', { constraints: { allowed_tools: ['Read'] },
requestGate: bound => bound.maxInputTokens < remaining })` (token bounds are
bigints). The callbacks must return synchronous bools. Exceptions fail closed.
For leased Node background work, await `stopBackgroundWorkAsync`/`closeAsync`
before closing the Runtime, allowing JS to answer callbacks during join.

Zig `RequestGateLease` and Rust `RunConstraints::with_request_gate` retain a
heap/Arc context for background children; release/drop the caller's owner after
the synchronous entry returns. A raw C context must live until its paired
release. See the [binary contract](../doc/AGENTCORE_BINARY_ABI.md#per-run-constraints-revision-32)
for exact field, validation and thread semantics. Sources and evaluation budget
accounting remain Host choices; the kernel applies the existing request gate
and tool ceilings at their original execution boundaries.

## Stopping a shell command

Revision 32's extension profile appends a second optional Session slot,
`session.abort_shell`, at offset 80 (the table is 88 bytes; discovery argument
1 still returns the 72-byte table). Each binding reads an optional slot only
when the table reaches that slot's end offset (80 for
`run_input_constrained`, 88 for `abort_shell`) and the slot is non-null. A
`run_shell` request that carries `"operation_id"` can be stopped from another
thread with `abort_shell(operation_id)`; its result then carries
`"interrupted":true`. `OK` only means the signal reached the running command,
so show the `run_shell` result, not the abort status. Zig:
`api.session().abortShell()`; Rust: `api.session().abort_shell()`; Python:
`session.abort_shell(operation_id)`; Node: `session.abortShell(operationId)`.
The Python and Node clients do not bind `run_shell` yet, so they cannot send
a command with an `operation_id`, and their `abort_shell` has nothing to stop
until they do; the Zig and Rust bindings expose both.
See the [binary contract](../doc/AGENTCORE_BINARY_ABI.md#shell-abort-revision-32).
