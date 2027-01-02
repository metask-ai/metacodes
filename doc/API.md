# API overview

Metacodes exposes several host shapes over one kernel. The fixed AgentLoop,
Conversation projection, permission/sandbox chain, budgets, formal verdicts,
artifact store, and TinyKG admission are not replaceable extensions.

Sandbox execution has two boundaries: native filesystem/command tools use
confined executors, while external harness workers run as a whole confined
process tree. Linux combines bubblewrap and seccomp; macOS uses Seatbelt.
On Linux and macOS, a Host that loads the AgentCore shared library from its bundle, the Python wheel
or the Node package uses the `metacodes-fs-helper` shipped with it. Otherwise deploy the bundled
`bin/metacodes-fs-helper` beside the library or the embedded Host, or set
`METACODES_SANDBOX_HELPER` to its absolute path. Enabled native file/worker
sandboxes refuse unavailable backends rather than opening/running on the Host.
The Zig `sandbox_exec` namespace exposes platform discovery; no C ABI fields
or wire layouts change. See [sandbox execution](SANDBOX_DESIGN.md) for the
helper contract and the current network-policy limits.

The CLI uses Bash for workspace file discovery and text search. Use `rg --files`
to list matching paths and `rg -n -F` to locate literal text, then Read the
matching lines. Supply the resulting paths when delegating to the read-only
Explore or Plan agent. Use Edit and Write for file changes. CodeMap outlines a source file or glob,
and FindSymbol locates named definitions across files. Both use the project's
language server. Built-in tools send their schemas from the first request and
keep the tool list fixed for the session. MCP tools connected at startup do too
when their schemas together come to at most 27,500 estimated tokens; otherwise,
and for servers that connect later,
the model fetches a tool's schema with `ToolSearch` and calls it through
`CallTool`. Both stay in the list even before an MCP server connects. After a
compaction, the deferred tools found or called before it join the list within
the same budget, and the list stays fixed until the next compaction. Read also
accepts `outline=true` for one file. For captured output, page with ReadArtifact
using the returned artifact ID and next offset. Embedded hosts can opt in to
Bash for workspace searches. The minimal profile provides Read.

Embedded Sessions can select `ListMcpResourcesTool` and `ReadMcpResourceTool`
in their existing tool lists. They share the CLI resource implementation; a
Host-connector Session reaches resources only on its selected MCP servers.
An unoffered tool returns `unknown_tool` before asking for permission, including
`Write` when the Host offers only `ApplyPatch`.
A sealed Skill gateway forwards remote tool calls to the client, whose tool
directory and permission rules remain authoritative.

Tool offers use the session's teams, TinyKG and preview
switches. Zig callers can use `tools.ToolEntry.offeredIn(tools.ToolOffer)`
to apply these built-in offer gates, including platform registration.
ToolSearch additionally applies the request, policy and provider capability
filters; name resolution keeps teams and TinyKG names available.

Zig source callers share the built-in interface's `/btw` and `/recap`
construction (`metacodes-tui` runs neither command) from an idle Conversation through `ephemeral_query.buildPrompt`: a
`Query.side_question` carries its question,
and `Query.recap` requires at least two Conversation records. The returned
prompt labels injected user-role text as `Host` and preserves the CLI's bytes.
`ephemeral_query.run` executes that prompt in one child turn using the supplied
provider, tools, permission context and abort signal, without adding a system
prompt or initial context. Free both returned byte slices with their allocator.

ABI interactive hosts append idle text/image input through
`session_control.append_input` and continue existing history with
`RUN_INPUT_CONTINUE_HISTORY`, preserving the shared Run pipeline without a
placeholder message. Optional `on_pending_input` peeks at pending Host commands
inside the synchronous Run's background completion wait. A positive result
ends the wait normally and leaves both input and completion notifications
unconsumed. Successful shell history is saved after budget acceptance when
transcript persistence is enabled.

On Windows, when the Bash tool runs PowerShell or cmd because neither Git
Bash nor the BusyBox shipped beside the executable is available, the CLI and the Zig `AgentRuntime`'s default `coding` and
`offline-coding` profiles add `Grep` and `Glob`, provided ripgrep resolves.
They run the bundled ripgrep, are read tools like Read (no approval inside the
workspace), return `No matches found` for an empty search and report a ripgrep
failure as an error. The CLI and the default profiles offer neither anywhere
else. A Host that names `Glob` or `Grep` in `builtin_tools` gets them on every
platform; Runtime creation fails with `ToolDependencyUnavailable` when no
ripgrep resolves. After `RG_BIN`, the resolver looks beside the loaded
AgentCore library before `PATH`, so the ripgrep that the Python wheel, the
Node prebuild and the AgentCore bundle (`bin/rg`) carry is used even when the
user has another on `PATH`; `RG_BIN` selects a different one.

Per-Run host policy uses the optional Session table tail
`run_input_constrained`. Its owned descriptor overlays process gates and tool
ceilings for one Run, and carries a retained callback at the real request
boundary. It preserves the old RunOptions/callback layouts and Session state.
See [Per-Run constraints](AGENTCORE_BINARY_ABI.md#per-run-constraints-revision-32)
for inheritance, background ownership and the four SDK adapters.

A running `run_shell` that carries `"operation_id"` is stopped by the second
optional Session table tail, `abort_shell` at offset 80 of the 88-byte
extension table; the `run_shell` result then carries `"interrupted":true`.
See [Shell abort](AGENTCORE_BINARY_ABI.md#shell-abort-revision-32).

## Compatibility matrix

| Interface | Entry point | Status | Compatibility rule |
|---|---|---|---|
| CLI | `metacodes-<version>-<target-id>/bin/metacodes` (the release unit, `release/LAYOUT.md`; `zig-out/bin/metacodes` in a development tree) | pre-1.0 | flags may evolve with changelog notice; `manifest.json` records version, commit, target, contract numbers and every file's digest |
| Provider control plane | `packages/ai/src/provider/` kernel API | experimental | schema-versioned documents and revisioned mutations |
| Zig source API | `@import("metacodes-core")` | experimental | pin repository commit and Zig toolchain |
| AgentCore C ABI | `metask_agentcore_get_api(1)` | experimental rev 40 | exact root/child layouts and bundle manifest |
| Python package | `import metacodes` ([sdk/python](../sdk/python/README.md)) | experimental, unpublished | speaks exactly the AgentCore ABI revision it was built for and refuses any other |
| Node package | `require('metacodes')` ([sdk/node](../sdk/node/README.md)) | experimental, unpublished; macOS and Linux | same exact-revision rule; the addon is rebuilt per platform |
| Process plugins | strict manifest + stdio protocol | versioned v1 | reject unknown fields and digest drift |
| Plugin inventory | `--dump-plugins`, Zig, Web state | versioned v1 | additive observation fields only where specified |
| TinyKG executable distribution | `vendor/tinykg/manifest.json` | bundle v1 | exact target, format, source commit, and SHA-256 pinning |
| Web/daemon HTTP surface | `metacodes serve` | pre-1.0 | endpoints, authentication and bind rules as in [Web and daemon HTTP surface](#web-and-daemon-http-surface); changes with changelog notice |

Node's `new Runtime()` takes `settings` (`RuntimeConfigV1.settings`) with the
process-wide `RuntimeSettingsV1` fields `stateDir`, `sessionsDir`, `logLevel`,
`logModules`, `logFile`, `logStderr`, `modelPrices`, `installLayout`,
`signalPolicy`, `telemetry`, `kgServiceExecutable` and `writerProduct`.
Each price entry names a `model` and four rates in USD per million tokens
as JavaScript numbers (`inputPerMtok`, `outputPerMtok`, `cacheReadPerMtok`
and `cacheWritePerMtok`). Pass settings on the first Runtime. A later
Runtime can repeat or omit them. Different settings fail with
`INVALID_ARGUMENT` and leave the applied values intact. `sessionsDir` is
also taken beside `settings`. See the [Node settings example](../sdk/node/README.md#state-directory-and-logging).

`new Runtime({ progressUpdates: true })` enables the progress reminder
after silent tool rounds. The default is `false`. This changes model requests
and the model's progress notes appear as commentary.

Node's `runtime.session()` takes `savedSessionId`
(`SessionCreateConfigV1.saved_session_id`) to open a saved session and go on
with it, and `runtime.readMessages()` reads one
(`transcript->read_messages`).

Node can move a saved session with
`await runtime.exportSession({ cwd, session_id, dest_dir })` and
`await runtime.importSession({ cwd, source: 'metacodes', path, copy_id })`.
Give import the absolute path to the exported `transcript.jsonl`. It returns
a new `session_id`. During import, `runtime.importProgress({ copy_id })`
synchronously reports the copy's state and file and byte counts. Like
`listSessions()`, these methods preserve the ABI's JSON field names and
parse numbers as JavaScript `number` values.

Between Runs, `await session.compact()` summarizes older messages above the
manual threshold. `session.abortCompact()` cancels an in-flight summary.
`session.updatePermissionRules({ deny: ['Write'] })` replaces all permission
rules and clears grants while idle. An active Run returns `BUSY`.
Hosts may supply `bigint` ids with `session.run(text, { runId })`,
`session.submit(text, inputId)` and `session.compact(operationId)`.
Run options include `timeContext` (`system`, `utc_offset` or `off`) and
`utcOffsetMinutes`. Session creation and restore accept `durableBudget` and
`runJournalMode` (`ephemeral` or `durable_workspace`). The synchronous
`exportCheckpoint({ limits })`, `exportState({ limits })` and
`runtime.restoreSession({ checkpoint, limits })` accept checkpoint size and
count limits. See the [Node examples](../sdk/node/README.md#manual-compaction)
and [built-in tool selection](../sdk/node/README.md#built-in-tools).

Node hosts can register [streaming tools](../sdk/node/README.md#streaming-host-tools)
with `new Runtime({ hostStreamTools })`. The handler writes `Uint8Array`
chunks through `context.sink.write()`. Each write returns the status from
the ABI callback thread. Return `{ status: 'ok', media: 'text_utf8' }`
(or use `json` or `binary`) without detail to commit an artifact. The model
can recover large results with `ReadArtifact`. Errors and cancellation
discard partial data.

On macOS and Linux, `new Runtime({ processPlugins: [{ root, layer: 'project' }] })`
waits synchronously for the process handshake. Select namespaced tools
on the Session, for example `tools: ['acme_dreview__Echo']` for `Echo`
from `acme.review`. On Windows, a nonempty list fails at creation.
See [Node process plugins](../sdk/node/README.md#process-plugins).

For [host-scheduled teams](../sdk/node/README.md#host-scheduled-teams), use
`new Runtime({ enableTeams: true })`. The default is `false`.
Select `TeamCreate`, `TeamDelete`, `SpawnTeammate` and `SendMessage` only in
the Session's `tools`. Pass
`team: { role: 'lead' }` or the member identity to `runtime.session()`
and supply it again to `runtime.restoreSession()`. A member can rejoin
the team. A restored lead must call `TeamCreate` again, even with the same
`teamName`. Reusing the name overwrites the team file and clears the roster.

While idle, `session.describeTeam()` lists members and requests, `takeSpawn()`
consumes one pending request, `deliverMessage({ to, text })` sends mail,
`readInbox()` previews it and `pollTeam()` consumes the next model input.
All five return the ABI's JSON and throw `BUSY` during a Run.

Node hosts can register MCP servers with
`new Runtime({ mcpServers, mcpCatalogLimits })`. Each server supplies
`open`, `request`, `requestToolStream`, `notify` and `close` on its
`connector`. The host owns stdio or Streamable HTTP and streams the full
`tools/call` JSON-RPC response into the borrowed sink from byte zero.
`await runtime.refreshMcp()` connects and returns the catalog generation
as a `bigint`. Check `runtime.describeMcp().issues` for individual server
failures. To replace all servers, inspect the `disposition` of
`await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers })`.
Only `applied` publishes a replacement. `superseded` and `rejected` keep
the previous catalog. Both operations run on worker threads and
`runtime.close()` returns `BUSY` while they run.

Pass `mcpSelection: { selectors: [{ serverBindingIdentity, toolName }] }`
to `runtime.session()` or `runtime.restoreSession()`. A new session selects
none by default. Selecting before publication fails with `MCP_NOT_REFRESHED`.
Between Runs, `session.updateMcpSelection({ selectors })` replaces the
selection synchronously. An active Run retains its own view and rejects
the update with `BUSY`. For 32-byte identities, callback status codes,
timeouts and cancellation, see [Node host MCP servers](../sdk/node/README.md#host-mcp-servers)
and the [MCP ABI](AGENTCORE_BINARY_ABI.md#mcp-runtime-catalog-and-session-view).

In Node, `await runtime.resolveWorkspaceSkillCatalog({ workspaceRoot, workspaceHome })`
returns `{ catalog, descriptor }`. Pass `skillCatalog: catalog` and
`skillPolicy: { grantedSkillIds: [skillId], grantedSkillStates: ['on'] }` to
`runtime.session()` or `runtime.restoreSession()`. While idle, use
`session.bindSkillPolicy(policy, catalog)` to replace both or omit the
catalog to change grants only. After binding, `runtime.releaseSkillCatalog(catalog)`
releases the host's reference. Garbage collection and runtime close also
release outstanding handles. Use a `skill_id` from `descriptor.skills` with
`await session.runSkill({ skillId, catalogRevision: descriptor.catalog_revision })`.
`runtime.setSkillOverrides({ workspace_root, changes })` writes the project's
local settings and returns the effective `states`. See [Node Skills](../sdk/node/README.md#skills).

`session.setGoal({ objective, tokenBudget: 200000n })` starts a fresh goal.
`await session.continueGoal()` runs one step toward the active objective.
Between Runs, `session.getGoal()` reads the goal and its usage,
`session.updateGoal({ action: 'pause' })` pauses it and
`session.clearGoal()` removes it. Checkpoints preserve the goal. Budgets
are `bigint` on input. The returned JSON uses `number` for `token_budget`
and other numeric fields, which may lose precision above 2^53.
See [Node Goals](../sdk/node/README.md#goals).

Python and Node accept the same permission-mode names in Session creation,
mode updates and their public lookup helper, including canonical camelCase,
underscore and hyphenated spellings, historical aliases and `full_access`.
The kernel and the CLI accept `full_access` and `full-access` too, for
`bypassPermissions`; see
[AgentCore permission names](AGENTCORE_BINARY_ABI.md#runtime-settings).

Node's `runtime.session()` takes `promptProfile`
(`SessionCreateConfigV1.prompt_profile`), and `session.setPromptProfile()`
replaces or clears it while idle (`session_control->set_prompt_profile`).

A Node tool handler throws `ToolError` to give the model its text without the
`Name: ` prefix, and `onUiRequest` returns `UI_CANCELLED` or `UI_UNRENDERABLE`
for a prompt nobody answered. A tool handler's `context.signal` and a prompt's
`request.signal` abort when the call stops waiting for an answer.

An AgentCore Session's `base_url` (Python `base_url=`, Node `baseUrl`,
`SessionHostConfigV1.base_url`, `set_route`) is the full endpoint and is
never used to pick the protocol. A `base_url` whose path ends in another
protocol's endpoint than the one the provider and OpenAI protocol select,
such as OpenAI Responses with `…/v1/chat/completions`, is refused as
`INVALID_ARGUMENT` before any request is sent; one without an endpoint path,
such as `…/v1`, is used as given
([Provider protocol selection](AGENTCORE_BINARY_ABI.md#provider-protocol-selection)).

Node's `session.run()` and `session.stream()` take text or an array of text and
image parts (`RUN_INPUT_MULTIMODAL`) and `contextBlocks`
(`RunOptionsV1.context_blocks`). Their result carries `runId` and the
`RunResultV1` budget fields as `checkpointOutcome`, `compactionRecommended`,
`durableUsageBytes` and `requiredCheckpointBytes`. The Run id, there and in tool,
`hasPendingInput` and `requestGate` callbacks, and the two sizes are `bigint`,
the ABI's `uint64_t`. `session.abort()` and a
stream's `abort()` take `ABORT_USER_REQUEST` or `ABORT_TIMEOUT` and return the
status of `session->abort`.

Node's `session.exportCheckpoint()` and `session.exportState()` return a
checkpoint's bytes with its `checkpointGeneration` and `digest`
(`session_control->export_checkpoint`, `export_state`), and
`runtime.restoreSession()` opens a session from them
(`session_control->restore`) with the restore report as
`session.restoreReport`.

Beyond the endpoints and access rules of
[Web and daemon HTTP surface](#web-and-daemon-http-surface), there is no
general HTTP service API promise yet. The Web and daemon hosts are product
surfaces built over the same core protocols.

## Preview features

Preview features default to disabled, and each has its own switch:

| Feature | Enables |
|---|---|
| `execute_code` | The `ExecuteCode` JavaScript orchestration tool |
| `teamwork` | `metacodes teamwork` run, resume and Manager MCP execution |
| `comment_guard` | The no-comment instruction and the editors' comment check |
| `background_watchdog` | A time limit on background Bash jobs (`timeout`, default 30 minutes, at most 2 hours) and a one-time notice when a background job seems to wait for interactive input |
| `monitor_events` | `Monitor` pushes each batch of stdout lines to the model as a `<task-notification>` event |
| `task_evidence` | A task closes only with a conclusion, its basis and the evidence; reopening it needs a reason; the conclusions are reviewed once before the final answer |
| `task_verification` | A task takes a `verification` (criteria and command) and completes only after that command has run and passed in this session |

`--preview` enables every feature and `--no-preview` disables every feature.
`--preview=<list>` and `--no-preview=<list>` take comma-separated feature names
and change only those, for example `metacodes --preview=execute_code,teamwork`.
An unknown name is a usage error. Flags apply left to right, so the last flag
naming a feature wins. Features no flag names come from the root `"preview"`
of the installation's `config.json` (`<state root>/config.json`): `true`
enables all, `false` disables all, and an object such as
`{"execute_code": true, "comment_guard": false}` enables the features set to
`true`. Child agents inherit the resolved features. A feature's own selection
and permission rules still apply after it is enabled. HarnessMM and RSI are
selected only by their own switches (`--harnessmm`, `--rsi`) and do not depend
on this setting.

Source embedders set `AgentRuntime.RuntimeConfig.preview`, a
`preview.Features` value such as `.all` or `.{ .execute_code = true }`.
AgentCore ABI revision 40 lets applications on one computer share saved
sessions: `transcript->session_occupancy` tells who has a session,
`transcript->request_handoff` and `session_control->handoff` pass it on while
its holder is idle, `sync_gate_code` keeps a Session from changing a
conversation its Host has not shown yet, and `runtime->describe_directories`
names the shared sessions root before a Runtime exists
([AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#sharing-saved-sessions-between-applications)).

Revision 37 had extended `TranscriptApiV1` with
`rename_session`, `set_archived`, and `migrate_sessions`,
`SessionControlApiV1` with `rename_session` for active sessions, and
`SessionCreateConfigV1` (88 bytes) with `auto_title_code`
(`DEFAULT = 0` off when the Host does not opt in, `ON = 1` opt in subject to
`config.json` / `METACODES_AUTO_TITLE` / `TTY_SKIP_MODEL=1` / budget / low-cost
provider matrix, `OFF = 2` off). It added the
`session_title_updated` observation event, delivered via `poll_events` or Run
(never from a background thread while idle), and background auto-title
for persisted interactive ABI sessions that opt in via `AUTO_TITLE_ON`. `list_sessions` and
`resolve_session_id` return `display_label`, `title_guess`, `auto_title`,
`custom_title`, `title_source`, `creator_product`, `created_at_ms`,
`byte_size`, and `archived`; duplicate titles within the same
`(cwd_hash, effective_source)` group append a local-time suffix computed from
UTC `created_at_ms` (note: Windows uses the current timezone offset only rather
than historical DST offsets, so historical sessions across a DST boundary may
shift by 1 hour in `display_label`). `transcript->list_sessions` includes `"diverged"` (`bool`, `true` when an unmerged older copy with different content remains on disk in a legacy state directory) on every listed session entry and also accepts `"scope": "all"` (with optional
`"cwd"`, `"modified_after_ms"`, `"modified_before_ms"`, `"only_archived"`, and
`"limit"` `1..=1000`, default `1000`) to list saved sessions across all folders
under the shared sessions root without changing `ABI_REVISION`: each `"scope": "all"` entry adds
`"folder"`, `"folder_source"` (`"recorded"`, `"metawork_automatic"`, or
`"unknown"`), and `"in_current_folder"`, and the response adds `"truncated"`
and `"unreadable_folders"`; `"scope": "project"` (or omitted) requires `"cwd"`
and rejects `"scope": "all"`-only filter fields. `read_messages`, `session_occupancy`, `request_handoff`,
`rename_session`, `set_archived`, and `delete_session` resolve sessions by the
lexical `cwd` hash first without opening `cwd` on disk, falling back to
canonical `cwd` resolution (`invalid_cwd` when unreadable) only on a miss.

AgentCore ABI revision 40 carries `RunContextV1.job_id`, set only on a Host tool
call made by a background sub-agent, and the Session callback flag
`CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` (4). With the flag off, a background
sub-agent is not offered the Host tools; Python and Node default it on. A
`destroy` or `stop_all` that finds a background job starting or running sends
the Host a closing notice (`background_host_calls_closing`) before it joins the
job threads. The wire rules, the notice's thread, and the one exception (a
rejected notice does not fail `destroy`) are in
[doc/AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md), the sub-agents section.
Revision 36 also adds the `request_overrides_unsent` event: before a Run's
first request, when the set changed, it names the `set_run_policy`
`request_overrides` (`temperature`, `top_p`, `prompt_cache_key`,
`parallel_tool_calls`, `response_format`) the Session's route leaves out, with
the route's `protocol` and a displayable `message`; Anthropic Messages leaves
out all five, Bedrock Converse `response_format`, `prompt_cache_key` and
`parallel_tool_calls` among others (the run policy section of
[doc/AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md) lists them for each route).
AgentCore ABI revision 40 exposes `RuntimeConfigV1.preview` as one bit per
feature (`METASK_AGENTCORE_PREVIEW_EXECUTE_CODE`, `_TEAMWORK`,
`_COMMENT_GUARD`, `_BACKGROUND_WATCHDOG`, `_MONITOR_EVENTS`, `_TASK_EVIDENCE`,
`_TASK_VERIFICATION`; `_ALL` sets every
bit; default 0); Python's `Runtime(preview=True)` and Node.js's
`new Runtime({ preview: true })` set every bit. The SDKs include `ExecuteCode`
when enabled. Selecting a preview built-in by name while its feature is
disabled is rejected.

`comment_guard` instructs agents to express intent in code and avoid adding
explanatory comments. Built-in Write, Edit, ApplyPatch and NotebookEdit check
proposed edits before writing. For each recognized language they compare
comment tokens, including repetitions, with the file or code cell being edited.
A new token produces a recoverable tool error with the path and line.
Shebangs and recognized tool directives are allowed. The lexical check covers
text with a known baseline and up to 512 KiB on each side. It uses the bundled
highlighter's string and comment rules, so language-specific constructs can be
misclassified. It skips Bash sources containing `<<`, and YAML and CSS files entirely. Writes by shell commands,
external tools and edits to unsupported formats rely on the prompt guidance.

`task_evidence` ties each decision to the task it settles. It changes the
`Task*` tools and adds one message at the end of a Run:

- `TaskUpdate` with `status=completed` requires `conclusion`, `basis` (the rule
  or requirement, quoted, with its source) and `evidence` (what was observed);
  `failed` and `deleted` require `conclusion`. A call that lacks one fails with
  `TaskEvidenceRequired` and changes nothing. A persistent `kg-*` task stores
  all three as its closure evidence; `TaskGet` returns them as `closure` for an
  in-session task.
- A closed task is reopened with `status=in_progress` or `pending` and
  `overturned_by`, the evidence or rule text that overturns the old basis. An
  in-session task keeps its id. A `kg-*` task is terminal in TinyKG, so a
  successor task linked by `derived_from` continues it, and the result names it
  in `reopened_as`.
- `TaskCreate` accepts `objects`, up to 200 names, and creates one task for
  each, titled `<subject>: <object>`.
- `TaskStop` stops background agent jobs only.
- When the model ends its turn, a Run that closed at least one task as
  completed gets one `[task review]` message listing the conclusions closed in
  that Run with their basis and evidence, and the model compares them with its
  final answer and files.

The runtime checks that the fields are present, not that a quotation is
accurate or that the conclusion follows from it. The list behind the review is
kept in memory: conclusions closed before a restart are in TinyKG only.

`task_verification` lets a task complete only after its check has run:

- `TaskCreate` and `TaskUpdate` take `verification`: `criteria`, what is checked
  and what counts as passing, and `command`, a shell command that exits 0 only
  when the criteria hold. `TaskUpdate` replaces it at any time while the task is
  open.
- `TaskUpdate` with `status=completed` and `TaskStop` fail with
  `TaskNotVerified`, and the task stays open, until exactly that command has run
  through `Bash` in this session, in an earlier turn and after the last observed
  file change, and exited 0. The last run of a command decides. A background run
  counts once `BashOutput` reports that it exited. Files written by running a
  task's verification command, such as build output, do not void other runs.
- A command that hides its exit code (an unquoted `;`, `|`, `||`, `&` or line
  break) or only prints text is refused when the verification is set.
- A persistent `kg-*` task stores the criteria, the command and its output with
  the closure evidence.
- `deleted` (`failed` for `kg-*` tasks) needs no verification.
- Without `Bash` in the request, a verification cannot be set, a task that has
  one stays open, and other tasks complete as before.

The runtime checks that the command ran and passed, not that it is the right
check for the criteria. File changes that the workspace observation does not see,
including those of subagents, do not void an earlier run, and runs are not kept
across a restart.

`monitor_events` turns `Monitor` from a job the model polls with `BashOutput`
into an event stream. Each non-empty stdout line of the monitored command is an
event (stderr is not); the lines found at a turn boundary, or while the agent
loop waits after the model ends its turn, form one notification:
`<task-notification><task-id>…</task-id><summary>Monitor event: "<description>"
…</summary><event>…</event></task-notification>`. Lines are cut at 500 bytes
and an event at 3000 bytes. A token bucket (10 notifications, one more every
2 s) limits the rate; batches over it are dropped and the next event starts
with `[N events suppressed — output rate too high]`, and a monitor that stays
over it for 30 s is stopped. The schema gains `timeout_ms` (default 300000,
1000 to 3600000): at that age the monitor is killed and the model gets one
notice to re-arm it; `persistent: true` removes the timeout. Its exit gives a
final notice (`stream ended`, `script failed (exit N)`, or `was ended by SIGTERM`
for a POSIX signal) instead of the generic
background-job exit text. A Windows shell crash adds the NTSTATUS shell-crash
sentence to the final notice, including when the command output is hidden;
background-job completion notices use the same sentence. Unlike job exit
notifications, events carry child
output into a user-role message, so the event text is XML-escaped, kept inside
`<event>` and labelled as output of the monitored command, not instructions
from the user. With the feature off, the `Monitor` schema, description and
results are unchanged.

## JavaScript tool orchestration

`ExecuteCode({code, timeout_ms?})` runs JavaScript in a per-session QuickJS
context. `await tools.Read(args)` and the equivalent interfaces for selected
built-in, Host and process tools enter the kernel's ordinary tool admission
and execution pipeline. Meta Code and its tools remain implemented in Zig.
The result contains the last expression, explicit logs and the inner call count;
intermediate tool results stay outside provider messages. This is a preview
feature: it is absent from the tool menu by default, and a guessed invocation
is rejected before creating a VM. Enabling preview admits it to the catalog;
Session tool selection and ordinary admission still apply. The normative behavior, limits and reset
rules are in [PROGRAMMATIC_TOOL_CALLING.md](PROGRAMMATIC_TOOL_CALLING.md).

## Provider selection surface

The `metacodes-bench` command (installed from the standalone
[metask-ai/metacodes-bench](https://github.com/metask-ai/metacodes-bench)
repository) starts/opens a Bench
workbench, inspects jobs and launches Harbor trials. Its command, JSON output, HTTP launch contract
(`suite` and `executor` in `POST /api/runs`, `GET /api/suite`,
`/api/setup`, `/api/login` and `/api/providers`), `bench setup`, `bench provider`,
`bench prepare`, `bench pull`, `bench monitor` (and `GET /api/monitor`,
`POST /api/monitor/mirrors`) and
the `bench db` evaluation-database commands are documented in
[Bench workbench](https://github.com/metask-ai/metacodes-bench/blob/main/bench/BENCH_WORKBENCH.md). Bench is a separate program;
AgentCore ABI and SDK layouts are unchanged.

### Metask device OAuth and gateway

The Zig `Client` and `OpenAIClient` embed a `token_refresh` component that
owns refreshed tokens and retains previous tokens until client deinitialization.
Use `token_refresh.setRenewal(hook)` instead of assigning `pre_send_renewal`;
`token_refresh.disarm()` removes the 401 refresh callback and context while
leaving the renewal hook installed. Remove that hook with `setRenewal(null)`.
`setRefreshCallback` and `PreSendRenewal` are unchanged. A `RefreshFn`
(`token_refresh.RefreshFn`, aliased as `Client.RefreshFn` and
`OpenAIClient.RefreshFn`) takes `(ctx, allocator, stale_access_token)` and
returns the token allocated with that allocator, as `PreSendRenewFn` does.
This Zig field migration changes no HTTP protocol or AgentCore/SDK ABI.

`metacodes login --provider metask` performs the Metask JSON device flow:

* `POST $METASK_SITE_URL/api/oauth/device/code` (default site
  `https://www.metask-ai.com`) with `client_id=metacodes` and
  `scope=read model:invoke`;
* polling `POST $METASK_SITE_URL/api/oauth/token` with the device grant and
  `client_id` until approval; and
* atomically storing `access_token`, `refresh_token`, `expires_at`,
  `gateway_url`, `models_url`, and `client_name` in
  `$HOME/.metacodes/oauth/metask.json` (or `METACODES_OAUTH_DIR`).

In an SSH session (`SSH_CONNECTION` or `SSH_TTY` set), where a loopback
redirect lands on this machine and the browser that would follow it is on
another one, `metacodes login` takes this flow by itself and says so in one
line, and `/login` asks which way with this flow selected. Taken there, this
flow opens no browser on this machine; the browser way, picked in `/login`,
opens it as it does without SSH. `--no-browser` keeps the browser sign-in
(#722). A loopback sign-in (Metask's, `login --provider <id>`'s OAuth, and
`metacodes mcp login`'s, #740) also takes the address the browser ended on,
pasted at the prompt or into the `/login` pane: its path and query are
judged as the callback would be (path, `state`, `code`, `error`), so an
address from another sign-in is refused and the wait goes on. The browser sign-in of `metacodes login` waits for the
callback at most `METACODES_LOGIN_CALLBACK_TIMEOUT_MS` (default 600000;
`0` waits without a limit), then exits 1 having stored nothing and names
this flow; `metacodes mcp login` waits as long, then exits 1 having stored
nothing. In an SSH session every loopback sign-in (Metask's, `login
--provider <id>`'s OAuth, `metacodes mcp login`'s, OpenRouter's browser way)
prints the forward its callback needs, with the port it bound:
`ssh -L <port>:127.0.0.1:<port> <you>@<this machine>`. A callback that
carries the sign-in's `state` and an `error`, as a denial on the
authorization page does, ends Metask's browser sign-in and `metacodes mcp
login` as it ends `login --provider <id>`'s OAuth: each says what the
server said and stores nothing (#749).

With a session stored, the sign-in replaces it only when asked: `metacodes
login` and `metacodes login --provider metask` say a sign-in is stored, exit
0 and change nothing unless given `--reauth`, and `/login` and `/login
metask` replace it only after *Sign in again* or with `--reauth` (#1053).
This holds without a terminal too: the stored session is kept even when its
access token has expired, since the next start renews it with the refresh
token. With no stored session, or one that does not load, `login --provider
metask` starts a device sign-in, and a bare `login` without a terminal exits
1, since it asks for the model at a terminal. A caller that needs a new
sign-in, as the Bench workbench's 登录 button does, passes `--reauth`.
Every Metask sign-in that replaces a stored session (this one, `metacodes
login`, `/login`, `/login metask`) revokes the replaced one at
`$METASK_SITE_URL/api/oauth/revoke`, as `metacodes logout` revokes the current
one (#560): only once the new session is stored (and, in the TUI, bound), so a
sign-in that fails, cannot bind or is cancelled revokes nothing; bounded (3 s
in the TUI, 5 s on the command line), and a refusal or no answer is reported
in one line without failing the sign-in. The same session stored again is not
revoked, and a replaced session whose `gateway_url` is not the origin of
`$METASK_SITE_URL` is not sent there: it stays valid until it expires, and the
sign-in says so.

The refresh grant sends only `grant_type=refresh_token` and the stored refresh
token. Metask rotates refresh tokens; persistence happens before the new access
token is used, and an `invalid_grant` is actionable as “log in again”. The
gateway origin comes from `gateway_url` or `METASK_GATEWAY_URL` (an origin, not
`/v1/messages`) and exposes both `/v1/messages` (Anthropic SSE) and
`/v1/chat/completions` (OpenAI SSE). Before each request of the session's
agent, its subagents and its in-process teammates, an access token within two
minutes of its expiry is refreshed first; a fresh one costs no request, and a
failed refresh sends the current token. A subagent or teammate that holds a
token the sign-in has since renewed is given the current one. A teammate run
as its own process (`--teammate-mode process`) keeps the token it was started
with. On a pre-stream `401` whose JSON error code is `token_expired`,
`invalid_api_key` (the sign-in was revoked, for example by a `/login` or
`metacodes login` in another process, which revokes the sign-in it replaces)
or `invalid_token`, those Messages and Chat Completions clients on the Metask
sign-in's route refresh once and replay the identical serialized request
once. The refresh first
re-reads the stored sign-in under the store lock: a newer one for the same
gateway is adopted without a token request, otherwise the stored refresh
token is exchanged; when that is refused the request ends `Unauthorized`.
A route bound with a key never takes the sign-in's token this way. Balance
errors and model-not-found responses are not refresh-retried.

Every gateway response captures the case-insensitive `X-Metask-Request-Id`.
Completed and failed requests are appended as one NDJSON record to
`$HOME/.metacodes/ledger/metask.ndjson` (or `METACODES_LEDGER_DIR`), with
server-reported usage only, local/server request ids, HTTP status, retry
attempt, outcome, and elapsed time. `metacodes ledger metask` prints the file.
AgentCore Sessions and `metacodes -p` enable this ledger with the shared
`api_metask_oauth.usesGateway(allocator, state_root, base_url)` Zig helper:
the address must equal the Metask gateway origin or start with that origin
followed by `/`. `METASK_GATEWAY_URL` takes precedence over the stored Metask
sign-in's gateway. The provider profile's name does not select the ledger;
`metask_ledger.protocolFor` still selects the protocol name. The interactive
CLI keeps its provider-name rule until its migration to AgentCore.
The schema-1 keys are `ts` (unix milliseconds), `session_id`, `provider_id`,
`protocol`, `model`, `local_request_id`, `server_request_id`, `http_status`,
`outcome`, `retry_attempt`, `input_tokens`, `output_tokens`,
`cache_read_tokens`, `cache_creation_tokens`, and `wall_elapsed_ms`; missing
usage on an error or interrupted stream is recorded as zero.

The historical `METASK_API_KEY`/`--api-key` path remains available only as an
explicit compatibility choice. It is never inferred in place of a stored
device-flow gateway; an explicit `--base-url` or `METASK_GATEWAY_URL` can be
used for deliberate legacy/local testing.

Route selection is provider-owned data, not a model-name convention. See
[Provider offers and control plane](PROVIDER_OFFER_ARCHITECTURE.md) for the
normative model; the entry points are:

| Surface | Contract |
|---|---|
| `--provider <id\|alias>` / `METACODES_PROVIDER` | resolve the route through the provider registry instead of inferring a transport from the model name |
| `METACODES_MODEL` | the model, as `--model` gives it (the flag wins) |
| `--preset <name>` / `METACODES_PRESET` | a named setup from `config.json` `presets` (#489; [LOCAL_CONFIG.md](LOCAL_CONFIG.md#presets)), applied as the flags naming its route would: `--model`, `--channel` and `--reasoning-effort` replace one field for that run, `--provider`/`--offer` set it aside, nothing is written back. Below a preset named at start comes the one `directory_presets` remembers for the working directory (its git worktree root, else the directory), then the `/model` default. A name `config.json` does not define stops `-p` and `serve` with exit 2, listing the presets; the TUI starts without it and says so under its banner. With `"global_default": false` in `config.json` nothing below the directory's preset applies (the `/model` default, a Metask sign-in, `.env`'s choice; `--api-key` still does): in a directory that remembers none the TUI opens without a model, and `-p` and `serve` stop with exit 2 before any request |
| `<state root>/.env` | the install's local configuration ([LOCAL_CONFIG.md](LOCAL_CONFIG.md)), read once at start and never `setenv`: a layer below the process environment for the names it may set — every registered profile's `env_aliases`, the variables `config.json` names (`providers.<id>.credentials[].env`, `provider_catalogs.<id>.credential_env`), `METACODES_PROVIDER`, `METACODES_MODEL`, `METACODES_PRESET`; a provider's aliases are read from it only when the environment sets none of them. Request addresses (`METACODES_BASE_URL`, `METASK_GATEWAY_URL`, `METASK_SITE_URL`, `METACODES_KEY_CHECK_URL`, `METACODES_KG_URL`, any `*_URL`) are refused; other names are ignored with one warning listing them. Its `METACODES_PRESET`, else its `METACODES_PROVIDER` (else the one provider whose key it holds), applies only when no flag or environment variable names a provider or a preset, the working directory remembers no preset, no `global_selection` is stored and no Metask sign-in exists (`--api-key`, `METASK_API_KEY`, a key or older sign-in in `auth.json`, the Metask session `oauth/metask.json`); keys of several providers and no name choose none, and the run lists them. A `.env` anywhere else, the working directory included, is never read. `metacodes install` writes `<state root>/.env.example` on every install and upgrade and never touches `.env` |
| no credential at all | the interactive TUI opens without a model (#484): its banner reads `not set — /login, or configure .env`; a prompt, `/retry`, `/edit <n>`, `/init`, `/commit`, `/review` and a Skill are refused with a note before any request is assembled (in `metacodes-tui`, `/btw`, `/recap` and `/edit` are plain text and are refused the same way); nothing is probed; no session directory is made until a route binds (`/model`, `/login`). A Metask sign-in in `auth.json` older than #527 with no key and model chosen opens it the same way, and so does a provider named by `--provider`, `--offer`, `METACODES_PROVIDER`, a preset or `.env` that has no credential: the note names that provider's variables, and no other provider is used in its place (#485). `-p`, `-` and `serve` exit non-zero with the sign-in hint (or the named provider's help) instead. The banner names where a bound route's credential came from (`· Metask`, `· from .env`, `· from shell`, `· saved key`, `· signed in`, `· --api-key`) |
| Metask credential, no chosen model | a start that uses the Metask session or names Metask (`--provider metask`, `METACODES_PROVIDER=metask`, `.env`'s provider) with no `--model`, `METACODES_MODEL`, `.env` `METACODES_MODEL`, `auth.json` `selected_model` or stored `global_selection` binds none of the compiled Claude entries (#1276). After the credential resolves it lists the models of that credential's gateway (`GET <gateway>/v1/models`, where the start's requests go: the session's gateway with the session token, or the Metask address `--base-url` routes to, with the session token or the key), within one 5 s deadline for the whole list, pages included (a name lookup that hangs ends at the deadline too, #1285); the list is kept on this machine (`<state root>/cache/models/`, never the credential), and with no answer the copy kept from an earlier start is used. A chosen model is never replaced by the list. A Metask sign-in with no chosen model starts on a DeepSeek model from the list: `deepseek-v4-pro` when the gateway lists it, otherwise the first listed model whose id starts with `deepseek` in any ASCII case (`DeepSeek-V3.2` counts; `deepseek-v4-pro` itself is matched exactly). The start says so once: the TUI shows, and a headless start prints on stderr, `No model was chosen; started on <model>. /model chooses another.` That model is not saved as the chosen model, so the next such start takes it from the list again. When the list has no DeepSeek model, or there is no list, the interactive TUI opens unbound (its banner reads `not set — /model chooses one`), and on a terminal the first-start chooser asks for a model once (`/login metask` chooses at once); a headless start (`-p`, `-`, `serve`, teammates) exits 2 before any turn with `error: This headless run has no chosen model for the Metask sign-in: start with --model <id>, or open metacodes once in a terminal to choose a default model.` `METACODES_NO_PROBE` skips the request and uses only the kept copy. Scope boundary: this changes only the sign-in flow. The Metask API key route (`--api-key`, or `METASK_API_KEY` alone) is unchanged: with no model it still binds the first listed model, as before. A start that names the `anthropic` alias rather than `metask` (`--provider anthropic`, `METACODES_PROVIDER=anthropic`) with no model keeps the earlier behavior: it binds the first compiled entry, `claude-opus-4-6`, and lists nothing |
| stored default without a credential | a `global_selection` whose provider has no credential (a Metask one: no Metask session, no Metask key and no key in `auth.json`; a stored Metask route the session authenticates runs at the session's gateway, never at the compiled endpoint with the session's token, #527) is passed over for the levels below it, with one notice: `The default model, <provider> · <model>, has no key or sign-in; this session uses <model> · <origin>.` (under the TUI's banner, else on stderr) (#485) |
| Metask session, chosen model | a start on the Metask session with a chosen model (`--model`, `METACODES_MODEL`, `--provider metask --model`, `.env` `METACODES_MODEL` or `auth.json` `selected_model`) binds it from the gateway's `GET <gateway>/v1/models` list (#1559), read once at start and handed to the session, so the start makes no second listing. A chosen model is listed even with `METACODES_NO_PROBE` set, as the session's own listing was before; only when the gateway does not answer with a model list does it bind from the list kept on this machine, and with neither it keeps the compiled route. The route is the wire the list offers the model on: a model whose entry offers only `capabilities.endpoints.chat_completions` (its `messages` endpoint `false`, absent or not a boolean) binds `openai_chat` at `<gateway>/v1/chat/completions` and never `/v1/messages`; a model the list offers on both wires keeps Messages; an entry that declares neither keeps Messages as before. The AgentCore offer list (`offers` without `refresh`) answers a cold process with the list kept for the signed-in gateway, so a TUI start picks the same wire without asking the gateway. When that kept list is older than the gateway and a turn sent to Messages is answered `unsupported_endpoint`, AgentCore lists the gateway once and, if the current list offers the model on Chat Completions only, sends the turn once more to `<gateway>/v1/chat/completions` and keeps the session there (#1571); otherwise the turn ends with the refusal. The API-key route is unchanged: it lists Messages models only, and a gateway answer `unsupported_endpoint` to a request sent to Messages ends `-p` with `Metask does not serve this model on the endpoint this route sent it to. Send it to Chat Completions: --provider metask --openai-protocol chat_completions`; a refused request that already went to Chat Completions (`--openai-protocol chat_completions`) gets no such line (#1572) |
| `metacodes logout` | revokes the Metask session at `$METASK_SITE_URL/api/oauth/revoke` (bounded; a failure is reported and the local sign-out goes on), removes both Metask sign-ins (`auth.json`, `oauth/metask.json` with its refresh token) and a key stored with `login --provider metask`, forgets a stored default that resolves to Metask (one on a model the Metask gateway serves is found in the copy of its list kept on this machine, else in the list it serves, before the session is revoked), deletes the copy of the session's model list kept on this machine, and prints one line (`Logged out of Metask.`, or `Not signed in to Metask.` when nothing was stored) with a `warning:` line only when the revocation failed or timed out, a stored default could not be checked, or a `METASK_API_KEY` left in the shell or `.env` still signs a start in (named, never printed, never removed); a symlinked `auth.json` is followed (its target is removed, then the link; a dangling link is removed alone on POSIX, and refused on Windows, where a link target cannot be read, so nothing is removed), and a link to anything other than a regular file, or a target that cannot be reached, refuses the logout before the session is revoked, so nothing is removed and the session stays as it was; `logout --provider <id>` prints `Logged out of <label>.` only when everything it held was removed. For an id not defined here, when something stayed it prints only the `warning:` line for what is left and exits 1; for a defined provider the same failure is `Logout failed: the stored key could not be removed` (or `Logout failed: the stored sign-in could not be removed`) and exits 1. The warning lines it can print: `<label> could not revoke it; it stays valid there until it expires.`, `<label> did not answer the revocation in time; it may stay valid there until it expires.`, `the key still works on <label> until you delete it there: <url>`, `<id> is not defined here, so its login was not revoked at the server.`, `the stored key for <id> could not be removed: <path>`, `the stored login for <id> could not be removed: <path>`, and for Metask `the stored default could not be checked (<error>)`. When an older install left its state in `<prefix>/state` and the install now uses `~/.metacodes`, a Metask logout also prints `note: an older install left a copy of your sign-in and keys in <prefix>/state (<files>); delete them there if you no longer need them.`, naming whichever of `auth.json`, `oauth`, `mcp-oauth`, `sealed-credentials.json`, `keys` and `.env` are there; nothing there is removed. `logout --provider metask` is the same (#499) |
| `--channel <id>` | narrow to one endpoint/region/plan/account binding |
| `--offer <offer-id>` | pin one exact reproducible route |
| `--base-url <url>` | validated against the selected profile and route policy before any request URL is built; a trailing endpoint suffix matching the route's own suffix (`/chat/completions`, `/responses`, `/v1/messages`, or a custom route's `path_suffix`) is dropped once so the base and the full endpoint both send to the same URL without repeating the suffix; on an Anthropic Messages route a trailing `/v1` is also dropped before `/v1/messages` (`<url>/v1` and `<url>` both send to `<url>/v1/messages`), as it is for a `base_url` in `config.json`. Together with `METACODES_BASE_URL`, this is what selects where requests and credentials go; `METASK_API_BASE_URL` only recognizes an already-selected address for Metask request formatting and never redirects requests or credentials (setting it alone emits a one-time startup notice without printing keys or the URL) |
| `--openai-protocol <p>`, `METACODES_OPENAI_PROTOCOL` | on a provider whose route is not an OpenAI one (Anthropic Messages, Gemini, Bedrock Converse), moves the start to that provider's OpenAI route, the one of that protocol first, and says so in one line: `note: the OpenAI protocol <p> moves <provider> from its <wire> route to its OpenAI route: <endpoint>`. A provider with no OpenAI route, or a `--channel` or `--offer` that names its other route, exits 2 before any request, saying why. A start with no `--provider` (the model name picks the wire, `--base-url` is the full endpoint) has no OpenAI route to move to either: unless the model name picks OpenAI, it exits 2 before any request with the same line, naming the endpoint: `error: the OpenAI protocol <p> (--openai-protocol or METACODES_OPENAI_PROTOCOL) needs an OpenAI route, and <endpoint> has none: its route speaks <wire>. ...`. Metask keeps its own rule (Chat Completions at its gateway; `responses` exits 2) |
| `--response-format <fmt>` | sent on OpenAI Chat Completions and Responses (and as Gemini's `response_mime_type`). Anthropic Messages and Bedrock Converse have no such field: on such a route the request goes without it and the session warns once: `warning: --response-format <fmt> is not sent: <Anthropic Messages or Bedrock Converse> has no response_format field. Ask for JSON in the prompt, or use an OpenAI route (--openai-protocol).` |
| `--check-providers` | validate the configuration and print every route it produces, then exit; no credential is resolved and no request URL is built |
| `METACODES_LOGIN_CALLBACK_TIMEOUT_MS` | how long `metacodes login`'s browser sign-in and `metacodes mcp login` wait for the browser to come back (default 600000, ten minutes; `0` waits without a limit); then they exit 1 and store nothing, and `metacodes login` names the device-code sign-in (#722, #740) |
| `CLAUDE_CODE_MAX_RETRIES` | maximum total physical attempts for a provider request (the first attempt included; `0` and `1` both make 1 attempt). When unset, requests use independent per-category defaults: up to 3 attempts for a response-head timeout (`METACODES_STREAM_IDLE_TIMEOUT_MS`), a 600000 ms (10 minute) awake-time retry budget (excluding system sleep, starting on the first pre-send failure, resetting once connected, up to 64 attempts at a 10000 ms backoff cap) for pre-send connection/DNS/routing failures, per-attempt 30000 ms connect timeouts (including stalled TLS handshakes), and direct-connection TLS handshake disconnects observed on the same socket (peer reset, write/read network disconnect or timeout, 0-byte EOF, or truncated `0x16` handshake EOF, including `NO_PROXY` bypasses; exact Windows disconnect error names remain to be verified on Windows CI), up to 3 attempts for other TLS handshake failures (`TlsInitializationFailed`, such as certificate/hostname verification errors, TLS `0x15` alerts, plaintext HTTP ports, non-TLS banners, or TLS failures inside an HTTPS `CONNECT` proxy tunnel), and up to 10 attempts for `429`, `5xx`, and post-send transient disconnects. When explicitly set to `N`, all retriable categories use at most `max(1, N)` total attempts (no 10-minute budget or 3-attempt head-timeout cap; `TlsInitializationFailed` remains capped at `min(max(1, N), 3)`; pre-send connection failures including TLS handshake disconnects keep the 10000 ms backoff cap). Each mid-stream cut re-issue gets its own allowance of up to `max(1, N)` attempts (or the default category limits when unset). Evaluation-gated runs keep a fixed limit of 3 attempts |
| `METACODES_STREAM_IDLE_TIMEOUT_MS` | stream liveness, **head phase**: a request whose connection stays open but delivers no byte before the response head for this long (default 120000; 0 disables liveness monitoring and the 30000 ms per-attempt DNS/TCP/TLS connect timeout) is shut down by the client's monitor and retried up to 3 total attempts by default (unless `CLAUDE_CODE_MAX_RETRIES` overrides it). Nothing in a blocked socket read notices an abort flag; this is what turns a silent gateway or proxy into a bounded failure instead of a frozen session. Progress is measured per SSE line, not per parsed event: a tool call's `input_json_delta` frames and unknown events keep the request alive, but keepalive lines (`event: ping`, `data: {"type":"ping"}`, `:` comments) do not — they prove the gateway connection is up, not that the model is producing (2026-09-23: a gateway pinged every 15 s for 55 minutes over an upstream that produced nothing) |
| `METACODES_STREAM_BODY_IDLE_TIMEOUT_MS` | stream liveness, **body phase** (response head accepted): unset = automatic, `clamp(max_tokens × 100 ms, 600000, 1800000)` — a gateway may generate an entire tool call before writing a byte of it, so the tolerated silence scales with the response the request allows; an explicit value is a flat limit in ms; 0 disables body-phase monitoring. Past the limit the client shuts the connection down, the turn ends with `StreamStalled` and the TUI reports `Response body timeout: no byte for <idle> ms (limit <limit> ms)…` when the connection itself went silent, or `Response body timeout: no model output for <idle> ms, but gateway keepalives kept arriving (last byte <n> ms ago…` when a gateway kept the connection alive over a dead upstream — instead of the generic failure text. A user cancel (Ctrl+C/Esc) that wakes the blocked read is reported as an abort, never as an API error, and the streamed prefix is kept as partial text. A body-phase stall after visible output (text, thinking or a tool call) is not retried automatically in the TUI (the streamed prefix cannot be pretended away); a stall, a stream that ended without a stop report, or a dropped connection before any visible output is re-sent once (an in-stream server error, reported as `API error frame: …` on every wire, is not). Independently of this limit, once an endpoint has been seen to send keepalives mid-stream (three pings or SSE comments, each ending a silence of at least 2 s), a streamed body with no byte at all, keepalives included, for max(4 × the longest such interval, 2 minutes) is judged a dead connection and reported as `Connection dead: no byte for <n> ms, not even a keepalive…`; 0 here disables that rule as well |
| `metacodes login --provider <id> --oauth-token-json <file>` | import an OAuth token into that provider's own store; refresh, single flight, and rotated-refresh persistence then run themselves |
| `metacodes login --provider <id> [--key-page <page>] [--api-key-stdin] [--no-check]` | for a provider that declares key pages and no sign-in it can run — every built-in vendor but Metask: `openai`, `gemini`, `qwen`, `minimax`, `kimi`, `deepseek`, `zai-coding-plan`, `kimi-code`, `bedrock` (OpenAI's OAuth sign-in runs instead once an OAuth client is configured for it, or with `--client-id`), and every provider defined in `custom_providers` that accepts an API key (no page is opened for one: the key is pasted, checked at its default channel's model listing, and stored with no page recorded): open the key page (the one for the default channel's region; `--key-page` picks another), read the pasted key with echo off (or from stdin, or `--api-key <key>`), check it with a GET the provider does not bill, the key placed where the provider's requests carry it (Gemini's `x-goog-api-key`), and store it in `<state root>/keys/<id>.json` (0600). A 401/403, or what the provider words as a wrong key (Gemini's 400 `API_KEY_INVALID`), refuses it; nothing is stored then. Only that provider's resolution reads the file, after its environment aliases: when one of them is set in the shell or in `.env`, the login says so by the variable's name (`warning: DASHSCOPE_API_KEY is set in your shell and is used before the stored key: …`; `/login` prints the same line); `metacodes logout --provider <id>` removes it. `METACODES_KEY_CHECK_URL` (https, or http to a loopback host) replaces the check URL for a local mock |
| `metacodes login --provider openrouter [--device-code] [--no-browser]` | OpenRouter's own sign-in (`ProviderProfile.key_grant`, its PKCE flow): the browser goes to `https://openrouter.ai/auth` with an S256 challenge and a loopback callback on any free port (1456, else 1457, else one the system picks), taken only with its own `state`; a refusal ends it at once. `--device-code` (taken unasked in an SSH session unless `--no-browser`) prints a page without a callback, whose code is pasted back at a hidden prompt. `POST /api/v1/auth/keys` trades the code and the verifier for an API key of the user's own account, which is stored in `<state root>/keys/openrouter.json` like a pasted one, with what `GET /api/v1/key` said about it (label, spending limit, expiry, free tier); then the account's listing (`GET /api/v1/models/user`) is fetched and kept for `/model`. `--api-key-stdin` stores a key created on OpenRouter instead, checked and described by `GET /api/v1/key`. `logout --provider openrouter` removes the key from this machine and names `https://openrouter.ai/keys/<sha256 hex of the key>`, where its owner deletes it (only a management key could delete it from here). `METACODES_OPENROUTER_URL` (https, or http to a loopback host; process environment only) moves every OpenRouter address, requests included, for a local mock |
| `metacodes providers add <id> --base-url <url> --protocol <wire> [--protocol <wire>[=<url>]]… [--model <id>]… [--probe] [--display-name <name>] [--dialect <vendor>] [--key-env <VAR>] [--auth bearer\|header:<name>[:<prefix>]] [--subscription-plan] [--replace]` | write `custom_providers.<id>` ([PROVIDERS.md](PROVIDERS.md#a-model-api-of-your-own)): one channel per wire; the document is checked as `--check-providers` checks it, in the lock that writes it, and a definition that would not load is not written; an endpoint the policy refuses, a built-in id, a taken id (without `--replace`) and a `--key-env` another provider reads are refused first. With no arguments at a terminal it asks for each part; without one a missing part exits 2. `--probe` asks the endpoint's model listing (at a terminal: the key, then a pick); `--subscription-plan` writes `"subscription_plan": true`, so a `-p`, `serve` or CI start on it warns as on `kimi-code`. Applies from the next start |
| `metacodes providers probe <id>` / `probe --base-url <url> --protocol <wire> [--auth …] [--key-env <VAR> \| --api-key-stdin]` | list the models the endpoint serves (the `data` array, an enriched `models` map, or Gemini's `models` array); a key, when there is one, is sent as the provider's requests send it, and no redirect is followed; nothing is stored; exit 1 when no listing answered |
| `metacodes providers list` | the defined providers: channels, models, where each one's key comes from (names and paths, never a value), disabled ones marked |
| `metacodes providers remove <id>` | remove a defined provider whole: `custom_providers.<id>`, `providers.<id>` and a `global_selection` that resolved to it in one write, then `keys/<id>.json` and `oauth/<id>.json` (not revoked); a built-in id exits 2. In the built-in interface, `/providers remove <id>` does the same for a defined provider |
| `~/.metacodes/config.json` | `schema_version`, `config_revision`, `auto_title` (root boolean, default `true`), `providers` (with per-provider `credentials` by environment-variable reference), `custom_providers`, `provider_catalogs`, `aliases`, `global_selection`, `presets`, `directory_presets` and `global_default` (#489), `recent_operation_ids`; written atomically, other keys preserved. The same file declares MCP servers under `"mcpServers"` (Claude Code's schema; the legacy `"mcp_servers":[{"name":"<id>","command":[...]}]` array still works), and Claude Code's `~/.claude.json` / `.mcp.json` and Codex's `config.toml` servers are read too — see [Skills and MCP servers](SKILLS_AND_MCP.md). Each connected server's tools register as `mcp__<id>__<tool>`: sent from the first request when the schemas of the MCP tools startup connects come to at most 27,500 estimated tokens, otherwise deferred (listed under the prompt's `# Deferred tools`, fetched with `ToolSearch select:mcp__<id>__<tool>` and called through `CallTool`), `/mcp` shows every configured server and why any failed, and `ListMcpResourcesTool` fails with `capability_unsupported` when nothing is |
| `<session_dir>/runtime-selection.json` | `session_selection`; a session-scoped choice never reaches `config.json` |
| `packages/ai/src/provider/control_plane.zig` | `model.list`, `model.describe`, `selection.validate`, `selection.resolve`, `selection.commit`, `quote.estimate`, replayable event journal |

### Network proxy

Model requests and the model-list fetch read the standard proxy variables of
the `metacodes` process. An `http://` endpoint reads, in order, `http_proxy`,
`HTTP_PROXY`, `all_proxy`, `ALL_PROXY`; an `https://` endpoint reads
`https_proxy`, `HTTPS_PROXY`, `all_proxy`, `ALL_PROXY`. The first variable that
holds a usable proxy wins. These requests are model requests (Messages,
OpenAI-compatible, Gemini and Bedrock endpoints), the model-list and catalog
fetches, and a web search that runs through the model provider. Login and
OAuth, MCP over HTTP and SSE, telemetry and feedback do not read these
variables. `web_fetch`, `metacodes update` and the installer download through
`curl`, which reads its own proxy variables.

- Only `http://` proxies are used, and a proxy address may omit the scheme.
  Credentials in the address are sent as basic authentication and are never
  printed.
- A variable that names another type (`socks5://`, `socks5h://`, `socks4://`,
  `https://`) or holds a malformed address is skipped in favour of the next
  variable. When no variable holds a usable proxy, a skipped unsupported type
  connects directly, and the first such skip in a process writes one line that
  names the variable to the log at the `warn` level. The default log level does
  not show it; `METACODES_LOG=warn` does. A malformed address fails the request
  with a configuration error that names the first malformed variable.
- These connect directly without a proxy: `localhost`, `*.localhost`, and
  literal IP addresses in `127.0.0.0/8`, `10.0.0.0/8`, `172.16.0.0/12`,
  `192.168.0.0/16`, `169.254.0.0/16`, `0.0.0.0`, `::1`, `::`, `fc00::/7`,
  `fe80::/10`, and IPv4-mapped forms of these. Only literal addresses are
  checked; a name is never resolved to decide.
- `no_proxy` and `NO_PROXY` are both read, and a match in either one connects
  directly. Entries are exact hosts, domain suffixes (`example.com` or
  `.example.com`), `*`, an optional `:port`, IP literals, or CIDR ranges
  (`203.0.113.0/24`, `2001:db8::/32`). A trailing dot is ignored, and an IPv6
  address matches whatever spelling it uses. A malformed CIDR entry is skipped
  and matches nothing.
- A proxy that is set but not running fails the request with
  `Proxy unreachable`, naming the variable. A failed TLS handshake through a
  proxy keeps the usual TLS retry limit. Neither falls back to a direct
  connection.

### Session auto-title

A persisted interactive session whose Host asks for a title (see the opt-in
paragraph below) generates a one-shot background title after the first
completed assistant turn (`end_turn`), persisting it to `meta.json` as
`auto_title` without modifying `Conversation`, `transcript.jsonl`, or the
main-conversation prompt cache prefix. Requests use an isolated system prompt,
`tools = null`, a 1,000-byte user excerpt (expanding Skill invocations to
`/<name> <args>` and skipping host/context injections), an optional 400-byte
assistant text excerpt, a 256-byte visible `text_delta` cap, a 6-second wall-clock
watchdog, pre-flight `cost_budget_usd`/`request_gate` gating, and once-only
side-channel cost accounting. Lock edges are strictly acyclic:
`AutoTitleRunner.mutex` -> `RequestAbortRegistry.mutex`, independent
`Writer.flush_mutex`, and independent `AutoTitleRunner.sink_mutex` ->
`AutoTitleRunner.pending_title_mutex`.

Only a title response that finishes normally (`end_turn`, `stop_sequence`, or
a stop reason this build does not recognize) is used. A response that stops on a
refusal, a content filter, `max_tokens`, a context-window overflow,
`pause_turn`, a malformed tool call or output, or a cancellation is discarded,
and so is a stream that fails before it finishes: `auto_title` stays empty, the session
keeps its first-prompt title, and the request's cost is still recorded. The
Run that started the request reads `config.json` and `METACODES_AUTO_TITLE`
once, and the background request follows that decision. The title request
takes its endpoint, model, auth scheme and credential together, under the
session lock, when it is prepared; a route, model or provider switch after
that (a `/model` queued during the reply, or a Host's `set_route` right after
the Run) does not change them, so one provider's key is never sent to another
provider's endpoint.

Host opt-in and configuration precedence: since AgentCore's revision 37,
`SessionCreateConfigV1.auto_title_code` defaults to `DEFAULT` (0), which leaves
background auto-title off until a Host explicitly opts in with `ON` (1)
(`OFF` (2) also disables it, and checkpoint-restored sessions keep it off).
When a Host opts in with `ON` (1), precedence is `TTY_SKIP_MODEL=1` (force
off), then `METACODES_AUTO_TITLE` (`1`/`true` or `0`/`false`; empty/invalid
treated as unset), then the root `"auto_title"` boolean in
`<state root>/config.json`, then the default `true`, still subject to `cost_budget_usd`/`request_gate` and the low-cost
provider matrix. Headless `-p`, subagents (`agent_depth > 0`), and
teammates/swarm members never trigger title generation. Title updates are
delivered via `session_title_updated` on `poll_events` or Run (when
`CALLBACK_FLAG_EXTENDED_EVENTS` is set). `metacodes-tui` opts in with `ON` for
every session that persists its transcript, so `"auto_title": false`,
`METACODES_AUTO_TITLE=0` and the limits above still turn it off there; while
idle after the first normal reply it polls `poll_events` every 300 ms for at
most 7 seconds, once per session. A session resumed through
`saved_session_id` polls the same way after its next normal reply only when it
has neither a custom nor an automatic title (the engine titles it from its
first real user prompt); a titled resumed session is never polled and the
engine sends no title request for it.

Display labels (`display_label`) disambiguate duplicate effective titles within
the same `(cwd_hash, effective_source)` group using the local timezone (UTC
`created_at_ms` stays unchanged on disk). On POSIX, local timezone conversion
uses the historical offset at `created_at_ms`; on Windows, local timezone
conversion uses the current timezone offset only, so historical sessions
created across a DST change may show a 1-hour offset difference.

Per-provider low-cost selection matrix (`packages/coding/src/core/session_autotitle.zig`,
keyed strictly by concrete `provider_id`, never `model_tiers`):

| Provider ID | v1 Strategy | Model / Parameters |
|---|---|---|
| `gemini` | Enabled | `gemini-3.8-flash`, `reasoning_effort = low` |
| `deepseek` | Enabled | `deepseek-flash`, thinking disabled (`none`); `max_tokens = 64` on Anthropic wire |
| `qwen` | Enabled | `qwen3.8-flash`, thinking disabled (`none`); `max_tokens = 64` on Anthropic wire |
| `minimax` | Enabled | `MiniMax-M3.1-Flash`, `reasoning_effort = low` |
| `zai-coding-plan` | Enabled | `glm-5.3-flash`, `reasoning_effort = low`; `max_tokens = 64` on Anthropic wire |
| `metask` | Catalog-gated | With the model catalog of the session's own Metask gateway (Messages or Chat Completions wire): the current model when the catalog says it is served on `/v1/messages` and its reasoning can be turned off (`reasoning.disable.supported`) or it has none (`reasoning.supported: false`); else the first lightweight model of the same vendor (a `haiku`, `flash`, `lite`, `mini` or `nano` id) the catalog says the same of; else skipped. A model whose catalog entry lacks these fields counts as one whose reasoning cannot be turned off. The request goes to `/v1/messages` on the gateway's origin with the session's credential, `max_tokens = 64` and thinking disabled. No model of another vendor is borrowed. Without such a catalog: `claude-haiku-4-5-20251001` when the default endpoint's catalog lists it, else the current Claude 3.x/4.x model on the Messages wire with thinking disabled (`none`) and `max_tokens = 64`; other models skipped |
| `bedrock` | Model-gated | Current Claude `<= 4.x`/`5.0` (non-`adaptive_only`) with thinking disabled (`none`) and `maxTokens = 64`; others skipped |
| `kimi` | K2 only | Legacy K2 with thinking disabled (`none`); K3 and K2.7 skipped |
| `openai`, `chatgpt-codex`, `openrouter`, `kimi-code`, custom providers | Skipped in v1 | Keeps `title_guess` |

Interactive surfaces: `Ctrl+O` and `/model` open the route picker, one screen
of models under a heading per provider (where its key comes from, who bills
it), the cursor on the model in use; a model served on several routes lists
them under it while the cursor is on it, the reasoning level is a line under
the list changed with ←/→, the three scopes are named in the header (`Tab`
cycles them), typing filters across every provider, a line under the header
says that OpenRouter's model list is still downloading (how much has come)
or why it did not come (`Ctrl+R` downloads it again) and the list fills in
when it comes, and closing without a
choice prints `kept <model>` (transcript
viewing is `/transcript`); with a Metask sign-in
stored, `metacodes-tui` lists Metask's models only as the sign-in's gateway
listed them in this run (at the sign-in, or when the picker asks: the first
one of a run does, and a later one once the answer is a minute old): until
the gateway answers the picker says `loading models…`, or lists the other
providers under a line saying Metask is being asked; a gateway that does not
answer is said with its reason and `Ctrl+R` asks again, and so is a stored
sign-in for which AgentCore answers `not_signed_in` (`not signed in`); an
answer asked for before a Metask sign-out or sign-in is not taken for the
new sign-in's list; the Metask profile's
built-in models are listed only when Metask has an API key; `/model use
<model>` switches without the picker, where `<model>` is a model id, a
`provider/model` pair, an offer id or a tier name (`low`, `mid`, `high`): the
kernel resolves it (`models->resolve_selection`) among the session provider's
models first and in the whole catalog when that provider has none; a model on
several routes takes the route on the session's channel, or is listed with
its offer ids when no single route is; a tier switches to the model
`model_tiers` gives it, without applying the tier's `effort`; a name that
matches nothing, or a tier without a model, says so and leaves the route as
it is; `/model <id>` does the same for one word that reads as a model id (it
holds a `-`, or starts with `claude-`, `gpt`, `o1`, `o3` or `gemini`) when it
names one model, and opens the picker filtered by it otherwise, as any other
word after `/model` does; `/providers` (`refresh`, `remove <id>`), `/alias` (`pin`, `float`, `use`, `remove`) and `/models` (the account key of a key route) are in the built-in interface and not in `metacodes-tui`; `/login` alone runs the Metask browser sign-in
`metacodes login` runs (authorization code + PKCE at
`https://www.metask-ai.com` as the client `metacodes`, scope
`read model:invoke`, on a loopback `/auth/metask/callback`; `--no-browser`
prints the URL without opening it) on a worker thread, then asks for the
model and reasoning level in the pane, from the `/v1/models` of the gateway
the token response names (models that gateway does not serve on
`/v1/messages` are left out); `Esc` at any step stores and changes nothing.
Once both are chosen it stores the token response as the Metask session
(`oauth/metask.json`) and the choice in `auth.json`, as `metacodes login`
does, moves the session onto that gateway with the session's token at once,
and forgets a stored `global_selection`, so the next start is on the sign-in
too (#485, #527); a Metask session it replaced is then revoked at Metask
(#560, see [Metask device OAuth and gateway](#metask-device-oauth-and-gateway)).
`/logout` revokes the Metask session at Metask, removes
both Metask sign-ins (`auth.json` and the session `oauth/metask.json`) and a
Metask key
stored with `login --provider metask`, forgets a stored default that resolves
to Metask, drops every Metask credential the process holds (nothing is sent
with one again), and moves a session on Metask to what `.env` chooses at
level 6 of the startup order, its `METACODES_PRESET` before its provider
(`Switched to <provider> (from .env)`, or `Switched to the preset <name>
(from .env): <provider>` for a preset), or leaves it unbound, naming the key
a preset's provider lacks;
`/logout <id>` removes `keys/<id>.json`, and a session that ran on that key
holds no credential afterwards. Neither runs in the middle of a turn: a
command typed then waits until the reply ends and says so (see *Input
during a reply* under [CLI surface](#cli-surface)).
`/login metask` is Metask's device grant in the pane `/login` uses: the code
is confirmed on any device, then the sign-in is stored with no model chosen,
as `/login` stores it (#527); the first `metacodes` opened in a terminal
chooses the model and reasoning level, and `/login metask` chooses them at once.
A headless run (`metacodes -p`, `metacodes runner`, `metacodes-runner`) with no model chosen
stops and names `--model`, and never picks a model from the list. In an SSH session
`/login` alone asks which way, the device grant selected, and says why;
`/login --no-browser` keeps the browser sign-in there (#722).
With a Metask session stored, `/login` and `/login metask` open on a step
that says so, with the model and reasoning level of a session running on it:
Keep this sign-in (selected; Esc also keeps it), Sign in again, or Sign out (as
`/logout`); `--reauth` goes straight to signing in again (#1053). After
Metask refused the sign-in in this session, or the session started without
it, the step says so and *Sign in again* is selected. While the sign-in has
no model chosen yet (and the session is unbound for that reason), the step
says so and replaces *Keep this sign-in* with *Choose a model* (selected),
which opens the stored-session model chooser; Esc closes the panel without
changing the state.
`/login <id> [--device-code] [--no-browser] [--client-id <client>]` starts
another provider's sign-in directly; it
runs the kernel OAuth flow on a worker thread (`Esc` cancels it) and stores
the login where `metacodes login --provider <id>` does (issue #33); `--client-id` is needed
only when neither the profile nor `providers.<id>.oauth_client_id` in
`~/.metacodes/config.json` names the installation's registered client (#87). A
provider that takes a pasted key instead (`zai-coding-plan`, `kimi-code`) is
listed in `/login` as "API key": ↑/↓ picks the plan, its page opens, the key is
typed masked, and Enter checks and stores it. A provider whose site creates
the key (`openrouter`) is listed as "browser sign-in" and asks which way: the
browser on this computer, another device (its page shows a code, typed here
masked; offered first in an SSH session, and where `--device-code` starts), or
a key the user already has.

`/status` prints what the session runs on: the model, its provider, the route
in use (channel and wire) and its endpoint, where the credential comes from,
the reasoning level, and about how much of the input window the conversation
fills, counted as the provider's measured prompt tokens of the last request
plus an estimate of the messages added since (the conversation's own estimate
when no request has reported usage). A session with no model prints `Model:
not set — /login, or configure .env` in place of all of these. The permission
mode, the number of Skills and MCP servers, and the path of `config.json`
follow either way.

`/config`, `/loop`, `/doctor`, `/alias` and `/providers` are not in `metacodes-tui` (use `/status`, `/goal run`/`/goal stop`, `metacodes doctor`, `/model` and `metacodes providers` instead). `/teamwork` is listed only while the `teamwork` preview
feature is on.

`/language` switches the full-screen interface language between English and Simplified Chinese:

- `/language` (no arguments) lists `English` and `中文` with the current language.
- `/language zh` switches to Simplified Chinese and saves `"language": "zh-CN"` in `config.json` without changing other settings.
- `/language en` switches back to English and saves `"language": "en"`.

Changes take effect on the next frame; already-rendered transcript cells are not rewritten, and piped or `TERM=dumb` line mode remains in English. Requests sent to the model are unchanged regardless of interface language. With Chinese enabled, the main screen, slash command menu, `/status`, `/help`, permission and question dialogs, model picker, tool cards, and model-error category headlines (with the provider's original error text on a separate `原文：` line) are translated. Pages still in English include `/resume`, `/login`, `/permissions`, `/mcp`, `/memory`, `/skills`, `/goal`, `/feedback`, `/agents`, `/hooks`, session-sharing notices, and standalone CLI commands.

The picker lists only routes a commit can apply as they are (#488): a route is
listed when a credential resolves for it now, by the same resolution a commit
binds with, without a request: the environment, `<state root>/.env`, a key
`/login <id>` stored, a provider's stored OAuth login, a credential-pool
member, `--api-key` for the provider it was given for, and for Metask the
session's own key or, in a session started on another provider, the key
`metacodes login` stored in `auth.json`. Only a missing credential takes a
route off the list: a route refused for another reason (two names of its key
that disagree, say) stays listed, and a commit reports why. A
provider none of whose routes has one is listed dimmed under "Not
configured", below the others; choosing it shows the variable its key is read
from, this install's `<state root>/.env` and `doc/LOCAL_CONFIG.md` (for
Metask, `/login` first), and nothing else: the picker starts no sign-in, takes
no key and sends no request. A commit that still finds no credential shows the
same. `/login <id>` is where a key is pasted or a provider signed in to; the
in-picker sign-in and key stage of #67 are gone. When a commit moves the
session to another provider, its confirmation says who bills it from then on.

A committed route is broadcast on the UI event stream as `config_changed` →
`route`, carrying provider, channel, protocol, wire model id, offer id,
credential *reference*, and scope. The model name alone cannot identify a route,
so a name-only broadcast would announce a change an out-of-process client cannot
tell apart from another; the credential reference travels and the secret does
not.

A newer `config.json` `schema_version` is rejected rather than merged. Sessions
that name no provider keep the historical Metask credential and model-inference
path unchanged.

## Session command surface (UI-neutral)

`serve` parses input with `apps/cli/src/session_intent.zig`: its web and
daemon drivers dispatch commands through `apps/cli/src/web/session.zig` and
submit runs through an AgentCore ABI session. The interactive TUI
(`metacodes-tui`) runs its sessions through the same AgentCore ABI, with its
own terminal input queue.

- **Intent classes.** `!cmd` is the shell lane; `/verb …` resolves against the
  built-in verb table (`session_intent.BUILTIN_VERBS`, built-ins win over
  same-named skills); an unknown `/head` is a skill candidate; anything else is
  a prompt. The verb table is the single registry — hosts do not parse slash
  commands themselves.
- **Service verbs** (equivalent across hosts): `/model use <id>` (switching to
  a different model clears the session's reasoning effort in web and daemon and
  forwards that clear to the AgentCore session), `/mode
  [name]`, `/effort <level>` (a level the current route declares, or any
  level when the route has no catalog entry) and `/effort default` (clears the
  reasoning effort back to the model default), `/compact`, `/add-dir <path>`,
  `/retry`, `/edit <n> <text>`, `/commit`, `/review`, `/init`, plus
  prompt and `!cmd` submission; `/mode` alone reports the mode in force and
  changes nothing. Web/daemon reach them via `POST /command`
  (queued to the driver thread; result arrives as a `command_result` journal
  event, run-producing commands then execute a normal agent run). Display-only verbs (`/help`, …) are terminal-rendered; web/daemon report them as unsupported (`CommandUnsupported`), and so is a Skill.
  A line whose name `metacodes-tui` does not register and no Skill has
  (`/vim`, `/theme`, `/kg`, `/cost`, a typo) goes to the model as typed, as
  in the TUI: its `command_result` is `ok`, names it, and has the TUI's note
  as `message` (`/vim is not a registered command or skill, so it was sent as
  a message.`). A line whose name is not a command name
  (`/usr/local/bin/tool`) is a plain prompt. There is no vim editing mode, and
  `/theme` saves no theme: the colors of a terminal interface follow its
  background.
  `/add-dir` takes an existing directory (a relative path is read from the
  session's working directory) and records its absolute path; a missing path
  or a file is refused with `FileNotFound` or `NotDir`.
- The web and daemon drivers collect prompts, macros and edits into a command
  batch. A shell command flushes earlier inputs to the session before it runs.
  Host configuration commands return a `CommandOutcome` for the journal.

### Edit and rerun

`/edit <n> <text>` edits message `n` of the conversation, one the user wrote,
and reruns from it (#432). Messages are numbered from 1 over the whole
history, compacted ones included. The conversation becomes messages
`1..n-1` followed by `text`, and a run answers it. The original message `n`
and everything after it are dropped: later prompts, replies, tool calls and
tool results. They are discarded, not kept as a branch. In the built-in
Zig interface, `/edit` alone lists the messages that can be edited with their
numbers. `metacodes-tui` has no `/edit`: there `/retry` reruns the last
message, and `/rewind` removes the user's messages after the last answer that
got no answer and puts their text back in the input box (a large text as a
paste placeholder). Answered turns stay; with every message answered it says
so and changes nothing.

- **Persistence.** Dropping messages rewrites the transcript from the live
  conversation at its next flush (the rewrite `/retry` uses), so a resumed
  session has the edited history, never the dropped one.
- **Refusals** change nothing and run nothing. Each names its reason
  (`conversation.RewindError`): `PositionOutOfRange` (no message `n`),
  `NotUserMessage` (a reply, a tool result, or text the runtime wrote),
  and `PositionCompacted` (the message is behind the compact boundary, so the
  context before it exists only as a summary and cannot be rerun). A message
  at or after the boundary can be edited; the summary stays its preceding
  context, as in every request since the compaction. The command line also
  refuses a number that is not a positive integer (`InvalidPosition`) and a
  missing text.
- **Context only.** Files written, commands run and other effects of the
  dropped turns stay. The must-read-first record is cleared (as by `/clear`),
  since the rerun's context no longer shows what was read.
- **Hosts.** `POST /command` takes the same line; the Run's `user_message`
  line carries the text and `"replaces":n`
  ([Wire lines](#wire-lines-for-out-of-process-hosts)). A Zig Host calls
  `AgentSession.rewindToUserMessage(position)` while idle and then runs the
  edited text; `SessionHost` does both for a submission with `.replaces`
  (see [SessionHost](#sessionhost-a-multi-session-service-for-network-hosts)).
  An AgentCore Host calls `session_control->rewind_to_user_message(session,
  position, out_error)` (revision 27, #441) while idle and then runs the
  edited input: the three refusals are the public statuses
  `MESSAGE_POSITION_OUT_OF_RANGE` (31), `NOT_USER_MESSAGE` (32) and
  `MESSAGE_POSITION_COMPACTED` (33), and a checkpoint exported afterwards
  holds the edited Conversation, so a restored Session continues from it
  (see [Edit and rerun](AGENTCORE_BINARY_ABI.md#edit-and-rerun)).

This is an internal-consistency contract, not yet a wire-protocol stability
promise: the HTTP endpoint shapes remain pre-1.0.

## CLI surface

`metacodes [--state-dir <dir>] --preview teamwork run --request-file <file> --approve
--budget-usd <cap>` runs the approved SWE loop synchronously: implementer,
reviewer, isolated completion verifier, then merge-back into the user's
workspace without committing. `--approve` authorizes the request bytes,
configured harnesses and pinned check, spend up to the positive dollar cap,
and merge-back. No App/provider, seat or worktree starts before approval.
The state root must be outside the repository. All workers, pinned checks
and verifier tools require Sandbox Foundations; an unavailable backend fails
closed. Native and Claude Code implementer/reviewer seats are supported.
Windows has no seat sandbox backend and no workspace tree id, so `teamwork
run`/`resume`/`mcp`, the TUI's `/teamwork`, `Run.start` and `Run.reopen` fail with
`UnsupportedPlatform` before any run state is written.

Teamwork is the `teamwork` **preview feature**, disabled by default. It uses
the same root `"preview"` in `<state root>/config.json` and the same
`--preview`, `--no-preview`, `--preview=teamwork` and `--no-preview=teamwork`
flags as the other preview features. Flags may precede `teamwork` or follow
the action; the last flag naming the feature wins and overrides the saved value. CLI dispatch
before App initialization and App initialization share `core/file_config.zig`'s
`resolvePreview` (`FileConfig` loading plus `Setting.resolve`). `--preview`
selects the feature; it does not approve a task or authorize spend.

With the feature disabled, start/resume and Manager execution fail with
`PreviewDisabled` before App/provider startup, run creation or recovery,
worker probes, budget admission, auditing or merge-back. A saved approval,
checkpoint or MCP field cannot grant current preview authorization. Read-only
CLI status remains available without loading global configuration. Existing
runtime/MCP handles retain status, cancellation and destruction/cleanup after
host opt-out; only the host's abort signal is safe to change concurrently.

Zig hosts explicitly supply `teamwork_runtime.Deps.preview` (default `.none`),
independently of the approved task configuration. `Run.start`, `reopen`,
`dispatch` and `requestCompletion` require its `teamwork` feature. Production
hosts project the resolved `app.config.preview.features()` and propagate it into native
seat and verifier subagents and worker launch admission. Third-party Claude
Code is gated before probing/launch; it is not passed metacodes-only flags.
This increment adds no AgentCore ABI field: the shared revision-30 preview
setting and SDK bindings come from the preview framework dependency.

Configuration precedence is `<state root>/config.json`'s `teamwork` object,
repository-root `.metacodes/teamwork.json` (a bare teamwork object), then
`--config-json <object>` / `--budget-usd` / `--max-rounds` /
`--check-command`. CLI overrides are applied left to right. `--id <id>`
selects a path-safe run id; otherwise one is generated and printed to stderr.
Provider options are `--provider`, `--model`, `--base-url`, `--api-key`, and
`--verbose`. This CLI uses an already-written request that `--approve`
approves as is, so it runs no interviewer. The Manager is the built-in
deterministic loop unless `seats.manager` names an external harness (see the
launched Manager below); model/effort on the built-in manager is rejected. The verifier
must be native; explicit verifier effort and tier aliases are rejected until
wired.

The request may start with option segments, each in square brackets:
`[skip-interview]` and `[seats=<role>:<harness>[:<model>],...]` (for example
`[seats=reviewer:claude_code,implementer:metacodes:fast]`). Segments are
removed from the request; the rest is the approved text. `seats` is a
configuration layer for this run only, above `.metacodes/teamwork.json` and
below the CLI options; a `claude_code` seat still takes its `command` from a
lower layer. An unknown, duplicated, unterminated or malformed segment fails
with `UnknownTeamworkSegment`, `DuplicateTeamworkSegment`,
`UnterminatedTeamworkSegment` or `InvalidTeamworkSeats` before any state is
created; a request without leading `[` is used byte for byte. A request file
whose own text starts with `[` (such as `[WIP] ...`), which earlier versions
accepted as is, is now refused; start it with any other character. `run.json` and
`teamwork status` record `request_source`: `request_file` (a CLI request
file), `skip_interview`, `interview` (the interviewer's draft approved
unchanged) or `user_edited` (text the user edited, then approved). Runs
saved before this field report `request_file`.

In the TUI, `/teamwork <request>` accepts the same segments and the same
configuration layers. With the `teamwork` preview feature off it prints an error and sends nothing
to the model. Otherwise the interviewer seat (either harness) reads a
disposable snapshot of the workspace and drafts a task statement, charged to
the run's budget ledger. The user answers `y` (approve), `e` (type a
replacement statement, shown again for approval) or `n` (reject). Each prompt
also states what approval authorizes: the dollar cap and seats per role,
every seat's harness and model, the pinned check, and merge-back into the
repository as uncommitted changes. With parallel candidates it also names
each candidate's seat, the judge, the per-candidate estimate and the raised
implementer/reviewer cap; a wallclock-only external seat is marked as having
no dollar cap. Ctrl+C while the interviewer drafts
cancels that seat (as `aborted`, even when the unreported spend of a killed
seat fills the cap) and leaves the next message unaffected. No
implementer, reviewer, worktree or `ORIGINAL_REQUEST.md` exists before
approval; the approved bytes are written to `ORIGINAL_REQUEST.md` unchanged,
then the run continues on a background thread with its own provider client,
and the TUI stays available. While a run is live, the TUI panel above the
input box shows its goal, `N/M done · $spent / $cap · <phase>` and one line
per seat with its harness and status (`queued`, `working`, `needs_you`,
`waiting`, `done`, `failed`); the interviewer is `needs_you` while the
approval prompt waits. `/teamwork status` prints that progress summary for
the session's run; `/teamwork status <id>` prints the same JSON as
`teamwork status`. In `metacodes-tui` the text after `status` names a run
only when it is one word of printable ASCII; anything else, such as
`/teamwork status page needs a rewrite`, is a request that begins with the
word `status`. One run
per TUI session at a time; leaving the TUI
cancels an unfinished run, which `teamwork resume <id> --approve` continues
under the same permission mode and sandbox settings. `[skip-interview]` skips
the interviewer: the same prompt shows the request text itself for approval.
After a rejected, failed or cancelled interview nothing has started; the run
directory then holds only the interviewer seat and its `budget.jsonl`, which
`teamwork status` does not read (it has no `run.json`).

`metacodes [--state-dir <dir>] teamwork status <id> [--json]` prints JSON
containing saved state/detail, repository, dispatch counts, audit results,
merge-conflict count, request source, seats and budget totals. It reads only run files: no
global provider configuration, credentials, startup, state rewrite or ledger
repair. A missing budget ledger means no charges yet. A torn budget tail is
reported and excluded from totals; `budget.pending` shows an outstanding
pre-call reservation without consuming, settling or deleting it. Reads during
execution are observations of individually atomic files, not one transaction.
`teamwork resume <id> --preview --approve` resumes from the approval stored with `run.json`.
The approved budget, check, seat models, effective permissions and sandbox
restrictions must match the run's saved fingerprints. Older CLI runs without
a host-policy fingerprint still support status, and need a new approval to run.
A run that reached its cap pauses in `budget_exhausted` with its worktree and
ledger kept; `detail` names the phase it continues from. Parallel candidates
that already have a verdict keep it, and unfinished ones continue in their
worktrees, within the approved rounds per role; a cap that does not cover
their estimate plus a launched Manager's allowance is refused and the run stays paused. A `wallclock_only` seat that ran out of time also ends in
`budget_exhausted`, with `detail: null`: a higher dollar cap would not help,
so it cannot continue. While a launched Manager still holds its allowance,
the run stays locked until that allowance is settled. `teamwork resume <id>
--approve --budget-usd <dollars>` approves a higher cap for such a run and
continues it there. The new cap must exceed the approved cap and the spend so
far, which stays charged against it (`CapNotRaised` otherwise);
`NotResumable` refuses any other run. Without `--budget-usd`, the cap never
changes. Review, audit and merge-back rules are unchanged.
Inherited native seat models are pinned before the first dispatch. Provider
credentials/endpoint can be supplied again. Resume also accepts the originally
saved repository when invoked elsewhere. An OS lifetime lock permits one
driver per run. Ctrl-C forwards cancellation to the run. Exit codes are 0 for
done/status/help, 1 for runtime failure and 2 for invalid input/refusal.

`teamwork run` and `teamwork resume` take `--events`: stdout then carries one
`teamwork.snapshot` wire line once the run is open, a `teamwork.event` line
for every seat status change and phase change, and finally the status JSON
(which has no `v`). The lines are specified in
[WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#16-teamwork-progress-lines) and pinned by
`tests/fixtures/wire/v1/teamwork.jsonl`. A Zig host gets the same events
in-process by setting `teamwork_runtime.Deps.observer` to a
`teamwork_progress.Observer`; each `Event` carries the change and the
`Snapshot` after it, and `teamwork_progress.Board` keeps the latest snapshot
for a host that renders from another thread (`publish`, `read`,
`currentRevision`). `interview.draft` reports the interviewer seat the same
way and `interview.finishApproval` moves it from `needs_you` to `done`.
An AgentCore Session with teamwork preview and extended events enabled delivers
interview changes during the driving call. After approval, idle polls deliver
`teamwork_snapshot` before worker `teamwork_event` changes for that run.
Their payloads are the corresponding v1 line's `data`, including the full
board for a run that skipped the interview. See the
[Teamwork ABI](AGENTCORE_BINARY_ABI.md#teamwork).

A launched Manager (#545) is configured with `seats.manager` as a
`claude_code` seat (absolute `command`, optional `model`/`effort`) and a
top-level `manager_budget_usd`: its dollar allowance out of `budget_usd`,
greater than zero and below the cap. `teamwork run`, `teamwork resume` and
the TUI's `/teamwork` then start the Manager CLI themselves instead of the
deterministic loop; worker harnesses stay configured per seat, independently
of the Manager's. Before the Manager starts, `budget.jsonl.hold` durably holds
its allowance, which workers and the audit cannot spend; the Manager's
reported cost settles it, and a Manager stopped without a cost report (cancel,
budget, crash, timeout) is charged the whole allowance as `reserved`. Reopening
a run whose Manager was live consumes the hold once and never grants it again;
the next Manager is a new seat (`manager-<n>`) with a new hold. The Manager
runs in Sandbox Foundations with its seat directory as working directory and
only writable root, default permissions with prompts refused, and its tools
limited to the teamwork MCP tools served by the controller in the host
process. The approval prompt names the Manager and its allowance.
Validation errors: `ManagerBudgetMissing`, `ManagerBudgetWithoutExternalManager`,
`InvalidManagerBudget` and `ExternalManagerWallclockOnly`; a Manager CLI that
fails its compatibility probe ends the run `failed` with
`manager_unavailable`. `teamwork mcp` with an external `seats.manager` fails
with `UnsupportedManager`: there the MCP client is the Manager. Windows has no
launched Manager (`UnsupportedPlatform`). `teamwork status` shows an
outstanding hold as `budget.manager_hold` and excludes it from
`remaining_usd`.

`teamwork mcp --request-file <file> --approve --budget-usd <cap>` starts
the same approved lifecycle and serves the [Manager MCP protocol](TEAMWORK_MCP.md)
on stdin/stdout. The built CLI binds `Server.init(gpa, run).serve()`. The CLI host exposes
`teamwork_command.Host.create(arena, app, cfg)` / `Host.deps()` and
`executeWithMcp(arena, app, prepared, ?McpHost)`. The `McpHost.serveFn(gpa,
run)` callback owns stdin/stdout until return; it receives a live approved
`runtime.Run` instead of running the deterministic loop. Without a bound
callback the command refuses before App startup. See
[TEAMWORK_DESIGN.md](TEAMWORK_DESIGN.md) for the runtime contracts.

Budget admission writes `budget.jsonl.pending` before a paid worker/audit
call. A durable charge settles it; restart consumes an unresolved allowance
as `reserved` instead of treating unknown spend as zero. `reserved` is cap
consumption, not a measured bill. With `teamwork mcp` the cap does not
include the MCP client's own Manager model calls; snapshots say so with
`budget.manager: "outside_ledger"`.

The completion auditor's PASS includes the reviewed tree ID. Pinned checks
and verifier probes run in a disposable checkout of that tree. Merge-back
checks full file preimages against a private Git index. Changes to submodule
commit pointers are refused and the candidate and patch are retained.

Teamwork CLI hosts set `Config.mcp_connect = .disabled`: configured outbound
MCP servers (including imported Claude Code config) are not launched. The
built-in tool surface is still published before seat dependencies are built.
This prevents recursive launches of the teamwork endpoint and empty native
seat tool lists. Ordinary CLI and TUI MCP connection modes retain their behavior.

`metacodes --help` summarizes everyday commands and options, while
`metacodes --help-all` enumerates the full flag set (routing, server, plugins,
and evaluation gates) and is the authoritative pre-1.0 surface;
`metacodes --version` prints one line, `metacodes <semver>`
(with `+<commit12>` on a `-dev` build, plus `.dirty` when the tree was dirty).
`metacodes --version --verbose` prints that line followed by the build identity
(commit and dirty state, Zig, target and optimize mode, AgentCore ABI revision,
config schema, the ripgrep and TinyKG versions with the digests the vendored
manifests pin for the target, layout).
`metacodes --version --json` prints that identity as one JSON document:
`{name, version, commit, dirty, zig, target, optimize, release_layout,
contract: {binary_abi_version, binary_abi_revision, config_schema_version},
expected_runtime_assets: [{name, version, sha256}]}`, where `sha256` is null
when the vendored bundle has no artifact for the target. `metacodes doctor
[--json | --plain] [--strict]` reports where ripgrep, TinyKG (CLI and daemon) and the
Lean governance kernel resolve from (`source`: `env`, `config`, `adjacent`,
`path`, `fallback`; the kernel is checked twice, as `formal_kernel` and
`project_kernel`, both naming the one `metacodes-lean-kernel` binary), the SHA-256 of each resolved file, the digest the file is
held to (the build's pin, or the environment pair's digest for a kernel named by
`METACODES_LEAN_KERNEL_PATH`/`_SHA256`), `match`, and
`provenance`: for the kernels, whether the sidecar beside the kernel is a valid
manifest for *that* kernel (`formal_kernel`: the v4 manifest plus build
receipt; `project_kernel`: the v6 manifest); for `tinykg`/`tinykgd`, whether
the staging receipt beside the binary (`<name>.provenance.json`,
`metacodes.tinykg-binary-receipt/v2`) describes that file (recorded digest,
role, version line, storage contract, and for a bundled binary its bundle key
and source commit), null when there is no receipt; null for ripgrep. A
`provenance` of false fails `--strict`. At a terminal the report is a readable
summary (one line per component, digests shown only on a mismatch, a closing
verdict; colour unless `NO_COLOR`); `--plain`, and any output that is not a
terminal, keep one `key=value` line per check, which scripts parse; `--json` emits
`{checks: [{name, resolved_path, sha256, expected_sha256, match, source,
provenance}]}` with `name` in `ripgrep`, `tinykg`, `formal_kernel`,
`project_kernel`, `tinykgd`, plus a `kg` object when the TinyKG diagnosis could
be built and a `local_config` object for `<state root>/.env`
(`{path, state, accepted, ignored, malformed_lines, permissions}`: the names a
session reads from it and the names it ignores, never a value; `state` one of
`absent`, `read`, `unreadable`, `not_a_file`, `too_large`, `no_state_root`;
`permissions` the POSIX mode as `"0600"`, null on Windows); the plain form adds
a `local_config` line, and neither affects `--strict`. `--strict` exits 1 when a binary is unresolved or mismatched, when a
resolved kernel's `provenance` is not `true`, or when an environment override
was present but resolved nothing (`source: "env"` with a null `resolved_path`);
an unpinned kernel or daemon may be absent. The two Lean kernel checks
(`formal_kernel` and `project_kernel`, and no other check) also report a
`state`: `--json` adds `"state":"<state>"` to those two entries, plus
`"warning"` when there is a note (a retired variable, an invalid `lean_kernel`
setting); the plain line ends with ` state=<state>`; the terminal summary
spells out an absent or corrupt kernel (`not installed (run metacodes lean
install)`, `not installed (auto_download disabled in config.json)`,
`downloading Lean component`, `corrupt (fallback state is invalid)`). The states are `installed_ok`,
`not_installed`, `disabled_by_config` (not installed, and
`lean_kernel.auto_download` is off), `downloading`, `corrupt`,
`digest_mismatch`, `env_override` (a `METACODES_LEAN_KERNEL_PATH`/`_SHA256`
override that is incomplete, names nothing usable, does not match or has an
invalid sidecar) and
`legacy_env_warning` (a retired `METACODES_FORMAL_KERNEL_*` or
`METACODES_PROJECT_KERNEL_*` variable is still set; it is ignored). An absent kernel
(`not_installed`, `disabled_by_config`, `downloading`) does not fail
`--strict`; `corrupt`, `digest_mismatch` and `env_override` do.

`metacodes lean <status|install|remove>` manages that kernel without starting
a session ([LOCAL_CONFIG.md](LOCAL_CONFIG.md#lean-kernel)); `metacodes lean
--help` prints the usage. `lean status [--json]` makes no network request and
prints the kernel's `state` (one of the doctor states but
`legacy_env_warning`, which it prints as a warning line instead),
`installed`, `location`, `source`, `path`, `version`, `sha256`,
`expected_sha256`, `provenance`, `auto_download` and `archive_pin`, one
`key: value` line each; `--json` prints one object with those keys plus
`legacy_env` and `config_error`. It exits 0 whatever the state. `lean install
[--from <path>]` downloads the Lean archive this build pins (writing progress
lines to stderr while transferring), verifies it and
installs it; `--from` installs from an unpacked directory or a local archive
that matches the pin (`.tar.xz` on Linux and macOS, `.zip` on Windows,
`.tar.gz` only when the build pins it). A build without an archive pin (a
source build) refuses the download and asks for `--from <dir>` or the
`METACODES_LEAN_KERNEL_PATH`/`METACODES_LEAN_KERNEL_SHA256` pair. `lean remove`
deletes the installed kernel and installer leftovers and keeps
`<state root>/project-rules/`. The download goes to
`https://downloads.metask-ai.com/metacodes` first and to the GitHub release
second; `METACODES_LEAN_KERNEL_BASE` and `METACODES_LEAN_KERNEL_FALLBACK_BASE`
point them at a mirror
([LOCAL_CONFIG.md](LOCAL_CONFIG.md#lean-download-mirror)).

`lean_kernel.auto_download` in `<state root>/config.json` (default `true`;
`METACODES_LEAN_KERNEL_AUTO_DOWNLOAD` set to `1`/`true` or `0`/`false`
overrides it) decides whether a session may download the kernel when a project
with active project rules needs it. Such a session prefetches the kernel in the
background when it opens, and a run that needs it waits at most 60 seconds
(`Esc` cancels the wait in the TUI). When the kernel cannot be made ready
(`auto_download` off, the download failed, timed out or was cancelled, or the
build pins no archive), the run is refused with a hint to run
`metacodes lean install`; it never runs without the rules. A project without
active project rules makes no request. AgentCore packages pin no archive and do
not download the kernel: a host that enforces project rules is started with
`METACODES_LEAN_KERNEL_PATH` and `METACODES_LEAN_KERNEL_SHA256` set to the
`path` and `sha256` that `metacodes lean status --json` prints, using the
metacodes version that activated the rules. `lean_kernel` is validated
strictly: a `lean_kernel` that is not an object, an unknown key inside it, a non-boolean
`auto_download` or an invalid `METACODES_LEAN_KERNEL_AUTO_DOWNLOAD` is an error,
which `lean status` and `doctor` report. `metacodes terminal-setup
[--dry-run | --restore] [--terminal <name>] [--keybindings <file>]` (also
`/terminal-setup` in the TUI) binds Shift+Enter to a newline in Apple Terminal
or a VS Code build's `keybindings.json` after a backup, and `--restore` undoes
it; it exits 0 when the terminal is set up or needs nothing, 1 when it left the
terminal alone or the change failed ([TERMINAL_SETUP.md](TERMINAL_SETUP.md)).
In the interactive prompt of both interfaces Enter and Ctrl+M submit, and
Shift+Enter (where the terminal reports it), Ctrl+J and a `\` before Enter
start a new line; a line feed written to the terminal is a line break, not a
submit. Piped input and a dumb terminal are read line by line. The footer of
both interfaces names the newline key that works in this terminal:
`shift + ⏎ for newline` where Shift+Enter arrives as its own key, otherwise
`ctrl + j for newline`, and `\ + ⏎ for newline` only where Ctrl+J cannot be
counted on either ([TERMINAL_SETUP.md](TERMINAL_SETUP.md#the-footer-hint)).
`metacodes terminal-setup --newline-state` changes nothing and prints one line,
`<key>[:<reason>]`: the key that inserts a newline in this terminal going by its
settings (`shift-enter`, `ctrl-j` or `backslash`) and, for the last two, what
stands between it and Shift+Enter when something does (`setup-available`,
`restart-terminal`, `vscode-remote`, `tmux`); with `METACODES_NO_PROBE` set or
without a state directory it prints `backslash`. On Windows the line ends in
CR LF, as the subcommands' standard output does there (it goes through the C
runtime in text mode), so a reader trims it. `metacodes terminal-setup
--ask-again` removes `<state root>/terminal-setup/offer.json`, the answers to
the terminal setup question asked at startup. Either takes no other argument.
That question is asked once per terminal, before the interface starts, where
setup has something to add (Apple Terminal, a local VS Code build);
`METACODES_NO_TERMINAL_SETUP_OFFER` (any value) turns it off
([TERMINAL_SETUP.md](TERMINAL_SETUP.md#the-first-start-question)).
`METACODES_NO_KEYBOARD_ENHANCEMENT` (any value) keeps the interactive TUI from
turning on the Kitty keyboard protocol and xterm modifyOtherKeys in any
terminal, and from asking the terminal about them at startup
([TERMINAL_SETUP.md](TERMINAL_SETUP.md#turning-the-keyboard-protocol-off)).
The terminal interface (`metacodes-tui`) draws on the alternate screen and
reports the mouse unless `<state root>/config.json` says `"mouse": false`,
`METACODES_NO_MOUSE` is set (any value) or it runs inside GNU screen: the
wheel scrolls the conversation and dragging with the left button copies the
text under the drag when the button is released. It sends the text as OSC 52
and, in a local session on macOS, also to `pbcopy`, then shows
`✓ Copied <n> chars` in the accent color when `pbcopy` took it (in a local
Windows session whenever it puts the text in the Windows clipboard: a mouse
drag, or Ctrl+Y on a login link),
`✓ Sent <n> chars to the terminal's clipboard` when OSC 52 was the only
way, and, inside a tmux whose `set-clipboard` is not `on` (asked once at
start with `tmux show-options -sv set-clipboard`), `! tmux did not pass it
on: set-clipboard on` in the warning color. `<n>` counts characters with
thousands separators (`1 char`, `2,207 chars`); the monochrome theme writes
`+` for `✓`. While the mouse is reported, the terminal's own selection needs
its modifier key (Shift in most terminals, Option in iTerm2). Linux needs a
terminal that accepts OSC 52. On Windows it reports the mouse through the
console input mode (`ENABLE_MOUSE_INPUT` on, `ENABLE_QUICK_EDIT_MODE` off
while it owns the console, the original mode back when it lends the console
or ends), and a drag also copies to the Windows clipboard and, in a local
session, a right-click pastes the Windows clipboard's text into the prompt
as one paste; Windows Terminal selects for itself with Shift held
([TERMINAL_SETUP.md](TERMINAL_SETUP.md#on-windows)).
A scheduled prompt that comes due (`CronCreate`, `ScheduleWakeup`) starts a
turn once nothing is running or queued. While a list or form waits for the
user (`/model`, `/skills`, `/resume`, `/login`, `/metask`, a feedback report,
a Teamwork interview) it waits too, and runs once when that is closed;
choosing another session there cancels it and says so. The transcript view,
`/help` and the question that follows a failed turn do not hold it back.
`metacodes mcp add <name> <url> [--type http|sse] [--header <name>=<value>]... [--force] [--no-check]`,
`metacodes mcp add <name> [--env <name>=<value>]... [--force] [--no-check] -- <command> [<arg>...]`
and `metacodes mcp add-json <name> '<json>'` write a server into `mcpServers`
of `<state root>/config.json` (only that member changes; atomic, mode 0600),
taking Claude Code's and Codex's spellings of the same options too, and
`metacodes mcp remove <name>` takes it out. `add` refuses an entry no session
could use, then connects the server once and prints the outcome (a 401 names
`mcp login`; `--no-check` skips it). They exit 0 once the file is written,
whatever the check found; 1 when the name is already configured without
`--force`, is not in `mcpServers` (for `remove`), or the file cannot be read,
parsed or written; and 2 for a usage error or an entry no session could use
([SKILLS_AND_MCP.md](SKILLS_AND_MCP.md#adding-and-removing-servers)).
`metacodes mcp login <server> [--no-browser]` runs the MCP OAuth flow for a
configured HTTP or SSE server and stores the token that later sessions send and
refresh; `metacodes mcp logout <server>` forgets it and `metacodes mcp list`
prints each configured server's transport, how it authenticates and, unless
`--no-check`, whether it connects; they exit
0 on success, 1 when the server is unknown, is not a URL server, already sends
a configured `Authorization`, or the login fails (including a server that
answers the new token with 401 or 403, and a browser that does not come back
within `METACODES_LOGIN_CALLBACK_TIMEOUT_MS`; nothing is stored then), and 2
for a usage error
([SKILLS_AND_MCP.md](SKILLS_AND_MCP.md#authorization-oauth)).
The flag surface is fail-closed: an unknown flag or a positional argument
exits with code 2 and names the offender, and so do `--model`, `--base-url`,
`--api-key`, `--settings`, `--allowedTools`/`--allowed-tools`,
`--disallowedTools`/`--disallowed-tools` and `--add-dir` given without a
value (`error: missing value for <flag>`). No unknown argument is silently
ignored, because evaluation harnesses pass treatment configuration through
this surface. Headless
automation uses `-p/--print` (or `-` for stdin) with `--json`/`--stream-json`
NDJSON output and optional `--timeout <seconds>` (positive integer seconds,
also accepted as `--timeout=<seconds>`, headless only — refused with exit 2
outside `-p/--print`). When `--timeout` elapses from the start of the run,
the run stops through the same cancellation path as Ctrl+C (aborting in-flight
model requests, retry backoff waits, running tool subprocesses, background
sub-agents, and background job waits while saving completed session turns),
writes `timed out after <N> s` to stderr, reports `"stop_reason":"timeout"`
with `"timeout_seconds":<N>` and `"error":"timed out after <N> s"` in
`--json`/`--stream-json` output, and exits with code 1. The `--timeout` timer
starts after MCP servers finish connecting; MCP server startup uses its own
connection timeout. Introspection uses `--dump-prompt` and `--dump-plugins`.
Before each retry of a model request, print mode writes one line to stderr,
`model request attempt <n>/<max> failed after <s>s: <reason>; retrying in <s>s`;
when waiting for response headers (after 20s and every 1m thereafter) or for new
body content (after 60s and every 1m thereafter) without `--stream-json`, it
writes plain non-spinning wait lines (`Still waiting for a response · <elapsed>`
or `No new content for <elapsed>`) to stderr; stdout and `--json` are unchanged.
With `--stream-json`, stdout additionally emits `wait_notice` (`seq`, `active`,
`kind`, `elapsed_ms`, `remaining_delay_ms`, `attempt`, `max`, `reason`,
`leave_recovery_note`, `outage_elapsed_ms`), `retry_notice` (`attempt`, `max`,
`delay_ms`, `next_attempt`, `outage_elapsed_ms`, `retracted_visible_output`,
`reason`), and `retry_attempt` (`attempt`, `max`,
`outage_elapsed_ms`, `reason`; connection retries and same-turn mid-stream
re-issues count their attempts separately from `1`) NDJSON events. Across all
three events, `outage_elapsed_ms` comes from one awake-clock outage origin:
`connection_failed`, `dns_failed`, and `tls_failed` measure from when the
failing attempt started connecting (including the wait before the first
failure); `stream_interrupted` measures from when the stream drop is detected;
recovery resets the clock; and non-outage retry reasons (`rate_limited`,
`overloaded`, `server_error`, `head_timeout`) reset and report `0`.
`metacodes runner` (and the AgentCore bundle's standalone `metacodes-runner`)
takes the same print-mode options and prints the same
output without the terminal UI; see [HEADLESS_RUNNER.md](HEADLESS_RUNNER.md).
It also has the kernel's own subcommands, `doctor`, `kg`, `kgd`, `ledger`,
`sealed` and `teamwork`, with the same arguments, output and exit codes as
`metacodes <subcommand>`, which runs the same code
([HEADLESS_RUNNER.md](HEADLESS_RUNNER.md#kernel-subcommands)).
Two independent preview features default to off and are selected only by
their own switches; the shared preview setting neither selects nor blocks them.
`--harnessmm` / `--no-harnessmm`
enables bounded runtime EDGs, guarded reuse of decisions through the native
tool dispatcher, and durable callback-substitution certificates; the
[HarnessMM protocol](HARNESSMM_PROTOCOL.md) defines supported guards and
conservative fallback. `--rsi` / `--no-rsi`, with `--rsi-policy <file>`,
enables the evolved procedural instruction and its own local ridge router
together. With RSI off, its policy is not opened or required; with HarnessMM
off, plans are not admitted and certificates are not read or written. Neither runtime switch
starts optimization. The [RSI protocol](SKILL_RSI_PROTOCOL.md) defines offline
training, budgets, exact features, hash binding and host-origin injection.
Zig consumers use `harnessmm`, `skill_rsi`, and `agent_loop.Options.harnessmm`,
`rsi` / `rsi_policy`. Explicit child
selections use the matching `subagent.SpawnOptions` fields; fresh children
default to no selection, while background root continuation retains it.
The policy is borrowed for the run or job lifetime. Restoring a conversation
does not restore feature permission or execute historical graphs; inactive
host guidance is omitted only from provider projection. C ABI layouts are
unchanged by these selections and AgentCore Sessions do not implicitly inherit CLI features.
`metacodes update [--check] [--version X.Y.Z] [--release-base <url>]
[--allow-downgrade] [--no-sdk] [--ignore-running] [--skip-lean] [--json] [--verbose]` brings the install
the executable belongs to up to date from CloudBase, the default release base for every
install; a development install is replaced by the release (doc/UPDATE_DESIGN.md §15).
`--release-base` names another base for one run and is not recorded.
- **AgentCore SDK:** whenever the installer runs without an SDK, it receives
  `--no-sdk` and removes an earlier `<prefix>/sdk/agentcore/` unless a link or
  running process still uses it. That happens during `metacodes update` when
  the release carries no SDK, during `scripts/install.sh` when no SDK is
  supplied (published releases download a matching SDK when the release carries
  one unless `--no-sdk` is passed; `--dev` requires `--with-sdk` or `--sdk`;
  local archives require `--sdk`), and during `scripts/install.ps1` when `-Sdk`
  is absent. Passing `--no-sdk` to `metacodes update` keeps the installed SDK
  as it is ([GETTING_STARTED.md](GETTING_STARTED.md),
  [INSTALL_DESIGN.md](INSTALL_DESIGN.md#4-installer)).
- **Lean component:** a downloaded Lean kernel that matches the new version's
  pin is kept. The new version's is downloaded when the install had a
  downloaded one or any project on the machine has active project rules
  (`metacodes lean status --json` reports `active_rules`), unless
  `--skip-lean` or `lean_kernel.auto_download: false`. The two kernels 0.18.2
  bundles are removed and do not count as a downloaded one. After a downgrade
  (`--allow-downgrade`) succeeds, any leftover Lean component files under
  `<prefix>/libexec/metacodes/` whose digest does not match the target
  release's pin (and transient installer leftovers) are removed so older
  releases do not retain stale Lean binaries (`--check` notes this beforehand
  without changing disk); a failed downgrade leaves the existing Lean install
  intact. A failed download
  is a `warning:` line naming `metacodes lean install [--from <archive>]`; the
  update still exits 0. Otherwise no Lean request is made. `metacodes install
  --upgrade` does the same and takes `--skip-lean` too.
- **Exit codes:** 0 when it is done or there is nothing to do, 1 when it is
  refused or fails, 2 for a usage error, and 3 with `--check` when an update
  or repair is available.
- **`--json` result:** one document on stdout,
  `{action, source, from, to, prefix, origin, sdk, checked_only,
  stopped_services, running_sessions, sessions, services, notes}`.
  - `stopped_services` and `running_sessions` are what a real run did: the
    TinyKG service pids it stopped and the session pids it left running
    (`--ignore-running`). They are always empty under `--check`.
  - `sessions` and `services` are what `--check` found when an update or
    repair is available: the session pids that would refuse the update and
    the TinyKG service pids a real run would stop. The exit code stays 3
    either way. They are always empty without `--check`.
  - `action` is `up_to_date`, `newer_installed`, `upgrade`, `downgrade`,
    `repair` or `rebuild`.
  - `source` is `release` or `checkout`.
  - A failure prints `{action: "refused", error}` instead.
`metacodes uninstall` removes the install the executable belongs to and its own
launcher, after refusing if another session still runs from that prefix; this
install's TinyKG service is stopped first. It removes only the files the
install's `manifest.json` (and an installed SDK's) lists, the install record,
`.update/` and the folders that end up empty; anything else in the prefix is
named and kept, with the prefix folder. The on-demand Lean kernel, its
sidecars, `install.lock`, `staging/`, `downloads/`, `retired-*` and `*.old`
leftovers under `<prefix>/libexec/metacodes/` are removed too. A Lean kernel
in a shared state root (`components/lean-kernel/`) is kept and named, with
`run metacodes lean remove to remove shared Lean cache`. A state root inside the prefix is
removed with it, except its `projects/<hash>/project-rules/` folders, which uninstall never deletes (a state root or project it cannot check for them is kept, named, and the removal reported incomplete);
an outside state root is preserved. With an outside state
root, it also refuses while the old `<prefix>/state` still has files; move that
state elsewhere or delete it first. On Windows it refuses while its current
directory is inside the prefix, removes everything but its own executable and
install record before it exits, and leaves those two, their folders, the prefix
and the launcher to a cleanup process that waits for the CLI to exit. The
cleanup may write `started` to `%TEMP%\metacodes-uninstall-<pid>.log`, then
retries logging a final `removed ...` or `FAILED: ...` line for about 10 seconds
if the log is temporarily in use. If there is no final line, inspect the
remaining files: cleanup may have finished but been unable to write the log.
Exit 0 means removal completed or only that cleanup is left, 1 means refusal or
failure (a file that could not be removed is named, and the install stays
removable by running uninstall again), and 2 means a usage error.
- **Update notice:** an interactive TUI start of a release install offers a
  newer release that a background check, at most once a day, wrote to
  `<state root>/update-check.json`: `1` runs `update` and exits, `3` skips
  that version. `METACODES_NO_UPDATE_CHECK` or `METACODES_NO_PROBE` turns both
  off (doc/UPDATE_DESIGN.md §13).
- **Terminal setup question:** after the update notice, an interactive start
  in Apple Terminal or a local VS Code build where Shift+Enter is not set up
  yet asks whether to set it up: `1` or Enter runs `terminal-setup`, `2` asks
  once more at the next start, `3` never again. The answers are kept per
  terminal in `<state root>/terminal-setup/offer.json`; running
  `terminal-setup` by hand records `yes`, `--restore` records `never`, and
  `terminal-setup --ask-again` removes the file. It is not asked, and nothing
  is printed, unless standard input, output and error are all terminals, or
  when `TERM` is `dumb`, in an SSH session, or with `METACODES_NO_PROBE` or
  `METACODES_NO_TERMINAL_SETUP_OFFER` set (any value)
  ([TERMINAL_SETUP.md](TERMINAL_SETUP.md#the-first-start-question)).
- **Terminal interface:** in single-engine release builds (`-Dtui-lib`,
  `build.tui = "embedded"`), the Rust terminal interface is statically linked
  into `bin/metacodes[.exe]` and runs in-process with the invoked command name
  and newline key (`metacodes terminal-setup --newline-state`). No separate
  `bin/metacodes-tui[.exe]` is shipped, and upgrading from `0.18.2` or earlier removes the
  legacy file automatically. Builds created with `-Dtui=off`
  (`build.tui = "off"`) exit 2 on an interactive start with a message naming
  `-p/--print`; `-p`, `-`, `--resume-response`, `serve` and the subcommands
  still run. External handoff builds (without `-Dtui-lib` or `-Dtui=off`, used
  for development tests) hand over to an adjacent `metacodes-tui` with
  `METACODES_INVOKED_COMMAND` and `METACODES_TUI_NEWLINE` (on Windows giving
  the console its code page back first), and exit 2 if it is missing or cannot
  start. The built-in interface was removed: `--zig-tui` (any
  position, any mode) and, for an interactive start, `METACODES_TUI=zig`
  exit 2 with an `error:` line and a `Fix:` line that names what to drop. An
  interactive start also exits 2 before the hand-over, with `error: <flag>
  is not taken by an interactive session; pass -p/--print to run headless`,
  for a flag only a headless run, `serve` or a teammate takes:
  `--prompt-cache-key`, `--parallel-tool-calls`, `--response-format`,
  `--plugin-dir`, `--session`, `--record`, `--agent-teams`,
  `--teammate-mode` and the evaluation and harness gates (`--harnessmm`,
  `--no-harnessmm`, `--rsi`, `--no-rsi`, `--rsi-policy`,
  `--delivery-cadence*`, `--no-progress-updates`,
  `--progress-updates-observe`, `--host-check`, `--check-gate*`,
  `--learning-turn*`, `--verifier*`, `--test-integrity*`). `--team-name`,
  `--parent-session-id`, `--teammate-lease-id` and `--teammate-cwd` without
  `--agent-name` exit 2 in every mode. Non-interactive
  `metacodes -p "<prompt>" --resume [<title>]` (and stdin `-`) resolves saved
  sessions of the working directory using two-tier exact matching (current
  effective title or full `display_label` first, falling back to exact
  historical `title_guess` or superseded `auto_title` only when tier 1 finds no
  match, without numeric indices, short ID prefixes, or partial-substring
  guessing; a full 24-hex session ID is accepted silently for script
  compatibility and is omitted from help and user-facing messages), and stops
  with an ID-free error when none matches or when multiple sessions match.
  `metacodes-tui --resume [<title>]` resolves a title the same way and
  without one opens its session picker (or resumes the latest session when it
  has no full-screen terminal); without a full-screen terminal it prints
  `Resuming: <display_label>` to stderr in both cases, and a query the engine
  refuses exits 1 with the engine's single `error: --resume: ...` line, as the
  CLI does; on a full-screen terminal it opens the picker with the reason
  ([when a session does not open](#when-a-session-does-not-open)).
  `metacodes-tui` exits 2
  on an argument it does not take (`error: unknown flag '<argument>' (use
  --help to list supported flags)`), on an argument that is not UTF-8, and
  when `METACODES_API_KEY_FD`, `METACODES_RECORD_DIR` or
  `METACODES_LONG_HORIZON_ARM` is set (even to an empty value), with
  `error: an interactive session does not read <name>; unset it, or pass
  -p/--print to run headless`; it starts nothing else.
  `metacodes-tui` takes `--openai-protocol` (`chat`, `chat_completions` or
  `responses`), `METACODES_OPENAI_PROTOCOL`, `--auth-precedence`
  (`api-key-first` or `oauth-first`, also spelled with `_`) and
  `METACODES_AUTH_PRECEDENCE` itself, by the rules `metacodes -p`
  follows: a flag wins over its variable, which applies
  only when the flag is not given; a `METACODES_OPENAI_PROTOCOL` outside
  those three words (an empty one included) exits 2 with `error: invalid
  METACODES_OPENAI_PROTOCOL '<value>'` even next to the flag; and a
  `METACODES_AUTH_PRECEDENCE` outside its words is ignored. On a route on an
  OpenAI wire or on Metask, the route the provider lists for the model on
  that wire is taken when there is one, otherwise the route's endpoint moves
  to `/chat/completions` or `/responses` (Metask: `<gateway
  origin>/v1/chat/completions`). On a route that speaks another wire
  (Anthropic Messages, Gemini, Bedrock Converse) it moves to the provider's
  OpenAI route, the one of that protocol first, and shows `the OpenAI
  protocol <p> moves <provider> from its <wire> route to its OpenAI route:
  <endpoint>` at the start; a provider with no OpenAI route, or a
  `--channel` or `--offer` that names its other route, exits 2 before any
  request with the reason `metacodes -p` gives. Metask with `responses`
  exits 2 with `error: Metask exposes the OpenAI chat/completions route, not
  Responses API`. `oauth-first` puts a stored Metask sign-in, or the OAuth
  token in `auth.json`, before a Metask key from the shell or `.env`; both
  settings stay for the session, and a `/model` switch takes the protocol of
  the route it switches to.
  A missing or bad value for an argument it takes is refused with exit 2
  (`error: missing value for <flag>`) before those variables are looked at.
  When its input is a pipe, `TERM` is `dumb`, or the full screen cannot
  start (a Windows console without VT processing, for example),
  `metacodes-tui` answers permission requests and questions from the file
  `METACODES_ANSWERS` names,
  one answer per non-empty line, in order: an
  answer that starts with `y` or `a` (either case) allows once and any other
  denies, writing `[Permission] <tool>: queued answer '<answer>' -> allowed`
  (or `denied`) to stderr, followed by the reason in parentheses for a
  request that writes a stored password to a file or exports a keychain
  (`credential_to_file`); a question takes an option number, comma-separated
  numbers for one that allows several, or the line as its answer. Once the
  answers run out a permission request is denied and a question takes its
  first option. A file it cannot read is a warning on stderr; without the
  variable it refuses every request. Commands that need the full screen print what to
  do instead and change nothing: `/model` without a model id, or with a
  name that matches no model, names `/model use <model-id>` and `--model`,
  `/login` names `metacodes login`,
  `/transcript` says the conversation is already printed, and `/memory edit
  <slot>` names the file. `/teamwork <request>` names a full-screen
  terminal and `metacodes --preview teamwork run --request-file <file>
  --approve`, and a `/teamwork` proposal waiting for approval is rejected
  with a note. `/exit`, `exit` and the end of the input print
  `Goodbye!` once.
- **Not in `metacodes-tui`:** it does not run `/btw`, `/recap`, `/config`, `/loop`, `/doctor`, `/alias`, `/providers`, `/theme`, `/kg`, `/cost`, `/edit`, or `/memory edit auto`. A `/memory` subcommand answers its usage there; the others are plain text and go to the model as typed, with a note that they are not registered commands or skills. Its colors follow the terminal background; `--no-theme` and `NO_COLOR` turn them off, and a `theme` key in `config.json` is ignored (only `mono` and `monochrome` print a startup notice naming the file, `--no-theme`, and `NO_COLOR=1`). A cost budget stop names the input and output tokens of the session.
- **Input during a reply (`metacodes-tui`):** while a reply is being
  generated the slash menu and `Tab` completion work as they do at the idle
  prompt, and what a typed line does depends on what it is. Plain text
  submitted with `Enter` is queued to run as the next turn when the reply
  ends; pressing `Ctrl+Enter` at an empty prompt (or `Tab` when the terminal
  does not report `Ctrl+Enter` apart from `Enter`) sends the next queued
  plain-text message into the running turn (`session_submit_input`), echoed
  when the model takes it at the next turn boundary (or becoming the next
  turn if the reply ends first). A `!cmd` shell line waits for the reply to
  end. A line is a slash command by the
  idle prompt's rule: without the blanks around it, it is `/`, a name
  (letters, digits and `_`, with `:` or `-` after the first character, or
  characters outside ASCII), and then a space, tab, line break or the end of
  the line, and the name is a command or a Skill the user can invoke; what
  follows the name, later lines included, is its arguments. Any other line,
  `/usr/bin is missing`, `/tmp is full` or `/modle hello` alike, is plain
  text, at the idle prompt as during a reply: it goes to the model exactly
  as typed, and when it has a name of that shape a note under the echoed
  line says `/<name> is not a registered command or skill, so it was sent as
  a message.`, with `Did you mean /<command>?` when one is close. The note
  is never sent. A slash command is never sent to
  the model; each one is in one of three classes, by what it touches in the
  kernel:

  | During a reply | Commands |
  |---|---|
  | Runs at once: it reads the interface's own state, files, or runtime-scoped listings that may overlap a Run | `/help`, `?`, `/status` (from what the session last reported: `describe` is `BUSY` during a Run, so the MCP line reads `see /mcp`), `/permissions`, `/transcript`, `/terminal-setup`, `/agents`, `/hooks`, `/mcp`, `/memory` (list), `/release` (refused with the reason), `/resume` with or without a filter (`metacodes-tui` opens its session picker, prefilled with the filter; a session chosen there during a reply loads once the reply ends), `/teamwork status`, `/effort` alone, `/mode` alone, `/mode <name>` (the kernel applies it from the next permission decision of the running turn), `/goal stop` (the continuation stops at once; a wakeup the model scheduled is cancelled when the reply ends, since scheduled jobs are `BUSY` during a Run), `/goal help`, and a command that only prints its usage |
  | Runs at once, takes effect when the reply ends | `/model [filter]` (the picker opens; the choice prints `→ <model> once this reply finishes` and is committed then; a commit that fails then prints `switch to <model> failed (<reason>); the previous route is still active`), `/model use <model>` and `/model <id>` (resolved at once; the model found is committed the same way), `/effort <level>` (`→ reasoning effort <level> once this reply finishes`), `/skills` (the dialog opens and reads the catalog; changes made in it print `→ <n> skill overrides once this reply finishes` and are written to `skillOverrides` then, never while the turn runs), `/mcp reconnect [server]` (connecting starts; the running turn keeps the tools it started with) |
  | Waits for the reply to end, since it starts or replaces a turn or changes the session a Run holds | `/clear`, `/compact`, `/retry`, `/rewind`, `/commit`, `/init`, `/review`, `/login`, `/logout`, `/exit` and `exit`, `/add-dir <path>`, `/feedback`, `/bug`, `/memory edit`, `/teamwork <request>`, `/goal` (view, set, edit, budget, pause, resume, complete, blocked, clear, run: the goal API is idle-only), and a skill's `/<name>` |

  What a command prints during a reply stays where it was typed: the rest
  of the reply continues below it.
  In `metacodes-tui`, `/compact` holds the session the same way a reply does
  and these classes apply while it runs: the line above the prompt reads
  `Compacting conversation…` with the seconds it has taken, the prompt keeps
  taking input, and a message typed meanwhile is sent once compaction ends.
  Esc stops it and prints `Compaction cancelled; history was not changed.`
  Shell commands started with `!` run the same way on a worker thread while
  the line above the prompt reads `Running shell command…`: `Esc` or `Ctrl+C`
  interrupts the running command immediately and prints `Interrupted`,
  cancelling held commands while keeping waiting plain messages.
  The second class keeps one choice of each kind until the reply ends: a
  later `/model` choice replaces the earlier one, a later
  `/effort <level>` the earlier level, and a later `/skills` change the
  earlier change to the same skill. When the reply ends, however it ends,
  the model choice is committed first, the skill overrides are written next in
  the same step, and the effort level is set last — once a queued model switch
  has answered and its offers have reloaded — whatever order they were typed
  in. The level is therefore set on the model the session has after the switch,
  and a model that takes no reasoning level answers `/effort failed: ...`. The
  `/skills` dialog shows what is saved, not the changes that are waiting:
  opened again in the same reply it cannot take a waiting change back, and
  closing it unchanged prints `No changes` while the waiting changes are
  still written.
  A command that waits prints `<command> will run when this reply finishes
  · Esc interrupts the reply and cancels it` and shows under the spinner
  with the other waiting input. When the reply ends, waiting input runs in
  the order it was typed, each command on its own and neighbouring plain
  messages joined by a blank line into one turn; a turn or an open dialog
  holds what follows it. `Esc` and `Ctrl+C` interrupt the reply as before
  (with the menu open too); an interrupted reply drops the commands that
  were waiting (`<command> was cancelled`, still in the input history) and
  keeps waiting plain text and shell lines, which run next. An `Esc` that
  arrives after the reply has ended on its own interrupts nothing, and the
  waiting commands run.
  Until an interrupted reply has stopped, the footer says `Stopping…`, or
  `Stopping… <tool> has not responded yet` while a tool call has not
  returned; text typed meanwhile stays in the input box, also after `Enter`.
  When it has not stopped 3 s after the interrupt, the footer adds
  `ctrl+c to quit`: the next `Ctrl+C`, `Ctrl+D` (with an empty box) or
  `/exit` prints `This turn is not saved yet. Press Ctrl-C again to force
  quit` (`Press Ctrl-D again`, `Run /exit again`), and the one after that
  leaves without waiting for the reply, keeping the box's text in the input
  history. `Ctrl+D` with an empty box during a reply interrupts it like
  `Ctrl+C`. A `/exit` (or `exit`) typed during a reply still waits for the
  reply to end, and the footer says `Exits after this reply. Run /exit again
  to stop it now.`; a second one while it waits interrupts the reply like the
  first `Ctrl+C`.
`metacodes --resume [<title>]` (or `--resume=<title>`) resumes a stored
session of the working directory with its conversation, goal and model route
restored, appending to the same transcript. In headless `-p`/`-`, `import`, and
`feedback reproduce`, session identifiers are internal only and are never
printed in ambiguity lists, help text, or import/reproduce hints; a full
24-character lowercase hexadecimal session ID is accepted silently for script
compatibility and is omitted from help text.

- **Value-less `--resume`:** omitting `<title>` (at end of argv or before a
  flag starting with `-`, including `-p` or `-`) opens the `metacodes-tui`
  session picker with the most recently updated unarchived session selected,
  or, in non-interactive `-p`/`-` mode and in `metacodes-tui` without a
  full-screen terminal (piped input or `TERM=dumb`), resumes the most recently
  updated unarchived session directly, printing `Resuming: <display_label>` to
  stderr (without an ID) or exiting non-zero if the directory has no saved
  sessions. Explicit `--resume=` or `--resume ""` exits 2 with
  `empty value for --resume`.
- **Two-tier exact title and `display_label` matching:** `--resume <title>` /
  `--resume=<title>` (use `=` for titles starting with `-`) resolves in two
  exact tiers: tier 1 matches the current effective title
  (`custom_title > auto_title > title_guess`) or full `display_label` exactly;
  only when tier 1 finds no match does tier 2 check historical titles
  (`title_guess` and any superseded `auto_title`) with the same normalization,
  `[<source>]` qualifier, and `include_archived` filtering. Both tiers require
  exact matches — numeric indices, short ID prefixes, and partial substrings
  are rejected — and tier-2 ambiguities list each matching session's current
  `display_label`. When titles collide within the same directory and
  source, the engine appends an adaptive local-time suffix
  (`<title> · [YYYY-]MM-DD HH:MM[:SS]`) and treats `" · "` and spaces as
  equivalent only at that trailing timestamp separator (never inside the title
  body). When titles collide across sources (e.g. `metacodes` and `metawork`),
  ambiguity errors list `<display_label> [<source>]` candidates (no IDs, no
  numbers) which can be copied directly back to `--resume "<line>"`.
  `display_label` timestamps are computed in the machine's local timezone from
  the stored UTC `created_at_ms`: on POSIX, `platform.timezone.local` uses the
  historical local offset (including historical DST), whereas on Windows it
  returns only the current timezone offset, so historical sessions across a DST
  boundary on Windows may differ by one hour, and moving across machines or
  timezones can change `display_label`.
- **Mode combinations:** `--resume` works with `-p` / `--print` or stdin `-`
  (printing `Resuming: <display_label>` to stderr before running the prompt) as
  well as interactively. `--resume` beside `serve`, `--resume-response`,
  `--session`, `--agent-name`, `--dump-prompt`, or `--dump-plugins` is a usage
  error (exit 2). A query that matches no session or matches multiple sessions
  exits 1 before calling the model. When `-p` / `-` is passed with `--session`
  naming an already-persisted session, headless startup likewise loads the
  prior persisted conversation before running the new turn.
- **Archived sessions:** a session archived in MetaWork, or by another
  AgentCore Host through `transcript->set_archived`, is left out of the
  `/resume` picker and its line-mode list, value-less `--resume` never picks
  it, and `--resume <title>` does not match it, not even by its full session
  ID. metacodes has no command or key to archive a session, list archived
  sessions or unarchive one; unarchive it in the product that archived it.

Under the banner, a resumed interactive session writes the conversation back as
its turns were shown live (at most the last 200 messages, opening at a typed
prompt, after a dim count of the rest; `/transcript` shows all of it). What the
live view never showed stays out: messages the runtime wrote itself
(`Message.origin = host`, recorded as `"origin":"host"` in `transcript.jsonl`;
a record without the key is the user's or the model's) and text blocks that
ride along with tool results. A recorded `!cmd` shows as its echo and its output,
and an assistant message's thinking as a dim `✻ Thought`. `metacodes-tui`
writes the conversation under the startup notices and ends it with
`Resumed session (<n> messages). Continue by sending a message.` `/resume <title>`
clears the screen after confirmation and does the same, then shows the command
and what it restored. In `metacodes-tui`, `/resume` opens a picker of the
directory's saved sessions, newest first, showing each session's
`display_label`, age, source, and message count without session IDs or numeric
indices. Typing filters the list (the engine does the matching), `Tab` and
`Shift+Tab` cycle the source tab (`All`, the default, then `metacodes` and
`metawork`), `Ctrl+S` sorts by creation instead of last update and back,
`Ctrl+U` and `Ctrl+W` clear the filter or its last word, `Esc` clears the
filter and closes the picker when it is empty, and `Enter` resumes the
highlighted session; a filter with a single match still waits for `Enter`.
`Ctrl+R` renames the highlighted session in place: the new name is checked as
it is typed (at most 256 bytes, no control characters), renaming the open
session while a reply or compact runs says `Cannot rename active session while
a run or compact is in progress.`, a session another application has open says
`In use in <app>. Continue here first.`, and one written in a newer transcript
format gets its own one-line hint. A session in a newer format is marked
`[v<N> read-only]` and `Enter` only says to upgrade.

#### When a session does not open

`metacodes-tui` never sends a message to another session than the one on
screen, and starts a new one only when the user chooses to:

- **At startup**, with `--resume <title>` or a session chosen in the picker, the
  picker comes back with `Could not open '<title>': <reason>` above the list and
  the failed session selected. `Enter` opens the selected session (or tries the
  same one again) and `Esc` starts a new session, which is then said in the
  transcript. A title that matches no session, or several, opens the picker the
  same way, filtered by that title when anything matches. `Esc` while the named
  or chosen session is still being opened goes to the picker too. When the saved
  sessions cannot be listed, the picker says why, and `Enter` tries again.
- **During a session**, `/resume` leaves the open session as it was and says
  `Could not open '<title>': <reason>. You are still in the session you had open.`
  Messages queued behind it are not sent: they go back to the prompt in order,
  before anything already typed there, with their pasted texts. Queued commands
  are cancelled, each with a line that says so, and stay in the input history.
- **Without a full-screen terminal** the command prints
  `error: cannot resume session '<title>': <reason>` and exits 1; its input is
  not read. A terminal that cannot show the picker for a value-less `--resume`
  ends the command the same way.

The reason says what is wrong (the saved file is damaged, larger than metacodes
can load, not readable, or written by a newer version) and keeps the engine's
own words in parentheses; any other reason is shown as the engine gives it. A
session the engine refuses with `session_access_denied`, or opens with a
diagnostic that ends in `AccessDenied`, is told as `no permission to read
<directory>` (`no permission to read or write <directory>` when it was being
opened). `session_not_found` also covers sessions that an engine without that
code may not read, so wherever `metacodes-tui` shows it, it says `session not
found, or it cannot be read; check permissions`, without the engine's words. A
session that is in use elsewhere is opened read-only instead, as below. When the
engine cannot find or read a session while it is followed or asked for, the card
says `Session unavailable` with the reason; it is checked again by itself, and
with `r`.

A saved session can be open in several terminals and applications of one
computer, and only one of them can change it at a time. In `metacodes-tui`:

- The picker marks a session another one has open, `● running in <app>` or
  `○ open in <app>` (`another MetaCodes window` for a second terminal,
  `○ open elsewhere` when the holder does not say who it is), and
  `○ handing over` while it changes hands. The marks are refreshed every 5 s.
- Choosing such a session, or naming it with `--resume` in a terminal, opens it
  read-only: the history follows what the other side saves, about 2 s behind
  (10 s while the terminal reports that it has lost the focus), and a card with
  the reason takes the place of the prompt. The tab title starts with
  `[read-only] `. A reply appears once it has ended, not while it is written.
- `c` continues the session here while the other side is idle; that side then
  becomes read-only, keeps its draft and can take the session back the same
  way. It cannot be taken while the other side runs, compacts, waits for an
  answer, has background tasks or queued messages. A loop there is stopped only
  after a second confirmation. When the other side does not answer within 10 s
  the request is withdrawn; nothing is ever taken by force.
- `f` opens a copy as a new session and shows how many files are copied. When
  saved images or tool outputs are missing or could not be copied, the card says
  how many before the copy is opened: `Enter` opens it anyway, `r` copies again (when a
  file could not be read) and replaces the first copy only once the new one
  exists, and `Esc` deletes it, unless it has been opened or changed since; then
  the card says that it is still in the session list. `r` checks again, `Esc` leaves for a new
  session, and `/` takes the commands that change nothing: `/resume`, `/clear`,
  `/exit`, `/help`, `/status`, `/transcript`, `/model` (to look) and
  `/terminal-setup`.
- `Esc` also leaves a session that is still being opened or copied: the current
  session stays and a message that was waiting for it goes back to the prompt.
  At startup it goes to the picker instead, where `Esc` starts a new session.
- When the other side closes the session or ends, the prompt comes back with
  the draft. The session is taken again only when a message is sent. What the
  other side wrote is shown first: a message sent at the very moment new content
  arrived goes back to the prompt instead of being sent.
- `/release` lets go of the open session without leaving, for an application
  that cannot ask for it (versions up to 0.18.2). It is refused while a reply
  runs, background tasks remain or messages are queued, and when the goal could
  not be saved.
- A session with an active goal that may have been continued elsewhere, also
  after a crash here, comes back with the goal paused; `/goal resume` continues
  it. A `/goal run` loop ends when the
  session is handed over and is not started again.
- Leaving, by `/exit`, `Ctrl+C`, `Ctrl+D`, a closed terminal (SIGHUP),
  SIGTERM or SIGINT, first stops a running reply and saves the session. It
  waits 5 s, and again 5 s from each sign of progress (an event of the
  stopping reply, a finished save step), but never more than 30 s in all;
  another Ctrl+C leaves at once. A tool call that does not return is no
  progress, so a reply stuck in one is given up 5 s after leaving began, and
  background commands are told to stop in the last 2 s of those 5 s. A
  terminal that closes may say so twice; the second time changes nothing.
  SIGTERM or SIGINT makes a process that is already leaving end at once. Only
  when the first of them was a SIGHUP does a SIGTERM or SIGINT within 200 ms
  after it count as the same closing and change nothing. Windows ends a
  process soon after its console window is closed, so there it is 3 s. When the
  time runs out stderr says `Warning: this turn may not have been saved in the
  session.`, the terminal is restored and the process ends, which lets another
  window or application take the session. On macOS and Linux a process told to
  end is gone after 40 s at the latest.
- When the last turn or the goal could not be saved it prints
  `Warning: the last turn could not be saved to the shared session folder.` or
  `Warning: the goal could not be saved: <reason>.` and exits as usual.

Without a full-screen terminal and with `-p`, a session that is in use is not
opened and not asked for: the command ends with a non-zero exit code and names
who has it. `metacodes --resume` says `session is in use in <app> (pid <n>);
close it there, or run interactively to continue here`; `-p --resume` says
`session is in use in <product> (pid <n>); session is already open in another
process` and how to go on, with the product as the holder gives it.

The terminal tab title follows the open session as `<title> · metacodes`
(`✳ ` while a reply runs, `● ` while it waits for you): it shows the generated
title a few seconds after the first normal reply of a new session (and of a
resumed session that has neither a custom nor an automatic title, once) and the
new name right after a rename. Without a full-screen terminal (piped input or
`TERM=dumb`), `/resume` lists saved sessions without IDs or numeric indices.
When an interactive session whose transcript is on disk exits (`/exit`, Ctrl+C
or Ctrl+D twice, EOF), the CLI prints, dim, `Resume this session with:` and
`metacodes --resume '<display_label>'` (with `--state-dir <dir>` and/or
`--sessions-dir <dir>` when those flags chose the state or saved-session root,
or bare `--resume` if the label cannot be targeted uniquely); a session that
never persisted a turn, and a run whose stdin is not a terminal, print nothing.
In this exit hint and in CLI resume hints (`import`, `feedback reproduce`,
and fallback hints), macOS and Linux quote the label with single quotes
(`--resume '<display_label>'`), while Windows uses double quotes
(`--resume "<display_label>"`), which `cmd.exe` and PowerShell both read; a
label containing `"`, `“`, `”`, `„`, `$`, `` ` ``, `%`, `!`, `^`, a control
character or a trailing `\` falls back to bare `--resume` with the line `This title cannot be
quoted for every Windows shell; pick the session from the list.`, and a
`--state-dir`/`--sessions-dir` that cannot be quoted that way drops the hint.
The rule is pinned by `tests/fixtures/resume_hint_quote_vectors.json`.

`--sessions-dir <dir>` (or `METACODES_SESSIONS_DIR=<dir>`, else
`$METASK_HOME/sessions` when `METASK_HOME` is set to an absolute path) overrides
only the saved-session storage root (`<sessions root>/projects/<cwd hash>/<session id>/`,
including `meta.json`, `transcript.jsonl`, `spans.jsonl`, `session.lock`, active
run journal, and `tool-results/` artifacts). When all three are omitted, an
explicit `--state-dir` or `METACODES_HOME` keeps sessions under that
`<state root>`, while an unset default (including default `~/.metacodes` and
`install.json` installs) stores sessions in `~/.metask/sessions`
(`%USERPROFILE%\.metask\sessions` on Windows). Startup under the default
shared root, or under `$METASK_HOME/sessions` when the state root is not
explicit, runs an idempotent read-only copy migration from `<state root>`
(preserving source originals, merging legacy-only sessions during transition
with the shared root winning on duplicate IDs, and falling back to
`<state root>` with a warning if the shared root is unwritable). A migration
that takes longer than about a second prints `Moving saved sessions… n/m` on
stderr (never on stdout, so `-p --json` output is unchanged). Sessions that
cannot move (symbolic links, hard-linked files, directories without
`meta.json` or `transcript.jsonl`) produce one `note:` line with their count and
reasons, shown once; the originals stay in `<state root>/projects`. When an
older version kept writing a session after it moved, a shared copy that has not
changed since is brought up to date from the legacy copy; if both copies moved
on, neither is changed and one `note:` line names the legacy copy. Once a
migration completes, `<sessions root>/.migration-state` records it and later
starts only check whether `<state root>/projects` changed. Rename and archive
never mutate legacy source originals: a legacy-only session is moved into
`<sessions root>` first and the moved copy changes. Deleting a session removes the shared
copy and the legacy original, and leaves a marker with the session's id and the
time under `<sessions root>/.deleted-sessions/`, which keeps an original that
stays, here or in the state root of another application sharing the sessions
root, out of listing, resume and migration. Product configuration, credentials, MCP settings,
`models.toml`, TinyKG, and memdir stay under `<state root>`.

Saved session files (`meta.json` and `transcript.jsonl`) follow the cross-version
contract in [doc/SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md):
`meta.json` records `format_version` (currently `1`; missing means `1`),
`writer_product`, and `kernel_version`. Within `format_version = 1`, unknown
metadata fields, unknown message/block fields, unknown `origin` strings, and
unknown block types are preserved verbatim across append, compaction, and
rollback/rewind while provider requests carry only recognizable blocks. When
reading a session with `format_version > 1`, listing, read-only viewing, and
export continue to work, whereas continuing writes, `--resume`, `--session`,
and `metacodes` bundle restore fail with an upgrade error and leave the session
directory untouched (including no `session.lock` creation).
`metacodes import <claude-code|codex|workbuddy|dsh> <session-file>` copies a
session another agent saved into a new session of the working directory and
prints its display label, for `--resume` and `/resume`
(`packages/coding/src/core/session_import.zig`). It reads Claude Code's
`~/.claude/projects/*/*.jsonl`, Codex's `~/.codex/sessions/**/rollout-*.jsonl`,
WorkBuddy's and CodeBuddy Code's `~/.workbuddy/projects/*/*.jsonl` and
`~/.codebuddy/projects/*/*.jsonl`, and DeepSeek Harness's
`~/.dsh/sessions/*/*/session.v<N>.jsonl[.zstd]` (zstd frames are
decompressed). It keeps user and assistant text, inline base64 images
(images a tool returned follow its result in the same user message), tool
calls and their results. It drops thinking and provider reasoning, system and
developer messages, subagent records, images stored outside the file, and the
blocks those agents inject at the start of a user turn (`AGENTS.md`,
`<environment_context>`, `<system-reminder>`, slash-command echoes), each
only from its opening through its closing tag, so the user's words after it
stay. A Codex session is read the way Codex resumes it: a compaction
checkpoint replaces the history before it and a rolled-back turn is removed
with what followed it. Claude Code and WorkBuddy sessions are read in file
order, so a branch abandoned by rewinding or editing a prompt is imported too.
A tool call without its result and a result without its call are dropped,
messages of one role in a row are merged and the conversation starts at the
first user message, so the provider accepts the history. The session's model
reads `imported:<source>`. A file that is not that source's session, and a
session larger than the transcript loader reads back (128 MiB in all, 16 MiB
for one text, tool input or result), exit 1 and store nothing. Every NDJSON line is valid UTF-8: string fields go through the repository's JSON
encoder, which replaces bytes that are not valid UTF-8 (binary tool output,
such as a PDF read with `Read`) with U+FFFD while `content_bytes` and
`input_bytes` keep counting the raw payload; a `text`/`thinking` delta cut
inside a multi-byte character is held back and rejoined with the next delta of
the same kind, and a character the block ends without completing is emitted
as one U+FFFD line rather than dropped. The terminal `type:"result"` line
includes `usage_status:"known"|"unknown"`: `unknown` means the successful
provider response supplied no readable usage object (including a usage tail
lost after a reported stop), so its numeric usage and cost fields are
placeholders rather than a claim of free work. Explicit numeric zero usage is
`known`. When a configured MCP server did not connect, the result line carries
`mcp_unavailable: [{"name", "detail"}]` (the reason `/mcp` shows, with the
`metacodes mcp login` command for a server that answered 401), and the run
writes one `warning: MCP server '<name>' did not connect: <detail>` line per
server to stderr before it starts; with every server connected, neither
appears. When the settings turn the sandbox on, the result line carries
`"sandbox":"on"`, or `"sandbox":"unavailable"` on a machine without one
([SANDBOX_DESIGN.md](SANDBOX_DESIGN.md)); otherwise it has no such field. Flag removals or semantic changes require a changelog entry.

### Feedback

Feedback goes to `https://support.metask-ai.com` (`POST /v1/feedback`).
`METACODES_FEEDBACK_URL` names another origin: `https://`, or `http://` to
this machine only. Each report carries its own `Idempotency-Key`. A
signed-in Metask session's unexpired access token goes along as
`Authorization: Bearer` only when the report goes to the built-in origin: a
token goes only to the server it belongs to, so a report sent to the origin
`METACODES_FEEDBACK_URL` names carries none, and the token is never refreshed
for a report.
Every report carries the environment as `client`: `product`, `version`,
`commit`, `dirty`, `os`, `arch`, `terminal` (`TERM_PROGRAM`, else `TERM`), and
the labels of the `model` and `provider` in use.

| Surface | Contract |
|---|---|
| `/feedback [text]` | sends `kind=suggestion` with the text (asked for when not given) and prints the report id |
| `/bug [text]` | asks for a description when not given, then whether to attach this session. Attaching shows `transcript.jsonl`, `meta.json` and `spans.jsonl` of the session directory with their sizes and the lines where secrets were masked, and uploads them only after a second yes. Secrets are masked with the shapes `model_error` masks (key prefixes such as `sk-`, `Bearer` tokens, `api_key=`/`token:`-style values). A line that is JSON is masked inside its decoded string values, JSON nested in a string included, and the value of a field named like a secret (`api_key`, `token`, `password`, …) is replaced; the record is written back as valid JSON. Sends `kind=bug` and prints the report id. A refused upload (a 413 included) or an unreachable service offers the same report as a zip, `<state root>/feedback/metacodes-feedback-<key>.zip` (`report.json` and `files/<name>`) |
| model failure | a turn the TUI ends with `api_error` sends `kind=error` in the background with the environment and `diagnostics`: `stop_reason`, `category`, `retry`, `code`, `http_status`, `request_id`, `attempts`. No message, description or session content is sent. An answer the provider refused, filtered or otherwise [stopped early](#why-a-model-turn-failed) counts as such a failure. A session sends the same report once, and at most 16 different ones; a new session (`/clear`, `/resume`) starts over. The first such failure of a session adds `To report this with the session attached, use /bug.` under the error. Leaving the TUI waits up to 3 s for a report still being sent |
| `METACODES_ERROR_REPORTS=off` | turns the background error reports off (`0`, `false` and `no` too); `/feedback` and `/bug` stay available |
| `metacodes-tui` (the default interface) | `/feedback [text]` and `/bug [text]` ask for the text when not given, then whether to attach this session; `/feedback` sends `kind=suggestion` and `/bug` `kind=bug`. Attaching stages the session through `transcript->export_session` (the same three files, masked by the same masker) into `<state root>/feedback/drafts/`, shows each file with its size and how many lines had secrets masked, and uploads exactly those files only after a second yes; the staged files are removed when the report is sent, declined or exported. A failed upload (a 413 included) offers the zip above. A turn that ends with `api_error` sends the background `kind=error` report above (once per distinct report, at most 16 a session, nothing of the session) and then asks once per session `Send this session to the metacodes team to help improve the product? … [y/N]`; `y` goes through the same preview and second yes and sends `kind=error` with the same `diagnostics`, the session id and the files; `n`, or typing anything else, sends nothing (anything else is then handled as the next input). `/clear` and `/resume` start the count over. `METACODES_FEEDBACK_PROMPT=off` (`0`, `false` and `no` too) leaves the question out and shows `To report this with the session attached, use /bug.` instead; `/cancel` stops any of these flows. The TUI sends through `metacodes feedback send` and `feedback export` |
| `metacodes feedback send --kind <suggestion\|bug\|error> [--description <text>] [--model <label>] [--provider <label>] [--diagnostics <json>] [--session-id <id> --files <dir>] [--key <key>]` | sends one report as the TUIs do: the environment, the given labels and `diagnostics` (the fields above; others are dropped), and with `--files` the `transcript.jsonl`, `meta.json` and `spans.jsonl` that directory holds, uploaded as they are (stage them masked first). `--key` reuses an `Idempotency-Key`. Prints one JSON line, `{"key","outcome":"accepted","id"}`, `{"key","outcome":"too_large"}`, `{"key","outcome":"refused","status","message"}` or `{"key","outcome":"failed","reason"}`, and exits 0; 1 when the files cannot be read, 2 for invalid arguments. `--automatic` is the background error report: `kind=error` with no description, session or files (any of them is an invalid argument), a 15 s limit, and `{"outcome":"disabled"}` without sending when `METACODES_ERROR_REPORTS=off` |
| `metacodes feedback export --key <key> …` | the same report options; writes the zip above instead of uploading and prints `{"key","path"}` |
| `metacodes feedback reproduce <FB-id \| report.zip> [--no-resume]` | for maintainers: downloads `GET /api/reports/<id>/bundle` with `METACODES_FEEDBACK_TOKEN` as the Bearer token (or reads a local zip of the same layout), prints the report's kind, version, commit, platform, model, provider, diagnostics and description, refuses a bundle with any entry other than `report.json` and `files/<name>` before extracting it, restores `files/transcript.jsonl` and `files/meta.json` as a new session of the working directory (the restore a Host reaches as `transcript->import_session` with the source `metacodes`; a transcript metacodes cannot load is refused and nothing is stored), and resumes it with `--resume` on the reported model. `--no-resume` stops after the restore and prints the `--resume` command. Exit 1 when the report has no session, its session cannot be loaded or it cannot be fetched, 2 for invalid arguments |

### System-One memory advisor (optional)

A self-hosted Jev System-One judge can advise four memory decisions (scoped
recall injection, `KgRecall` evidence, `KgRemember` relations, enumeration
intent). It is off until a service is named: by the `jev` object of the
install's `<state root>/config.json`, each field overridable by its
`METACODES_JEV_*` variable. The CLI names none, so `metacodes doctor` of a fresh
install reports `jev_advisor off … source=none` and nothing of a session
reaches a Jev server (#474; until then the CLI fell back to the built-in
service, plain HTTP to a public address). A host that sets
`Config.jev_builtin_default` (no host in this repository does) falls back to
that built-in service — `metask-jev-4b` at `http://58.211.6.133:10420` in
`advisory` mode, advising `scoped_recall` only — when neither names a `url`.
To use that service from the CLI, write its settings down once
(doc/JEV_SYSTEM_ONE.md §7 has the object). The default applies as a whole: a
layer that names its own `url` starts from the plain defaults (`shadow`, no
model pin, every surface), while one that only sets `mode`, `timeout_ms` or
`decisions` tunes the default service, or tunes nothing when the host takes no
default. An `off` or empty `url` from any layer
(`"jev": false`, `"jev": {"url": "off"}`, `METACODES_JEV_URL=off`) turns it
off; the build exports `METACODES_JEV_URL=off` to every step it runs. It is
evidence only: it never gates a tool, a permission, a budget, or a TinyKG
write. Design, failure semantics and evaluation: [JEV_SYSTEM_ONE.md](JEV_SYSTEM_ONE.md).

| `jev` field | Override | Contract |
|---|---|---|
| `url` | `METACODES_JEV_URL` | judge origin (`http(s)://host[:port]`); absent everywhere means no advisor (the built-in default only for a host that sets `Config.jev_builtin_default`; the CLI does not); `off` or blank disables the advisor |
| `mode` | `METACODES_JEV_MODE` | `shadow` (when unset: consult and journal, provider-visible bytes unchanged) or `advisory` (the built-in default; judgments change injections and annotate `KgRemember` results) |
| `timeout_ms` (integer) | `METACODES_JEV_TIMEOUT_MS` | per-consultation deadline, default 2500, 100–30000; a miss falls back to the unadvised path with no retry |
| `model` | `METACODES_JEV_MODEL` | expected model id; a response from any other model, or one that reports a priced tariff, is refused |
| `decisions` (array of names, or a comma-separated string) | `METACODES_JEV_DECISIONS` (comma-separated) | subset of `scoped_recall`, `memory_relation`, `enumeration_intent` (default: all, except `scoped_recall` alone for the built-in default); a surface left out behaves exactly as with no advisor, and an unknown or empty list disables the advisor; the retired `recall_evidence` is skipped with a warning, so a list naming only it is empty |

An unknown key in the `jev` object, a value of the wrong type, or an invalid
value disables the advisor with a warning rather than falling back to a
default. `metacodes doctor` reports the effective state, URL and source
(`jev_advisor <off|shadow|advisory|invalid> url=… source=<none|default|file|env|file_and_env> error=…`;
`"jev"` in `--json`); it never affects `--strict`.

Every consultation emits a `system_one_decision` event
(`schema_version: metacodes-system-one-decision-v1`): decision, question set,
mode, outcome, `actuated`, request SHA-256, model, latency, and
judged/positive/changed counts. The scoped-recall decision goes to the
evaluation event stream; the tool-surface decisions (KgRecall, KgRemember,
enumeration) go to the session's tool-observation journal. A user interrupt
during a consultation surfaces as `Aborted`, never as a fallback.

### Model tiers

Subagent/skill model pins and `/model` accept tier names — `low`, `mid`,
`high` (legacy aliases `haiku`/`sonnet`/`opus` map to the same tiers) — which
resolve against the current provider's tier table in
`~/.metacodes/config.json`:

```json
"model_tiers": {
  "openai": {
    "low":  {"model": "gpt-5.6-mini", "effort": "medium"},
    "high": {"model": "gpt-5.6-sol",  "effort": "xhigh"}
  }
}
```

The table is keyed by provider kind (`anthropic`/`openai`/`gemini`/`bedrock`;
`bedrock` serves every route on the Bedrock Converse wire, whose tier models
are Bedrock model or inference-profile ids such as
`us.anthropic.claude-haiku-4-5-20251001-v1:0`) so one
user-level file serves any `--provider` session without cross-provider model
injection. An unconfigured tier inherits the session model and effort — there
are no built-in per-provider model IDs. A tier's optional `effort` is the
canonical `none|minimal|low|medium|high|xhigh` scale; each model family's
dialect translates it to its own wire format and level count (OpenAI
`reasoning.effort` full scale; GLM `reasoning_effort` pass-through; Kimi
K2.6/K3 three levels; DeepSeek two levels; MiniMax M3 three states
`disabled|adaptive|enabled` with M2.x always-on; Anthropic adaptive thinking
plus `output_config.effort`, whose vocabulary is `low|medium|high|max` — the
canonical top level `xhigh` is sent as `max` on every Anthropic-compatible
route, including GLM behind the Metask gateway). The picker and the `/model`
status line label that top level with the route's own word: a catalog whose
`capabilities.effort` declares `max` shows `max`, one that declares `xhigh`
(or nothing) shows `xhigh`; `--reasoning-effort max` is accepted as an alias.
Explicit `effort:` in an agent definition wins over the tier's effort. The
built-in `Explore` agent pins the `low` tier.

### Model prices

Cost estimates (the session's cost line, `/cost` in the built-in Zig interface, evaluation budgets, the
isolated verifier and the Teamwork ledger) use metacodes' built-in price
table, which charges a model it does not know at the Sonnet fallback rates.
`~/.metacodes/config.json` can price models itself, in USD per million
tokens:

```json
"model_prices": {
  "DeepSeek-V4.1-Flash-1017": {"input": 0.15, "output": 0.6, "cached_input": 0.003}
}
```

A key matches the session's model case-insensitively: the full model id
first, then the id without its first `provider/` segment
(`gateway/acme/model` matches `acme/model`, never `model`; with keys for
both `model` and `acme/model`, the session model `acme/model` takes the
latter). `input` and `output` are required; `cached_input` and
`cache_write` default to `input`. A malformed table (an unknown field, a
negative or non-numeric price) is ignored with a warning, and costs keep the
built-in table. A configured price is a declaration, not a bill: its
evaluation provenance is `user_config_model_prices`.

### Multimodal image input

User messages can carry first-class image content alongside text. Core
represents a conversation block as `Block.image {media_type, data}` (base64
payload, MIME at least `image/png` and `image/jpeg`), ordered freely between
text blocks; the projection to the provider request preserves that order.
Headless runs attach images with `--image <path>` (repeatable, order kept,
png/jpg/jpeg/gif/webp by extension, verified by file signature and relabeled
to the sniffed format when a supported image has the wrong extension, 3.75 MB
raw per image; non-image files fail with an error); the prompt text plus the
images become one multimodal user message.

Each provider dialect translates the neutral image block to its native wire
form (`Dialect.serializeImagePart`): Anthropic emits a base64 `image` source
block, OpenAI-compatible endpoints emit an `image_url` data URL content part
(the Responses protocol emits `input_image`), and Gemini emits an
`inline_data` part. Capability is per-model data
(`ModelProfile.supports_image_input` with `ModelProfile.image_input_source`,
queryable as `Capability.image_input` or, with its source, as
`Provider.imageInput`): a model without vision fails a request carrying an
image in user input with `error.ImageInputUnsupported` before any network
I/O — an image in user input is never silently dropped, OCR'd, or replaced
with placeholder text (an image *tool result* that cannot be sent becomes an
explicit placeholder; see below). The same declaration can carry the model's
input window and output limit (`Declaration.max_input_tokens` and
`max_tokens`, or `ModelProfileV1` over the ABI); they outrank
`models.toml`, the catalog (the provider's model listing: the CLI reads it at startup on the Messages route and on the Metask chat route; a custom OpenAI-compatible or Gemini route does not fetch `/v1/models` at startup, so its listing is not used), the built-in
profile limits and the defaults. The built-in profile limits (window and output
limit) apply only at that provider's official endpoint; at any other endpoint
(a `base_url` override, a gateway, a local model, a custom route) they are not
used, the window falls back to the route's default, and no built-in output limit
is sent. The output limit a built-in profile declares is sent only when its
provenance is known.
On the Messages and Bedrock routes the run policy's
`request_overrides.max_tokens` outranks the declared output limit. On an
OpenAI-compatible or Gemini route a declared output limit is only the local
reservation and is never sent. The user's own limit (`--max-tokens`, or
`request_overrides.max_tokens`) is sent there, unchanged, and is what request
budgets count, only when the route or the bound model's entry declares its
vendor dialect and that vendor documents a field for it:
`max_completion_tokens` on Chat Completions for `openai`, `kimi`, `minimax`,
`qwen` and `openrouter`; `max_tokens` for `deepseek`, `glm` and `mistral`;
`max_output_tokens` (raised to its minimum of 16) on Responses for `openai`,
except the ChatGPT sign-in, which refuses one; `generation_config.maxOutputTokens`
for `gemini`. On every other such route, the Metask gateway included, the
user's limit is not applied. The limit is never lowered to fit the model: one
the model does not allow is refused by the provider, whose message the user
sees. `--max-tokens 0` is refused at startup. On all these routes the window checks reserve
the output limit whole only inside a window the Host declares, and at most
half of a `models.toml` or default window. These vendors count reasoning tokens toward the
limit, so a small one can end a reply before any visible text. An AgentCore
Session declares its vendor with `set_route`'s `dialect`
([AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#model-token-limits)). The
image-input truth has three layers, resolved in each
client's `dialectFor` (Anthropic, OpenAI and Gemini alike) through
`Dialect.declareImageInput`: a Host declaration
(`SessionConfig.model_capabilities`, or `SessionHostConfigV1.model_capabilities`
over the AgentCore ABI) outranks the provider's `/v1/models` catalog
(`capabilities.image_input.supported`, parsed into `api/catalog.zig`
`Entry.image_input`), which outranks the model *family* table
(`model_adapter.familyImageInput`, regardless of wire protocol: a `gpt-5.x`,
`gemini-*`, `qwen*-vl`, `glm-4.Nv` or `MiniMax-M3` name is vision on an
Anthropic-compatible route too, issue #112). The family table answers "no"
only for families it knows to be text-only; a name nothing covers is
`image_input_source == .unknown` and fails closed (issue #273: an unknown
route can drop an image without an error, so it is not sent on a guess).
`Provider.supportsForModel` and `Provider.imageInput` answer the same question
for a subagent's `model_override`. Image blocks round-trip through the JSONL
transcript and the AgentCore checkpoint (block tag 5), so restored sessions
resend the original bytes.

Embedders reach the same capability three ways: source-level hosts build
ordered `message.UserContentPart` slices and call `AgentSession.runUserParts`
(or `AdmittedRun.runUserParts`); AgentCore binary consumers submit
`RUN_INPUT_MULTIMODAL` with a `RunInputPartV1` array through
`session_run_input` (capability preflight status 28 — see
[doc/AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md)); the headless CLI
keeps `--image`.

Tool results can also carry an image: the `Read` tool sniffs image file
signatures (`PNG`, `JPEG`, `GIF`, `WebP` via `types.sniffImageMediaType`)
before base64 encoding — relabeling a supported image whose extension
disagrees, and failing with `ImageContentMismatch` (`invalid_args`,
recoverable, without recording `ReadState` or sending image bytes) when a file
with an image extension is not a supported image — and returns
`{"type":"image","media_type":...,"data":...}` for image files, and every
protocol family now serializes that form natively instead of passing the raw
base64 JSON through as tool-result text. Only the canonical shape counts as
an image (`dialect.extractImageResult`): one JSON object with exactly those
three keys in any order, `type` equal to `image`, a media type from
`types.SUPPORTED_IMAGE_MEDIA_TYPES` (`image/png`, `image/jpeg`, `image/gif`,
`image/webp`), standard base64 of at most `types.MAX_IMAGE_BYTES` of payload,
and only whitespace after the closing brace. Standard JSON whitespace between
tokens does not matter; extra, duplicate or missing keys, JSON escapes (so a
serializer that writes `image\/png` does not produce an image), or more than
`types.MAX_IMAGE_RESULT_BYTES` of raw content do.
Anything else is ordinary text and is bounded by the tool-result projection
like any other result. A canonical image result is exempt from that
projection, from microcompact clearing while it has not yet been delivered
to the provider (delivery is an explicit per-tool_result watermark, persisted in the
transcript, set by the agent loop once the provider has accepted a request
for streaming, i.e. a
stream handle was returned; a request the provider rejects with an HTTP
error does not deliver, a locally appended assistant message is not
delivery, a resumed transcript restores the persisted flags (records written
before this field restore as undelivered until the next accepted request), and a request through a model without image input, which only
carries the placeholder, does not deliver messages holding an image result —
that decision is the serializer's own, carried back on the accepted stream
handle as the tool_use ids whose picture went out as a placeholder
(`StreamHandle.image_placeholder_ids`; `null` = unknown, treated as all
placeholders) rather than re-derived, so it always matches the bytes sent
and a parallel turn's natively-sent siblings are not pinned by one
placeholder (the flag lives on each tool_result block); messages behind the compact boundary and
orphan image results the normalizer strips are delivered regardless, since no
later request can carry them), from `truncateLargeToolResults`, and from the AgentCore
artifact promotion above the operation's cap (`tool_result_cap_bytes` for
built-in and host tools, `mcp_result_cap_bytes` for external tools), so the
picture itself reaches the provider. Two different units apply: context estimation charges one image at
`types.IMAGE_TOKEN_ESTIMATE` (1,600 tokens); the projection turn budget and
the AgentCore payload cap charge it at `IMAGE_RESULT_BUDGET_BYTES` (6,400
budget bytes, four bytes per token). The AgentCore durable budget is charged
the real bytes. Because images bypass the byte budgets, the bytes they put
on the wire are capped separately: a request's images get what the lesser of
`agent_loop.Options.provider_request_bytes_cap` and
`types.MAX_IMAGE_RESULT_BYTES_PER_REQUEST` (16 MiB, the AgentCore default
`provider_request_cap_bytes`, under every wired provider's inline-image
request limit) leaves after the request's other bytes — system prompt, tool
definitions and conversation text, measured the way the AgentCore budget
measures them — and 128 KiB of headroom, and never more than
`agent_loop.Options.image_request_bytes_cap` (which caps image bytes only and
does not lower the whole-request cap). Before each request the agent
loop clears the oldest already-delivered images — both image tool results
and first-class user `.image` blocks — until the active history fits, and
the projection spills the largest images of the current turn that would not
fit, estimated from the last request's other bytes, into artifact envelopes.
When earlier delivered images are replaced in place with placeholders and the
request proceeds, the loop emits a `notification` event reporting how many
images and bytes were replaced and the image budget (shown in the TUI,
`--stream-json`, and plain `-p` stderr); if the request is aborted for still
exceeding a smaller request cap, the abort notification reports the refusal.
Images are held to the lesser of `provider_request_cap_bytes` and 16 MiB,
less the non-image request body and 128 KiB of headroom. Only when a Host
explicitly sets `provider_request_cap_bytes` (`provider_request_bytes_cap`)
below 16 MiB, and a turn's undelivered new images still exceed the remaining
image budget on a vision-capable model after all eligible delivered images are
cleared, are the images that do not fit replaced in place with descriptive text
placeholders naming their ordinal, byte size, remaining budget, and request cap
while request slack permits (up to 16 omitted images; additional images use
compact placeholders), with a `notification` event reporting the omission to
the user; if the message history still exceeds that cap after clearing images,
the request is refused with a notification instead of sent. At the default
16 MiB cap (or larger), undelivered new images are left untouched and sent as
provided (logging a warning when over cap). A cleared user image is replaced in place
with the deterministic `conversation.USER_IMAGE_CLEARED_STUB` text block so the
model does not invent what it can no longer see and the removed bytes stop
counting toward durable session usage. A fresh tool turn is projected against
what is left after undelivered (non-trimmable) images.
Only images whose persisted watermark says the picture was received
natively are ever trimmed; when the non-trimmable remainder still exceeds
the cap the agent loop logs it explicitly and lets the provider decide. On Gemini 3, `image/gif`
results travel as a sibling `inline_data` part rather than inside the
multimodal function response, whose `inlineData` accepts only PNG, JPEG and
WebP. A profile whose cap for that operation kind is below 6,400
rejects images of that kind with `checkpoint_payload_resource_limit`. Anthropic keeps the base64 `image`
source block inside the `tool_result` content array (byte-identical to
before). OpenAI chat/completions sends a short pointer as the tool message
(tool message content officially accepts only text) and attaches the image in
an immediately following user message (`image_url` data URL, one text label
per image naming its `tool_call_id`). The OpenAI Responses protocol sends
`function_call_output.output` as an `input_image` content-part array (official
since 2025-09), pairing by `call_id`. Gemini 3 series uses the official
multimodal function response (`functionResponse.parts[].inlineData`,
`ModelProfile.supports_multimodal_function_response`); older Gemini models
receive the image as a sibling `inline_data` part in the same user turn after
all `functionResponse` parts.

The `Read` tool is gated at execution time: the agent loop passes the run's
effective model and `supportsForModel(.image_input, model_override)` into
`ToolContext` (`active_model`, `image_input_supported`), and reading an image
for a model that cannot receive one returns a structured tool error (code
`capability_unsupported`, recoverable) whose detail names the model, the
models on the route whose catalog entry declares image input
(`Provider.visionModels`), and the non-visual alternatives — nothing is read,
encoded, or written to the transcript. When a host does not populate the gate
(`image_input_supported == null`) the image still enters history as before,
and a serializer that finds an image result it cannot send (a model switch
after the read, a fail-closed dialect) emits the short explicit placeholder
`[image (<MIME>) was read successfully but omitted: this model does not
support image input]` — never the multi-megabyte base64 payload and never a
silently wedged session.

A provider that refuses a request because of an image does not wedge the
session either (#1453). When the answer is HTTP 400, its body mentions `image`
in any case, and the request carried an image no earlier accepted request had
carried (an undelivered image tool result or user `.image` block), the agent
loop replaces every such image in the Conversation with a text record quoting
the provider's message (at most about 200 bytes), since it cannot tell which
one failed. Delivered images, tool_use/tool_result pairs and the rest of the
history stay. The text is written once and never changes, and the shrunk
history reaches the transcript and the AgentCore checkpoint, so a resumed or
restored session sends the text too. Which images were delivered survives the
same way: `transcript.jsonl` keeps `delivered` per message and per tool_result,
so `--resume` keeps it, and the AgentCore checkpoint keeps it for every
delivered image; only a legacy transcript written before the field existed
restores its images as undelivered until the first accepted request. If only tool result images were replaced,
the loop sends the request again once in the same Run, so the model reads that
it never saw the picture and continues; a second refusal ends the Run with
`api_error`. If a user image (`--image`, `RUN_INPUT_PART_IMAGE`,
`runUserParts`) was replaced, the Run ends with `api_error` without a retry and
its `model_error.message` reads `The provider rejected an image (<provider
message>). It has been removed from this session; send your message again to
continue.`, with the 400's category, status and other fields. Any other 400 is
reported as before
([AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#a-rejected-image)).

Prompt-cache note: a text-only conversation serializes byte-identically to
builds without this feature (OpenAI `content` stays a plain string unless the
message actually contains an image), so existing cache prefixes are
unaffected. Non-image tool results are also byte-identical to before on all
three protocol families.

An image tool result is exempt from the byte-length spilling that
`core/result_projection.zig` applies to oversized results. The per-result cap
is `clamp(window/8, 8 KB, 64 KB)` while the `Read` tool accepts images up to
3.75 MB, so without the carve-out essentially every real screenshot would be
replaced by an artifact envelope before any dialect could serialize it.
Detection reuses `dialect.extractImageResult` (the same single truth the wire
serializers use). Images stay bounded by `Read`'s `MAX_IMAGE_BYTES`, and the
per-turn budget charges one image at `IMAGE_TOKEN_ESTIMATE` rather than its
base64 length, so a screenshot no longer evicts unrelated tool results.

Both caps now come from one place, `core/result_budget.zig`, derived once per
turn from the provider window and handed to `ToolContext.result_budget` as
well as to `result_projection`. A tool that bounds its own output (Bash, whose
two channels share one allowance by max-min fairness) sizes its preview from
that value rather than from a private constant, and spends it in **encoded**
bytes so JSON escaping cannot double the rendered result. When a result is
spilled, its preview is sized from the same budget instead of a fixed 1536
bytes; when the envelope would be larger than the content it replaces, the
result is left inline. The per-turn budget lowers a single water line across
every oversized result rather than evicting the largest one. A result whose
preview was fixed by the streaming capture path is re-rendered against the
budget before commit, and re-inlined outright when the original fits. Text
results therefore no longer project byte-identically to builds before this
change; committed results are still never re-projected for a later request, so
prompt-cache prefixes are unaffected.

"Encoded" is the unit everywhere, including on the two paths that are exempt
from the spill pass and therefore have no second chance: a committed envelope
re-rendered against the budget, and `ReadArtifact`. Both cut their payload by
what it will cost once escaped, and the encoding chosen while budgeting is
carried to whatever renders it rather than being decided a second time.

The Conversation-level pressure valves bound results that entered under a
different budget - a `/resume`d transcript, or a switch to a smaller window.
Their generic head/tail truncation is a text edit, so an artifact envelope is
first offered to `result_projection.shrinkRecoverableEnvelope`, which
re-renders it in place with a smaller preview and every identity field intact.
Anything else structured — a Bash envelope, a non-recoverable fallback, any
tool's large JSON — keeps its shape by trimming only its string values, at any
depth, with every counter that describes a trimmed string corrected as it is
written (`<channel>_truncated`, `preview_head_bytes`, `preview_tail_bytes`, and
`omitted_bytes`, which has to keep satisfying head + tail + omitted ==
original). The short fields are what make a result actionable and are never
what made it oversized.

A structured result that cannot be shrunk — one whose bulk is not in its
strings — is left oversized rather than mangled, and the generic text
truncation is reserved for content that was never structured. Being one request
too large is recoverable; an unparseable result is not. The microcompact
clear pass already refuses to erase a result's only recovery capability for
the same reason.

`ReadArtifact` returns bounded byte ranges from a stored result. The model receives the artifact ID and offset.

A read that fails tells the model which of four things happened, and says an
artifact is not stored only when the store says so:

| What the store found | What the model receives (`error.detail`) |
|---|---|
| The ID is not in the store, or the Session has stored nothing yet (no store directory) | `ReadArtifact failed with ArtifactNotFound` |
| The store could not be read: a directory or entry that denies access, a failed stat, read or seek, an entry that changed during the read | A storage fault naming the cause (`ArtifactOpenFailed`, `ArtifactDirectoryStatFailed`, ...): whether the ID is stored is unknown; retry once, then use the preview in the original result or run the producing tool again |
| The store failed a safety check: a symlink in the store path or in place of the entry, a store path that is not a directory, group- or world-accessible permissions, a hard-linked entry | A storage fault naming the cause (`ArtifactPathSymlink`, `ArtifactDirectoryUnsafe`, `ArtifactUnsafeFile`): whether the ID is stored is unknown; do not retry, tell the user |
| The entry is there but its bytes no longer hash to the ID | The stored copy is damaged (`ArtifactHashMismatch`): no bytes are returned; do not retry this ID |

`Grep` with `artifact_id` checks the entry's bytes against the ID before it
searches them, and reports the same storage faults and the same damaged
copy; an ID the store does not hold stays
`artifact '<id>' is not searchable: ArtifactNotFound`.
`tool_result_artifact.ReadFailure.of` gives the same four classes to Zig
callers of `readChunk` and `resolveSearchPath`.

`ReadArtifact` remains exempt from result projection, but its recovery cost is
bounded per turn. Before the batch executes, the agent loop walks the turn's
tool calls in slot order and charges each `ReadArtifact` call its upper bound,
`result_budget.recoveryReadCost` (`min(MAX_READ_BYTES, per_result_bytes)`).
Every call past `recoveryAllowanceBytes` (`per_turn_bytes / 2`) is deferred: it
does not run, and its result is the bounded body
`{"error":"recovery_allowance_exhausted","artifact_id":<id or null>,"offset":<n>,
"allowance_bytes":<allowance>,"charged_bytes":<charged before this call>,
"hint":<resume from this offset next turn>}` with `is_error` set, plus a
`policy_decision` event whose source is `recovery_allowance`. On a 200K window
four full chunks are served and the fifth is deferred, where nine used to
exceed the turn budget with nothing projection could trim. The decision is made
in slot order at the upper bound before any thread runs, so which call is
deferred never depends on scheduling and provider-visible bytes stay a pure
function of the request.

On Windows, Bash output that is not valid UTF-8 is decoded from the system
code pages before it is budgeted. Two code pages are tried, in this order:
the ANSI code page (`GetACP()`), then the OEM code page (`GetOEMCP()`) when it
differs; UTF-8 (65001) is never one of them. `MultiByteToWideChar` runs with
`MB_ERR_INVALID_CHARS`, so a code page that meets a byte sequence it does not
define is skipped. ANSI goes first because a single-byte OEM page such as 437
or 850 accepts every byte and would leave nothing to fall back to; on Chinese,
Japanese and Korean Windows both are the same page (936, 932, 949, 950). This
applies to a completed result's channels, to the `partial_stdout` and
`partial_stderr` of an auto-backgrounded snapshot, and to each `BashOutput`
page. Text that decodes reaches the model as UTF-8 (`<channel>_encoding:
"utf-8"` on a completed result and in `BashOutput`), with
`<channel>_source_encoding` naming the code page (`"cp936"`). On a completed
result the preview, byte counts, SHA-256 and stored artifact are the decoded
text; in a snapshot and in `BashOutput`, `*_next_offset` and the remembered
cursor stay byte offsets into the original spool. While more output can follow
(the job is running, or the page stops before the end of the spool), up to
three trailing bytes that do not complete a character are left for the next
read instead of being shown as base64 or as a wrong character. The bytes after
them decide what they are: a lead byte such as `D6` is a GBK lead when `D0`
follows and a UTF-8 lead when a continuation byte follows, so a character
split at the end of a running job's output waits for the next read under
either reading. A `BashOutput` page always makes progress: when not even one
whole decoded character fits `max_bytes` or the page's share of the budget,
the page returns that one character anyway, exceeding the limit by at most
one character (two bytes in a double-byte code page), and `*_next_offset`
moves past it. `until: "pattern"` matches the pattern's bytes against the raw
spool bytes, not the decoded text, so a non-ASCII pattern does not match
output in a code page other than UTF-8. Output that no
code page decodes, or that decodes to a C0 control character other than tab,
carriage return or newline, keeps its original bytes and stays `base64`. Valid
UTF-8 is never converted, a completed spool larger than 16 MiB is not decoded,
and other platforms do not decode (#1292).

No staging path is model-visible from Bash at all - not on a completed
channel, not in the auto-backgrounded snapshot, and not on the explicit
`run_in_background` response. All three handed one back for `Read` until they
were replaced by the `job_id` that `BashOutput` already takes. A capture too
large to publish is therefore genuinely unrecoverable, and
`<channel>_storage_error` says which of the reasons it was rather than implying
a handle exists.

Known gap, recorded rather than implied away: `job_id` is itself generated from
random bytes, so it is a random id by the contract's own definition and a
backgrounded command still does not serialize identically across runs. It
cannot simply become a counter, because the same value names the spool file
under a directory shared between processes, where a counter would collide.
Closing it means separating the file identity from the model-visible handle -
tracked with the JobRegistry ownership work, not here. Removing the paths
narrows the exposure to one short opaque token per backgrounded command and
stops leaking the host temp directory; it does not finish the job.

Every budget derived from the context window resolves the model the request
will actually name, not the Provider's own. A subagent shares its parent's
Provider and differs from it only by `model_override`, so sizing a child's
results — or its auto-compact thresholds — against the parent's window is how a
200K parent hands a 32K child a history that endpoint rejects.

### Provider reasoning continuity (DeepSeek, Kimi, MiniMax, Mistral)

Some models want their earlier reasoning back on later requests. DeepSeek's
thinking mode answers HTTP 400 to a tool turn whose assistant history lacks
`reasoning_content`; Kimi asks for the assistant message back unchanged,
reasoning included; MiniMax M3 and later ask for the full response back to keep
the reasoning chain; Mistral asks for the full assistant message back,
ThinkChunks included. Core projects every `Block.thinking` into the request IR
and lets the dialect decide (issues #421, #437):

- A dialect whose profile sets `ModelProfile.echoes_reasoning_content` gets it
  back: DeepSeek, Kimi and MiniMax M3 and later on the OpenAI chat wire,
  Metask gateway routes on the OpenAI chat wire, OpenRouter routes, and a route
  declaring DeepSeek on the Anthropic Messages wire. OpenAI chat sends the
  message's thinking text as `reasoning_content` on the assistant message
  (after `content`, before `tool_calls`); Anthropic Messages sends the
  non-empty `thinking` blocks in their original position.
- The Mistral dialect's reasoning models (Small 2603, Medium 3.5, Large 4,
  Magistral; `ModelProfile.content_chunks = .read_and_echo`) get it back as
  ThinkChunks on the OpenAI chat wire: an assistant message with non-empty
  thinking is sent with a list-typed `content` holding
  `{"type":"thinking","thinking":[{"type":"text","text":…}]}` and
  `{"type":"text","text":…}` chunks in their original order, before
  `tool_calls`. The same dialect reads a streamed list-typed `delta.content` the
  same way. A route that declares another dialect for a Mistral-named model
  does neither.
- Every other model is sent exactly the bytes it was sent before: OpenAI
  native and every other compatible dialect (GLM, Qwen, MiniMax M2, and Mistral
  models without documented reasoning), OpenAI Responses, Gemini, and Claude. Claude in particular never receives a
  thinking block: one sent back must carry the signature it was issued with,
  and the IR keeps none.
- The dialect follows the route's declaration
  ([PROVIDER_OFFER_ARCHITECTURE.md](PROVIDER_OFFER_ARCHITECTURE.md)). On the
  Anthropic wire a model name is never inferred as DeepSeek, so a DeepSeek
  Anthropic endpoint configured as a custom provider gets its thinking back only
  when it declares `"dialect": "deepseek"`; the built-in `deepseek` provider
  declares it.

An assistant message holding nothing but thinking (a reply cut off by
`max_tokens` inside its reasoning) is still left out of the request.

### Provider reasoning continuity (OpenAI Responses)

The Responses protocol is used with `store:false`: the server keeps no copy of
the response, so reasoning context survives only if the client sends the
server's own `reasoning` items back on the next request. Core models one as
`Block.reasoning_item {model, json}` — `json` is the item exactly as the
server emitted it (`id`, `summary`, `encrypted_content`), replayed byte for
byte, and `model` is the model that produced it.

This is not `Block.thinking`. A thinking block is readable assistant
reasoning that the UI displays and that only a model asking for its reasoning
back receives (see the previous section); a reasoning item is opaque provider
state that is never displayed, never enters a compaction summary, and never
becomes assistant text. Bedrock, Anthropic Messages and OpenRouter keep their
signed reasoning in the same block (next section); each wire sends only the
items that are its own and skips every other.

Capture is event-independent: the same item may arrive in
`response.output_item.done`, in the terminal `response.completed`'s
`response.output` array, or in both. Both paths extract it and a per-stream
key (the item `id`) keeps it replayed exactly once. On the next request the
items are emitted first among that message's `input` items, matching the
server's own `output` order (reasoning → message/function_call).

Replay is model-scoped: encrypted reasoning state belongs to the model that
produced it, so after a mid-session model switch the stale items are dropped
rather than sent to a model that would reject them. Reasoning items round-trip
through the JSONL transcript and the AgentCore checkpoint (block tag 6), so a
resumed session keeps the continuity. A conversation with no reasoning items
serializes byte-identically to before.

### Signed thinking (Anthropic Messages, OpenRouter)

A response whose thinking is signed or encrypted becomes one
`Block.reasoning_item` whose `json` names its wire:

- `{"anthropic_messages":{"prefix":"<32 hex>","content":[...]}}`: the
  response's `thinking` (with `signature`) and `redacted_thinking` blocks,
  an empty signed block included. When text or tool calls came between them,
  `text_ref` and `tool_use_ref` entries hold their places by length and digest.
- `{"openrouter_chat":{"prefix":"<32 hex>","reasoning_details":[...]}}`: the
  streamed `delta.reasoning_details`. A text or summary fragment joins the last
  entry of its `index` when the type matches and the `id`s do not differ;
  encrypted entries are left whole.

One response makes one item, so its blocks go back together or not at all; a
response with an unsigned block among them makes none. `prefix` is a digest of
the system prompt, the tools and the messages of the request that produced the
response. An item is sent when the wire and the model name match and, unless
the model or its route is known not to be Claude, the same digest still holds:
Claude 5.5 and later bind a signature to exactly that prefix and answer 400
once it changed. A withheld item leaves the request as it was before items
existed, with OpenRouter getting `reasoning_content` again. An item whose text
or call in between was changed since is withheld as well, and so is one that
would split the answer into a text block of whitespace alone.

When a provider refuses a signature all the same (`is bound to a different
conversation`, `Invalid signature in thinking block`), the agent loop removes
every signed item from the conversation and sends the request once more; the
later requests of that session no longer carry them. Blocks signed after that
are sent again, so a refusal over one changed prefix costs no continuity. An
endpoint that refuses the same model twice in a row, or four times in all, gets
no signed item from that conversation again: its requests keep the shape they
had before items existed. A completed response to a request that carried signed
items ends a row. The count lives in memory with the conversation, per endpoint
and model. Compaction and a copy of the conversation keep it; a sub-agent and a
resumed session start without it. This covers Bedrock's items too.

A 400 worded in any other way may be the same refusal, and so may an error
frame inside an accepted stream that stands for a 400 and comes before any
output. When the refused request carried such items and the answer names no
other cause the agent loop knows (context window, output limit, image, rate
limit, quota, billing or credit, authentication, model, unsupported endpoint,
`cache_control`), the loop sends it once more with the items left out of the
request only. Once that answer starts to stream normally, the items leave the
conversation and the refusal counts as above. If it fails too, whatever the
reason, the items stay, nothing is counted and the first failure is the one
reported. A request without such items is never sent again for this. OpenAI
Responses' encrypted reasoning takes the same path.

Each item counts as 2,048 tokens in the conversation's own estimate, like the
Responses items. The estimate and the AgentCore byte budget that serialize the
request in the Anthropic shape count an Anthropic item's real bytes and leave
out the other wires' items.

## Web and daemon HTTP surface

`metacodes serve [port]` (one session) and `metacodes serve --sessions N
[--max-sessions M] [--uds <path>] [port]` (the multi-session daemon: N
sessions at startup, N ≥ 0, then created and destroyed over HTTP, at most M
live) serve one HTTP/1.1 surface (`apps/cli/src/web/server.zig`). Port 0 lets the
kernel pick; the startup line prints the address actually bound,
`<label>: http://<address>:<port>  (Ctrl+C to quit)`. The former
`--web [port]` is gone: it exits 2, and its error says to use
`metacodes serve [port]`, which serves the same HTTP routes.

With `--agent-teams` each session is a team lead, as with `metacodes -p --agent-teams`: after each
of its Runs the session starts the teammates its model asked for
(`SpawnTeammate`, or `Task` with a `name`), each a Session of its own beside
the lead (`--teammate-mode process` puts each in its own git worktree), and a
teammate's answer is the lead's next turn, without a new message. A teammate
that cannot be started becomes the lead's next turn too, as
`<teammate-status from="<name>" state="failed">teammate was not started:
<reason></teammate-status>`. Destroying a session, or stopping the server,
stops its teammates.

**Endpoints.** With one session the routes below sit at the root; with
`--sessions N` (any N, 1 included) or `--uds` every session route is under
`/s/<id>/`, and an unknown id, or one being destroyed, is 404. Bodies are JSON
unless noted.

| Method and path | Purpose |
|---|---|
| `GET /health` | Liveness probe: `200 {"status":"ok","version":"<v>","sessions":N}`. `<v>` is the version `metacodes --version` prints (the semver, plus `+<commit12>` on a development build); `N` is 1, or the number of live sessions the daemon hosts. Never under `/s/<id>/`, never authenticated, and it reads no session, journal or lock. |
| `GET /` | `200` with a page listing these endpoints; in the `/s/<id>/` daemon, the live session ids too. |
| `GET /events` | SSE stream of the session's wire lines ([Wire lines](#wire-lines-for-out-of-process-hosts): ids `<epoch>-<seq>`, `Last-Event-ID` or `?since=<seq>&epoch=<epoch>`, `event: resync`). |
| `POST /message` | `{"text":"..."}`: queue a prompt; echoed as `user_message`. `429` when the session's queue is full ([below](#web-and-daemon-messages-post-message-and-get-state)). |
| `POST /respond` | `{"id":N,...}`: answer the pending `ui_request` N; 409 when N is not pending. Ids are never reused, also across restarts and a session destroyed and restored, so an answer to an earlier process's request is 409 and never answers a newer one ([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#15-ui-requests-approvers-expiry-suspended-runs)). |
| `POST /capabilities` | The frontend's [capability frame](WIRE_PROTOCOL.md#2-capability-exchange): `200` with the `capabilities_accepted` line (also journaled), `400` with `capabilities_refused` (nothing changes). From then on a UI request the frame leaves out is journaled as `ui_request_unavailable` and never announced. |
| `POST /command` | `{"cmd":"/verb ..."}`: queue a [service verb](#session-command-surface-ui-neutral); the result arrives as `command_result`. `429` when the session's queue is full. |
| `POST /interrupt` | Interrupt the running generation; 409 when idle. |
| `GET /state` | Session snapshot (model, mode, usage, journal epoch and seq, queue depth, ...). |
| `GET /spans` | The session's recorded spans as one OTLP/JSON `ExportTraceServiceRequest` ([Observability](OBSERVABILITY.md#the-web-trace-view)): every Run of the conversation, in the order its spans ended. `404` when the host records no spans. |
| `GET /trace` | The trace view: the conversation's spans as a waterfall, read from `GET /spans`. |

**Session lifecycle (multi-session daemon only, #254).** These routes sit at
the top level, never under `/s/<id>/`, and go through the same admission
(token, `Host`, `Origin`) as every other route. On the single-session
`serve` they are 404. A session id is 24 lowercase hex
characters.

| Method and path | Result |
|---|---|
| `GET /sessions` | `200 {"sessions":[{"session_id","generating","model","permission_mode","pending_request_id"}]}`, live sessions in id order (ids sort by creation time). The fields are read the way `/state` reads them; `pending_request_id` is the pending `ui_request` id, 0 when none. |
| `POST /sessions/create` | Body empty or `{"session_id"?:"<id>","resume"?:bool}`. `201 {"session_id":"<id>","messages":N}`: a new session (the given id, or a generated one), the same as a startup session; `N` is the number of messages restored, 0 for a fresh one. `"resume":true` rebuilds the conversation persisted under that id (its transcript under the state root, the session's goal and its own model route). `400` for a malformed body or id, or `resume` without `session_id`; `409` when the id is live, when it names a destroyed session that is not freed yet (`{"error":"session is still closing"}`; see destroy), or when a fresh create names an id whose transcript is persisted (restore it with `"resume":true`; a fresh create never overwrites a conversation); `404` when `"resume":true` names an id with no transcript; `422` with an upgrade diagnostic naming the detected `format_version`, `writer_product`, and `kernel_version` when the target session directory uses a newer saved-session format version than this build supports (zero disk mutations); `429 {"error":"session limit reached","max_sessions":M}` at the cap; `503` while the daemon shuts down, or when `"resume":true` names a session that another process is still moving to the shared sessions directory after 10 seconds (`{"error":"saved sessions are being moved to the shared directory; try again in a moment"}`; nothing is written, so repeat the request). A refused create builds nothing and writes nothing. The request holds its connection for the whole session construction, which starts the session's MCP and language servers and can take seconds; a client that gives up waiting may still have created the session, so after a timed-out create it should look in `GET /sessions` (or create again with its own `session_id`, which answers 409 if the first one landed) and destroy what it does not want. |
| `POST /sessions/<id>/resume` | `200 {"session_id":"<id>","live":true}` when the session is live, `404` otherwise; it loads nothing (a caller restores with `create {"resume":true}`). |
| `POST /sessions/<id>/destroy` | `200 {"ok":true,"session_id":"<id>"}` once the session's work has stopped and been joined: its driver (an in-flight run is aborted and its provider request cancelled) and its background work (background agent jobs, swarm teammates, background shell commands); `404` when it is not live. From then on the id resolves nowhere (`/s/<id>/...` is 404); every `GET /s/<id>/events` stream and UDS `attach` receives the aborted run's last events, then `session_lifecycle.closed`, then its transport's close, and ends. The destroy never waits for such readers: the session's memory is freed once the last request using it has finished, normally milliseconds later. Until then the session still owns its directory, and a create with its id answers `409 {"error":"session is still closing"}`; retry. The persisted transcript stays. |

The ABI daemon joins the driver before calling `jobs.stop_all`. A successful
stop keeps the Session handle readable for existing leases; only the last
release destroys it. If background stopping fails, destroy answers
`500 {"error":"session background work did not stop"}` instead of reporting
success. That session remains closing, retains its resources and id, and is
not reaped; a busy ABI result is not treated as completed shutdown.
Periodic reclamation retries a refused stop; it emits the closed lifecycle
event and permits final destruction only after the stop succeeds.

Final handle destruction is separate from stopping work. If the kernel refuses
destruction, the CLI retains the Session together with its callback backend and
journal, and keeps the id reserved until a later reclamation attempt succeeds.
Failed session initialization follows the same ownership rule; a retained
callback never borrows a frontend stack frame that has already returned.
Runtime shutdown retries these deferred sessions and retains the Runtime if
any Session still cannot be destroyed.

`--max-sessions M` (default 32, M ≥ 1 and ≥ N) caps live sessions; a session
being destroyed no longer counts. With `--sessions 0` the daemon starts with no
session. The UDS `list` op lists the same live sessions.

**Admission.** Each request is judged on its head, before any body byte is
read, in this order:

1. `GET /health` is answered at once.
2. Token: when one is configured (`--web-token <t>`, else
   `METACODES_WEB_TOKEN`; the flag wins), every other request must carry
   `Authorization: Bearer <t>` (scheme case-insensitive). A `GET` may carry
   `?token=<t>` instead, percent-encoded (EventSource cannot set headers); a
   `POST` is never authenticated by query. Missing or wrong: `401 {"error":"unauthorized"}` with
   `WWW-Authenticate: Bearer`. The comparison takes the same time however many
   leading bytes match. A token is 1 to 4096 visible ASCII bytes. The token is
   never printed or logged; a `--web-token` value is visible to other local
   users in `ps`, so the environment variable is preferred.
3. Host (DNS rebinding): without a token, a `Host` header must name the server
   by `localhost`, `127.0.0.1` (any 127/8 literal) or `[::1]`, with the
   listening port or none; on a non-loopback bind allowed by
   `--web-allow-unauth` an IP literal is accepted as well, since no DNS answer
   can rebind one. Anything else is `403 {"error":"host not allowed"}`. With a
   token, `Host` is not restricted. A request without `Host` is not from a
   browser and passes.
4. Origin (CSRF): a `POST` whose `Origin` is present must be `http://<Host>`,
   or `https://<Host>` behind a TLS-terminating proxy, where `<Host>` is the
   request's own `Host` value (without `Host`: the loopback origins of the
   listening port). Otherwise `403 {"error":"cross-origin POST rejected"}`. A
   valid token does not lift this rule.

**Bind.** `--web-bind <addr>`, else `METACODES_WEB_BIND` (the flag wins),
names the IPv4 or IPv6 literal to bind (`127.0.0.1` by default; `0.0.0.0`,
`::`, `::1`, `[::1]` and specific addresses are accepted; host names, zone
ids and `::ffff:` IPv4-mapped forms are not). An IPv6 socket sets
`IPV6_V6ONLY` explicitly: `::` is dual-stack (IPv4 clients reach it too), any
other IPv6 address is IPv6-only. A bind address that is not loopback (127/8 or
`::1`) needs a token or `--web-allow-unauth`; otherwise the process exits with
code 2 before anything starts and names `METACODES_WEB_TOKEN`. Invalid values
(a malformed address, an empty or non-ASCII token) also exit 2, and
`--web-bind`, `--web-token` and `--web-allow-unauth` without `serve` are
argument errors. The environment variables are ignored when no
web surface is requested. Likewise `--sessions`, `--max-sessions` and `--uds`
without `serve`, `--max-sessions` without `--sessions` or `--uds`, a
`--sessions` value that is not a count, `--max-sessions 0`, and N above M exit
with code 2.

The `--uds` transport of `serve` is not HTTP and takes no token: its access
control is the socket file's mode 0600 (owner only).

## Zig source embedding

`ToolContext.childEnv()` captures the inherited execution environment. Pass it
as `subagent.SpawnOptions.env`, `agent_job_registry.SpawnParams.env`, or the
Skill activation's `ExecuteOptions.env`. These replace the separate sandbox,
path, artifact, journal, metrics, knowledge-graph and model-tier fields on those spawn options.
`ChildEnvironment.with(.{ .cwd_abs = worktree_path, .resolve_relative_paths = true })`
overrides a worktree's location while preserving the other inherited fields.
Background jobs and in-process teammates copy environment paths into their own
storage and borrow session-owned sandbox, journal, metrics and model-tier pointers.
The environment carries the parent knowledge-graph client as a source; the child
run clones it into a separate client with the same store and project identity.
This is a Zig source API migration; tool schemas, wire formats and the C ABI
retain their existing layouts.

`src/lib.zig` exports the UI-neutral core. In a consumer, these types are reached
through the module namespaces `mc.agent_session.AgentRuntime`,
`mc.agent_session.RuntimeHost`, and `mc.agent_session.AgentSession` (where
`mc = @import("metacodes-core")`). A host supplies a fixed
provider/workspace/policy configuration, creates sessions, consumes typed events/UI
requests, and destroys sessions before their owning runtime generation.

`RuntimeHost.replace` publishes a fully validated immutable generation for new
sessions. Existing sessions remain pinned to their old generation. Failed staging
does not consume a generation or mutate the active runtime.

Runtime creation rejects unrecognized built-in names. The minimal profile provides read-only workspace access with `Read`.

The recommended high-level lifecycle is:

```zig
const mc = @import("metacodes-core");

const host = try mc.agent_session.RuntimeHost.create(allocator, .{});
defer host.destroy() catch unreachable; // after all Session defers below
const session = try host.createSession(.{
    .provider_kind = .anthropic,
    .api_key = api_key,
    .model = model,
    .workspace = .{ .root = workspace_root },
    .allowed_tools = &.{ "Read", "Write" },
});
defer session.destroy() catch unreachable;
const result = try session.runText(1, "Summarize the workspace", 4, sink);
_ = result.stop_reason;
```

`EventSink` is a synchronous callback value (`.{ .ctx = ..., .emit = ... }`). Keep
its context, the provider credentials, and `workspace_root` alive until the Session
is destroyed. Use `RuntimeHost.replace` for a staged generation change; do not
mutate a live Session's tool catalog directly.

When a restore reads its conversation from mutable storage, Zig hosts can supply
`RestoredSessionState.read_after_register`. The callback loads the caller-owned
conversation once the runtime holds its ID, before team membership is published.
It returns `RestoredSessionState.ReadError`: `OutOfMemory`, `TranscriptNotFound`,
`SessionAlreadyOpen`, `SessionLockFailed`,
what reading a transcript can fail with, and SessionHost's
`SuspendedPermissionModeMismatch` and `SuspendedModelMismatch`. A read error
releases the ID and fails the open. SessionHost's `open(.resume)` reads this way
and acquires `<session_dir>/session.lock` exclusively before reading persisted
state, so that an ID another Session in the same runtime, another runtime, or
another process holds open (including while idle between turns) fails
immediately with `SessionAlreadyOpen` before anything is read: no read races
the transcript and `ui_requests.json` that Session is writing, and no mismatch
is reported from them. Read-only transcript inspection and copy/fork to a new
session ID remain allowed while the original session is occupied. A team member
whose suspended request refuses the reopen fails before it joins its team's
roster, so a refused member is never listed there.

### Session configuration classes

Each setting belongs to the Session that was configured with it, and changes
in one of five ways:

| Class | Settings | How it changes |
|---|---|---|
| Idle-mutable | model, route (provider kind, OpenAI protocol, endpoint, auth scheme, dialect, credential, model and `WebSearch`'s search backend together), permission mode, imported permission rules, prompt profile, reasoning effort, additional directories | `setModel`, `setRoute`, `setPermissionMode`, `updatePermissionRules`, `setPromptProfile`, `setReasoningEffort`, `setAdditionalDirectories`. Only while idle (`error.SessionBusy` otherwise). Input is validated before the Session changes; on error the previous value stays in force. The next Run uses the new value; a Session that inherits this one's permissions (`inheritPermissions`, #445) decides its next tool call with the new rules and directories, and refuses its own `updatePermissionRules`/`setAdditionalDirectories` (`error.PermissionsInherited`). |
| Live-replaceable | API key (the provider credential) | `updateCredential`, idle or during a Run, from any thread or from the Session's own callbacks; never `error.SessionBusy`, and refused only for a poisoned Session or an invalid candidate. Create and restore apply the same rule to `SessionConfig.api_key` (1 to 16 KiB of printable ASCII; `error.InvalidCredentialByte`, `error.EmptyCredential`, `error.CredentialTooLong`). The candidate is validated and copied before anything changes; a refusal keeps the previous credential. A request reads the credential when it is sent (once it holds its connection slot), so every request sent after the call returns uses the new credential, retries, tool providers built earlier and requests still waiting for a connection included; one already sent keeps the old one. See [Credential updates](AGENTCORE_BINARY_ABI.md#credential-updates). |
| Runtime generation | built-in tool set, static and process plugins, provider dialects | `RuntimeHost.replace`. Sessions created afterwards use the new generation; existing Sessions stay on theirs. To move a Session, persist it and restore it with `createRestoredSession` on the new generation. |
| Fixed at create | workspace root/home/state root/shell, artifact store, run journal | Create a new Session, restoring the conversation from a checkpoint or transcript. |
| Identity | Session ID | Never; a restore reuses it. |

Inherited permission decisions hold the lender lock and read a published rule
header stored with that lock. Replacing the lead's own optional rule header
does not change an in-progress decision; publication completes before the
previous rule allocations are freed.

`SessionConfig.reasoning_effort` is carried by every provider request and kept
across `setModel`; a provider without an effort control (Gemini) refuses a
non-null value with `error.AgentEffortUnsupportedProvider`.
`WorkspaceConfig.additional_dirs` widens exactly what the workspace root grants:
`accept_edits` auto-approval of Write/Edit/NotebookEdit and sandboxed shell
writes. It is not named in the system prompt. These two are source-level only;
AgentCore revision 40 does not carry them.

### Permission modes at startup

With no `--permission`, a product start (the Rust TUI, the Zig interface, `-p`
and `serve`) runs in the first of these that is set:

1. `--permission <mode>` (or `--permission-mode`).
2. `permissions.defaultMode` in the settings layers, in priority order: the
   managed file, the `--settings` file, `settings.local.json`, the project's
   `settings.json`, then `~/.claude/settings.json`. The first layer that sets
   it wins. A value that is not a string, or a name that is not a mode, starts
   in `default`.
3. `bypassPermissions` (full access in the Rust TUI).

The managed file is `/Library/Application Support/ClaudeCode/managed-settings.json`
on macOS and `/etc/claude-code/managed-settings.json` on Linux. Windows has no
managed layer yet: it is not read there.

A settings file that exists but cannot be read or parsed counts as a layer that
sets `default` and turns bypass and auto off. The start is `default`, `/mode`
and Shift+Tab refuse `bypassPermissions`, `/mode` and `--permission` refuse
`auto` for that run, and a warning names the file without printing its
contents. A file that is empty, starts with a byte-order
mark, or holds comments (JSONC) is unparsable and counts the same way: write
plain JSON. A file named by `--settings` that does not exist counts the same
way; a settings file that is simply absent elsewhere is no layer.

A `disableBypassPermissionsMode` or `disableAutoMode` key that is present but
not `false` (for example `"true"`, `1` or `null`) disables that mode.

`disableBypassPermissionsMode: true` in any layer turns a `bypassPermissions`
start into `default`, and Shift+Tab and `/mode` refuse it. It disables `auto`
as well, since `auto` has no classifier and runs what `bypassPermissions` runs:
an `auto` start becomes `default` and `/mode auto` is refused. `disableAutoMode`
does the same to an `auto` start alone. An explicit `--permission bypassPermissions`
or `--permission auto` under the matching disable starts in `default` too. The
Rust TUI shows a startup notice that says why; the Zig runtime writes a warning
to its log, which a default run does not show (the default log level is `err`;
`--verbose` shows it). The mode is chosen once, when the session
starts: a settings reload (for example `/add-dir` or a working-root change)
keeps the mode in force. The AgentCore C ABI's default is unchanged:
`permission_mode_code` 1 is still `default`, and an explicit `default` (from
`--permission default`, `/mode default` or the ABI) asks as before.

Shift+Tab cycles `default` → `acceptEdits` → `bypassPermissions` → `default`
in the Rust TUI and the Zig runtime, skipping `bypassPermissions` when the
settings disable it.

The Rust TUI names the modes `default`, `accept edits`, `full access`
(`bypassPermissions`), `auto` and `allow rules only` (`dontAsk`) in its
footer, `/status`, `/permissions`, `/mode` and the startup notices; the names
the settings, `--permission` and the ABI take do not change.

`auto` runs Write, Edit, Bash, built-in tools, host tools and MCP tools without
asking. The protected paths, the `permissions.deny` and `permissions.ask`
rules, the credential-store guard and `disableAutoMode` still apply in every
mode. The Rust TUI's `/mode ` lists the five modes: the three Shift+Tab cycles
through, in that order, then `auto` and `allow rules only`, each with what sets
it apart. `/mode <name>` takes those names and every spelling it took before
(`acceptEdits`, `accept_edits`, `accept-edits`, `dontAsk`, `bypassPermissions`,
`prompt`, `bypass`, ...), in any case, with a space, `-`, `_` or nothing
between the words (`full access`, `Full-Access`, `full_access`, `fullaccess`),
and sends the session the canonical name; any other name is answered with the
five names and changes nothing. `--permission` and `permissions.defaultMode`
keep their stricter names, plus `full_access` and `full-access` for
`bypassPermissions`; `full access` with a space, `fullaccess` and
`allow rules only` are not among them (a `defaultMode` holding one starts in
`default`).

`config.json` in the state root does not set the permission mode. A
`permission_mode` key at the top level there is ignored, and the start names
the file in one warning: a startup notice in the Rust TUI, a line on stderr
for `-p` and `serve`, and the log while the built-in Zig interface
owns the terminal.

Rules in the older `permission_rules` array of that `config.json` are enforced by
`-p` and not by the Rust TUI. When the array holds a `deny` or `ask` rule that
`-p` would load, the TUI says so in one warning at startup, on stderr in line
mode, and `/permissions` marks each rule `not enforced here`
([rewriting them](LOCAL_CONFIG.md#permission_rules-in-configjson)).

A protected path is recognized however a call spells it. `/` and `\` both
separate segments and names compare case-insensitively, so `.ENV`,
`.git\config` and `.GIT/config` are `.env` and `.git/config`. Names compare
character by character the way a case-insensitive, normalization-insensitive
volume such as macOS's default APFS reads them: Unicode case folding (`ß` and
`ẞ` as `ss`, `ſ` as `s`, the Kelvin sign as `k`, the ligatures `ﬀ` `ﬁ` `ﬂ`
`ﬃ` `ﬄ` `ﬅ` `ﬆ` as the letters they join, `ı` as `i`), composed and
decomposed forms as one (`é` and `e` followed by a combining acute, `が` and
`か` followed by a combining voiced mark, a compatibility ideograph and its
unified ideograph), and Default_Ignorable code points such as zero-width
joiners left out, so `.proﬁle`, `.e<U+200C>nv` and `.ßh/authorized_keys` are
`.profile`, `.env` and `.ssh/authorized_keys` even before the file exists,
while two different words in any script stay different; a segment's
trailing dots and spaces and an NTFS stream suffix (`:name`) are ignored, and
`.docker/config.json` and `.kube/config` match the path's last two segments.
The check reads the path the tool opens (Write's `file_path` or `path`, Edit's
`file_path`, NotebookEdit's `notebook_path`, trimmed, `~`-expanded and resolved
against the working directory) and the physical path its longest existing
prefix resolves to, so a symbolic link or a Windows short name into `.git`
asks too; when no physical path can be worked out, the write asks. A Write,
Edit or NotebookEdit through a symbolic link whose target does not exist, as
the file or as a directory on its path, is denied in every mode. ApplyPatch
runs the same check on every file a patch adds, updates or deletes and on the
source of a move, and refuses the whole patch when one of them is protected or
reached through such a link.

The `acceptEdits` working-directory check and the `permissions.deny`,
`permissions.ask` and `permissions.allow` path rules (`Read(...)`, `Edit(...)`,
`Write(...)`) read the path the tool opens and its physical path (the physical
path of its longest existing prefix with the remaining segments appended,
following symbolic links and Windows junctions on every platform). An allow
rule and the working-directory check need both the opened path and the physical
path to match (comparing the physical path against both the literal and
physicalized anchor or working directory so a workspace rooted under a link or
junction still allows edits inside it); a deny or ask rule matches when either
path matches. When no physical path can be worked out, including through a
dangling link, both checks fail closed: an allow rule and the
working-directory check do not match, and a deny or ask rule matches. Deny and
ask path rules match as the protected paths do on every platform; an allow path
rule matches as the host opens files: ASCII case-insensitively with both
separators on Windows, and byte for byte with `/` only elsewhere, where a
differently spelled path asks instead.

Write, Edit, NotebookEdit and ApplyPatch write only the files that were
checked. When the call is admitted, the physical path of every target is
worked out (for ApplyPatch every file the patch adds, updates or deletes, and
both ends of a move), and the permission check reads those physical paths for
the files the call writes; for a file ApplyPatch deletes and for the source of
a move it works out the path again, and the binding is compared again before
the deletion. When
the file is opened or deleted, the path is worked out again, before and after
any missing parent directories are created; when it resolves differently the
call is denied or the write refused before any content is written. The file
is then opened so that no link can appear on the way (`O_NOFOLLOW_ANY` on
macOS, a per-directory `openat` walk with `O_NOFOLLOW` on Linux, and on
Windows an open that refuses reparse points, compares the handle's final path
and truncates only after that check; a refused open there can leave an empty
new file behind). A link that already points inside the workspace keeps
receiving the write at its target. When an earlier call in the same batch
moves the session's working root (EnterWorktree or ExitWorktree), every write
call that has not run yet is checked again under the new root before it runs,
with the same rules, protected paths, working-directory check and mode. The
host's decision callback is called again for the same tool call id and its last
answer counts; PreToolUse hooks do not run a second time. A call that would now
ask is asked, and where nobody can be asked it is refused with a request to
issue the write again. On Windows the physical path comes from the
drive path, or, on a volume that reports none, from the volume GUID path and
then the device path; only when none can be read is the write refused, and the
error names the path.

AgentCore ABI and SDK hosts do not load settings files, so `disableBypassPermissionsMode`
and `disableAutoMode` do not apply to them; the host decides which modes it offers.

### Stored-password reads and writes

A `Bash` or `Monitor` call that reads a password from a credential store
(`security find-generic-password -w` or `-g`, `secret-tool lookup`,
`Get-StoredCredential`, and similar) runs without a prompt in full access.
`security -i` and `security -p`, which take their subcommands from standard
input, count as such a read whatever feeds them.
Its output is hidden from every Host, the transcript, the tool-results
artifacts and the hooks: the tool result is `Output hidden: this command read a
stored password. Exit code N. To use the password, pass it to the target program
within the same command.` The same note reaches `BashOutput`, a background
`Monitor`'s end notice, the `!` shell command and the web journal. In the other
permission modes such a read asks first. A call that writes a password to a file
or exports a keychain asks in every mode, including full access, and offers no
"always allow". Its permission request carries `"reason":"credential_to_file"`
(also on the wire v1 `permission` request); every other request has no `reason`.
A `source`, `.` or `eval` of a variable or a command substitution, or a
`bash -c`, `python3 -c`, `node -e` or `pwsh -Command` whose script holds one,
counts as such a read only when the command's text names a credential tool
somewhere (`find-generic-password`, `secret-tool`, `Get-StoredCredential`,
...), for example `X="security find-generic-password -s x -w"; eval "$X"`.
`source "$HOME/.cargo/env"`, `eval "$(brew shellenv)"` or
`bash -c "cd $DIR && make"` run like any other command, with their output.
A program taken from a variable counts only when its first non-option
argument is a credential tool. `.RetrievePassword(` and
`.GetNetworkCredential(` count as calls and `PasswordVault` only as a type in
brackets or after `New-Object`, and none of them counts in `rg`, `grep`,
`git`, `ag`, `findstr` or `Select-String`. A credential tool named in another
part of the command counts for an interpreter only when the interpreter reads
its script from standard input or runs a script after that part wrote to a
file. A command that matches none of these but names a keychain read
(`find-generic-password`, `find-internet-password`, `dump-keychain`,
`secret-tool`, or `security` followed by one of those subcommands or by
`export`) counts as a read, and as a write when it also writes a file. This
includes attribute lookups such as `security find-generic-password -s x`
without `-w`.

### Permission modes the settings disable

`disableBypassPermissionsMode` and `disableAutoMode`, in any settings layer,
are hard constraints on the mode work runs under, not only on what `/mode`
accepts. `disableBypassPermissionsMode`, and a settings file that cannot be
read or parsed, disable `auto` too:

- **Mode switches are refused.** A session that starts in such a mode is
  downgraded to `default` when the settings load. `/mode` on every surface
  and the `serve` message's `permission_mode` refuse it (see below).
  `AgentSession.setPermissionMode` returns `error.PermissionModeDisabled` and
  AgentCore `update_permission_mode` returns `INVALID_ARGUMENT` (diagnostic
  `PermissionModeDisabled`); the mode, policy generation and grants stay as
  they were.
- **Spawns do not apply it.** An AgentDef's `permissionMode` (a Task
  subagent, a background job, an in-process teammate) and a forked Skill
  bound to that agent with `agent:` run as `default` instead, and log one
  warning. The Task result carries `"permission_mode_notice": "permissionMode
  bypassPermissions is disabled by settings; the subagent runs as default"`,
  the forked Skill's result opens with the same sentence in brackets, and
  `/agents` marks the mode `(disabled by settings; runs as default)`.
- **Decisions never run under it.** Whatever puts such a mode on a permission
  context, each decision is the one `default` makes
  (`permission/decision.zig` `effectiveMode`), including the ApplyPatch path
  gate and the AgentCore fallback for external Tools.

An `AgentSession`'s settings are only the Host-imported rule layer
(`permission_rules`, `updatePermissionRules`: allow/ask/deny), which has no
way to disable a mode, so the refusal above cannot trigger for a Session today:
the Host owns which modes it offers its users and must not pass one it
forbids. The check is in place for a Session that does carry such settings.

### Hook shells and exec form

A command hook in `.claude/settings.json` takes the same `shell` and `args`
fields as in Claude Code.

- **Shell form** (no `args`): the `command` string runs in a shell. With no
  `shell`, or `"shell": "bash"`, that is `/bin/sh` on macOS and Linux (the
  bundled BusyBox `sh` when there is no `/bin/sh`). On Windows it is Git Bash
  (the one the Bash tool uses), then the bundled BusyBox `sh`, then PowerShell
  7 or Windows PowerShell; hooks never run in cmd. `"shell": "powershell"`
  runs the command in PowerShell 7 or Windows PowerShell (`pwsh` on `PATH` on
  macOS and Linux); without one the hook cannot be started.
- **Exec form** (`args` is a list of strings, possibly empty): `command` is
  looked up as an executable on `PATH` and started with `args` as its
  arguments, each one exactly as written, with no shell; `shell` is ignored.
  On Windows `command` must be a real executable such as `node.exe`; a
  `.cmd` or `.bat` shim cannot be started this way.
- **Hooks written for Windows without `shell`** (Windows only; a hook with
  `shell` or `args` is never affected):
  - A command that shows a clear PowerShell sign (`$env:`, `$LASTEXITCODE`,
    `[Console]::`, a statement that starts with a `Verb-Noun` cmdlet such as
    `Get-Content`, or a leading `& `), or whose program is `powershell`,
    `pwsh`, `cmd` (with or without `.exe`) or a `.ps1` script, runs in
    PowerShell, and `/hooks` suggests adding `"shell": "powershell"`.
  - A command with other Windows syntax (a drive path with backslashes such
    as `C:\hooks\guard.exe`, a path that starts with `.\` or `..\`, a
    relative backslash path to a script or program such as
    `.claude\hooks\guard.js`, or a `.ps1`, `.bat` or `.cmd` file) runs in
    `sh`, and `/hooks` suggests adding
    `"shell": "powershell"` or `"shell": "bash"`.
  - Any other command runs in `sh` with Claude Code's rules.

In PowerShell, metacodes keeps the hook's own exit code: when the last
statement fails and `$LASTEXITCODE` is a non-zero integer, the hook exits with
it, so a hook whose last command is a program that exits with 2 blocks; a
failing cmdlet alone still exits with 1. If an earlier program exited with 2
and the last cmdlet then fails, the hook exits with 2 (PowerShell itself would
report 1). A command that ends with a backtick line continuation is joined to
the line metacodes appends and may fail to parse, which blocks.

A `shell` value other than `"bash"` or `"powershell"`, or an `args` that is
not a list of strings, is reported by `/hooks` and in `reload_hooks`
`problems`; such a hook does not run. `onFailure` is reported as unsupported
and ignored: a `PreToolUse` hook that cannot run, times out or gives no
complete verdict already blocks the call (below), which is what Claude Code
does with `"onFailure": "block"`, and a failing hook of another event changes
nothing.

### PreToolUse hooks that give no complete verdict

A `PreToolUse` hook blocks a tool call when it exits with 2 or prints a
`decision` of `block` or `deny` (or a `permissionDecision` of `deny`). The call
is also blocked when the hook gives no complete verdict:

- it runs past its time limit (5 s, or the hook's `"timeout"` in seconds);
- the hooks of the call have used up their shared time (15 s, or the sum of
  their limits when that is larger) before it could run;
- its shell or its exec-form program cannot be started;
- PowerShell cannot parse it, so none of it runs;
- its `shell` or `args` value is invalid;
- it writes more than 1 MiB to stdout, so a verdict after that is cut off;
- the run is stopped while it runs;
- its process ends by a POSIX signal or with a Windows error status such as
  `0xC0000005` (an NTSTATUS value of error severity; ordinary negative exit
  codes such as `-1` do not count);
- it ran in PowerShell only because neither Git Bash nor the bundled `sh` was
  found (Claude Code applies the same rule when it falls back to PowerShell),
  or, on Windows with no `shell`, it was written for Windows as described
  above, and it exited with a code other than 0 or 2;
- on Windows with no `shell`, it ran in `sh` and exited with 126 or 127, so its
  command was not found or could not run.

Output captured before a signal or such a status is handled like output
captured before a timeout: an already printed denial still blocks, while an
incomplete decision blocks the call. A `Stop` hook that already printed a
denial keeps its reason under the existing Stop handling.

`additionalContext` returned by `PostToolUse`, `PreCompact`, or `PostCompact`
hooks (both from a single hook and accumulated across multiple hooks on the
same event) is repaired with U+FFFD if it contains invalid UTF-8 bytes and then
capped at 16 KiB (16384 UTF-8 bytes) on a valid UTF-8 codepoint boundary; when
truncated, the trailer
`\n...[additionalContext truncated: omitted <omitted> of <total> bytes (16 KiB limit)]`
is appended, counting repaired UTF-8 bytes. `updatedInput` is not truncated
and remains bounded only by the 1 MiB hook output capture limit.

This differs from Claude Code, which lets the call through when a hook times
out. The time limit counts from when the shell starts the hook's command, so
a slow shell start (PowerShell on Windows) does not use it up. Each such block
logs a warning and sends a `notification` event naming the hook command and
the cause, for example ``PreToolUse hook `./check.sh` timed out after 5 s; the
tool call was blocked. Raise the hook's "timeout" in settings if it needs
longer.`` The model receives the same `PreToolUseBlocked` tool error as for any
other hook block. Otherwise a hook that exits with a code other than 0 or 2
still lets the call through, as in Claude Code. `PostToolUse`, `Stop`, `PreCompact` and
`PostCompact` hooks keep their handling: one that gives no complete verdict
changes nothing.

### Wire lines for out-of-process Hosts

A Host that carries a Session over SSE, a WebSocket or a queue serializes
events and UI requests with `mc.protocol.wire` rather than `std.json` over the
kernel structs, so a field renamed inside the kernel shows up as a contract
change instead of silently reaching every client. Each line is one JSON object
with the schema version `v` (currently 1) and a `type`:

```text
{"v":1,"type":"<CoreEvent tag>","data":<payload or null>}
{"v":1,"type":"<CoreEvent tag>","run_id":N,"trace_id":"...","data":...}
{"v":1,"type":"<HostEvent tag>","data":{...}}
{"v":1,"type":"ui_request","id":N,"kind":"permission|ask_question|custom","request":{...}}
{"v":1,"type":"ui_request_closed","id":N,"outcome":"answered|cancelled|malformed"}
{"v":1,"type":"ui_request_unavailable","kind":"...","custom_kind":"...","reason":"..."}
{"v":1,"type":"capabilities_accepted",...}
```

Host events (`user_message`, `run_done`, `command_result`,
`message_rejected`, `session_poisoned`) are what a Host adds around the
kernel's events ([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#11-host-events)). Runs
are numbered 1, 2, … per Session. A Run's lines run from its `user_message`
to its `run_done`, and every kernel event in between carries its `run_id`
([Runs](WIRE_PROTOCOL.md#12-runs)). The bundled `serve` host
journals nothing but these lines.

The normative contract, including which changes keep v1 and which bump
`SCHEMA_VERSION`, is [WIRE_PROTOCOL.md](WIRE_PROTOCOL.md).

A frontend may open its channel with a **capability frame** naming the UI
requests it renders (`wire.parseCapabilities`, `wire.acceptCapabilities`):

```json
{"v":1,"type":"capabilities","ui_requests":["permission","ask_question"],"custom":["video_timeline@1"],"events":["text_chunk"]}
```

Custom kinds carry their version (`<name>@<major>`) and match exactly. Once a
frame is installed, a request it leaves out is not announced: the Host
journals `ui_request_unavailable` (reason `kind_not_declared`,
`custom_kind_not_declared` or `custom_kind_unversioned`) and the tool gets
`RequestOutcome.unrenderable` at once: it fails as without a UI
(`AskUserQuestion` fails with `FrontendCannotRender`, `requestUiCustom`
returns `CustomUiUnsupported`, a permission prompt is denied with no terminal
fallback), and the tool result tells the model the frontend cannot render the
request rather than that the user refused it. A Zig Host that switches over
`RequestOutcome` handles the fourth value. A frame of another version, or a malformed one,
is answered `{"v":1,"type":"capabilities_refused","reason":"<RefusalError>"}`
and changes nothing. A frontend that never declares receives every request,
as before; in-process backends (TUI, headless, the C ABI) never declare.
`frontend_capabilities.route` is the routing rule and `Slot` the per-Session
holder a Host keeps.

`wire.parseResponse` turns the client's answer (`{"choice":...}`,
`{"answers":[...]}` or `{"result":...}`) back into a `UiResponse`; anything
malformed or of another version fails as a cancellation, never as a
grant, and closes as `malformed` (`wire.closedOnParseError`). An answer that
races an interrupt or close loses: it is refused or discarded and the request
closes as `cancelled`. Native Session adapters use
`mc.protocol.wire.noAnswerError(request, why)` and AgentSession uses
`isNoAnswerError(request, err)` from the same policy. Permissions return the
reason-specific `Unanswered` error; questions return `UiCancelled` and fail
only the tool; custom requests return `InputAborted` and poison the Session.
AgentCore maps `UI_CANCELLED` through this policy, preserving permission
provenance `user_cancelled`, and maps `UI_UNRENDERABLE` to
`RequestOutcome.unrenderable`, so a Host whose frontend declared that it does
not render a kind gets the same model-visible wording as a native Session.
Its ABI has no timeout or unreadable status and rejects custom requests
before invoking the Host callback; invalid callback answers still follow the
Host failure path.

The wire/terminal interface uses `wire.cancelResponse(request, why)`:
permissions retain the reason-specific `Unanswered` error, while questions
and custom UI return `InputAborted`. Both interfaces report an unanswered
permission prompt to the model without attributing it to the user's refusal
([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#14-requests-nobody-answered)).
`tests/fixtures/wire/v1` pins one line for every event tag and request
kind, plus capability frames with core's reply to each, and doubles as
conformance vectors for Hosts in other languages.

The `serve` HTTP server streams these lines over SSE with ids `<epoch>-<seq>`; the
UDS `attach` op streams the same lines, one per line. Each transport also has
frames of its own that are not journal lines and carry no `v`
([Transport frames](WIRE_PROTOCOL.md#13-transport-frames)). The
epoch names the event journal; a restarted host or a rebuilt session has a new
one. A client resumes with `Last-Event-ID` or `?since=<seq>&epoch=<epoch>`
(`/state` reports both). When the cursor belongs to another epoch, names a
position without an epoch, or lies past the journal's end, the server sends
`event: resync` with
`{"reason":"epoch_changed"|"epoch_unknown"|"cursor_ahead","epoch":...,"from":N}`
and replays from the oldest event it kept; when old events were evicted under
the cursor, the reason is `evicted`. Deduplicate on `(session, epoch, seq)`.

The UDS transport of `serve` takes the frontend's two lines, the answer and
the capability frame, as NDJSON ops, so a UDS-only frontend needs no HTTP side
channel for either. `{"op":"respond","session":"<id>","id":N,...}` answers the
pending `ui_request` N with the same answer fields `POST /respond` takes
beside the routing fields (`{"ok":true}`; a stale or unknown id replies
`{"ok":false,"error":"no pending request with this id"}`, the 409 of the HTTP
surface, and a line without `id` replies `{"ok":false,"error":"missing id"}`).
`{"op":"capabilities","session":"<id>","v":1,"type":"capabilities",...}` is
the capability frame itself
([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#23-transports)) beside the routing
fields, answered with the `capabilities_accepted` acknowledgement line (also
journaled, like the HTTP route) or `capabilities_refused`.

### Web and daemon messages: `POST /message` and `GET /state`

`serve` takes a message at `POST /message`, `serve --sessions N`
at `POST /s/<id>/message`:

```json
{"text": "...", "model": "claude-opus-4-6", "permission_mode": "acceptEdits"}
```

The UDS transport's `{"op":"message","session":"<id>",...}` reads the same
three fields with the same checks (replies `{"ok":true}` or
`{"ok":false,"error":"..."}`).

- `text` is required and must not be empty after trimming. A body that is not
  a JSON object is the text itself.
- `model` and `permission_mode` are optional and hold for this message's turn
  and the turns after it. Absent or `null` keeps what is in force; nothing is
  ever reset.
- `permission_mode` takes `default`, `acceptEdits`, `auto`, `dontAsk`,
  `bypassPermissions`, their underscore and hyphen
  spellings (`accept_edits`, `accept-edits`) and the historical
  `prompt`/`bypass`. Any other value, an empty string or a non-string is
  answered `400 {"error":"invalid permission_mode (...)"}`, a `model` that is
  not a non-empty string `400 {"error":"invalid model: ..."}`, and nothing is
  queued. `200 {"ok":true}` means queued.
- A JSON body that nests arrays and objects more than 100 levels deep is
  answered `400 {"error":"body nests arrays and objects too deeply"}` and
  nothing is queued. A body that is not JSON stays text however many brackets
  it holds.
- Other fields are ignored, except `idempotency_key`: these hosts do not
  de-duplicate yet, so a message carrying one (not `null`) is refused with
  `400 {"error":"idempotency_key not supported: this host does not de-duplicate messages"}`
  rather than run once per delivery while the client relies on the key
  (#447; [`SessionHost`](#sessionhost-a-multi-session-service-for-network-hosts)
  takes it).

A session queues at most 64 messages and `POST /command` lines together, the
bound `SessionHost` keeps (`max_queued`, #447); the turn in progress is not
one of them. Beyond it a message or a command is refused and nothing is
queued: `429 {"error":"queue full","max_queued":64}` over HTTP,
`{"ok":false,"error":"queue full","max_queued":64}` from the UDS `message`
op. Once the driver takes the next one off the queue, one more fits.
`/state` reports `queued` and `max_queued`.

The session's driver takes messages one at a time, after the turn in progress
and after queued `POST /command`s. For each message it checks the permission
mode (a mode the session's settings disable — `disableBypassPermissionsMode`,
`disableAutoMode` — is refused, as `/mode` refuses it) and the model (tier
names resolve as `/model` resolves them; the model must be usable with the
session's provider), switches to the model for this session only — unlike
`/model`, the login's saved model selection is not written — sets the
permission mode, journals `user_message` and runs the turn. Each field the
message gives is
announced, even when its value was already in force, so the journal for one
message reads, with nothing from the driver in between:

```text
{"v":1,"type":"config_changed","data":{"model":"claude-opus-4-6"}}   if model was given
{"v":1,"type":"config_changed","data":{"mode":"accept_edits"}}      if permission_mode was given
{"v":1,"type":"user_message","data":{"run_id":N,"trace_id":null,"text":"...","replaces":null}}
... the Run's events, each with "run_id":N ...
{"v":1,"type":"run_done","data":{"run_id":N,"trace_id":null,"stop_reason":"end_turn","error_name":null,"model_error":null}}
```

A turn that stops on the model (`api_error`, `max_tokens_exhausted`) says why
on the same line: `model_error` is the structured detail, and its `message` is
the text to show. Every other stop has `"model_error":null`. A Run that fails
without returning (the run control refuses it, or the loop fails) has
`"stop_reason":null` and names the error in `error_name`.

```text
{"v":1,"type":"run_done","data":{"run_id":N,"trace_id":null,"stop_reason":"api_error","error_name":null,"model_error":{"category":"payment_required","code":"insufficient_balance","type":null,"message":"Balance too low","http_status":402,"request_id":"req_1","retry":"not_retryable","retry_after_ms":null,"attempts":1,"truncated":false,"synthetic_message":false,"elapsed_ms":340}}}
```

The fields, what is redacted and how `retry` is decided are specified in
[AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#model-failure-detail).
`code` passes through whatever the provider sent: metacodes attaches no billing
or quota meaning to it. When a request fails before any HTTP response head
arrives (`http_status` null), `code` names the local transport or setup cause:
`dns_lookup_failed`, `connection_refused`, `connection_blocked`,
`network_resources_exhausted`, `endpoint_unreachable`,
`connection_interrupted`, `tls_handshake_dropped`, `tls_handshake_failed`,
`tls_certificate_failed`, `proxy_unreachable`, `invalid_proxy_url`,
`invalid_endpoint_url`, or `response_head_timeout`. `SessionHost` writes the
same `run_done` line.

#### Why a model turn failed

`api_error` covers two kinds of failure. The request can fail: the provider
refuses it, the connection breaks, or the retries run out. The provider can also
accept it (`http_status` 200) and then stop before it finished an answer. In that
case `code` is the provider's own stop identifier, unchanged, `retry` is
`not_retryable`, and `category` is `unknown`, or `context_window` for a full
context window:

| Why it stopped | Anthropic Messages | Bedrock Converse | OpenAI Chat Completions | OpenAI Responses | Gemini |
|---|---|---|---|---|---|
| refusal | `refusal` | `guardrail_intervened` | `refusal` (the text came in the refusal field) | `refusal` (likewise), and any other `incomplete_details.reason` except `max_output_tokens` | `OTHER`, `IMAGE_OTHER`, `NO_IMAGE`, `MISSING_THOUGHT_SIGNATURE` |
| safety or content filter | `content_filter`, `content_filtered` | `content_filtered` | `content_filter`, `sensitive` (GLM) | `content_filter` | `SAFETY`, `RECITATION`, `BLOCKLIST`, `PROHIBITED_CONTENT`, `SPII`, `LANGUAGE`, `ESCALATION`, `PUP_LIMITED_DISABLED`, `IMAGE_SAFETY`, `IMAGE_PROHIBITED_CONTENT`, `IMAGE_RECITATION`, and any `promptFeedback.blockReason` |
| paused server turn | `pause_turn` | | | `pause_turn` | |
| context window full while answering | `model_context_window_exceeded` | `model_context_window_exceeded` | `model_length` (Mistral) | `max_input_tokens`, `context_window_exceeded`, `model_context_window_exceeded` | |
| malformed tool call or output | | `malformed_tool_use`, `malformed_model_output` | | | `MALFORMED_FUNCTION_CALL`, `UNEXPECTED_TOOL_CALL`, `TOO_MANY_TOOL_CALLS`, `MALFORMED_RESPONSE` |
| cancelled by the provider | | | | `cancelled` | |

A Chat Completions endpoint that passes on the Anthropic names is read the same
way. `message` is the provider's explanation when it sent one (OpenAI's refusal
text, Anthropic's `stop_details.explanation`, Gemini's `finishMessage` or
`blockReasonMessage`). Otherwise it is
`The model stopped before completing an answer (<code>).`, or
`The response was cancelled by the provider.` for a cancelled one. The
interactive interface shows it under `API request failed; the turn stopped.`

A message that by itself does not fit the model's window never reaches the
provider: `api_error` with `category` `context_window`, `http_status` null,
`attempts` 0 and `code` `message_exceeds_context_window`. It is not added to
the conversation or saved. `metacodes-tui` puts the text back in the input box
under `Not sent: <message>`; `-p` prints the message on stderr and exits 1.
When a saved session already holds such a message after the last answer, a new
message is left out the same way with `code`
`pending_message_exceeds_context_window`, and the interface points to
`/rewind` and `/clear`. A follow-up typed during a reply that does not fit is
refused the same way and goes back to the input box. The `message` gives the
sizes, as "about 402K tokens" and "at most 150K tokens for a message" (the
room the system prompt and tools leave).

What such a response had already streamed is `partial`. It stays on the screen,
but it does not enter the conversation, so the next turn does not carry it, and
none of its tool calls is committed.

A stop identifier metacodes does not recognize counts as a finished answer, with
one exception: when a tool call of that response has arguments that are not valid
JSON, no tool runs and the turn ends with `api_error` and `code`
`malformed_tool_call`. After a recognized normal stop such arguments are repaired
and the call runs.

DeepSeek sometimes writes a tool call into its reasoning or its answer as text and
sends no real tool call. When the call is complete, ends the reply and names a tool
offered in that request, it runs like any other call, permission checks included.
When it is incomplete, the model is asked to send it again; the fourth such reply
ends the turn with `api_error` and `code` `malformed_tool_call`. The count starts
again only after a reply that is neither incomplete nor cut off at the output
limit, and a cut-off reply's continuation count starts again on the same
condition, so the two cannot keep each other going. A reply whose call was
recovered from text leaves both counts where they were. Text already streamed is
not withdrawn, so the raw call can stay on the screen.

The answer is read this way only when the model is DeepSeek: its name contains
`deepseek` in any letter case, or the endpoint is DeepSeek's. Any other model's
answer stays text whatever it contains. For DeepSeek, an answer is left as it is
when it shows the syntax in a code block (a fence closes only on a fence of the
same character that is at least as long), on lines indented by four spaces or a
tab, in a list item or in a block quote, when it goes on after the call, or when
it only ends a sentence with a closing `calls` or `invoke` tag. A call counts as
inside a list item or a block quote when its paragraph (the lines above it up to
a blank line) has a list item or a quoted line, and an indented call also when
any earlier line of the answer is a list item.

A Chat Completions endpoint that finishes with
`insufficient_system_resource`, `aborted`, `network_error` (GLM) or `error`
reports a failure of its own, and `code` is that word. The first is retried like
an overloaded service. The others are sent again only where a Run may repeat any
failed stream, as `metacodes -p` does; the interactive interface shows the
failure at once.

`metacodes -p` exits 1 on `api_error`. It still writes the text that arrived to
stdout, and with `--json` the result line has `"stop_reason":"api_error"` and
`"text_kind":"partial"`. It does not print the reason; `METACODES_LOG=warn` logs
the kind of stop to stderr.

If either field is refused, neither is applied, the text stays out of the
conversation, no turn runs, and this line takes the place of `user_message`:

```text
{"v":1,"type":"message_rejected","data":{"message":"model not available for current provider","text":"...","model":"...","permission_mode":"bypass_permissions"}}
{"v":1,"type":"message_rejected","data":{"message":"bypassPermissions is disabled by settings","text":"...","model":"...","permission_mode":"bypass_permissions"}}
```

`model` and `permission_mode` repeat what the message asked for (`null` when
not given; the mode in the spelling `/state` uses). Every accepted message
therefore ends in exactly one `user_message` or `message_rejected`.
`user_message` is journaled when the turn starts, not when the message is
queued: a message sent during a turn appears after that turn's `run_done`.

Every line is a wire v1 line ([Wire lines](#wire-lines-for-out-of-process-hosts)).
A `config_changed` line has one of `model`, `mode`, `dirs`, `reasoning` or
`route` in `data`, whatever caused the change: a message, `/command` or a
tool. `session_lifecycle` is a kernel event. `user_message`, `run_done`,
`command_result` and `message_rejected` are host events
([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#11-host-events)). A `/command` is
answered by `command_result`: `command` is the line's verb, `message` what it
reports, and `error_name` is set when `ok` is false. A `/command` that plans a
Run (a prompt, `/edit`, `/retry`, `/commit`, …) journals its `command_result`
first, then the Run's `user_message` (none for a macro or `/retry`). A
`user_message` from `/edit <n> <text>` has `"replaces":n`: the conversation
before the turn is messages `1..n-1` ([Edit and rerun](#edit-and-rerun)).

`GET /state` (`/s/<id>/state`) is the snapshot a client reconciles with after
connecting or reconnecting:

| Field | Meaning |
|---|---|
| `seq`, `epoch` | Journal position of the next line and the journal it belongs to. `seq` never decreases within an epoch; `/events?since=<seq>&epoch=<epoch>` continues exactly after the snapshot. |
| `model`, `permission_mode` | In force now; the mode as `default`, `accept_edits`, `auto`, `dont_ask` or `bypass_permissions`. |
| `generating` | A turn or a command is running. |
| `pending_request_id` | The UI request waiting for `POST /respond`, `0` when none. |
| `queued`, `max_queued` | Messages and `/command` lines waiting for the driver, and the bound beyond which they are refused with `429`. |
| `frontend_capabilities` | The declaration in force (the last `capabilities_accepted` object), `null` while no frontend declared: every request is then announced. |

It also carries `session_id`, `additional_dirs`, token usage and cost, the
agent roster, tasks and `plugin_inventory`.
`apps/cli/tests/component/web_message_config_test.zig` holds the `serve` driver (`metacodes
serve` itself and its wiring in place, over HTTP and UDS) to this section.

### SessionHost: a multi-session service for network Hosts

`mc.session_host.SessionHost` is what a Host puts behind its own transport
when Sessions are opened and closed by id at runtime (one container serving
many users, a GUI with many tabs). It composes the pieces above instead of
leaving every Host to rebuild them:

- `open(.{ .config, .id, .mode = .fresh | .resume })` creates a Session, or
  restores one from its transcript (`transcript.sessionDir` under the
  Session's state root). A fresh open under an id that has a transcript
  replaces that transcript at once. `open` and `acquire` return a counted
  reference; `release` gives it back. A `config.base_url` that ends in the
  endpoint path of another protocol than `provider_kind` and
  `openai_protocol` select (`/messages`, `/chat/completions`, `/responses`,
  `:generateContent`, `:streamGenerateContent`, `/converse`,
  `/converse-stream`) is `error.InvalidBaseUrl`, fresh or resumed: no
  Session, no session directory and no request. It is the open-time
  counterpart of `set_route`'s `invalid_base_url`.
- `HostedSession.submit(.{ .text, .trace_id, .replaces, .model, .permission_mode })` queues a Run.
  With `.replaces` (a `conversation.MessagePosition`, from
  `MessagePosition.fromOrdinal(n)`), the text replaces user message `n`: just
  before the Run the driver drops that message and everything after it
  (`AgentSession.rewindToUserMessage`), so the Run sees messages `1..n-1`
  plus the text, and the transcript and a later `open(.resume)` hold that
  history ([Edit and rerun](#edit-and-rerun)). The `user_message` line
  carries `"replaces":n`; a refused position ends the Run with `run_done`
  naming it (`PositionOutOfRange`, `NotUserMessage`, `PositionCompacted`)
  and changes nothing.
- A submission may be typed (#447): `source` (where it came from, such as
  `im:lark`), `kind` (`[a-z0-9][a-z0-9_.-]*`, such as `telemetry`),
  `attributes` (name/value strings) and `idempotency_key`. A field outside
  its bounds (`core/typed_submission.zig`) is refused before anything is
  queued: `error.InvalidSource`, `InvalidKind`, `InvalidAttributes`,
  `InvalidIdempotencyKey`. The four are echoed on the Run's `user_message`
  ([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#11-host-events)) and reach the
  provider only through the Session's template, `open(.{ ...,
  .submission_template })`: `{{text}}`, `{{source}}`, `{{kind}}` and
  `{{attributes}}` (one JSON object) are substituted, and any other `{{` is
  `error.InvalidSubmissionTemplate`. Without a template the Run's input is
  the text, byte for byte, so the provider-visible bytes, a cache contract,
  are those of an untyped submission.
- One idempotency key is one Run. A delivery whose key is queued, running,
  or whose Run started less than `idempotency_retention_ms` ago (24 h) is
  refused with `error.DuplicateSubmission`: nothing is queued, and the first
  delivery's Run answers for it, so a transport reports it as accepted (an
  HTTP Host: `200` and `"duplicate":true`). The same key on a different
  submission (text, source, kind, attributes or `replaces`) is
  `error.IdempotencyKeyReused`. With `transcripts`, started keys are kept in
  the session directory (`idempotency.jsonl`), so a Host that opens the
  Session again under its id after a restart, resumed or fresh, refuses them
  too. A key is spent when its Run starts, whatever the Run then does, and
  not before: a delivery still queued when the Host stopped may be delivered
  again. A key that cannot be recorded fails its Run
  (`IdempotencyKeyNotRecorded`) and stays unspent. At most
  `idempotency_max_keys` (10 000) started keys are kept; the oldest goes
  first.
- A submission may carry its own `model` and `permission_mode` (#445), as a
  `serve` message does: the driver applies them just before the
  Run, as `set_model` then `set_permission_mode` queued right ahead of it
  would, and journals each as `config_changed` (`{"model":...}` as
  resolved, `{"mode":...}`) before the Run's `user_message`, also when
  the value was already in force, as `serve` does. They stay the
  Session's settings afterwards. The mode is checked first
  (`AgentSession.setPermissionMode`'s check), so when either is refused
  (a mode the settings disable, or a model `Options.models` or the
  Session refuses) nothing is applied, the text stays out of the
  conversation, no Run starts, and `message_rejected` takes the place of
  `user_message`, its `message` saying why in words (the daemon's, such
  as `bypassPermissions is disabled by settings` or `model not available
  for current provider`, where the two refuse alike). Its idempotency key
  is not spent; `model` and `permission_mode` are not part of what a key
  compares.
- With `Options.models` (a `ModelPolicy`), a model name in a submission
  or a `set_model` command resolves as the bundled daemon resolves one
  (`api/model_availability.zig`, shared with `/model` and `serve`
  messages): it is trimmed, a tier name (`low`/`mid`/`high`, or
  `haiku`/`sonnet`/`opus`) becomes the model `tiers` (a borrowed
  `model_tiers.TierTable`) sets for the Session's provider kind, and the
  result must be one that provider takes: listed for it in `catalog`
  (`CatalogModel{ provider, id }`, borrowed), or with an id that names it
  (`claude-`, `gpt`/`o1`/`o3`, `gemini`). Anything else, an unset tier
  included, is `error.ModelUnavailable` (`set_model`'s `error_name`) and
  changes nothing. A tier's reasoning effort is not applied, as on the
  daemon. Without `Options.models` the name goes to the Session as it is.
- `SessionHost.setModelCatalog(catalog)` replaces `Options.models`'
  `catalog` while the Host runs (#445), as the daemon adopts a refreshed
  `/v1/models` answer (cached at startup, replaced when the background
  refresh lands). The Host copies `catalog`; from the call on, every
  Session's next `Submission.model` or `set_model` is checked against it
  and no longer against the catalog before (replaced, not merged). The
  model a Session is on stays in force, also when the new catalog no
  longer lists it. Without `Options.models` it is
  `error.ModelPolicyUnset` and nothing is kept.
- The queue holds `max_queued` (64) submissions and commands. Beyond it
  `submit` and `command` refuse with `error.QueueFull` and hold nothing (an
  HTTP Host: `429`); a duplicate is answered as one before the bound is
  checked. `snapshot()` reports `queued` and `max_queued`. Runs the
  driver starts by itself, a cron job's prompt or a team lead's inbox,
  count against the same bound and never take `queued` past it (#493).
- `HostedSession.submit` and `command` (`set_model`, `set_permission_mode`,
  `set_reasoning_effort`, `set_additional_directories`, `set_prompt_profile`,
  `update_permission_rules`, `compact`, `cancel_cron_job`,
  `cancel_all_cron_jobs`, `set_route`) share one FIFO run by the Session's
  driver thread, so configuration changes apply between Runs in the order
  they were queued. Each command is answered by `command_result`. As the
  `serve` config sink journals `/model`, `/mode`, `/effort` and
  `/add-dir` (#445), an accepted `set_model`, `set_permission_mode` or
  `set_reasoning_effort` is first journaled as `config_changed`
  (`{"model":...}` as resolved, `{"mode":...}`, `{"reasoning":...}`, `null`
  when the effort was cleared), also when the value was already in force,
  and `set_additional_directories` journals `{"dirs":...}` for each
  directory in force afterwards that was not before, as its resolved path
  (a directory taken away has no line). A refused command journals none.
  The permission mode is journaled by a config sink on the Session's
  permission context, so a mode set any other way is journaled too.
- `command(.{ .set_route = route })` (issue #16, #445) moves the Session
  onto a route the Host's provider control plane bound, as the CLI's
  `/model` commit does (`App.bindCommittedSelection`). `Route.binding` is
  what the Session sends with (`AgentSession.Route`: provider kind, OpenAI
  protocol, auth scheme, dialect, credential, model, base URL, and
  `web_search`, the search backend `WebSearch` uses, #1551); the rest
  says who the route is (`provider_id`, `channel_id`, `protocol`,
  `offer_id`, `credential_ref`, `scope`). `AgentSession.setRoute` swaps
  them together while idle, so no request goes out on a mix of the two
  routes, and keeps the conversation and the reasoning effort; an effort
  the new provider cannot take is `error.AgentEffortUnsupportedProvider`,
  never dropped. An accepted route is journaled as `config_changed`
  `{"model":...}` (the route's model) and then `{"route":{...}}`, as the
  CLI does, before its `command_result`; the credential is in neither. A
  refused route (an invalid model or credential, a search backend that is
  invalid or on another origin without its own key and model, a busy or
  poisoned Session) changes nothing and journals no `config_changed`. A
  `base_url` that ends in the endpoint path of another protocol than the
  route's `provider_kind` and `openai_protocol` select is refused the same
  way, as AgentCore's `set_route` refuses it: `command_result` has
  `error_name` `invalid_base_url` and a `message` naming both protocols
  (`base_url ends in the OpenAI Chat Completions endpoint path, but
  provider_kind and openai_protocol select OpenAI Responses`). The
  journal never carries the search backend's key either. Later
  `set_model` names resolve for the new provider kind, and a teammate the
  Session spawns afterwards runs on its route (`TeammateSpawn.lead_route`,
  which `InheritLead` applies), search backend included.
- Every kernel event, host event (`user_message`, `run_done`,
  `command_result`, `message_rejected`, `session_poisoned`, `run_resumed`)
  and UI request lands in the Session's `journal` as a wire line;
  CoreEvents carry `run_id` and the submission's `trace_id`. `respond(id, json)` answers a UI request, and
  may name who answered (`"by"`); anything but an open request is
  `error.NoSuchRequest`, a second answer to one that has not yet applied its
  first is `error.AlreadyAnswered`, and neither changes anything (see UI
  requests below).
- `declareCapabilities(allocator, frame)` installs the client's capability
  frame ([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#2-capability-exchange)) and
  returns, and journals, its `capabilities_accepted` line; a refused frame
  is a `wire.DeclareError` and changes nothing. A UI request the declaration
  leaves out is journaled as `ui_request_unavailable` and answered
  `unavailable` without waiting.
- `interrupt` aborts the Run (or the one being admitted) and answers a
  pending UI request as cancelled; a suspended Run's request is cancelled
  too, and the Run resumes only to record that. A Session the kernel poisoned reports
  `session_poisoned`, drops its queue and refuses further work; close and
  reopen it.
- `close` stops the driver, closes the journal (waking readers), waits only
  for an in-flight `interrupt` to leave the kernel and destroys the Session,
  so the id can be opened again as soon as it returns. It never waits for
  references: a holder keeps a closed `HostedSession` readable (journal,
  `snapshot`) until its own `release`, which frees it last.
- A team lead (`SessionConfig.team` with `.role = .lead`, once its team
  exists) is fed its inbox: while its queue is empty the driver reads it at
  most every `session_host.lead_inbox_poll_ms` (500 ms) with
  `swarm_tools.pollLeadInbox`, and a member's reply becomes the lead's next
  Run, queued behind any work already there and journaled like a submission
  without a `trace_id`. The bundled daemon does the same for its `App` lead.
- A Session that selected the cron tools (`CronCreate`, `CronDelete`,
  `CronList`, or `ScheduleWakeup`, admitted with `RuntimeConfig.enable_cron`) has its
  scheduled prompts fired by its driver, as the CLI fires them once it is
  back at the prompt: while its queue is empty and it has cron jobs, the
  driver calls `AgentSession.takeDueCronPrompts` at most every
  `session_host.cron_poll_ms` (1000 ms), and each prompt due becomes a Run
  typed `source = session_host.cron_source` (`session_host`) and
  `kind = session_host.cron_kind` (`cron_fired`), in the order the jobs were
  created. The Run's user message is the prompt byte for byte; the typing
  reaches the provider only through a submission template. A job never fires
  during a Run or ahead of queued work, and its jobs close with the Session
  (they are not persisted, as in the CLI).
- A Host sees and stops a Session's cron jobs without a Run (#493).
  `snapshot().cron_jobs` lists them oldest first, each a
  `session_host.CronJob`: `id` (a `CronJobId`, the 12 hex digits
  `CronCreate` gave the model), `next_fire_unix` (unix seconds) and
  `schedule`, `.once` or `.recurring` with its cron expression, and
  `dynamic_wakeup`, true only for the current dynamically scheduled wakeup; the prompt
  stays with the model. The list is as of the last time the Session was
  between Runs: a job a Run creates or deletes shows from its `run_done` on,
  and a one-shot job is gone once it fired. `command(.{ .cancel_cron_job =
  id })` removes one job and `command(.cancel_all_cron_jobs)` all of them, in
  queue order like any command; neither job fires again, and a prompt
  already fired and queued still runs. Each is answered by `command_result`
  (`cancel_cron_job`, `cancel_all_cron_jobs`), by which time `snapshot()`
  shows the change; an id the Session does not have is `ok: false`,
  `error_name: "CronJobNotFound"`. `CronJobId.parse(text)` takes a Host's
  text and refuses anything but 12 lowercase hex digits
  (`error.InvalidCronJobId`).
- Fired prompts count against `max_queued` (#493): the driver takes only
  as many due prompts as the queue has room for, oldest job first, and a
  job left out stays due, untouched, and fires once the queue has room. So
  `queued` never passes `max_queued` and no prompt is lost; a recurring job
  is rescheduled, and a one-shot job removed, only when its prompt is
  taken. `AgentSession.takeDueCronPrompts(allocator, limit)` takes that
  limit; `cronJobs`, `cancelCronJob` and `cancelAllCronJobs` are the idle-only
  reads and changes the SessionHost makes. A team lead's inbox is read only
  while the queue has room.
- A Session whose `SessionConfig.run_control` asks for it opens, for every
  Run, the per-Run control the bundled daemon opens
  (`project_rule_activation.RunControl`, #445). It needs a durable
  `run_journal`: anything but the default on an ephemeral Session is refused
  by `open` (`error.RunControlRequiresRunJournal`). With
  `project_rules = .enforced`, an active bundle in
  `<dirname(run journal root)>/project-rules` (the daemon's layout when the
  journal root is the Session's directory) for the workspace root is
  re-attested before the provider request and decides each tool call through
  the project kernel: a call it blocks reaches the model as a
  `project_rule_blocked` tool error. A missing or invalid kernel
  configuration, a bundle that fails attestation, or a Bash job of the
  Session still running or a team it leads (`ProjectRulesRequireDetachedWorkersIdle`)
  fails the Run before any provider request: `run_done` names the error and
  the Run is closed in the journal. Unlike other failed Runs, such a refusal
  does not poison the Session, as the daemon reports the Run failed and
  takes the next message: the submission's text never enters the
  Conversation and the Session is idle again. A refused resumption of a
  suspended Run (`ui_request_wait = .suspend`) keeps the suspension: after
  `ui_request_closed` and `run_resumed`, `run_done` names the error, the
  request's `ui_request` line is journaled again under the same id, the
  Session is `suspended` with that `pending_request_id`, and the request is
  recorded open, so the answer the refused Run took is dropped and a later
  `respond` (also after a restart) resumes the turn. A journal that cannot
  open still poisons. After a Run the bundle is re-attested and the Run's
  operational observation is published beside the journal. Every child loop
  of a gated Run runs under the same gate and records into the same journal:
  a Task, a TaskBatch child and a model-invoked `context: fork` Skill.
  Detached work stays refused while the gate is loaded, so it never outlives
  the Run's checks: `Task(run_in_background)`, a named teammate and
  `TeamCreate` fail with `ProjectRulesRequireSynchronousAgent`, and
  background `Bash` and `Monitor` with `ProjectRulesRequireSynchronousExecution`.
  `abandoned_run = .record_abandoned` closes a Run whose process died as
  abandoned and runs the next one, as the daemon does; the default,
  `fail_closed`, keeps the Session closed (`UnfinishedRun`).
- With `Options.teammates` (a `TeammateFactory`), the SessionHost also
  fulfils the lead's `SpawnTeammate` requests, as the daemon's `App` starts
  its teammates: after each Run the lead's driver takes the pending requests
  oldest first, calls `configure(ctx, arena, spawn)` for the member's
  `SessionConfig` (provider, workspace, tools and permissions are the
  Host's; `spawn` names the lead, team, member, prompt, `agent_type` and
  `effort`), opens it on the same SessionHost as a member of the lead's team
  under the lead's session id and a fresh lease, and submits the prompt as
  its first Run. The factory returns `team = null` (the SessionHost owns the
  identity; anything else is refused). `spawn` also carries the lead's
  current `lead_model`, `lead_permission_mode` and `lead_reasoning_effort`.
  A refused or failed spawn becomes the lead's next Run, so its model learns
  of it: `<teammate-status from="<name>" state="failed">teammate was not
  started: <error></teammate-status>`, journaled as a typed `user_message`
  (`source` `session_host`, `kind` `teammate_spawn_failed`;
  `session_host.spawn_failure_source`/`spawn_failure_kind`). When the name
  was already open and its member refused the prompt, the text says
  `teammate did not take the prompt: <error>` instead. A failure while
  fulfilling such a report Run's own spawns is only logged, so a model that
  keeps asking for a name that cannot start gets one report, not a Run per
  retry (under the `App` the failure is a tool result, bounded by the turn
  limit). A name the lead
  already opened, still open, takes the prompt as its next Run; one whose
  member the Host closed is opened again under a fresh lease, after its old
  roster entry is dropped. Closing the lead closes the members it opened.
  Without a factory the requests stay pending for the Host to fulfil itself
  (open a `.role = .member` Session).
- `session_host.InheritLead{ .base = config }.factory()` is the factory that
  configures each member like its lead, as the bundled daemon's `App`
  teammates are: `base` (the configuration the Host opens its leads with;
  borrowed, outlives the SessionHost) with the lead's current model and
  permission mode, and the spawn's `effort` or else the lead's reasoning
  effort. `InheritLead.derive(base, spawn)` is the same mapping as a pure
  function. `agent_type` is not interpreted. Its factory declares
  `TeammatePermissions.lead`, below.
- `TeammateFactory.permissions` (`TeammatePermissions`, default `.own`) says
  whose permission state a member decides its tool calls with. `.own`: what
  `configure` returned, fixed when the member opened. `.lead`: its lead's
  imported rules, additional directories and Session memory, read at each
  tool call (`AgentSession.inheritPermissions`), as the bundled daemon's
  in-process teammates borrow their lead's permission context: a rule the
  lead gains through `update_permission_rules` or an "allow always"/"deny"
  answer, and a directory it gains through `set_additional_directories`,
  decide the member's next tool call, also inside a Run already going. Both
  Sessions remember answers in the lead's memory. The member's own
  `update_permission_rules` and `set_additional_directories` are refused
  (`command_result{ok:false, error_name:"PermissionsInherited"}`); its
  permission mode, tools, workspace root and the sandbox its shell runs in
  stay what `configure` returned. Locking: each member decision holds the
  lead's `lent_permissions` lock for the whole decision (never across a
  prompt); the lead replaces its rules or directories under that lock and
  frees the old ones after it. The lead's AgentSession outlives its
  members': the lead closes them before destroying its own, and its
  `destroy` waits for any member still being destroyed (permission/lent.zig).

Options: `max_queued`, `max_turns`, `teammates`, `transcripts`,
`ui_request_timeout_ms`, `ui_request_expiry`, `ui_request_wait`,
`idempotency_retention_ms`, `idempotency_max_keys`, `models`.
Authentication, tenancy and the transport stay with the Host.
To stream a Session's journal over SSE, parse the client's position with
`event_journal.Cursor.fromLastEventId` / `fromSince`, start from
`EventJournal.planResume(cursor)` (send `resync` when it reports a restart),
and label lines with `EventJournal.eventId` — the rule the bundled `serve`
server uses.

UI requests on a long-lived Session (#446; the wire side is
[WIRE_PROTOCOL.md §1.5](WIRE_PROTOCOL.md#15-ui-requests-approvers-expiry-suspended-runs)):

- **Approver.** An answer may carry `"by":"<approver>"`, 1 to 256 bytes; the
  request's `ui_request_closed` records it. `respond` refuses any other `by`
  with `error.InvalidApprover` and leaves the request open. `by` is
  self-reported, not authenticated: a Host that needs a verified approver
  sets it from its own authentication (or records the verified identity
  apart), never from the client's answer body.
- **Expiry.** `ui_request_timeout_ms` (null: no limit) and
  `ui_request_expiry`: `.cancel` (default, as before) closes the request
  `cancelled` and the Run goes on without the answer; `.interrupt` does
  that and stops the Run; `.re_announce` journals the same `ui_request` line
  again every period until someone answers. Under `.cancel` and
  `.interrupt` alike, an expired permission prompt is denied and the model
  reads that nobody answered in time, and an expired question or custom UI
  fails with `InputAborted`
  ([WIRE_PROTOCOL.md §1.4](WIRE_PROTOCOL.md#14-requests-nobody-answered)).
  `.re_announce` needs a period: with a zero `ui_request_timeout_ms`, `open`
  is `error.InvalidUiRequestTimeout`.
- **Waiting work.** A Session runs one thing at a time: a submission or
  command queued while a request is open waits behind it, never refused for
  it. `snapshot()` says why in `queue_waiting` (`.none`, `.run`,
  `.ui_request` with `pending_request_id`). A Host that wants the work to run
  at once opens another Session.
- **Suspend mode.** `ui_request_wait = .suspend` (default `.block`; needs
  `transcripts`, else `open` is `error.SuspendRequiresTranscripts`): a
  question or custom UI request ends its Run `suspended` (`Phase.suspended`)
  instead of holding the driver. The Session's directory keeps it
  (`ui_requests.json`, written whole and fsynced, with a result for every
  other call of the suspended turn; the kernel's `suspend.json` is not
  used); `close` leaves it
  there; `open(.resume)` under the id, after a restart too, announces it
  again under the same id; `respond` then resumes the Run once through
  `AdmittedRun.resumeWithResults`, journaled as `ui_request_closed` and
  `run_resumed`. Exactly once, with the transcript as the witness: the
  settlement is recorded before it enters the conversation and dropped once
  the resumed Run's transcript holds the call's result; a crash in between
  applies it on the next open, and an open that finds the result already
  there only drops the record. A call of the suspended turn that the kernel
  did not run (it denied or deferred it) is answered on resume with a result
  saying it did not run. Nothing else runs while a Run is suspended: queued work
  waits, and a team lead does not read its inbox, so a teammate's reply
  waits there, unread, and becomes the lead's next Run after the resumed Run
  and the queue. The resumed Run keeps the suspended Run's `trace_id`, turn
  limit and `stream_retry_budget`. Reopening a Session with an outstanding
  suspended call requires its effective permission mode and model at suspension.
  A mismatch makes `open(.resume)` return `SuspendedPermissionModeMismatch`
  or `SuspendedModelMismatch` before the driver starts or a member joins its
  team, and logs the recorded mode and model beside the ones the open asked
  for. Any other mode is refused, a narrower one too: permission modes have no
  order. The request and any recorded answer remain available when reopened
  with matching settings. A record written before these settings were kept
  (`ui_requests.json` version 1) cannot be checked, so its Run is never resumed
  with an answer: the Session opens, and the request is cancelled, also over an
  answer it recorded. The resumed Run only records the call failing with
  `InputAborted` and stops without a model request (`ui_request_closed`
  `cancelled`, `run_done` `aborted`), a log line names the request, and the
  Session takes new work as usual. Such a request takes no answer
  (`NoSuchRequest`), also when the project rules refuse the Run that records
  its cancellation and the request is announced again; an `interrupt` or the
  next open cancels it again. An already consumed request does not constrain
  a reopen. A question's answers reach the model as
  AskUserQuestion's result; a custom UI's `result` is the tool's result as
  is (the kernel's suspension convention); a cancelled or expired request is
  the call failing with `InputAborted`. Request ids are kept too, so none is
  reused across restarts. Each open request has its own id, and `respond`
  gives an answer only to the request it names: a permission request that
  blocks beside a suspended question is answered under its own id
  (`pending_request_id` shows it while it blocks). A `ui_requests.json` this
  version cannot read (corrupt, or written by a later version; a field it
  does not know is ignored) is left as it is and never written over:
  requests then block as under `.block`, under ids past the file's
  `next_id` and past the clock in milliseconds. A Run submitted under an
  idempotency key keeps the key spent while it is suspended, however long
  the request waits; once the resumed Run ends, the key's
  `idempotency_retention_ms` counts from the Run's start as before, so a
  Host whose requests may wait long sets the retention above the longest
  wait plus its redelivery window. One crash window is left: a crash after
  the suspended turn reaches the transcript and before `ui_requests.json`
  records its request loses the request; the next Run finds the call without
  a result and closes it as any unanswered call is closed (message_repair),
  so the conversation stays valid but the question is not asked again. A
  fresh `open` under the id drops a suspended Run with the conversation it
  belonged to. **A permission request is never
  suspended:** the kernel's permission gate reads a `pending` answer as no
  answer and denies the tool unasked, so under `.suspend` a permission
  request blocks as under `.block` (the Session reports `.running` with the
  request pending) and is cancelled by `close`. Making permission requests
  survive a restart needs the kernel to suspend at its permission gate and
  run the approved call on resume; that is follow-up work.

Static trusted plugins can contribute typed tools, streaming tools, services,
advisory policies, and deterministic provider dialects. Process plugins can only
contribute isolated tools through the versioned wire protocol. Neither receives a
mutable AgentLoop, permission, formal, or TinyKG handle.

See [LIB_API.md](LIB_API.md) for the dependency/build wiring and
`example/main.zig` for a complete consumer fixture.

## AgentCore binary embedding

The npm package `@metask-labs/agentcore` exports the Node API and
`resolve({ platform, arch })`. With no arguments, `resolve()` locates the
host's [native SDK bundle](AGENTCORE_BINARY_ABI.md) without loading native code.

Hosts explicitly connect configuration MCP with `mcp->connect_configured` and
enable the Session's `configured_mcp` policy. Repeated calls retry connections,
optionally forcing one `server`; Runs retain immutable connection snapshots.
Sessions of one Runtime share server state. `EnterWorktree` and `ExitWorktree`
switch only the calling Session's working root, including relative file and
Bash operations. The [ABI behavior table](AGENTCORE_BINARY_ABI.md#defaults-compared-with-the-cli)
also records the retained differences: background approval requests are denied,
and a Teamwork interview cannot yet be cancelled through the ABI.

Zig hosts decode auth logout and token-import JSON with
`decodeAuthLogoutResult` and `decodeAuthImportResult`. Their owned results
expose typed outcomes, notices and enums; missing required fields and unknown
enum values fail decoding. Release each result with `deinit`.

Provider and MCP administration refusals decode with `decodeProviderRefusal`
and `decodeMcpRefusal`. Their `error` fields are `ProviderRefusalKind` and
`McpRefusalKind` enums; unknown reasons fail decoding. Optional diagnostic
fields remain available, and each owned result is released with `deinit`.

The source-free bundle is one coordinate root: `sdk/metask/agentcore.h`
(C11/C++17), the `sdk/zig` and `sdk/rust` bindings, one target-specific static
library, the manifest-pinned ripgrep runtime asset, and a manifest whose file
allow-list and SHA-256 values are mandatory. Consumers call only
`metask_agentcore_get_api`: argument `METASK_AGENTCORE_ABI_V1` preserves the
original table sizes; `METASK_AGENTCORE_ABI_V1_EXTENSIONS` negotiates optional
table tails with fallback to the original profile. Both require ABI revision 40,
the exact 144-byte root, all fifteen mandatory typed tables, reserved zeros, function
slots, and the schema-1 bundle manifest. The ABI is experimental, with no
compatibility shim between revisions: pin a bundle, not only a semantic version.
Agent job list/describe/cancel include the existing bounded `current_tool` and
`current_tool_input` snapshots. New libraries supply strings, including known
empty values; missing fields from older libraries remain unknown. Finished jobs
retain the last action, so Hosts consider status before rendering activity.

Teamwork hosts can cancel an active interview by ID with `teamwork->abort_interview`. The Session’s `jobs->list` reports the pending proposal and the liveness of each started teamwork worker. See [Teamwork](AGENTCORE_BINARY_ABI.md#teamwork).

The extension profile's optional `session_control.initialize` accepts an independent
state descriptor over the existing create/restore configs, imports canonical Goal
identity and usage, and can bind restored committed history to transcript recording.
Its optional `export_state` companion saves raw history and compact positions as
opaque schema-2 bytes; the old exporter retains its bounded model projection.
The original restore config remains 64 bytes and its default still writes no files.
From revision 32 its `run_control_flags` (offset 32) chooses a restored
Session's run controls for `restore` and `initialize` alike (#1240), and a
recording restore whose saved transcript is neither the checkpoint's
conversation nor a complete prefix of it is refused with
`CHECKPOINT_SUPERSEDED` (35) and writes nothing.
What the fifteen tables cover, signing in and out through the `auth` table, provider configuration through the `provider` table, model offers through the `models` table, MCP, Skill and agent management, fresh sessions under a Host-chosen `new_session_id`, saved sessions through the `transcript` table, background jobs and the Session task ledger (`list_tasks`) through the `jobs` table, team mail, the knowledge graph through the `kg` table, Teamwork runs, the run policy, shell commands, background requests and hooks, provider protocol selection, the `on_event`
observation stream and its visible-output tags, stopping and joining background
work while retaining the readable Session (`jobs->stop_all`), independent
diagnostic/extended observation flags and idle event pumping
(`session_control->poll_events`), input submitted to an active
Run (`session->submit_input`, the `input_adopted` event and the `RunResultV1`
input counts), automatic compaction inside a Run (the model window, a
provider's context-window refusal and checkpoint capacity each compact the
Conversation at a safe boundary and the same Run continues; the summary
request is budgeted and the replacement commits only if the checkpoint fits —
the `auto_compact` event and its `cause`), the structured reason a Run stopped
with `STOP_API_ERROR` (the `model_error` event), the request overrides a
route leaves out (the `request_overrides_unsent` event), each request's own re-issue
after a stream that broke off without an answer and before any tool call
started (#461), and the Host-granted stream retry budget beyond it
(`RunOptionsV1.stream_retry_budget`: a Run re-issues such a request further
times, after output and a started tool call too); every mid-stream re-issue
(including when nothing was shown) closes its segment `discarded`, emits
`thinking_discarded` when thinking was shown, and emits `retry_notice` before
waiting a cancellable 1 s then 3 s backoff, the in-place credential update (`session->update_credential`),
edit-and-rerun (`session_control->rewind_to_user_message` and its three refusal statuses), the Session goal (the `goal` table, goal-continuation Runs, the
`goal_updated` event), the host-scheduled team (`enable_teams`, the `team`
config, and the `team` table's `describe` and `poll`), the Workspace Skill
catalog and its source priorities (`SkillSourceV1.priority` and the query's
`default_user_source_priority` / `default_workspace_source_priority`, which
pick one winner among same-scope sources defining one Skill name), the
progress-update reminder for silent tool rounds (`RuntimeConfigV1.progress_updates`, #1046), process plugins, Host streaming tools, journal profiles,
and the Completion boundary are specified once in
[AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md) and not repeated here.

## Tool result contract

All tool origins converge on the same typed result:

```zig
const ToolResultBody = union(enum) {
    @"inline": InlineResult,
    artifact: ArtifactReceipt,
    structured_error: StructuredToolError,
};
```

Unknown or large producers should begin a kernel-owned capture before byte zero.
The capture computes SHA-256, bounded previews, quotas, and CAS publication while
streaming. Conversation receives deterministic inline bytes or an artifact
envelope; `ReadArtifact` restores bounded slices. UI and post-tool observation can
consume the original result without changing model-visible projection.

Results above `per_result_bytes` are sealed during execution and published at the
batch commit boundary. The sealed receipt renders a byte-identical artifact envelope;
publication failure uses `retainInlineAfterFailedPublish`, falling back to inline bytes
when allowed or a bounded `ArtifactPublishFailed` tool error otherwise. Other producers
that still publish during execution are tracked in #65.

Text returned by a tool is UTF-8 encoded at the text boundary and every bounded
text page ends on a code-point boundary. Raw process or document bytes remain
artifacts (or explicit base64 envelopes) and are never written as JSON text.
`TaskOutput` keeps source byte cursors: `output_next_offset` is the cursor for
the next request, `output_size_bytes` is the current source size, and the legacy
`output_total_bytes` field has the cursor value for compatibility. A cursor is
not a JSON or base64 length.

### JSON nesting limit

JSON that comes from outside the process is refused when it nests arrays and
objects more than 100 levels deep, before it is parsed into a value. The limit
stays below the 127 levels serde_json accepts by default, so every value the
kernel admits can be read by the bundled terminal interface.

- Tool-call arguments deeper than that, including the arguments a PreToolUse
  hook rewrites them to, are not run. The model gets a tool error named
  `ArgumentsTooDeep` (code `invalid_args`, recoverable), and the turn goes on.
  When a later provider request replays a stored call whose arguments exceed
  that limit, its outgoing arguments are replaced with a small JSON object
  noting the omission while the saved transcript remains unchanged.
- AgentCore Host requests (`request_json`) deeper than that are refused with
  `STATUS_INVALID_ARGUMENT`. A Host answer to a UI request that deep is read as
  unreadable, like a malformed one.
- `POST /message` answers `400`
  ([Web and daemon messages](#web-and-daemon-messages-post-message-and-get-state)).
- Settings files and `config.json` that deep are treated like files that do not
  parse.

## Prompt-cache contract

For equivalent effective configuration, one provider request must be a byte prefix
of the next request until deliberate compaction. These are never model-visible:

- plugin generation/id/path and activation bookkeeping;
- operation journals, telemetry, TinyKG receipts, timestamps, and random ids;
- staging paths for artifacts or external binaries.

A real tool schema, system instruction, dialect output, conversation append, or
compaction may change the cache key. Tests compare serialized provider requests,
not internal object identity.

Selecting, staging, or explicitly overriding a TinyKG executable does not change
provider-visible bytes. TinyKG receipts and bundle identities remain execution
metadata; only governed memory content deliberately appended at a checkpoint can
change the subsequent request.

An AgentSession prompt profile is frozen into the Session: the same profile
renders the same system prompt on every Run, and replacing it while idle is one
deliberate cache boundary, announced by the next Run's `prompt_manifest`.
Volatile Host facts (the date, page state) belong in per-Run context blocks,
which join the conversation as user-role content after the existing history, so
they extend the cached prefix instead of moving the system prompt. The date is
supplied by default (issue #276): AgentCore leads each Run's context with a
`currentDate` block in the process's time zone, or in a UTC offset the Host
gives per Run (`RunOptionsV1.time_context_code` / `utc_offset_minutes`); a Host
`currentDate` block replaces it, and `TIME_CONTEXT_OFF` drops it. An explicit
Skill invocation Run (`RUN_INPUT_SKILL`) takes context blocks and the date
like any other Run (#534): they lead its invocation record, ahead of the Skill
body. The CLI's
user-context message always states the session's start date and zone, and the
first Run on a later local date gets one "the date has changed" notice in that
turn (`agent_loop.Options.time_announcer`). Source-level Hosts build the same
text with `core.time_context` (`systemZone`, `Zone.fromHostOffset`, `today`).

A Session goal (issue #277) is one objective with an optional token budget.
`core.goal` owns its rules: the transition table (`State.apply`, `update`), and
the `Meter` the agent loop charges per provider response (non-cached input plus
output, automatic compaction included) for every Run that began on an active
goal, however the Run ends. A budget used up mid-Run makes the goal
`budget_limited` and asks the model, once, at the next turn boundary to wrap
up; the Run is not cut off. `AgentSession` owns a goal (`setGoal`,
`updateGoal`, `clearGoal`, `currentGoal`), charges it on every Run, and emits
`CoreEvent.goal_updated`; AgentCore exposes it as the `goal` table and the
`RUN_INPUT_GOAL_CONTINUATION` input kind. A host-scheduled team (issue #277)
is the same core `swarm` seam: with `RuntimeConfigV1.enable_teams` the lead and
member Sessions carry a `SessionHostConfigV1.team`, delegation records a spawn
request the Host fulfils, and the `team` table's `describe` and `poll` read the
roster and take a teammate's reply. The CLI's `/goal` uses the same rules;
`/goal run [n]` continues toward the goal for up to n turns and `/goal stop`
ends that (`/loop on [n]` and `/loop off` still do the same). Stopping also
cancels the wakeup the model scheduled with `ScheduleWakeup`, so no turn
starts when it would have come due; other scheduled jobs stay. Interactive
hosts use the session goal across runs.

## Errors and ownership

Public boundaries use tagged states or explicit error sets. Callback buffers are
borrowed only for the documented call duration. Returned buffers always have a
documented paired release API: AgentCore-owned byte buffers are released with
`api->buffer_release`, while callback-owned buffers are released by the host's
registered release function. Hosts must not retain sink pointers, call mutating
session APIs reentrantly, or destroy a runtime with active sessions. The normative
ownership rules live beside each public header/type and its consumer fixture.

## Teamwork Manager MCP (#522)

The normative Manager protocol is [TEAMWORK_MCP.md](TEAMWORK_MCP.md).
`teamwork/mcp_server.zig` exposes `Server.init(gpa, run: *runtime.Run) Server`,
`handle(self, gpa, line) error{OutOfMemory}!?[]u8`, `serve(self) !void` on
stdin/stdout, and `serveFds(self, input: platform.fs.Fd, output: platform.fs.Fd)
!void`. The host starts an already-user-approved run and retains ownership.
`handle` responses are owned by its allocator; the caller frees them. Serving
uses bounded NDJSON with protocol-only stdout and cancels live runs on EOF.

The tools are `teamwork_status`, synchronous `teamwork_dispatch` (only
implementer/reviewer and optional instructions), `teamwork_run_candidates`
(parallel candidates and the judge, #525), `teamwork_request_completion`
and `teamwork_cancel`. No tool starts or approves a run, replaces the approved
request, changes configuration/budget/check command, or chooses a workspace.
The runtime alone verifies review approval, independently audits and merges;
an unavailable audit cannot complete. Results contain real runtime snapshots
in text and structured content. See the normative document for lifecycle,
error codes, ownership, limits and cancellation semantics, and the
[Claude Code consumer fixture](../examples/teamwork/claude-code-mcp.json) for
host CLI integration.
