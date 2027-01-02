# metacodes for Node.js

Embed the [metacodes](https://github.com/metask-ai/metacodes) agent runtime in a
Node.js program. A small Node-API addon (`src/addon.c`) loads the AgentCore
shared library and runs each agent Run on its own thread, so the event loop
never blocks. No npm dependencies; Node 18 or newer on macOS, Linux or Windows.

```js
const metacodes = require('metacodes');

const runtime = new metacodes.Runtime({ tools: ['Read'] });
const session = runtime.session('claude-sonnet-4-5', { provider: 'anthropic', workspace: '.' });
const result = await session.run('Summarize this repository in three lines.');
console.log(result.text, result.stopReason, result.usage);
runtime.close();
```

A Run that stops on the model resolves normally with `stopReason === 'api_error'`,
and `result.modelError` says why: `category`, `code` and `type` (the provider's,
verbatim), `message` (safe to display), `http_status`, `request_id`, `retry`
(`'retryable'`, `'not_retryable'` or `'unknown'`), `retry_after_ms` and
`attempts`. It is `null` on any other stop. The SDK attaches no meaning to
`code`; whether it means "add funds" is yours to decide.

`result.runId` is the id tool handlers see as `context.runId`.
`result.durableUsageBytes` is the size of the session's durable state after the
Run (`0n` when an abort ended the Run before it started), and
`result.compactionRecommended` says that it reached the soft limit.
When `stopReason` is `'checkpoint_budget_exhausted'` or
`'checkpoint_resource_limit'`, `result.checkpointOutcome` (`'budget_exhausted'`
or `'resource_limit'`, otherwise `'none'`) and `result.requiredCheckpointBytes`
say what did not fit.

Run ids and these two sizes are `bigint`, as they are `uint64_t` in the C ABI.
`JSON.stringify` throws on a `bigint`, so give it a replacer to store a result:

```js
JSON.stringify(result, (key, value) => (typeof value === 'bigint' ? String(value) : value));
```

`run()`, `stream()`, `runSkill()`, `continueGoal()` and `continueHistory()`
accept a host-chosen `runId`. Use
increasing, nonzero ids. Omit it for automatic numbering, which continues
after a host-chosen id and across checkpoint restore. During a Run,
`session.submit('one more detail', 42n)` supplies an optional `inputId`,
nonzero and unique within that Run. The return value is still the acceptance
sequence, starting at 1.

```js
await session.run('What is due today?', {
  runId: 101n, timeContext: 'utc_offset', utcOffsetMinutes: 330,
});
```

`timeContext` defaults to `'system'`. Use `'utc_offset'` with minutes east of
UTC from −840 to 840, or `'off'` to omit the runtime's `currentDate` block.
The offset must be zero or omitted in the other modes. A host `currentDate`
block overrides `'system'` and conflicts with `'utc_offset'`.

For ids, time options, `runJournalMode`, `limits` and `durableBudget`, the SDK
reports a wrong type as `TypeError` and an integer that cannot fit its ABI
field as `RangeError`. An unknown mode string raises `Error`. Values that fit
the field still go to the library. For example, `runId: 0n` rejects the Run
with `AgentCoreError` and code `INVALID_ARGUMENT`.

Events and `result.modelError` are JSON from the library, so the Run id in them
is a number: `BigInt(result.modelError.run_id) === result.runId`.

The API key comes from `apiKey`, else the provider's usual variable
(`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GEMINI_API_KEY`), else
`METACODES_API_KEY`. `baseUrl` is the full endpoint; empty means the
provider's official one, except that `anthropic` goes to Metask
(`https://www.metask-ai.com/v1/messages`), so the key is sent there. A
`baseUrl` ending in another protocol's endpoint
path than the one `provider` and `openaiProtocol` select, such as
`openaiProtocol: 'responses'` with `.../v1/chat/completions`, throws an
`Error` with `code` `INVALID_ARGUMENT` whose message names both protocols.

Preview features default to disabled. `new metacodes.Runtime({ preview: true })`
opts in and includes the `ExecuteCode` JavaScript orchestration tool; Session
tool selection and ordinary permission checks still apply. Selecting
`ExecuteCode` with preview disabled is rejected. `preview: true` sets every `PREVIEW_*` bit. This requires AgentCore ABI revision 33.

`modelCapabilities` states what you know about your models, one entry per
model name (matched ignoring case): `imageInput` (`true` or `false`), and
`maxInputTokens` and `maxTokens`, the window and output limit (unsigned
32-bit integers; 0 or absent states none). An entry must state at least one of
them. The limits outrank `models.toml` and the provider's listing, hold across
`setModel`, and `describe()` reports them as `context.window_tokens`,
`max_input_tokens` and `max_tokens`:

```js
const session = runtime.session('my-model', {
  modelCapabilities: [
    { model: 'my-model', maxInputTokens: 400000, maxTokens: 32000 },
    { model: 'my-vision-model', imageInput: true },
  ],
});
```

`webSearch` gives the built-in `WebSearch` tool a search backend of its own,
`{ baseUrl, model, apiKey, authScheme }`: `baseUrl` is the full Anthropic
Messages endpoint (https, or http on loopback). With it an OpenAI Chat
Completions, Responses, Gemini or Bedrock Session offers `WebSearch` too, and
every search goes to the backend; without it only an Anthropic Session offers
`WebSearch`. On the Session's own origin `model` and `apiKey` may be left out,
and the search follows the Session's model and credential; on another origin
both are required. `authScheme` takes the values `set_route`'s `auth_scheme`
takes; without it an own key is sent as `authorization: Bearer`. The Session
passes it to AgentCore with `set_route` right after creation, so it needs
`apiKey`. `describe().web_search` reports it without the key. Sub-agents
(`Task`, `Agent`, `TaskBatch`) search at the same backend; without `model`
they search with their own model.

```js
const session = runtime.session('gpt-5', {
  provider: 'openai',
  apiKey: process.env.OPENAI_API_KEY,
  webSearch: { baseUrl: 'https://search.example.com/v1/messages', model: 'search-model', apiKey: process.env.SEARCH_API_KEY },
});
```

## Images and context

`run()` and `stream()` take a string, or 1 to 64 ordered parts that become one
user message, the same parts `appendInput()` takes. `data` is standard base64;
an image needs a model that accepts it (see `modelCapabilities`):

```js
await session.run([
  { kind: 'text', text: 'What is wrong in this screenshot?' },
  { kind: 'image', mediaType: 'image/png', data: fs.readFileSync('screen.png').toString('base64') },
]);
```

`contextBlocks` gives one Run facts about the host's own state, up to 32 blocks
of 64 KiB and 256 KiB together. They lead the Run's user message, so they stay
in the conversation, and `continueHistory()` takes none:

```js
await session.run('Shorten this paragraph.', {
  contextBlocks: [{ label: 'current page', text: 'Page 3 of 12, paragraph 2 selected' }],
});
```

## Skills

Resolve a workspace catalog before creating a session. The scan runs on a
worker thread. The result pairs an opaque handle with the library's JSON
descriptor. For example, to let the user invoke a local `review` Skill:

```js
const workspace = process.cwd();
const query = { workspaceRoot: workspace, workspaceHome: require('node:os').homedir() };
const { catalog, descriptor } = await runtime.resolveWorkspaceSkillCatalog(query);
const review = descriptor.skills.find((skill) => skill.invocation_name === 'review');
let session;
try {
  if (!review) throw new Error('review is missing from the catalog');
  session = runtime.session('my-model', {
    workspace, workspaceHome: query.workspaceHome, skillCatalog: catalog,
    skillPolicy: { grantedSkillIds: [review.skill_id], grantedSkillStates: ['user_invocable_only'] },
  });
} finally {
  runtime.releaseSkillCatalog(catalog);
}
await session.runSkill({
  skillId: review.skill_id, catalogRevision: descriptor.catalog_revision,
  argumentsJson: JSON.stringify({ values: ['src/main.zig'] }),
});
```

AgentCore reads `.agents/skills` under the workspace and home. The query
also accepts `workspaceEpoch` (a string identifying the host's workspace
generation) and `additionalSources`. Each source takes `scope` (`user` or
`workspace`), `root`, `sourceInstanceId` and optional `priority` and
`skillNamespace`. The two default sources take `defaultUserSourcePriority`
and `defaultWorkspaceSourcePriority`. Priorities are signed 32-bit integers.
Check `descriptor.issues` when `descriptor.health` is `degraded`.

Pass `skillCatalog` and `skillPolicy` together to `session()` or
`restoreSession()`. Grants name concrete Skill ids. An empty list denies
all Skills. Omit `grantedSkillStates` for `on` or supply one state per id:
`on`, `name_only`, `user_invocable_only` or `off`. Between Runs,
`session.bindSkillPolicy({ grantedSkillIds: [review.skill_id] })` replaces
the policy on the existing snapshot. A Skill edited on disk gets a new id
and catalog revision. Resolve again and pass the new grants and handle to
`session.bindSkillPolicy(newPolicy, newCatalog)` before using the new revision.
The old binding rejects it with `STALE_CATALOG`. A denied Skill raises
`SKILL_POLICY_VIOLATION` before any model request.

Creation, restore and rebind retain their own reference on success.
Release each host handle once. Garbage collection or `runtime.close()`
releases outstanding handles. Wait for scans to settle before closing the
runtime. A pending scan makes `close()` fail with `BUSY`.
The Skill and Goal tables are required by this ABI revision. If the
matching library lacks an operation in either table, loading it throws
an `Error` with code `UNSUPPORTED`.

`setSkillOverrides()` synchronously writes `.claude/settings.local.json`
and returns the effective states. The request and result use the ABI's
JSON spelling, including `name-only` and `user-invocable-only`. To apply
new grants to a live session, call `bindSkillPolicy()` separately.

```js
const { settings_path, states } = runtime.setSkillOverrides({
  workspace_root: process.cwd(), changes: [{ name: 'review', state: 'name-only' }], names: ['deploy'],
});
```

## Goals

Set a goal while idle, then ask AgentCore to write the input for one Run.
Both `continueGoal()` and `runSkill()` accept the usual Run options, including
`contextBlocks`, and return a Promise for the Run result.

```js
session.setGoal({ objective: 'Finish the importer', tokenBudget: 200000n });
await session.continueGoal({ onEvent: (event) => {
  if (event.goal_updated) console.log(event.goal_updated.tokens_used);
} });
const { goal } = session.getGoal();
session.updateGoal({ action: 'pause' });
session.updateGoal({ objective: 'Test the importer', tokenBudget: 300000n, action: 'activate' });
session.clearGoal();
```

`getGoal()`, `setGoal()`, `updateGoal()` and `clearGoal()` are synchronous and
require an idle session. Setting a goal replaces it and resets usage.
Updates apply the supplied objective, budget and action together. Actions are
`pause`, `activate`, `complete` and `block`. A budget of `0n` clears the limit.
AgentCore accounts for usage and saves the goal in checkpoints. An absent
or inactive goal makes `continueGoal()` reject with `GOAL_CONFLICT`.

Budgets go to AgentCore as unsigned 64-bit `bigint` values. `getGoal()`
returns the JSON document `{ goal: null }` or `{ goal: { ... } }`.
Its numbers, including `token_budget` and `tokens_used`, are JavaScript
`number` values and can lose precision above 2^53.

## The system prompt

`promptProfile` edits the named sections the system prompt is made of, in
order: `add` puts a section of yours (`host:<name>`) at `order`, `replace` gives
a section new text, and `remove` drops one:

```js
const session = runtime.session('claude-sonnet-4-5', {
  promptProfile: [
    { op: 'replace', id: 'metacodes:identity', text: 'You are the assistant of the Paper editor.' },
    { op: 'add', id: 'host:rules', order: 1500, text: 'The documents are in {{workspace_root}}.', interpolate: true },
    { op: 'remove', id: 'metacodes:tone' },
  ],
});
session.setPromptProfile([{ op: 'add', id: 'host:rules', order: 1500, text: 'Answer in French.' }]);
```

`setPromptProfile()` replaces the whole profile for the next runs, `null` clears
it, and it throws `BUSY` during a run. Each change starts a new prompt cache.
The safety policy and the system rules cannot be changed; a profile the library
refuses throws with `code` `INVALID_ARGUMENT` or `RESOURCE_LIMIT` and changes
nothing. The sections, the variables of `interpolate` and the limits are in
[doc/AGENTCORE_BINARY_ABI.md](../../doc/AGENTCORE_BINARY_ABI.md#system-prompt-profiles-and-context-blocks).

## Built-in tools

Choose the runtime's catalog with `new metacodes.Runtime({ tools: ['CodeMap', 'FindSymbol'] })`.
`metacodes.BUILTIN_TOOLS` lists the accepted names, including `ReadArtifact`,
`ApplyPatch`, `NotebookEdit`, `Monitor`, `PushNotification`, `TaskOutput`,
`KgRemember`, `KgRecall`, `KgContext`, `FormalAuditTask`, `CronCreate`,
`CronDelete`, `CronList` and `ScheduleWakeup`. A session can select a subset
with its own `tools`. When the shell is disabled, the default selection omits
`Monitor` along with `Bash`, `BashOutput` and `KillShell`. The cron tools
schedule prompts. Node has no binding for `jobs->take_due` yet.

## Host MCP servers

Pass `mcpServers` to register servers without opening connections. The host
supplies all five connector functions, synchronous or async. AgentCore
negotiates the protocol and builds the catalog. The host implements the
transport. In this example `dial` opens a fresh stdio connection and
`streamResponse` yields the raw JSON-RPC reply in byte chunks.

```js
const connector = {
  async open({ purpose, requestedEra, timeoutMs }) {
    const connection = await dial({ purpose, requestedEra, timeoutMs });
    return { status: 'ok', connection };
  },
  async request({ connection, requestJson, timeoutMs, signal }) {
    const body = await connection.exchange(requestJson, { timeoutMs, signal });
    return { status: 'response', httpStatus: 0, body };
  },
  async requestToolStream({ connection, requestJson, timeoutMs, signal, sink }) {
    for await (const chunk of connection.streamResponse(requestJson, { timeoutMs, signal })) {
      const status = sink.write(chunk);
      if (status !== 'ok') return status === 'aborted' ? 'cancelled' : 'fatal';
    }
    return 'response';
  },
  async notify({ connection, notificationJson, timeoutMs, signal }) {
    await connection.send(notificationJson, { timeoutMs, signal });
    return 'ok';
  },
  close(connection) { return connection.close(); },
};

const server = {
  namespace: 'weather', transport: 'stdio', negotiationPolicy: 'auto',
  clientName: 'example', clientVersion: '1', timeoutMs: 5000, connector,
  serverBindingIdentity: new Uint8Array(32).fill(1),
  configurationFingerprint: new Uint8Array(32).fill(2),
};
const runtime = new metacodes.Runtime({
  mcpServers: [server],
  mcpCatalogLimits: { maxServers: 8n, maxNamespaceBytes: 24n, maxIssues: 64n },
});
try {
  const generation = await runtime.refreshMcp();
  const { tools, issues } = runtime.describeMcp();
  const tool = tools.find((entry) => entry.canonical_name === 'forecast');
  if (!tool) throw new Error(JSON.stringify(issues));
  const selector = {
    serverBindingIdentity: Uint8Array.from(Buffer.from(tool.server_binding_identity, 'hex')),
    toolName: tool.canonical_name,
  };
  const session = runtime.session('my-model', { mcpSelection: { selectors: [selector] } });
  await session.run('Check the forecast for Paris');
  session.updateMcpSelection({ selectors: [] });
  const report = await runtime.applyMcpConfiguration({ desiredRevision: 1n, servers: [] });
  console.log(generation, report.disposition, report.activeRevision, report.catalogGeneration);
} finally {
  runtime.close();
}
```

Use a stable 32-byte `Uint8Array` for each identity. Give each server its own
`serverBindingIdentity`. The nonzero `configurationFingerprint` identifies the
endpoint, transport target and authenticated principal. Change it when any
of these change. Keep it when rotating credentials for the same principal.
Keep secrets out of both values. The optional runtime `mcpCatalogLimits` and
per-server `protocolLimits` take complete sets of `bigint` fields (see
[`index.d.ts`](index.d.ts)). Omit either object for AgentCore defaults.

- `refreshMcp()` reconnects and returns the catalog generation as a `bigint`.
  A failed server adds an entry to `issues`. Healthy servers remain available.
  `describeMcp()` preserves the catalog
  JSON, including snake_case keys, hex identities and `number` values.
- `applyMcpConfiguration({ desiredRevision, servers })` replaces the whole
  set, including removal with `servers: []`. Supply a nonzero `bigint`
  revision. The report has `desiredRevision`, `activeRevision` and
  `catalogGeneration` as `bigint`. Its `disposition` is `applied` on
  publication, `superseded` for an outdated revision or `rejected` if a
  replacement cannot connect. The latter two leave the active catalog
  intact. A rejected revision can be retried. AgentCore can reuse a fresh
  listing for an unchanged server when applying a configuration.
- Both methods run on worker threads. Await their promises before
  `runtime.close()` or it throws `BUSY`. Selecting tools before a catalog is
  published fails with `MCP_NOT_REFRESHED`.
- Pass `mcpSelection` to `session()` or `restoreSession()`. With no
  selection a new session offers no host MCP tools. Each selector names
  a server binding and a canonical tool. The model alias appears in
  `session.describe().mcp.tools`. An admitted Run keeps its tools and
  connections. `updateMcpSelection({ selectors })` replaces the selection
  synchronously between Runs and fails with `BUSY` during a Run.
- This path is independent of `connectConfigured()` and the
  `configured_mcp` Run policy for configuration-file servers.

### Connector lifetime and results

`negotiationPolicy` accepts `auto`, `modern_only`, `legacy_only` and
`legacy_2025_06_only`. Bind each successful open to the requested purpose
(`disposable_probe` or `actual`) and exact era (`2026-07-28`, `2025-11-25`
or `2025-06-18`). Keep mutable state separate across connections. For
`streamable_http`, the host manages credentials and cookies, sends
`MCP-Protocol-Version` after initialization and retains and resends the
server's `MCP-Session-Id` on that connection.

`requestJson` and `notificationJson` are JSON-RPC strings. For bounded
control responses return the complete `Uint8Array` body and `httpStatus`
(0 for stdio, the final 200–599 status for HTTP, including errors).
For `tools/call`, start with byte zero of the complete JSON-RPC envelope.
Write each `Uint8Array` chunk synchronously as it arrives. The borrowed
sink exposes `maxBytes` (129 MiB, a `bigint`) and returns `ok`, `aborted`,
`too_large`, `failed` or `closed` from `write`. Stop at the first failure.
Return `response` only after the last byte. AgentCore validates the frame
and publishes only its successful `result`. The model can recover large
results with `ReadArtifact`. Partial failures discard the capture.

| Callback | Success | Explicit failure | Deadline | Run cancelled | Throw, rejection or malformed return |
| --- | --- | --- | --- | --- | --- |
| `open` | `{ status: 'ok', connection }` | `{ status }` | `timeout` | no cancellation query | `fatal` |
| `request` | `{ status: 'response', httpStatus, body }` | `{ status }` | `timeout` | `cancelled` | `fatal` |
| `requestToolStream` | `'response'` | status string | `timeout` | `cancelled` | `fatal` |
| `notify` | `'ok'` | `'failed'` | `failed` | `failed` | `failed` |

Open failures are `timeout`, `network_error`, `auth_error`, `server_error`,
`child_exit` and `fatal`. Exchanges also accept `cancelled` and
`indeterminate`. Use an explicit status for a transport failure. A fatal
exchange retires the connection. The addon enforces each `timeoutMs` on
the native thread and polls the borrowed cancellation query there. The
`AbortSignal` on requests and notifications fires on expiry or cancellation.
Let JavaScript yield to the event loop so it can receive that signal.
Late completions are ignored and late writes return `closed`.

Each successful open gets one `close(connection)`, including a connection
that arrives after its deadline. Release may follow replacement when the
last session drops its old view. The addon queues close without waiting
for its promise and ignores close errors. The host owns transport cleanup.

## Tools written in JavaScript

```js
const lookupOrder = metacodes.tool({
  name: 'lookup_order',
  description: 'Look up an order by id.',
  inputSchema: { type: 'object', properties: { id: { type: 'string' } }, required: ['id'] },
  handler: async ({ id }) => ({ id, status: 'shipped' }),   // string or anything JSON-serialisable
});
const runtime = new metacodes.Runtime({ tools: ['Read'], hostTools: [lookupOrder] });
```

A handler gets a second argument, the call's context `{ sessionId, runId, jobId, signal }`:
`runId` is a `bigint`, `jobId` is the background sub-agent job that made the call, and `null` on the
Run's own path. `signal` is an `AbortSignal` to hand to `fetch` and the like; it
aborts when the call stops waiting for an answer. A background sub-agent's call needs the Session's
`backgroundHostTools: true` (the default).

Handlers may be async. A thrown error or rejected promise is returned to the
model as an ordinary tool error, `Name: message`, and the run goes on. Throw
`new metacodes.ToolError(text)` with a non-empty `text` to give the model that
text alone, for example a JSON receipt. So is a result
`JSON.stringify` cannot encode, such as a BigInt, a cycle or a function. An
`onUiRequest` answer that cannot be encoded is not answered: the run's promise
rejects with that error.

## Streaming Host tools

Register a tool in `hostStreamTools` to write its result in chunks. The
handler receives the same call context as a regular Host tool, plus a
write-only `sink`. Here `reportChunks` yields UTF-8 bytes.

```js
const runtime = new metacodes.Runtime({
  hostStreamTools: [{
    name: 'Report',
    description: 'Produce the workspace report.',
    async handler(args, { sink, signal }) {
      for await (const chunk of reportChunks(signal)) {
        const status = sink.write(chunk);
        if (status !== 'ok') return { status: 'failed', detail: status };
      }
      return { status: 'ok', media: 'text_utf8' };
    },
  }],
});
```

Each `write(Uint8Array)` waits for the native callback thread to write that
chunk and returns its actual status, one of `ok`, `aborted`, `too_large`,
`failed` or `closed`. Stop on the first non-`ok` result. The limit is
`sink.maxBytes` (134217728n). Use bounded chunks and yield to the event
loop so it can process cancellation. Finish all writes before returning.
Late writes return `closed`. A background sub-agent's signal follows the
job, independently of the parent Run.

Success requires `media` to be `text_utf8`, `json` or `binary`, with no
`detail`. Every success commits an artifact, even for a few bytes. The
`tool_result` event carries its receipt. Large results reach the model
as a preview with an `artifact_id` for `ReadArtifact`, which AgentCore
adds automatically. The kernel can put the full content back into the
model request when it fits the result budget.

Return `{ status: 'failed', detail }` or `{ status: 'rejected', detail }`
with optional text, or throw as in an ordinary Host tool. Use
`{ status: 'fatal' }` for a fatal callback failure. Failure, rejection,
cancellation or a failed write discards the whole capture.

## Process plugins

```js
const runtime = new metacodes.Runtime({
  processPlugins: [{ root: '/opt/plugins/review', layer: 'project' }],
});
const session = runtime.session(model, { tools: ['acme_dreview__Echo'] });
```

Use the absolute package directory containing `.metacodes-plugin/plugin.json`
and `.metacodes-plugin/process.json`. The layer is `builtin`, `personal`,
`project`, `session` or `managed`. On macOS and Linux, `new Runtime()`
starts each plugin for its handshake and blocks until it finishes. A bad
package or handshake throws an `AgentCoreError` with the kernel diagnostic.
On Windows any nonempty list fails at construction.

Select each process tool explicitly in the Session's `tools`. In the plugin
id replace `.` with `_d` and `-` with `_h`, then append `__` and the local
tool name. The example selects `Echo` from `acme.review`. See the
[process protocol](../../doc/PLUGIN_PROCESS_PROTOCOL.md) for package,
hash and framing requirements.

## Host-scheduled teams

Set `enableTeams: true` on the Runtime and list the desired tools on each
Session. This boolean defaults to `false`. The four team tools (`TeamCreate`,
`TeamDelete`, `SpawnTeammate` and `SendMessage`) cannot appear in the Runtime's
`tools`. The host starts each requested member and drives its Runs.

```js
const { randomBytes } = require('node:crypto');
const runtime = new metacodes.Runtime({ enableTeams: true });
const common = { workspace, workspaceHome, apiKey };
const lead = runtime.session(model, {
  ...common, team: { role: 'lead' }, tools: ['TeamCreate', 'SpawnTeammate', 'SendMessage'],
});
await lead.run('Create team crew and spawn solver to check the parser.');
const { team } = lead.describeTeam();
if (team) {
  const { spawn } = lead.takeSpawn();
  if (spawn) {
    const membership = {
      role: 'member', teamName: team.name, memberName: spawn.name,
      leadSessionId: lead.describe().session_id, memberLease: randomBytes(12).toString('hex'),
    };
    const member = runtime.session(spawn.model ?? model, {
      ...common, team: membership, tools: ['SendMessage'],
    });
    lead.deliverMessage({ to: spawn.name, text: 'Send your findings to team-lead.' });
    const { input } = member.pollTeam();
    await member.run([spawn.prompt, input].filter(Boolean).join('\n'));
    const { messages } = lead.readInbox();
    const reply = lead.pollTeam();
    if (reply.input !== null) await lead.run(reply.input);
  }
}
```

Use the same workspace home for all members. The lead may supply a
`teamName` or let `TeamCreate` name it. Generate a fresh 24-character
lowercase hex lease for each spawn.

Checkpoints omit team membership. To rejoin an existing team as a member,
pass the original `team` (including `memberLease`), `workspaceHome` and
selected `tools` to `runtime.restoreSession()`.

A restored lead starts without an active team, even if you supply
`teamName`. Its `describeTeam()` returns `{ team: null }` and `readInbox()`
fails with `no_team`. The lead must call `TeamCreate` again to create a team.
Reusing the same name overwrites the team file and clears the member list.

All five methods are synchronous and throw `BUSY` during a Run.
`describeTeam()` returns `{ team: null }` without an active team.
`takeSpawn()` removes the oldest pending request or returns `{ spawn: null }`.
`deliverMessage({ to, text, summary })` accepts a member, `team-lead` or
`*` and returns `{ to, delivered }`. The summary is optional.
`readInbox()` leaves messages unread. `pollTeam()` consumes the next input,
returning `{ input: null }` when empty. JSON keys such as `pending_spawns`
and `lease_id` retain their ABI spelling.

## Events and streaming

Set `progressUpdates: true` on the Runtime when displaying commentary. After
at least three silent tool rounds and ten seconds, AgentCore can add a
`[progress update]` reminder to the next model request, up to twice per Run.
It consumes tokens. This boolean defaults to `false`.

```js
const stream = session.stream('Fix the failing test');
for await (const event of stream) {
  const [[tag, payload]] = Object.entries(event);   // "text_chunk", "tool_start", "usage", ...
  if (tag === 'text_chunk') process.stdout.write(payload);
}
const result = await stream.result;
```

With teamwork preview and `extendedEvents: true`, the Session's `onEvent`
listener can redraw from `event.teamwork_snapshot ?? event.teamwork_event?.snapshot`.
Call `session.pollEvents()` while idle to deliver worker changes in order.

`session.run(prompt, { onEvent })` delivers the same events to a callback;
every event of a Run arrives before its promise settles. `result.text` is the
final answer rebuilt from the `output_segment_*` events. The event vocabulary
is listed in [doc/AGENTCORE_BINARY_ABI.md](../../doc/AGENTCORE_BINARY_ABI.md).
`session.abort()` stops the active run; a stream's `abort()` stops only the run
that stream started and does nothing once that run has ended or when the
session refused to start it. Both return the library's status for that run
(`session.abort()` between runs asks about the latest one): `'OK'` when the run
is stopping, `'TOO_LATE'` when it has ended and no run came after it,
`'STALE_RUN'` when a later run came or the library never saw it, and
`'INVALID_STATE'` when the session is closed or an error has made it unusable;
`'BUSY'` and `'SESSION_HANDOFF_IN_PROGRESS'` name what else the session is doing
between runs. Both take a reason, `metacodes.ABORT_USER_REQUEST` (the
default) or `metacodes.ABORT_TIMEOUT`; another number throws a `RangeError`, and
anything else, such as the event of a listener, counts as no reason. The first
reason given for a run stays. A run starts natively at the next turn of the
event loop, so an abort in the same synchronous code as `run()` or `stream()`
ends it `aborted` before it starts: it has no events (no `run_state`), `turns`
is 0 and `transcriptOutcome` is `none`. An abort that arrives later but before
the run's first request still ends it `aborted` without a request, after its
`run_state` `starting` event. An abort does not wait for the run's tool handlers
or for `onUiRequest`: a tool call without an answer fails with a text that says
its outcome is unknown, a prompt is cancelled, and a handler that has not been
called yet is not called. The handler itself keeps running until it acts on its
`signal` (`context.signal` in a tool, `request.signal` in `onUiRequest`), and
what it returns or throws after the abort is ignored. A background sub-agent's
tool calls are not part of the run and keep waiting; their signals abort with
`stopBackgroundWork()` and `close()`. `session.submit(text)` adds
user input to the active run. `session.updateCredential(apiKey)` replaces the provider key in place,
also during a run and from inside a tool or handler: every request sent
afterwards (the run's next turn, a retry) carries it, and a request already
sent keeps the old one. `session.rewindToUserMessage(position)` edits and
reruns: while idle it drops the user message at `position` (counted from 1 over
the whole history, as `describe().conversation.message_count` counts) and
everything after it, and the next `run()` takes its place; a refused position
throws with code `NOT_USER_MESSAGE`, `MESSAGE_POSITION_OUT_OF_RANGE` or
`MESSAGE_POSITION_COMPACTED` and changes nothing. Separate sessions run concurrently; one session runs one prompt at a
time. `session.close()` throws while a run is active, and the session stays
open; await the run, or `abort()` it, first. Host tool calls still waiting for a
handler, such as a background sub-agent's, are answered `session closing` before
the Session is destroyed, so `close()` returns even if a handler never does; a
handler's late answer is ignored. A call still open when the process exits gets
`runtime closed`. A handler that calls `session.close()` or
`stopBackgroundWork()` synchronously, before it returns, gets a `BUSY` error
instead; its own call still answers with its result. A call made after an
`await` in the handler is an ordinary close while a call is pending.

A gateway stream sometimes breaks off mid-answer, and a reasoning model has
usually shown thinking by then. Every request is sent again once by itself when
its stream broke off without an answer (a stall, a dropped connection, a stream
that ended before its stop reason) and no tool call had started.
`run(prompt, { streamRetryBudget: n })` (and `stream(...)`, 0 to 8, default 0)
lets the run send a request again up to `n` more times, after a started tool
call too; a server's error is never re-sent. Before each retry the run closes the attempt's
`output_segment_end` with disposition `'discarded'` (its text is not part of
`result.text`), emits a `thinking_discarded` event `{ index, turn, group, bytes }`
when thinking was shown while that segment was open, and emits `retry_notice`
before waiting a cancellable 1000 ms then 3000 ms backoff.

`session.setRunPolicy({ request_overrides: {...} })` sets `temperature`,
`top_p`, `prompt_cache_key`, `parallel_tool_calls` and `response_format`. Those
the Session's route leaves out (Anthropic Messages takes none of them) are named
once, before the next run's first request, in a `request_overrides_unsent`
event `{ fields, protocol, message }`; it comes again only when that set
changes. Event tags this package does not know reach `onEvent` unchanged.

## Permissions

Sessions start in `permissionMode: 'default'` with the shell disabled. A tool
call that needs approval reaches `onUiRequest`, which may be async; return an
answer, `UI_CANCELLED` when the person closed the prompt without answering,
`UI_UNRENDERABLE` when the frontend cannot show this kind of request, or `null`
when nobody can be asked. The model is told which of them it was, and without an
answer the call is not allowed:

```js
const session = runtime.session('…', {
  onUiRequest: async (request) =>
    request.kind === 'permission' && request.data.tool.name === 'Write' ? request.allowOnce() : null,
  allow: ['Read'],
  deny: ['Bash(rm *)'],
});
```

`session.updatePermissionRules({ deny: ['Write'] })` replaces all three lists
between Runs and clears session grants. Omitted lists are empty. Pass `{}`
to clear all rules. A malformed rule leaves the policy intact. An active
Run or background sub-agent makes the call throw `AgentCoreError` with
`code === 'BUSY'`. See [Permission rules](../../doc/AGENTCORE_BINARY_ABI.md#permission-rules).

## Manual compaction

```js
const summary = await session.compact(7n);
console.log(summary.outcome, summary.beforeContextTokens, summary.afterContextTokens);
if (summary.diagnostic) console.warn(summary.diagnostic);
await session.run('Continue where we left off.');
```

Use `session.compact()` for automatic numbering or give it an increasing
nonzero `bigint` operation id, separate from Run ids. You can call
`session.abortCompact()` or `session.abortCompact(7n)` as soon as `compact()`
returns its Promise. Cancellation returns synchronously. If the library
has yet to accept the operation id, the SDK retries once per event loop
turn until the library accepts cancellation or the operation ends.
Keep the event loop free to run these retries. If the summary is already
committed when cancellation reaches the library, it is too late.
Await the pending Promise before closing or starting a Run.
The operation runs on its own thread. The result includes `windowTokens`,
`manualCompactThreshold`, `inputTokens`, `outputTokens`, `cacheReadInputTokens`
and `cacheCreationInputTokens` as `bigint`, plus `transcriptOutcome` and
`transcriptError`.

Above half the model's input window, a successful compact returns
`'compacted'` and the next request carries the summary. Below the threshold,
`'no_change'` costs no request. Cancellation and summary failures both give
`'aborted'` and leave the conversation intact. Cancellation has an empty
`diagnostic`, while a failed summary carries the reason. ABI errors such as
`STALE_COMPACT` reject the Promise with `AgentCoreError`.

## Checkpoints

A checkpoint is a session as bytes: the conversation, the model, the goal and
the answers given for the session. Keep it wherever your program keeps its data
and restore it later, also in another process:

```js
const limits = { hardBytes: 64n * 1024n * 1024n, chunkBytes: 65536 };
const { data, checkpointGeneration, digest } = session.exportState({ limits });
session.close();

const restored = runtime.restoreSession({ checkpoint: data, limits, workspace: '.', onUiRequest });
await restored.run('Where were we?');
```

`exportState()` keeps every message; `exportCheckpoint()` keeps what the model
still sees, so messages a compaction folded are left with their summary only.
`digest` is the SHA-256 the library computed, in hex, and
`checkpointGeneration`, a `bigint`, counts the session's exports. Both throw `BUSY` during a run. The bytes are opaque, and only
the library reads them. They hold the conversation as it is, a secret someone
typed included, but not the session's API key.

`restoreSession()` takes the options of `runtime.session()` except those the
checkpoint answers itself, such as the model, the session id and the goal, and
those about saving (`persistTranscript`, `autoTitle` and `syncGate`): a restored
session does not save its conversation. It keeps its session id, so close the
original first, or the same runtime answers `LOGICAL_SESSION_CONFLICT`. Tools and
permissions are those of the new call.
`restored.restoreReport.skill` reports how many Skills remained enabled
and how many grants the runtime invalidated.
`restored.restoreReport` tells what became of the old session's grants: `health`
is `'degraded'` when some no longer apply. Data that is not a whole checkpoint
throws with a `CHECKPOINT_*` code.

`exportCheckpoint({ limits })`, `exportState({ limits })` and `restoreSession()`
accept the same optional limits. Override any of `hardBytes`, `maxSectionBytes`,
`maxStringBytes`, `maxMessages` and `maxBlocksPerMessage` with a `bigint`.
`chunkBytes` is a 32-bit number. Omitted fields retain the SDK defaults.

To bound the session's durable state and enable a Run journal, pass these
host options to `runtime.session()` or `runtime.restoreSession()`.

```js
const MiB = 1024n * 1024n;
const host = {
  durableBudget: {
    hardBytes: 64n * MiB, softBytes: 48n * MiB, inputCapBytes: 8n * MiB,
    providerRequestCapBytes: 16n * MiB, providerResultCapBytes: 4n * MiB,
    toolResultCapBytes: 2n * MiB, mcpResultCapBytes: 2n * MiB,
    auditReserveBytes: 4096n, terminalReserveBytes: 1024n,
  },
  runJournalMode: 'durable_workspace',
};
const session = runtime.session('claude-sonnet-4-5', host);
```

Omit `durableBudget` for the runtime defaults or supply the whole profile.
`runJournalMode` defaults to `'ephemeral'`. With `'durable_workspace'` the
runtime writes its journal in the session's state directory, beside the
transcript for a saved session.

A checkpoint does not contain the large tool results the session moved to files.
They stay in `agentcore/sessions/<session id>` under `settings.stateDir` (else
`METACODES_HOME`, else `.metacodes` in `workspaceHome` or `workspace`), so keep
that directory with the checkpoint; without it the model can no longer read
them. A session with `persistTranscript` keeps them beside its saved
conversation, where a restored session does not look.

## State directory and logging

The library keeps its state under `~/.metacodes` (or `METACODES_HOME`) unless
the Runtime names another place, and logs to stderr:

```js
const runtime = new metacodes.Runtime({
  settings: {
    stateDir: path.join(app.getPath('userData'), 'agent'),
    logLevel: 'info',                // else METACODES_LOG decides
    logModules: 'provider:debug',    // per-module levels, needs logLevel
    logFile: path.join(app.getPath('logs'), 'agent.log'),
    logStderr: 'suppressed',         // else 'allowed'
  },
});
```

`settings.sessionsDir`, which can also be given as `sessionsDir` beside
`settings`, moves only the saved sessions; without it they go where
`METACODES_SESSIONS_DIR` or `METASK_HOME` says, else under `stateDir`. These settings belong to the process: pass them
to the first Runtime. A later Runtime may repeat them or leave them all out;
different ones throw an `Error` with `code` `INVALID_ARGUMENT`, and so does a
`stateDir` given after an earlier Runtime has already settled on another one.

The same process-wide rule applies to these additional `settings`.

```js
const settings = {
  modelPrices: [{
    model: 'example', inputPerMtok: 2.5, outputPerMtok: 10,
    cacheReadPerMtok: 0.25, cacheWritePerMtok: 3,
  }],
  installLayout: 'release',
  signalPolicy: 'default',
  telemetry: 'off',
  kgServiceExecutable: '/opt/metacodes/bin/metacodes',
  writerProduct: 'report-host',
};
const runtime = new metacodes.Runtime({ settings });
```

Prices are finite nonnegative JavaScript numbers in USD per million tokens.
`installLayout` defaults to `development`. With `release` the library looks
beside the executable for bundled tools first. Set `signalPolicy` to
`sigpipe_ignored` only on the first create if the host ignores SIGPIPE.
`telemetry: 'on'` records spans for persisted transcripts and enables the
configured OTLP exporter. `kgServiceExecutable` is the absolute executable
path for starting the knowledge graph service. An empty path disables
startup. `writerProduct` identifies the writer in saved `meta.json` files
and defaults to `metacodes-agentcore`. A rejected settings change leaves
the current values intact. See [Runtime settings](../../doc/AGENTCORE_BINARY_ABI.md#runtime-settings).

## Saved sessions

With `persistTranscript: true` a session saves its conversation as it goes, by
default where the metacodes CLI saves its own, so either can list and continue
the other's:

```js
const cwd = path.resolve('.');
const { sessions } = runtime.listSessions({ cwd });
const { messages, next_offset } = runtime.readMessages({ cwd, session_id: sessions[0].session_id, limit: 50 });

const session = runtime.session('claude-sonnet-4-5', { workspace: cwd, savedSessionId: sessions[0].session_id });
await session.run('Where were we?');
```

`savedSessionId` opens that session under its own id, with its history, and
saves later runs to it; it implies `persistTranscript`. The model and every
other option come from the new `session()` call, not from the saved session. An
id with no saved session for `workspace` throws with `code` `INVALID_ARGUMENT`,
and one that is open anywhere, in this process or another, with
`LOGICAL_SESSION_CONFLICT`. `readMessages()` also reads a session that is open.
`runtime.resolveSessionId({ cwd, query })` resolves a saved session by exact
24-character id, title, `display_label`, `[<source>]` qualifier or
`latest: true`; when resolution fails it throws `AgentCoreError` with
`error.refusal` and `error.candidates` (the matching session entries with
`session_id`, `display_label`, `source`, `match_reason`, `title`,
`last_modified_ns`, `writer_product` and `creator_product` on
`ambiguous_session`, or `[]` on `no_matching_session`).
The requests and results are those of the `transcript` table in
[doc/AGENTCORE_BINARY_ABI.md](../../doc/AGENTCORE_BINARY_ABI.md#saved-sessions).

### Export and import

```js
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const cwd = path.resolve('.');
const { session_id } = runtime.listSessions({ cwd }).sessions[0];
const dest_dir = fs.mkdtempSync(path.join(os.tmpdir(), 'conversation-'));
const { total_bytes, files } = await runtime.exportSession({ cwd, session_id, dest_dir });
const copy_id = 'copy-1';
const copying = runtime.importSession({
  cwd, source: 'metacodes', path: path.join(dest_dir, 'transcript.jsonl'), copy_id,
});
const progress = runtime.importProgress({ copy_id });
const imported = await copying;
const copy = runtime.session('claude-sonnet-4-5', { workspace: cwd, savedSessionId: imported.session_id });
```

Like `listSessions()` and `readMessages()`, these three methods pass the
request through as JSON and return the parsed JSON with its original field
names. JSON numbers are JavaScript `number` values. Large integers such as
`last_modified_ns` can lose precision beyond `Number.MAX_SAFE_INTEGER`.

Export writes the last saved transcript and available metadata and spans,
masking known secret patterns. Use an existing absolute directory. Export
refuses to replace files. Each file reports `name`, `bytes` and `masked_lines`.
Import takes an absolute file path and creates a new saved session. For
`'metacodes'`, an optional `report_id` prefixes the title and `tool_results`
reports the copy counts. The other sources are `'claude-code'`, `'codex'`,
`'workbuddy'` and `'dsh'`. To import under another state root, start the
destination Runtime in another process with its own settings.

Both operations return Promises. Pass an optional `copy_id` of 1–64 visible
ASCII characters to check progress synchronously on the importing Runtime.
While copying, `state` is `'running'` with `files_done`, `files_total`,
`bytes_done` and `bytes_total`. Unknown totals are `null`.
Before registration and after completion the state is
`'none'`. A library without the optional progress slot reports `UNSUPPORTED`.
Wait for the Promises before closing the Runtime. A refused request carries
the library's JSON in `error.refusal`.

## Where the native pieces come from

With `npm install @metask-labs/agentcore`, the platform package holds the
addon under `prebuilds/<platform>-<arch>/` and the matching native SDK under
`bundle/`. Its [npm entry point](https://github.com/metask-ai/metacodes/blob/main/sdk/npm/agentcore/README.md) exposes the same
Node API and a `resolve()` helper for native builds.

In a package built with `scripts/build.js`, `prebuilds/<platform>-<arch>/` holds
the addon, AgentCore library and ripgrep, which the `Grep` and `Glob` tools use even when
another is on `PATH`, unless `RG_BIN` names a different one. On Linux and macOS
both packages also carry `metacodes-fs-helper`, which opens files for `Read`,
`Write` and `Edit` inside the sandbox under `shell: 'sandboxed'`; the library
finds it in the package. The library is otherwise looked up through the
`library` option, `METACODES_AGENTCORE_LIB`, `METACODES_AGENTCORE_SDK/lib`,
and the SDK of a metacodes install under `~/.local/opt/metacodes` or
`metacodes-dev`, which holds one only when it was installed with
`scripts/install.sh --sdk <AgentCore bundle>` or `--dev --with-sdk`; an install
or update without one removes it.

## Building and testing

```sh
zig build agentcore:bundle -Dtarget=aarch64-macos -Doptimize=ReleaseSafe
node sdk/node/scripts/build.js --bundle zig-out/agentcore/<resolved target>
node --test sdk/node/test/metacodes.test.js
```

`scripts/build.js` compiles the addon with `zig cc` against the running Node's
own headers (`NODE_INCLUDE_DIR` overrides) and copies the bundle's library and
ripgrep beside it. The tests drive the real library against a scripted local
mock provider; no network, no API key.

## Status

Experimental, like the AgentCore ABI it wraps. The addon builds on macOS,
Linux and Windows, where an x64 host also builds it for an ARM64 bundle.
On Windows, Node does not ship its headers, so point
`NODE_INCLUDE_DIR` at the `include` directory of the `node-api-headers`
package. MCP configuration-file inspection, edits, login and logout, and
incremental checkpoint export are still unwrapped.

`session.abortTeamworkInterview(runId)` targets an active interview on the same Session. `session.listJobs().teamwork` reports the pending proposal ID and the liveness of workers started by this Session.
