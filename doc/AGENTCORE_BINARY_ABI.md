# AgentCore binary library ABI v1

The AgentCore bundle is a thin binary facade over the existing internal
execution engine. Consumers do not add implementation source to their build
graph, and the Host owns all UI. AgentCore is versioned and distributed as an
independent component; this ABI does not expose or define any host product.

ABI v1 is an experimental in-process embedding contract for synchronous,
stateful AgentSession execution. It does not expose or define a host product
model.

**Status: experimental.** Revision 40 is one exact hard-cut Agent Runtime wire
shape. It keeps the existing checkpoint/restore, durable budget, MCP
Runtime/Session seams, Workspace Skill source/identity/policy binding,
hash-pinned process-tool packages, Host/MCP byte-zero Tool Result streaming,
active-Run intent/result journal, Revision 15's multimodal Run input,
Revision 17's per-file `file_target` Session grants, and Revision 18's Host
control of the system prompt (see "System prompt profiles and context
blocks"): `SessionCreateConfigV1.prompt_profile`,
`session_control->set_prompt_profile`, `RunOptionsV1.context_blocks`, and the
`prompt_manifest` observation event, Revision 19's
`session_control->update_permission_mode` (see "Permission mode updates"), and
Revision 20's `session->submit_input` with the `input_adopted` event and the
`RunResultV1` input counts (see "Active-Run input"), and Revision 21's Host
model-capability declarations (`SessionHostConfigV1.model_capabilities`,
`ModelCapabilityV1`, status 29 `IMAGE_INPUT_CAPABILITY_UNKNOWN`, and the
described `image_input`; see "Model capabilities"), and Revision 22's time
context (`RunOptionsV1.time_context_code` and `utc_offset_minutes`, and by
default a `currentDate` block leading every Run's context; see "Time
context"), and Revision 23’s Session goal (the `goal` table with `get`,
`set`, `update` and `clear`, the `RUN_INPUT_GOAL_CONTINUATION` input kind,
status 30 `GOAL_CONFLICT`, the `goal_updated` event and checkpoint marker 10;
see "Goals"), and Revision 24's host-scheduled team (see "Teams"): a seventh
root table, `team`, with `describe` and `poll`; the
`RuntimeConfigV1.enable_teams` flag that admits the team tools (`TeamCreate`,
`TeamDelete`, `SendMessage`, `SpawnTeammate`) to the catalog; and the
`SessionHostConfigV1.team` membership (`TeamConfigV1`, with `TEAM_ROLE_LEAD`
and `TEAM_ROLE_MEMBER`), Host-supplied at create and restore with no
checkpoint state, and Revision 25's `session->update_credential` (see
"Credential updates"), which replaces an existing Session's provider
credential in place, while idle or during a Run, from any thread or from the
Session's own callbacks, and the `MAX_CREDENTIAL_BYTES_V1` limit, and
Revision 26's Skill source priorities (#390, see "Skill catalog and typed
input"): `SkillSourceV1.priority` and the
`SkillCatalogQueryV1.default_user_source_priority` and
`default_workspace_source_priority` fields rank same-scope sources that define
one invocation name, where Revision 25 could only report them as a
`source_conflict`, and Revision 27's edit-and-rerun (#441, see "Edit and
rerun"): a tenth Session Control slot, `rewind_to_user_message`, which drops a
user message and everything after it so the next Run reruns from there, and
the statuses 31 `MESSAGE_POSITION_OUT_OF_RANGE`, 32 `NOT_USER_MESSAGE` and 33
`MESSAGE_POSITION_COMPACTED` that refuse a position, which grew the Session
Control table from 80 to 88 bytes. Over Revision 27 it adds a Host-granted
stream retry budget (#452, see "Stream retry budget"):
`RunOptionsV1.stream_retry_budget` takes the options' last reserved word and
lets a Run re-issue a request whose accepted stream broke off without an
answer after it had shown output, bounded by `MAX_STREAM_RETRY_BUDGET_V1`,
beyond the one re-issue every request has of its own (#461);
each such re-issue is announced by the existing `discarded` segment
disposition, the new `thinking_discarded` observation event and the existing
`retry_notice`. No table, struct, or descriptor changes size, and the root
stays 80 bytes. Revision 29 added the explicit preview opt-in. Revision 30
adds the progress-update opt-in (#1046), turns the preview opt-in into one bit
per preview feature and adds the process-wide Runtime settings (see "Runtime
settings") and the child-process serial lock (see "Child-process serial
lock"), which grows the Runtime table from 24 to 40 bytes, and an eighth
root table, `auth`, through which a Host signs in, reads what is stored and
signs out (see "Sign-in and stored credentials"), a ninth, `provider`,
through which a Host lists, adds, removes, probes and chooses providers (see
"Provider configuration"), a tenth, `models`, which lists and resolves model
offers (see "Model offers"), an eleventh, `agents`, which lists the custom
agents (see "MCP, Skill and agent management"), a twelfth, `transcript`,
which lists and reads the saved sessions (see "Saved sessions"), a
thirteenth, `jobs`, which lists, reads and stops a Session's background jobs
(see "Background jobs"), a fourteenth, `kg`, which reads and syncs the
project's knowledge graph (see "Knowledge graph"), and a fifteenth,
`teamwork`, which reads a Teamwork run's state and starts one (see "Teamwork"),
which grow the root from 80 to 144 bytes; the MCP table grows from 40 to 112
bytes with the configuration, login and `connect_configured` slots, the Skill table from 32 to 40
with `set_overrides`, the Team table from 24 to 40 with `deliver_message` and
`read_inbox`, the Session table from 56 to 72 with `run_shell` and
`request_background`, and the Session Control table from 88 to 144 with
`poll_events`, `append_input`, `set_run_policy`, `reload_hooks` (see "Run policy, shell commands and
hooks"), `set_reasoning_effort`, `set_route` and `set_additional_directories`
(see "Route, reasoning effort and additional directories"). A Run that reaches its cost budget or a Host's background request
ends with the new stop reasons `budget` (9) and `backgrounded` (10).
Revision 30 shipped in AgentCore 0.19.0 and 0.20.0. Revision 31 gives
`SkillPolicyV1` per-Skill states (`granted_skill_states`, offset 24) and
`SkillSourceV1` a `skill_namespace` (offset 48), both from reserved words,
and starts an inline Skill's body record with a `Base directory for this
skill:` line (see "Skill catalog and typed input"). It grows the Team table
from 40 to 48 bytes with `take_spawn` and adds `model` to a spawn request
(see "Teams"), keeps a saved Session's durable journal and Run
lease in the saved session's directory, and refuses only the Run, `BUSY`,
when another process holds that lease (see "Active-Run intent/result
journal"). It also reports shared-session transcript persistence outcomes in
`RunResultV1` (`transcript_outcome_code` / `transcript_error_code` at offsets
48/52), `CompactResultV1` (offsets 72/76) and `describe.transcript`, and grows
the Transcript table from 40 to 56 bytes with `delete_session` and
`export_session`; `import_session` also takes the `metacodes` source, the
files `export_session` and the CLI's `/bug` write. Revision 33 adds the
saved-session cross-version contract ([doc/SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md)):
`RuntimeSettingsV1` replaces its final `reserved[2]` words at offset 104 with
`writer_product` (up to `MAX_WRITER_PRODUCT_BYTES_V1`, 128 bytes; defaults to
`"metacodes-agentcore"`), `meta.json` and `transcript->list_sessions` /
`resolve_session_id` carry `format_version`, `writer_product`, and
`kernel_version`, unknown v1 fields/blocks are preserved verbatim across
append/compaction/rewind/checkpoint (checkpoint block tag 11) while omitted from
provider payloads, and sessions with `format_version > 1` remain readable
(`list_sessions`, `resolve_session_id`, `read_messages`, `export_session`)
while writable opens and `metacodes` bundle imports fail closed with status 36
`TRANSCRIPT_FORMAT_UNSUPPORTED`, `TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT` (8), or
`"unsupported_transcript_format"` without mutating disk. No table, struct, or
descriptor changes size in Revision 33. Revision 34 separates the saved-session
directory root from the product state root (#1327): `RuntimeSettingsV1` grows
from 120 to 136 bytes by appending `sessions_dir` (`BytesViewV1` at offset 120;
empty resolves the root from the environment and the state root, in the order
the `sessions_dir` row of the `RuntimeSettingsV1` table gives), so multiple products with separate `state_dir` roots (credentials,
`config.json`, MCP configuration, `models.toml`, TinyKG, memdir) can share one
saved-session root (`<sessions root>/projects/<cwd hash>/<session id>/`,
including `meta.json`, `transcript.jsonl`, `session.lock`, `spans.jsonl`,
active-run journals, and `tool-results/` artifacts for `ReadArtifact`). No
other table, struct, or descriptor changes size.
Revision 31 shipped in AgentCore 0.21.0 and 0.21.1. Revision 32 gives
`SessionRestoreConfigV1` `run_control_flags` (offset 32) from a reserved
word, and a recording restore whose saved transcript is not the checkpoint's
conversation returns the new status `CHECKPOINT_SUPERSEDED` (35) (see "State
initialization and restored recording"). It grows the extension profile's
Session table from 80 to 88 bytes with `abort_shell` at offset 80 (see
"Shell abort"); discovery argument 1 still returns the 72-byte table. The
extension profile's Session Control table grows from 168 to 176 bytes with
`export_increment` at offset 168 (see "State initialization and restored
recording").
`models->list_offers` takes `metask`, the credential Metask's model list is
read with, and every offer object carries `start_candidate` (see "Model
offers").
`ModelCapabilityV1` replaces its two reserved words with the nullable
`profile` pointer (offset 24), which points at a 72-byte `ModelProfileV1`
stating the model's input window and output limit, and a zero `reserved1`
(offset 32); its `image_input_code` may be 0 when the profile states a limit
(see "Model capabilities"). No other table, struct, or descriptor changes
size.
Revision 16 stays
skipped: it named the withdrawn first-class PDF input on `main`, and a
revision keeps a single meaning. The independent public Completion facade
stays removed. This is not a general v1 stability promise.

Consumers must pin an exact bundle (the manifest records the source commit)
and treat a different revision as incompatible. Layouts, numeric values,
function-table order, and semantics may change only through another explicit
revision cut while v1 remains experimental.

The current experimental bundle is **ABI v1 revision 40**. Revision 40 is a
hard-cut replacement for every earlier revision. Against Revision 39 no table,
layout or status code changes: `model_error` adds the `unexpected_html`
category (`code: "html_response"`), `synthetic_message`, `elapsed_ms` (awake
clock), and structured terminal codes `endpoint_redirect`,
`response_head_timeout`, and `response_body_timeout`; `retry_notice` adds
`next_attempt`, `outage_elapsed_ms`, `retracted_visible_output`, and `reason`;
and `wait_notice` and `retry_attempt` join the extended observation events
(`CALLBACK_FLAG_EXTENDED_EVENTS`), using awake-clock relative milliseconds
throughout. Revision 39 is a
hard-cut replacement for every earlier revision. Against Revision 38 no table,
layout or status code changes. A Session with a sandboxed shell reports more
refusals as tool results, such as `capability_unsupported` for `CodeMap` and
`FindSymbol`; the table after `SHELL_SANDBOXED` lists them with what the Host
does. Revision 38 lets
several applications on one computer share the saved sessions of a folder:
`TranscriptApiV1` grows from 80 to 104 bytes (`import_progress`, `session_occupancy` and
`request_handoff`), `SessionControlApiV1` from 184 to 192 bytes (`handoff` at
offset 184), and `RuntimeApiV1` from 40 to 48 bytes (`describe_directories`,
callable without a Runtime). The reserved words of `SessionCreateConfigV1`
(offset 84) and `SessionInitializeConfigV1` (offset 44) become
`sync_gate_code`, the status `SESSION_HANDOFF_IN_PROGRESS` (37) is new,
`read_messages` and `describe` report a `content_id`, and a full-state
checkpoint of a saved Session carries one ("Sharing saved sessions between
applications"). The root is no longer a
capability-tagged flat table. It is a 144-byte exact layout containing the
stable 16-byte discovery prefix, `buffer_release`, and fifteen non-null typed
table pointers. Every table is mandatory at discovery; consumers simply avoid
calling domains they do not use. There is no `query_interface`, string ID,
optional-capability negotiation, or compatibility shim:

- `metask_agentcore_api_v1` is 144 bytes and requires `abi_revision == 40`;
- Runtime, Session, Session Control, Skill, MCP, Goal, Team, Auth, Provider,
  Models, Agents, Transcript, Jobs, Kg, and Teamwork tables are respectively
  48, 72, 144, 40, 112, 40, 48, 80, 56, 40, 16, 104, 56, 32, and 48 bytes
  (with 88-byte Session and 192-byte Session Control negotiated extension tables);
- the root plus child tables expose 103 functions on the base `ABI_V1` profile
  (root `buffer_release` and 102 domain slots) and 111 functions on the
  negotiated `ABI_V1_EXTENSIONS` profile (root `buffer_release` and 110 domain
  slots);
- `MAX_CREDENTIAL_BYTES_V1` (16 KiB) bounds one `update_credential` candidate,
  one `auth->submit_login_input` input and one imported token response,
  `MAX_AUTH_REQUEST_BYTES_V1` (4 KiB) one auth request JSON,
  `MAX_JSON_REQUEST_BYTES_V1` (64 KiB) one request JSON of the `provider`,
  `models` and `agents` tables and of the MCP and Skill management slots,
  `MAX_WRITER_PRODUCT_BYTES_V1` (128) one `RuntimeSettingsV1.writer_product`,
  and `MAX_STREAM_RETRY_BUDGET_V1` (8) one Run's stream retry budget;
- `RuntimeConfigV1`, `SessionHostConfigV1`, `SessionCreateConfigV1`,
  `SessionRestoreConfigV1`, `RunInputV1`, and `RunResultV1` are respectively
  96, 168, 88, 64, 104, and 72 bytes on the required 64-bit ABI;
  `RuntimeConfigV1` replaces one reserved word with `enable_teams` (offset 64),
  the flag that admits the team tools. Revision 29 consumed the next reserved
  word for `preview` (offset 72). Revision 30 consumes the last two: one for
  `progress_updates` (offset 80) and one for the nullable `settings` pointer
  (offset 88), leaving no reserved word.
  `progress_updates` accepts only 0 or 1; other values are `INVALID_ARGUMENT`.
  `progress_updates = 1` turns on, for every Session of the Runtime, the
  progress-update reminder the streaming CLI sends (#114): when a Run's tool
  rounds stay silent for at least three rounds in a row and ten seconds, the
  next request carries a user-role `[progress update]` reminder asking the
  model for a short progress note before it goes on; a Run receives at most
  two. The note reaches the Host as ordinary `commentary`. `progress_updates =
  0` (the default) never sends it. Set it only when the Host shows a Run's
  commentary to a person: the reminder costs tokens and changes the requests.
  `preview` is a set of `PREVIEW_*` bits, one per preview feature in the
  order of `PreviewFeature` (`EXECUTE_CODE` 1, `TEAMWORK` 2, `COMMENT_GUARD`
  4, `BACKGROUND_WATCHDOG` 8, `MONITOR_EVENTS` 16, `TASK_EVIDENCE` 32,
  `TASK_VERIFICATION` 64; `PREVIEW_ALL` is 127); a bit
  outside `PREVIEW_ALL` is `INVALID_ARGUMENT`. Each bit enables its feature
  alone: without `EXECUTE_CODE`, `ExecuteCode` stays out of the catalog and
  selecting it explicitly is rejected; with it, `ExecuteCode` is admitted,
  subject to Session tool selection and ordinary kernel admission. The set
  propagates to children. It is runtime configuration, never a
  model-controlled wire field.
- `RuntimeSettingsV1` and `ModelPriceV1` are respectively 136 and 72 bytes
  (see "Runtime settings");
  `RunInputPartV1` is 72 bytes, and `RunInputV1` replaces two former reserved
  words with the `parts` pointer (offset 72) and `part_count` (offset 80) of
  the multimodal input kind; `RunResultV1` replaces its first reserved word
  with `input_accepted_count` (offset 40) and `input_adopted_count`
  (offset 44), and its next reserved word with `transcript_outcome_code`
  (offset 48) and `transcript_error_code` (offset 52); `CompactResultV1`
  replaces its first two reserved words with `window_tokens` (offset 56) and
  `manual_compact_threshold` (offset 64), and its third with
  `transcript_outcome_code` (offset 72) and `transcript_error_code`
  (offset 76);
- `SubmittedInputV1` and `InputReceiptV1` are respectively 48 and 24 bytes;
- `PromptSectionV1`, `PromptProfileV1`, and `ContextBlockV1` are respectively
  72, 56, and 56 bytes; `SessionCreateConfigV1` replaces one reserved word with
  the nullable `prompt_profile` pointer (offset 32) and, in Revision 30, its
  last three with `persist_transcript` (offset 40), `run_control_flags`
  (offset 44) and the `saved_session_id` view (offset 48) described in "Saved
  sessions", appends the `new_session_id` view (offset 64), and in Revision 37
  appends `uint32_t auto_title_code` (offset 80: `METASK_AGENTCORE_AUTO_TITLE_DEFAULT`
  0, `_ON` 1, `_OFF` 2) and, in Revision 38, `uint32_t sync_gate_code`
  (offset 84: `METASK_AGENTCORE_SYNC_GATE_OFF` 0, `_ON` 1; 88 bytes in all), and the 40-byte
  `RunOptionsV1` replaces two with the `context_blocks` pointer (offset 8) and
  `context_block_count` (offset 16), its next with `time_context_code`
  (offset 24) and `utc_offset_minutes` (offset 28), and its last with the
  `uint32_t` `stream_retry_budget` (offset 32) and a zero `reserved0`
  (offset 36);
- `SessionRestoreConfigV1` replaces its first reserved word with
  `run_control_flags` (offset 32) and a zero `reserved1` (offset 36),
  leaving three reserved words at offset 40 (see "Run policy, shell commands
  and hooks");
- `ProcessPluginSourceV1` and `RuntimePluginConfigV1` are respectively 48 and
  72 bytes; `HostResultSinkV1` and `HostStreamToolV1` are respectively 56 and
  96 bytes; the single `runtime->create` takes a nullable plugin config, where
  null and an empty valid config both mean no extra plugins;
- `McpConnectorV1` and `McpServerV1` are respectively 88 and 232 bytes;
  `McpResponseV1` is 40 bytes and carries the final HTTP status beside its
  Host-owned bounded control-frame body;
  `request` remains the bounded control-frame operation and
  `request_tool_stream` is mandatory for `tools/call`;
- checkpoint, restore, describe, MCP refresh/describe/apply/selection,
  Permission rule and mode update, compact, abort, submit_input,
  update_credential, and rewind_to_user_message entries are mandatory;
- `SkillSourceV1`, `SkillPolicyV1`, and `SkillCatalogQueryV1` are respectively
  64, 56, and 80 bytes; `SkillSourceV1` replaces its first reserved word with
  the `int32_t` `priority` (offset 40) and a zero `reserved0` (offset 44) and
  its last two with the `skill_namespace` view (offset 48), and
  `SkillCatalogQueryV1` its last reserved word with the `int32_t`
  `default_user_source_priority` (offset 72) and
  `default_workspace_source_priority` (offset 76);
- public status code 26 is a permanent tombstone; decoding it yields unknown,
  while `SKILL_CATALOG_INCOMPLETE` remains 27, `IMAGE_INPUT_UNSUPPORTED`
  is 28, `IMAGE_INPUT_CAPABILITY_UNKNOWN` is 29, `GOAL_CONFLICT` is 30, and
  `MESSAGE_POSITION_OUT_OF_RANGE`, `NOT_USER_MESSAGE` and
  `MESSAGE_POSITION_COMPACTED` are 31, 32 and 33, `CONFIG_CONFLICT` is 34,
  `CHECKPOINT_SUPERSEDED` is 35, and `TRANSCRIPT_FORMAT_UNSUPPORTED` is 36;
- `SessionHostConfigV1` stays 168 bytes and replaces two of its three reserved
  words with the `model_capabilities` pointer (offset 144) and
  `model_capability_count` (offset 152), and its last reserved word with the
  nullable `team` pointer (offset 160); `ModelCapabilityV1` is 40 bytes and
  replaces its two reserved words with the nullable `profile` pointer
  (offset 24) and a zero `reserved1` (offset 32); `ModelProfileV1` is 72
  bytes (see "Model capabilities");
- `GoalSetV1` and `GoalUpdateV1` are respectively 56 and 64 bytes;
- `TeamConfigV1` is 88 bytes; `TeamApiV1` is 40 bytes;
- `manifest.json` keeps schema version 1 and records revision 40 and root size
  144. Child-table validation belongs to ABI discovery and is not duplicated in
  bundle metadata.

Revision 40 provides no earlier AgentCore revision compatibility, shim, dual dispatch, or old
table layout. Consumers update the header, SDK, manifest, and library
atomically, validate the stable
`struct_size`/`abi_version` prefix before reading later fields, then validate
the exact root and every child table before publishing a safe API. Every
per-Run callback validates and copies any retained `RunContext`
fields during the callback, and Host registries bind/compare `session_id`
atomically under their per-Session lock.

Revision 40 deliberately exposes explicit process-package sources, their
namespaced `host_tool` contributions, and explicit Host stream-tool
descriptors. It does not expose the generic
data/static plugin grouping model or `metacodes.plugin-inventory/v1`; those
remain available through the source-level Zig Runtime plus CLI/Web JSON Host
interfaces. Projecting generic inventory into this binary table requires a
later explicit ABI revision. A revision-40 consumer must not infer plugin
identity from tool or Skill names, and every reserved field remains zero.

### Revision 40 table topology

The root layout is exact on the required 64-bit pointer ABI:

| Offset | Field | Contract |
|---:|---|---|
| 0 | `struct_size` | exactly 144 |
| 4 | `abi_version` | exactly 1 |
| 8 | `abi_revision` | exactly 40 |
| 12 | `reserved0` | zero |
| 16 | `buffer_release` | non-null function |
| 24 | `runtime` | non-null 48-byte table |
| 32 | `session` | non-null 72-byte default table; 88-byte negotiated extension |
| 40 | `session_control` | non-null 144-byte default table; 192-byte negotiated extension |
| 48 | `skill` | non-null 40-byte table |
| 56 | `mcp` | non-null 112-byte table |
| 64 | `goal` | non-null 40-byte table |
| 72 | `team` | non-null 48-byte table |
| 80 | `auth` | non-null 80-byte table |
| 88 | `provider` | non-null 56-byte table |
| 96 | `models` | non-null 40-byte table |
| 104 | `agents` | non-null 16-byte table |
| 112 | `transcript` | non-null 104-byte table |
| 120 | `jobs` | non-null 56-byte table |
| 128 | `kg` | non-null 32-byte table |
| 136 | `teamwork` | non-null 48-byte table |

Each child begins with `{uint32_t struct_size, uint32_t reserved0}` followed by
these mandatory slots in this order:

| Table | Ordered function slots |
|---|---|
| Runtime | `create`, `destroy`, `lock_process_spawn`, `unlock_process_spawn`, `describe_directories` |
| Session | `create`, `destroy`, `run_input`, `abort`, `submit_input`, `update_credential`, `run_shell`, `request_background`; the extension profile appends the optional `run_input_constrained` and `abort_shell` (see "Per-Run constraints" and "Shell abort") |
| Session Control | `restore`, `describe`, `set_model`, `update_permission_rules`, `compact`, `abort_compact`, `export_checkpoint`, `set_prompt_profile`, `update_permission_mode`, `rewind_to_user_message`, `set_run_policy`, `reload_hooks`, `set_reasoning_effort`, `set_route`, `set_additional_directories`, `poll_events`, `append_input`; the extension profile appends `initialize`, `export_state`, `rollback_for_retry`, `export_increment`, `rename_session` (offset 176), and `handoff` (offset 184) |
| Skill | `resolve_catalog`, `release_catalog`, `bind_policy`, `set_overrides` |
| MCP | `apply_configuration`, `refresh`, `describe`, `update_selection`, `list_configuration`, `edit_configuration`, `begin_login`, `poll_login`, `submit_login_input`, `cancel_login`, `release_login`, `logout`, `connect_configured` |
| Goal | `get`, `set`, `update`, `clear` |
| Team | `describe`, `poll`, `deliver_message`, `read_inbox`, `take_spawn` |
| Auth | `status`, `begin_login`, `poll_login`, `submit_login_input`, `complete_login`, `cancel_login`, `release_login`, `logout`, `import_token_response` |
| Provider | `list`, `describe`, `add_custom`, `remove_custom`, `set_default`, `probe` |
| Models | `list_offers`, `validate_selection`, `resolve_selection`, `usage_quota` |
| Agents | `list` |
| Transcript | `list_sessions`, `read_messages`, `resolve_session_id`, `import_session`, `delete_session`, `export_session`, `rename_session`, `set_archived`, `migrate_sessions`, `session_occupancy`, `request_handoff`, `import_progress` |
| Jobs | `list`, `describe`, `cancel`, `take_due`, `list_tasks`, `stop_all` |
| Kg | `status`, `plan_view`, `sync` |
| Teamwork | `snapshot`, `prepare`, `interview`, `start`, `abort_interview` |

A validator first checks non-null root alignment and only the stable
`struct_size`/`abi_version` prefix. It may read later root fields only after the
exact 144-byte/version check, and may dereference a child only after that child
pointer is non-null and aligned. Wrong revision, reserved values, child sizes,
or any null slot reject the entire discovery. The 280-byte Revision 13 root and
the 64-byte Revision 14 through 22 roots and the 72-byte Revision 23 root
therefore fail at root size without an out-of-bounds read. The 80-byte
Revision 24 through 28 roots and a reference layout of the same size fail at
the revision check, since none carries 33; a Revision 24 Session table is also
8 bytes short of the 56 of Revisions 25 through 29, as a Revision 19 Session
table was of the 48 of Revisions 20 through 24, and a Revision 26 Session
Control table is 8 bytes short of the 88 of Revisions 27 through 29, which ends
with the `rewind_to_user_message` slot; Revision 30's Session and Session
Control tables are 16 bytes longer still. A Revision 25 root has Revision 26's
table and struct sizes and is told apart only by its revision; a Revision 25
library would reject the Revision 26 source priorities as nonzero reserved
words. Likewise a Revision 27 root has Revision 28's sizes, and a Revision 27
library would reject a nonzero `RunOptionsV1.stream_retry_budget` as a
nonzero reserved word. A Revision 28 library likewise rejects a nonzero
`RuntimeConfigV1.preview`, and a Revision 29 library a nonzero
`RuntimeConfigV1.settings` or any `preview` other than 0 or 1; a Revision 29
Runtime table is 16 bytes short of Revision 30's 40, which ends with
`lock_process_spawn` and `unlock_process_spawn`, and every root before the
`auth`, `provider`, `models`, `agents`, `transcript`, `jobs`, `kg` and
`teamwork` tables is 64 bytes short of Revision 30's 144, and an MCP, Skill,
Team, Session or Session Control table without the slots Revision 30 added is
64, 8, 16, 16 or 16 bytes short. A Revision 30 Team table is 8 bytes short
of Revision 31's 48, which ends with `take_spawn`, and a Revision 30 library
rejects a nonzero `SkillPolicyV1.granted_skill_states` or
`SkillSourceV1.skill_namespace` as nonzero reserved words. A Revision 31
root is 144 bytes like Revision 32's and fails at the revision check; a
Revision 31 library also rejects a nonzero
`SessionRestoreConfigV1.run_control_flags` or `ModelCapabilityV1.profile` as
nonzero reserved words, and its extension-profile Session table is 8 bytes
short of Revision 32's 88, which ends with `abort_shell`. A Revision 32
root is 144 bytes like Revision 33's and fails at the revision check; a
Revision 32 library rejects a nonzero `RuntimeSettingsV1.writer_product`
as nonzero reserved words and does not implement the saved-session
format contract or `METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED`. A Revision 33 root is
144 bytes like Revision 34's and fails at the revision check; a Revision 33
library expects a 120-byte `RuntimeSettingsV1` and rejects Revision 34's
136-byte `RuntimeSettingsV1` carrying `sessions_dir`. Revision 34 has a
40-byte Teamwork table. Revision 35 appends `abort_interview` at offset 40
and adds in-memory teamwork activity to the jobs listing. Equal sizes never waive the exact revision check.

A future stability freeze first requires closure of the open items tracked in
`doc/AGENTCORE_V1_EXPERIMENTAL_LEDGER.md` (every group A item closed; every
group B item given an explicit disposition, with B1/B3 fixed or formally
argued). Only then do the two independent gates apply:

1. **Reference-closure audit** — every identifier, handle, or key the ABI
   hands to the Host must have a documented way for the Host to obtain or
   resolve it. Any dangling reference fails the audit.
2. **Real-consumer gate** — at least one consumer not written by the library
   authors exercises the claimed capability matrix (multiple concurrent
   Sessions × runtime-level Host tools × cross-thread abort) against the
   candidate surface.

## Build and verify

Use the repository-pinned Zig toolchain and an explicit target. A cross-target
bundle build compiles and link-checks source-free Zig, C, and C++17 consumers
without trying to execute foreign binaries:

```sh
zig build agentcore:bundle \
  -Dtarget=x86_64-windows-msvc \
  -Doptimize=ReleaseSmall
```

On a matching native host, the delivery gate runs the ABI tests, creates the
bundle, links the source-free consumers, and executes them:

```sh
zig build agentcore:gate \
  -Dtarget=x86_64-windows-msvc \
  -Doptimize=ReleaseSmall
```

`agentcore:gate` and `agentcore:consumer` require an explicit target that can
run on the current host. They fail during graph construction for a foreign
target and direct cross-target validation to `agentcore:bundle`.

To keep a validation run isolated from previous output, use a new empty prefix.
For example, on a native macOS arm64 host:

```sh
prefix=$(mktemp -d)
zig build agentcore:gate --prefix "$prefix" \
  -Dtarget=aarch64-macos.13.0 \
  -Doptimize=ReleaseSafe \
  -Dagentcore-strip=true
```

`--prefix /absolute/path` changes the install prefix. The target-specific
bundle root is nested below it so different resolved targets cannot overwrite
each other:

```text
<prefix>/agentcore/<resolved-target>/
├── lib/<target static-library filename>
├── lib/<target shared-library filename>
├── bin/rg[.exe]
├── bin/ripgrep-LICENSE-MIT
├── include/metask/agentcore.h
├── bindings/zig/
│   ├── build.zig
│   ├── build.zig.zon
│   └── src/{root,protocol,types}.zig
├── bindings/rust/
│   ├── Cargo.toml
│   ├── Cargo.lock
│   ├── link.cfg
│   ├── build.rs
│   ├── examples/link_probe.rs
│   └── src/{lib,raw}.rs
├── README.md
└── manifest.json
```

After `npm install @metask-labs/agentcore`, the platform package carries this
same layout under `bundle/`. Use
`require('@metask-labs/agentcore').resolve().root` as the SDK root, including
when the package manager nests the platform dependency. See the
[npm SDK guide](../sdk/npm/agentcore/README.md) for cross-target lookup.

The manifest records vendor/component identity, package and source identity,
the package target plus producer Zig and Cargo targets, optimization and strip
settings, binary ABI status/version/revision, system link requirements, the
shared library record, the declared runtime assets, and SHA-256 for every
shipped file. The source-free
consumer validates those fields,
the complete manifest file whitelist, and every declared payload hash, then
applies the declared link inputs to every language probe. Bundles require an
explicit `-Dtarget=<triple>` so an artifact cannot silently inherit the build
host. Files outside the manifest are local staging residue, not compatibility
surface: consumers ignore them and the archive command never includes them.

`bin/rg[.exe]` is the ripgrep runtime asset backing the built-in `Glob`/`Grep`
tools. Bundle assembly stages it from the repository's manifest-pinned vendored
set (`vendor/ripgrep/manifest.json`, upstream official release binaries,
SHA-256 verified at staging), records it in the manifest `files` whitelist, and
declares it under `runtime_assets` (name, upstream version and revision, path,
license, role); the MIT license text ships beside it as
`bin/ripgrep-LICENSE-MIT`. A target with no vendored ripgrep artifact fails
bundle assembly instead of shipping tools that cannot execute. Every target,
`aarch64-windows` included, gets an executable for its own architecture, and a
Windows `rg.exe` links the C runtime statically. Hosts deploy the file
next to their own executable (that location is probed automatically) or point
`RG_BIN` at it.

`agentcore:sdk-check -Dtarget=<triple>` compiles the static and shared libraries,
checks their symbols and C/C++ headers, and links Zig, C, C++17 and dynamic-loader
consumers. It does not execute target code or produce a deployment bundle.
The release workflow runs this check for both Windows ARM64 ABIs. It also packages
`aarch64-windows-msvc` with `agentcore:archive` and runs the packaged SDK on a
Windows ARM64 runner before drafting. In that bundle the Lean kernel and BusyBox
are x86_64 executables that need the x64 emulation of Windows 11; everything
else is native. Complete bundles still require their runner,
validated runtime assets, manifest hashes and installed-artifact checks.

`agentcore:bundle` cross-compiles one bundle per explicit target and link-checks
source-free Zig, C, and C++17 consumers against the installed artifacts. The
static library filename comes from Zig `out_filename` for that target (`.a` or
`.lib`) and is recorded in the manifest. The Windows/MSVC archive also exports
the `unlink`, `mkdir`, `rmdir`, `access`, `chdir`, and `getcwd` CRT spelling
shims needed by the current implementation. The x86_64 Windows/GNU archive
exports a strong `roundq`: bundled `compiler_rt` defines it weakly, GNU ld does
not load an archive member for a weak definition, and MinGW's libraries do not
provide it. These link-visible support symbols are not AgentCore ABI entry
points and carry no consumer stability promise; consumers must not call or
otherwise depend on them.

Every bundle also carries the same library as a shared library for Hosts that
can only load one at run time (Python `ctypes`, Node FFI/`koffi`, JNA, .NET
P/Invoke): `lib/libmetask_agentcore.so`, `lib/libmetask_agentcore.dylib`, or
`lib/metask_agentcore.dll`. A Host loads that file (on Windows with
`LoadLibraryEx` and `LOAD_WITH_ALTERED_SEARCH_PATH`, or with the DLL's
directory on the search path), resolves `metask_agentcore_get_api`, and from
there uses exactly the C ABI above; the library must stay loaded while any
Runtime it created exists. Its only ABI export is `metask_agentcore_get_api`
(ELF hides everything else with a version script). Two toolchain names are
also present and inert: Zig exports its DLL entry point `_DllMainCRTStartup`
from a Windows DLL, and its Mach-O linker exports the synthesized
`__mh_dylib_header` and `___dso_handle`; none is callable ABI. The macOS
install name is `@rpath/libmetask_agentcore.dylib`, the ELF soname
`libmetask_agentcore.so`. The manifest's `shared_library` records the path
(also pinned in `files`), `entry_point`, that load name (`install_name`, null
on Windows) and `needed`, the libraries the loader must find, read from the
built image. Bundle assembly refuses a shared library that exports anything
else or needs anything a clean installation of its OS lacks, with one
exception: an MSVC-ABI DLL needs the Visual C++ runtime (`VCRUNTIME140.dll`),
which its Host provides (Python ships it). Windows x64 SDK releases after
0.21.1 use the MSVC ABI. The native gate runs the C consumer a
second time against the shared library through `dlopen`/`LoadLibraryEx`, with
no AgentCore link input, from discovery through a complete Run.
`agentcore:consumer` additionally runs the resulting programs, while
`agentcore:gate` combines that native consumer check with the ABI test suite,
runs the Rust ABI link probe plus crate unit tests and always builds the separate
runner (`agentcore:runner`). With `-Dlean-kernel-sha256` both steps also run
`doctor --strict` with the bundled runner and with the separate one. Every process the gate
runs (its test binaries, the tools it builds and runs, its staging and repack
scripts, its nested `zig build`s and Cargo) gets a fresh `HOME` of its own
in the local Zig cache (`.zig-cache/agentcore-home/<step>`, never the install
prefix, so a release layout stays exact), with `XDG_CONFIG_HOME`,
`XDG_DATA_HOME`, `XDG_STATE_HOME` and `XDG_CACHE_HOME` inside it and
`CODEX_HOME`, `METACODES_HOME`, `METACODES_SESSIONS_DIR` and `METASK_HOME`
unset, so a developer's `~/.codex/config.toml`, `~/.claude.json` or state root cannot change what the
gate observes (#1229). The Cargo steps get the developer's toolchain as an
explicit `CARGO_HOME` and `RUSTUP_HOME`: the value set in the environment, or
`.cargo` and `.rustup` under the real `HOME`, or under the account's home
directory when `HOME` is unset too; with none of them the Cargo steps fail and
say so. A staging step whose output the build caches (QuickJS, TinyKG) runs
with only `PATH`, the Windows system variables and the locale from the build
environment, plus its own `HOME`, XDG directories and temporary directory:
the cache key of a run step holds its whole environment, so an unrelated
variable would otherwise change the staged tree's path and with it the bytes
of the release binaries compiled from it. The Zig compiler that the build
runner itself invokes is not one of these processes. When the build is configured, every run step the gate depends
on is checked, including the steps a compilation only reaches through its
module graph (generated C sources and include directories, such as the staged
QuickJS tree), and a step without such a `HOME`, or a Cargo step without an
explicit toolchain, or a step with a cached output that keeps any other
variable, fails `agentcore:gate` with its name. macOS bundles are
repacked from their object members with Apple `ar`/`libtool` before manifest
hashing; this preserves bundled `compiler_rt` while satisfying Apple `ld`'s
8-byte Mach-O archive-member alignment. A non-macOS build host therefore fails
closed instead of publishing a macOS AgentCore archive it cannot normalize.

`agentcore:rust` builds and links the bundled `metask-agentcore-sys` link probe.
Its `build.rs` reads the generated `link.cfg` line format instead of parsing the
full bundle manifest; the manifest remains the source of the projected target
and system-link values.
The checked-in raw Rust declarations are regenerated with bindgen 0.72.1 using
the fixed `x86_64-unknown-linux-gnu` Clang layout target and hermetic minimal
standard-type headers, so regeneration does not inherit the build host target.
`agentcore:archive` creates a coordinate-rooted Windows zip or Unix tar.gz from
only the manifest whitelist plus `manifest.json`, and writes an adjacent
SHA-256 file; it rejects an existing coordinate instead of overwriting it.

Current delivery status is intentionally target-specific:

| Target | Bundle/archive | Native source-free consumption |
|---|---|---|
| `aarch64-macos` | revision 25 ReleaseSafe bundle archived and gated by a `release.yml` dry run (`macos-latest`, run 40787422095, 2026-10-28); revision 24 ReleaseSafe bundle, schema-1 manifest, public-symbol, and source-free link gates passed locally (2026-10-17); revision 29 ReleaseSafe bundle, schema-1 manifest, public-symbol and source-free link checks passed locally (2026-11-18) | revision 25 native gate passed in run 40787422095; revision 24 native gate passed locally (2026-10-17): C and Zig source-free consumers (Session goals: the C one sets a goal, runs a goal-continuation Run whose runtime-written input the mock finds, sees it charged and is refused once the goal is paused; the Zig one carries a goal across checkpoint and restore over OpenAI Responses and keeps charging it; time context with a Host UTC offset; Host model-capability declarations; both submitting input to an active Run; host-scheduled teams: both consumers create a team member Session and read its roster through `team->describe` and its empty inbox through `team->poll`, and the L2 suite drives a lead delegating by `SpawnTeammate` and a member replying through the public ABI), C/C++ header compile, Rust SDK tests and link probe, including multimodal, fresh/restore and continued Runs; revision 29 Python SDK (39 tests) and Node.js SDK (33 passed, one skipped) consumers passed locally (2026-11-18); source-free C/C++/Zig consumers passed locally (9/9 steps); Rust native gate pending |
| `x86_64-windows-msvc` | revision 26 ReleaseSafe bundle, schema-1 manifest, public-symbol, and source-free link gates passed locally (2026-10-29), revision 25 on 2026-10-28; CI (`agentcore-windows.yml`, GitHub-hosted `windows-latest`) builds and gates it | revision 26 native gate (`zig build agentcore:gate -Dtarget=x86_64-windows-msvc -Doptimize=ReleaseSafe`) passed locally (2026-10-29): both source-free consumers, the Rust crate tests and the ABI suite, including the Workspace Skill source-priority L2 test (revision 29 not revalidated); revision 25 native gate passed locally (2026-10-28): the C consumer, statically linked and loading the DLL, rotates the provider credential from inside its Host stream tool callback mid-Run and again while idle, the Zig consumer does the same from its Host tool callback, and each consumer's loopback provider sees the creation, rotated and idle credentials in that order; revision 24 passed in CI on `main` at `7efc170d` (run 39107702062, 2026-10-18); the workflow repeats the gate on every push to `main` and on pull requests touching the native-gate paths |
| `aarch64-windows-msvc` | archived by `release.yml` (`build-windows-arm`, cross-built on `windows-latest`) | the packaged SDK runs on `windows-11-arm` in `release.yml` (`test-windows-arm`); the native `agentcore:gate` has not run |
| `aarch64-windows-gnu` | revision 14 evidence retained; revision 29 not revalidated | native revision 29 gate pending |
| `x86_64-windows-gnu` | revision 25 ReleaseSafe bundle archived by a `release.yml` dry run (`windows-latest`, run 40787422095, 2026-10-28) | revision 25 native gate passed in that run (revision 19 in the 0.5.0 release run 38111469169); revision 29 pending until the next release run |
| `x86_64-linux-gnu` | revision 25 ReleaseSafe bundle archived by a `release.yml` dry run (`ubuntu-latest`, run 40787422095, 2026-10-28) | revision 25 native gate passed in that run (revision 19 in the 0.5.0 release run 38111469169); revision 29 pending until the next release run |
| `aarch64-linux-gnu` | revision 25 ReleaseSafe bundle archived by a `release.yml` dry run on GitHub's hosted arm64 Linux runner (`ubuntu-24.04-arm`, run 40787422095, 2026-10-28, #307) | revision 25 native gate (`zig build agentcore:gate`, Rust triple `aarch64-unknown-linux-gnu`) passed in that run; revision 29 pending until the next release run |
| `x86_64-macos` | revision 25 ReleaseSafe bundle archived by a `release.yml` dry run on GitHub's hosted Intel macOS runner (`macos-15-intel`, run 40787422095, 2026-10-28, #307) | revision 25 native gate (`zig build agentcore:gate`) passed in that run; revision 29 pending until the next release run |

Cross-build success is not a support claim. In particular, the empty macOS
framework list remains provisional until the corresponding native gates pass.
This validation status is not an ABI restriction.

Revision 32 hard-cuts the current schema-1 manifest contract in place. The
manifest records the exact ABI version, revision, and root size, while runtime
discovery validates all seven mandatory child tables. There is no manifest
migration, dual parser, capability negotiation, or duplicated child-table
inventory; earlier-revision bundles are rejected by their recorded revision,
and Revision 13 additionally by root size.

ReleaseSafe bundles strip DWARF by default; the explicit
`-Dagentcore-strip=true` in the release command pins that policy in build
automation. Debug symbols belong in a separately retained symbols artifact,
not in the consumer bundle.

## Typed Zig SDK

Provider and MCP administration retain their existing refusal JSON objects.
`decodeProviderRefusal` and `decodeMcpRefusal` return owned `std.json.Parsed`
values with `ProviderRefusalKind` and `McpRefusalKind` enum discriminators.
The `error` field is required; unknown reasons and duplicate fields fail
decoding, additive fields are ignored, and absent optional diagnostic fields
default to null. Release each result with `deinit`. The SDK limits
`MAX_PROVIDER_CHANNELS` (16) and `MAX_PROVIDER_MODELS` (128) match the kernel.
These typed views do not change wire bytes or ABI revision.

The shipped Zig SDK remains source-free. `bindings/zig/src/types.zig`
contains the raw ABI declarations plus validated `Status` and `StopReason`
enums. `bindings/zig/src/protocol.zig` owns the ABI v1 `CoreEvent`,
`UiRequest`, `UiResponse`, and Skill-catalog wire types, their typed decoders,
the request-aware UI response encoder, and the bounded Skill-arguments
encoder. `bindings/zig/src/root.zig` re-exports both layers beside raw API-table
access.

`decodeCoreEvent` returns an owned `ParsedCoreEvent` whose value is either
`known: CoreEvent` or `unknown: { tag, payload_json }`. This lets an older Host
ignore or retain a valid observation event added by a newer ABI-v1 library.
The common known-event path scans the top-level tag and performs one typed
parse; only an unknown tag pays for a dynamic JSON tree.
`decodeUiRequest` and `decodeUiResponse` remain strict because an unknown
control message cannot be answered safely. All decoded strings and arrays
remain valid until `deinit`; consumers must not copy an owner and deinitialize
both copies.

`decodeSkillCatalog` returns an owned `ParsedSkillCatalog` for
`metask.skill-catalog/v1`. Revision 15 hard-cut the current experimental shape
of that schema, and Revision 32 keeps it: every earlier unreleased experimental
shape bearing the same token is void, and consumers must interpret the
descriptor only with the exact bundle they pin. The decoder validates the
schema, the 1024-Skill limit, identity forms, duplicate concrete `skill_id` or
`skill_policy_key` records, health and issue consistency, and each Skill
argument schema. AgentCore remains the canonical producer and independently
enforces those uniqueness invariants before publication. Because decoded
strings and arrays are allocator-owned, the consumer may release the AgentCore
descriptor buffer immediately after decoding.
`encodeSkillArguments` accepts positional UTF-8 values, enforces the 64-value
and encoded 1 MiB limits, and returns the allocator-owned canonical
`{"values":[...]}` representation accepted by `sessionRunSkill`.

```zig
var parsed = try sdk.decodeCoreEvent(allocator, event_json);
defer parsed.deinit();
switch (parsed.value) {
    .known => |event| consume(event),
    .unknown => |event| retainOrIgnore(event.tag, event.payload_json),
}

var catalog = try sdk.decodeSkillCatalog(allocator, descriptor_json);
defer catalog.deinit();

const arguments_json = try sdk.encodeSkillArguments(
    allocator,
    &.{ "apps/cli/src/main.zig", "deep" },
);
defer allocator.free(arguments_json);
```

Known payloads accept additive fields. Multiple tags, duplicate tags, malformed
JSON, and invalid known payloads are rejected. Adding an optional field or a new
observation tag is compatible; removing a tag, changing a required field, or
adding a UI request/response tag is breaking and requires a new ABI. Opaque
JSON-bearing strings are not recursively interpreted by the SDK.

`encodeUiResponse` returns an allocator-owned buffer suitable for
`metask_agentcore_owned_bytes_v1`, rejects response tags that do not match the request, and
validates the answer count for `ask_question`.

The public `CoreEvent` schema is not the internal frontend/daemon union.
`packages/agentcore/protocol_v1.zig` exhaustively maps internal events to the
v1 DTO before serialization. Presentation hints (`set_current_tool`,
`clear_current_tool`), implementation diagnostics (`diag_*`), and
App/daemon coordination events (`config_changed`, `session_lifecycle`,
`agent_lifecycle`, `tasks_changed`, `ui_request_pending`) do not cross the
ABI. Future internal event additions fail the adapter compilation until they
are explicitly mapped or excluded.

The v1 observation set is:

| Semantic group | Event | Meaning |
|---|---|---|
| Assistant visible-output segment protocol | `output_segment_begin` | Opens one visible-output segment and identifies its Run-local index, turn, and continuation group |
| Assistant visible-output segment protocol | `text_chunk` | UTF-8 data delta belonging to the currently open visible-output segment |
| Assistant visible-output segment protocol | `output_segment_end` | Closes that segment with the authoritative `commentary` / `final` / `continued` / `partial` / `discarded` disposition and byte count |
| Model reasoning-channel observation | `thinking_chunk` | Model reasoning delta, outside visible-output segments and final-output reconstruction |
| Model reasoning-channel observation | `thinking_discarded` | The `thinking_chunk`s delivered while segment `index` was open belong to an attempt the Run withdrew and re-issues (the request's own re-issue or its stream retry budget); carries the segment's `index`, `turn`, `group` and the withdrawn thinking `bytes` (see "Stream retry budget") |
| Provider stream boundary and retry | `stream_done` | One Provider stream completed; not a segment, turn, or Run completion signal |
| Provider stream boundary and retry | `retry_notice` | Provider retry attempt and delay: a connection retry, or any same-turn re-issue after a stream broke off without an answer (the request's own, or under the Run's stream retry budget); carries `attempt`, `max`, `delay_ms`, `next_attempt`, `outage_elapsed_ms`, `retracted_visible_output`, and `reason`. `outage_elapsed_ms` shares one awake-clock outage origin with `retry_attempt` and `wait_notice`: `connection_failed`, `dns_failed`, and `tls_failed` measure from when the failing attempt started connecting (including the wait before the first failure), `stream_interrupted` measures from when the stream drop is detected, recovery resets the clock to `0`, and non-outage retry reasons (`rate_limited`, `overloaded`, `server_error`, `head_timeout`) reset and report `0` |
| Provider stream boundary and retry | `retry_attempt` | Emitted when retry backoff ends and the next attempt starts (`attempt`, `max`, `outage_elapsed_ms`, `reason`); `attempt` and `max` count the same kind of retry as the `retry_notice` before it, a connection retry or a same-turn re-issue, and each kind counts from 1, and `outage_elapsed_ms` reads the same single awake-clock outage origin as `retry_notice` and `wait_notice` (`0` for non-outage reasons). Requires `CALLBACK_FLAG_EXTENDED_EVENTS`; does not change `run_state` |
| Provider stream boundary and retry | `wait_notice` | Kernel-managed wait-state observation (`seq`, `active`, `kind`, `elapsed_ms`, `remaining_delay_ms`, `attempt`, `max`, `reason`, `leave_recovery_note`, `outage_elapsed_ms`), using awake-clock relative milliseconds only; `outage_elapsed_ms` reads the same single awake-clock outage origin as `retry_notice` and `retry_attempt` (connect start for `connection_failed`/`dns_failed`/`tls_failed`, disconnect detection for `stream_interrupted`, reset on recovery and `0` for `service_busy`/`retrying_head_timeout`). Requires `CALLBACK_FLAG_EXTENDED_EVENTS`; does not change `run_state` |
| Tool execution observation | `tool_start` | Tool invocation identity, name, and input |
| Tool execution observation | `tool_progress` | Incremental progress text for one tool call |
| Tool execution observation | `tool_result` | Completed tool result, error flag, elapsed time, and optional successful file observations |
| Workspace modification evidence | `file_changes` | Per-file outcomes, locators, byte counts, and bounded unified diffs from one typed file-tool call or one observed `Bash` call |
| Run state and coarse progress | `run_state` | Root Run phase snapshot, per-Run transition sequence, turn/tool-call sample, and owned in-flight tool identities |
| Run state and coarse progress | `progress` | Current 1-based turn and cumulative tool-call progress sample; not a lifecycle boundary |
| Context management and accounting | `usage` | Token-usage delta |
| Context management and accounting | `context_warning` | Context-pressure thresholds and level |
| Context management and accounting | `auto_compact` | A compaction inside this Run committed: messages dropped and kept, context estimate before and after, and the pressure that asked (see "Automatic compaction inside a Run") |
| Permission-decision evidence | `permission_provenance` | Final Permission decision, canonical source, request binding, generation, and typed callback outcome |
| System prompt audit | `prompt_manifest` | The sections of the system prompt this Run sends (id, order, origin, class, SHA-256) and the prompt's SHA-256, when it differs from the previous Run's |
| Goal accounting | `goal_updated` | The Session's goal changed during this Run: its budget ran out (`budget_limited`), or the Run ended and its usage and time are on the goal; carries the whole goal as `goal->get` writes it (see "Goals") |
| Model failure detail | `model_error` | Why this Run stopped with `STOP_API_ERROR`: category, upstream code and type, displayable message, HTTP status, request id and retry guidance; exactly one, before the terminal `run_state` (see "Model failure detail") |
| Host input adoption | `input_adopted` | An input accepted by `submit_input` was appended to the Conversation before request `turn`; carries its `input_id` and receipt `sequence` (see "Active-Run input") |
| Request parameters | `request_overrides_unsent` | The `request_overrides` the Run's requests go without on the Session's route: `fields`, `protocol` and a displayable `message`, before the Run's first provider request and only when the set changed (see "Run policy, shell commands and hooks") |
| Session title | `session_title_updated` | A persisted Session's effective title changed via background auto-title or active `session_control->rename_session`: `session_id`, `title`, `display_label`, `title_source` (`"user"`, `"auto"`, or `"guess"`), and optional `usage` (`input_tokens`, `output_tokens`, `cost_usd`; present for auto-title, omitted for user rename). Requires `CALLBACK_FLAG_EXTENDED_EVENTS`; buffered in a single revision-ordered slot and delivered on the Host's thread via `session_control->poll_events` or during a Run, never from a background thread while idle |

Events describe observations, not commands. A Host may render, aggregate,
persist, or ignore them; consuming an event never drives the core execution
loop.

`on_event` is a non-durable observation stream delivered serially per
Session. A Host processes one Session's events in callback-arrival order, and
the callback is not concurrently re-entered for that Session even when events
originate from concurrent Tool workers. Different Sessions have no global
ordering and may invoke their callbacks concurrently. The stream has no common
event sequence number, cursor, replay, or exactly-once contract; only
`run_state.transition_seq` orders RunState snapshots.

From Revision 31 a Run can wait, after admission and before its first
request, for something the Session is still preparing. Its `run_state` is
then `phase: "waiting"` with `waiting_for` naming what it waits for, and
`waiting_for` is null in every other snapshot. The one reason today is
`knowledge_graph`: a Session with a knowledge-graph Tool probes TinyKG in the
background from its creation, and its first Run, a Text Run or a forked
Skill's root Run alike, waits for that probe. The
wait ends with a snapshot back in `starting`. `session_abort` during the wait
ends the Run `aborted` at once, with nothing appended to the Conversation and
no request made; the probe goes on, and a later Run uses its result. What to
show for a reason is the Host's.

`SessionCallbacksV1` is 88 bytes. Its appended `flags` word at offset 72
defaults to zero. `CALLBACK_FLAG_DIAGNOSTIC_EVENTS` (1) enables `diag_*`;
`CALLBACK_FLAG_EXTENDED_EVENTS` (2) enables the other kernel observations.
`CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` (4) lets a background sub-agent call the
Session's Host tools; without it those tools are left out of the background
sub-agent's tool list. `CALLBACK_FLAGS_ALL` is 7. The bits are independent;
unknown bits are `INVALID_ARGUMENT` at create and restore. With zero flags the
existing event kinds and encoded bytes stay the same. Python exposes
`diagnostic_events`, `extended_events` and `background_host_tools`, Node
`diagnosticEvents`, `extendedEvents` and `backgroundHostTools`; the last one
defaults to on in both. Zig and Rust set the callback flags.

Both flags provide a projection for every CoreEvent kind. Each new tagged
payload matches the `data` bytes from `core/protocol/wire.zig`; the ABI wraps
that data as `{"tag":data}`. Existing fork projection and child-event boundaries
still apply. These are the wire comparison exceptions:

| Observation | ABI behavior | Reason |
|---|---|---|
| `stream_done` | Keeps the existing `{}` payload; wire uses `null` | Preserves the default Host's bytes |
| Strings with invalid UTF-8 | Repairs invalid bytes to U+FFFD | The ABI guarantees valid UTF-8 JSON |
| `file_changes` with an invalid or truncated UTF-8 diff | Keeps only a valid prefix and clears `diff_complete` | Preserves the existing file-change completeness contract |
| `config_changed` axes other than `mode` | The Host records model, route, reasoning and directory changes after its API call | The kernel's source is `PermissionContext.setMode` |
| `session_lifecycle` | The Host records creation and closure; the typed wire projection supports both values | Session creation and destruction own that stream boundary |
| ABI `run_state`, `model_error` and `permission_provenance` | Retain their existing ABI schemas | They have no corresponding CoreEvent variant |

With extended events, a successful mode change emits `config_changed` once
from the permission context. Setting the current mode again emits nothing.
Idle events use `on_event(ctx, null, event_json)`: there is no Run identity,
and the callback's Session context identifies the owner. Events during a Run
keep their existing RunContext.

The Host calls `session_control->poll_events(session, out_error)` from its
idle loop to deliver any pending `session_title_updated` notice (from
background auto-title or active `session_control->rename_session`), newly
completed background agents, and a coalesced `tasks_changed.invalidated` when
the local ledger changed since the previous poll. Pending title updates are
held in a single revision-ordered slot under `pending_title_mutex` and
transferred out before acquiring `callback_mutex` (strictly non-nested) so a
background auto-title thread never calls `on_event` directly while idle. It
reuses the registry's completion drain; that marker is independent
of notices delivered to the model. A second unchanged poll emits nothing.
Mode changes arrive during the mutation itself. Polling starts no worker or
provider request and consumes no run id; it is a status-only call. A Run,
compact, checkpoint or other facade call in progress returns `BUSY`, including
re-entry from these callbacks. `jobs.list_tasks` remains callable in them.
Without extended events, polling succeeds without delivering events.

A rejected idle observation or an admitted poll that cannot construct its
observations returns the callback failure status and poisons the Session,
as a Run observation failure does. A mode change is already committed when
its observation is delivered. The Host may still stop background work and
destroy the poisoned Session. The Session Control table appends `poll_events`
at offset 128; Zig exposes `pollEvents`, Rust `poll_events`, Python
`Session.poll_events()` and Node `Session.pollEvents()`.

`SessionCallbacksV1.on_pending_input` is an optional function pointer appended
at offset 80. During the current synchronous Run's background-shell completion
wait, it receives the borrowed current RunContext and returns 0 for no pending
input, 1 for pending input. Any other result is a fatal callback failure and
poisons the Session. The default null preserves the existing wait behavior.
The Session checks its accepted text-input queue first, then this Host probe,
without holding the Session lifecycle lock while calling the Host. Background
workers never call it. The probe must be synchronous and only peek: it must
not consume or execute commands. Returning 1 ends the existing wait normally
with `end_turn`, leaving the pending command, later text and job notifications
for their ordinary FIFO handling. It adds no adoption or accepted-input count,
and does not request abort or backgrounding. Python `has_pending_input` and
Node `hasPendingInput` receive the Session and Run IDs and must return a bool;
their Run APIs propagate a probe exception after the kernel finishes.

`session_control.append_input(session, input, out_error)` is appended at offset
136. It accepts only `RUN_INPUT_TEXT` and `RUN_INPUT_MULTIMODAL`, using the same
validation, image capability checks and exact durable input budget as a Run.
It copies one user record while idle, updates durable accounting and, when
enabled, saves the transcript before returning. It creates no Run, provider
request or event. Validation, capability and budget refusal leave history
unchanged. Allocation failure while building the record is also atomic and
leaves the Session usable; a concurrent facade operation returns `BUSY`.

`RUN_INPUT_CONTINUE_HISTORY` (5) enters the existing `run_input` pipeline without
appending a user record. All input fields must be canonical empty and context
blocks must be absent; the per-Run date context is not appended. It preserves
ordinary admission, project rules, journal/lease, permissions, MCP/Skill
snapshots, hooks, budgets and events. Empty active history, an empty final
record, or a final assistant record still containing tool calls returns
`INVALID_STATE: NothingToContinue` before admission, without consuming the Run
ID or poisoning the Session. Tool-result resumption remains the separate core
`resumeWithResults` path. Stale Run IDs retain `STALE_RUN`; failures after
admission retain the existing Run poison boundary.

Python exposes `append_input` and `continue_history`, Node `appendInput` and
`continueHistory`; both expose the existing `set_run_policy`/`setRunPolicy` to
enable `background_job_notifications` for the probe. Zig and Rust expose the
typed append slot and the new Run input kind. A Host can append text A, execute
`run_shell`, append text B and continue once: the provider sees that order and
there is no fabricated empty user record or extra model request. Rewind and
saved-session restore preserve this history.

Successful `run_shell` history is saved only after result encoding, budget
measurement and acceptance; rejected records are removed before any save.
`persist_transcript = 0` still writes nothing. Transcript I/O retains the shared
Writer's warning plus `needs_repair` behavior: a failed save may leave disk
behind memory until a later repair, without poisoning or automatically
re-executing the shell. `transcript.read_messages` reads saved history, not a
live in-memory snapshot; this is not a disk transaction or rollback of shell
side effects.

`on_event` is mandatory in Revision 32. `run_state` is emitted for admitted-run
start, phase/tool-set/turn/tool-call changes, and terminal closure; it is not a
mirror of text or usage deltas. Its `transition_seq` starts at 1 for each Run
and advances only for emitted RunState snapshots. While the observation
channel stays usable, terminal closure is published exactly once, from the
Run's final result — an abort accepted from the `finalizing` callback is
reflected as `aborted`, a Run that never ran the loop still receives it, and a
post-admission cleanup failure closes it as `poisoned` — and it is delivered
even when tool-set observation was degraded. A Host that rejects any snapshot
(the terminal one included) fails the Run with `CALLBACK_FAILED` and poisons
the Session; a snapshot that could not be built fails it with the recorded
status (`OUT_OF_MEMORY`) the same way. No terminal snapshot is delivered after
that, and no later Run on that Session can report success. Usage remains authoritative
in the existing usage event stream.

The first event of every admitted Run, a Text Run and a Skill's Run alike, is
its `run_state` snapshot with `phase: "starting"` and `transition_seq` 1. It is
delivered on the Run's thread right after admission and before the Run sends
any provider request. A Host whose `session_abort` for a Run it has started
was answered `STALE_RUN` because the Run was not admitted yet can call
`session_abort` again from that callback: the Run then ends `aborted` and
sends no request. The Node and Python packages do this for an abort made
before admission.

Visible assistant output is bracketed by `output_segment_begin` and
`output_segment_end`. Their `index`, `turn`, and `group` match, at most one
segment is open in a Run, and `index` increases within that Run. Every
`text_chunk` belongs to the currently open segment. `thinking_chunk` is an
independent reasoning channel and never contributes to a visible segment or
final output. The closing `bytes` is the segment's UTF-8 byte count and its
disposition is authoritative:

- `commentary`: visible process output, not part of the completed answer;
- `continued`: retained pending another segment in the same `group`;
- `final`: completes the answer together with preceding `continued` segments
  in that group;
- `partial`: visible but incomplete output;
- `discarded`: rolled-back bytes that the Host must remove or ignore.

Thinking has no segment of its own, but every `thinking_chunk` arrives while
the segment of its Provider stream is open. When a Run re-issues an attempt
that showed output, `thinking_discarded` follows that segment's
`output_segment_end` (disposition `discarded`) with the same `index`, `turn`
and `group`: the Host removes or ignores the thinking delivered while that
segment was open, `bytes` in total, as it drops a `discarded` segment's text.
No other path emits it (see "Stream retry budget").

`stream_done` means only that one Provider stream ended; it neither closes nor
classifies an output segment. Hosts must not reconstruct final-output semantics
from Tool boundaries or Provider stop edges. Usage events are exact deltas and
must use checked arithmetic. Providers report a response's usage as provisional
running snapshots — Anthropic's `message_start` followed by cumulative
`message_delta` (whose counters may decrease once cached tokens are split out),
OpenAI-compatible usage objects repeated on several chunks, repeated Gemini
`usageMetadata`, and Bedrock Converse `metadata` — and AgentCore reconciles
them into a single `usage` event when the response finishes, so a Run's `usage`
events sum to the provider's authoritative per-response totals, not to the sum
or per-counter maximum of provisional snapshots.

`file_changes` is emitted once for each typed file-tool call that changed or
attempted files, and once for each `Bash` call whose observed workspace changed
or whose observation was incomplete, after the turn's Tools have completed and
before the corresponding `tool_result`. Its `id` is the Tool-use identity used
to correlate the two events. Each record carries a typed destination locator,
an optional source locator for moves, `kind`, `status`, Tool identity, agent
depth, before/after byte counts, and an optional bounded unified diff.
`rejected`, `failed`, and `no_change` records are evidence of an attempted
outcome, not claims that disk contents changed. `overflow` or `lost` makes
incomplete batch evidence explicit; an event may carry `lost` with no record
at all.

Typed file Tools report their own changes. `Bash` records come from observing
the workspace before and after a command the read-only classifier does not
accept: regular, non-ignored files below `workspace_root`, with `.git` and
other VCS metadata excluded. They describe what changed in the workspace while
the command ran, so another writer active in the same window can appear in
them. A modification is reported without a diff (`diff_complete` false) when
its previous content is unknown — always the case in a Session whose shell is
sandboxed, where the observation does not run git. In such a Session the
observation also lists and opens files through the sandbox, so a path the
sandbox hides from the command (`denyRead`) is never reported, with or without
its contents, as the new path or the old path of a change, even once the
command has deleted or moved the file. A call the observation could not cover
— a workspace too large to list, a listing that could not read every
directory, a changed file the sandbox would not open, a command that moved to the background or was started with
`run_in_background` — carries `lost`.

Core file-change evidence may retain arbitrary file bytes, but AgentCore's JSON
boundary publishes `unified_diff` only as valid UTF-8. A diff whose only
invalidity is an incomplete trailing code point is shortened to its complete
UTF-8 prefix; any other non-UTF-8 diff is omitted. Both cases set
`diff_complete` to false while preserving the record, locator, outcome, byte
counts, and batch completeness flags. This normalization affects only the
serialized AgentCore observation and does not mutate Core-owned evidence.

`output_segment_begin` and `output_segment_end` are additive ABI-v1 observation
tags. Older Hosts decode them through the `unknown` observation path; no C ABI
layout, function table, or ABI revision change is involved.

`file_changes` is likewise an additive ABI-v1 observation tag. Its JSON bytes
are borrowed only for the synchronous callback; the Zig SDK decoder returns an
owned typed value. Older Hosts retain the event through the `unknown` path.

`thinking_chunk` is an additive ABI-v1 observation event. An older Host may
decode it through the `unknown` observation path and ignore or retain it in
accordance with the forward-compatibility rules above. `thinking_discarded`
(Revision 28) is additive in the same way; a Run whose budget is zero never
emits it.

`tool_result.file_refs` is an optional Revision 28 observation field. It is
present only for successful selected built-in file-tool executions and contains
at most 32 entries. Each entry has one locator union (`workspace_path`,
`absolute_path`, or `uri`), an open-ended bounded `kind` string, a bounded
title, and an optional range whose `start`/`end` each contain 1-based `line`
and UTF-16 `column` positions (half-open). The v1 limits are 4096
bytes per path, 8192 bytes per URI, 256 bytes per title, and 64 bytes per kind.
The field is evidence only: the Host decides whether and how to open a target;
an absolute locator does not grant authorization. Failed, denied, rejected,
unobserved, or unavailable executions do not emit write-class references.

## Contract

`metask_agentcore_get_api` is the only discovery symbol. Argument 1 preserves
the base Revision 40 tables, including the exact 72-byte Session table.
Argument `METASK_AGENTCORE_ABI_V1_EXTENSIONS` (`0x00010001`) explicitly requests
optional table tails. Both roots retain ABI version 1 and revision 40. A new SDK
tries the extension profile first, then falls back to argument 1 if unavailable;
a revision 40 Host using only the base profile can still discover argument 1.
ABI v1 exposes
opaque Runtime, Session, and Skill-catalog handles, synchronous typed Runs,
abort, built-in and synchronous Host tools, tagged CoreEvent JSON, and
synchronous Host UI JSON.
Runtime copies Host tool metadata and callback references and must outlive every
Session. The Host retains ownership of each Host tool `ctx` and keeps it valid
until Runtime destruction succeeds. Session owns provider credentials,
workspace inputs, tool selection, Conversation, permission memory, jobs, and
Run state and an optional retained catalog snapshot. Session callback
descriptors are copied at creation; the Host retains
their `ctx` and keeps it valid until Session destruction succeeds.

### Runtime settings

Revision 30's `RuntimeConfigV1.settings` hands the library the process
settings a Host resolves at startup: where the library logs, its state root,
the model price table, the install layout and the SIGPIPE policy. The library
keeps these in its own copy of `packages/base` and `context_caps`, which a
Host that links the library has no other way to reach. Null leaves them as
the library resolves them from the environment.

They are process-wide, not per Runtime. The first `runtime->create` that
passes settings validates every field, then applies them before anything else
in that create, so before the library creates any I/O or writes any log line;
they stay applied if that create then fails for another reason. A later create
may pass equal settings, and different ones are `INVALID_ARGUMENT` that change
nothing. A create that fails on its settings applies none of them.

`RuntimeSettingsV1` (136 bytes):

| Offset | Field | Contract |
|---:|---|---|
| 0 | `struct_size` | exactly 136 |
| 4 | `log_level_code` | `LOG_LEVEL_FROM_ENVIRONMENT` (0) keeps `METACODES_LOG`; `DEBUG` 1, `INFO` 2, `WARN` 3, `ERROR` 4 set the default level |
| 8 | `log_modules` | empty, or comma-separated `module:level` entries (`debug`, `info`, `warn`, `error`) that override the default level per module; requires a nonzero `log_level_code`; at most `MAX_LOG_MODULES_BYTES_V1` (4096) bytes |
| 24 | `log_file` | empty keeps `METACODES_LOG_FILE`; otherwise an absolute path opened for appending (created 0644); a file the library cannot open is `INVALID_ARGUMENT` |
| 40 | `state_dir` | empty resolves the state root from the environment; otherwise the absolute state root, which also holds the learned context caps. A state root the process already resolved differently is `INVALID_ARGUMENT` |
| 56 | `model_prices` | nullable array of `ModelPriceV1`, borrowed for the call and copied |
| 64 | `model_price_count` | at most `MAX_MODEL_PRICES_V1` (256); zero installs no configured price |
| 72 | `log_stderr_code` | `LOG_STDERR_ALLOWED` (0) or `LOG_STDERR_SUPPRESSED` (1), which keeps the library's log off stderr while a Host draws on the terminal |
| 76 | `install_layout_code` | `INSTALL_LAYOUT_DEVELOPMENT` (0) or `INSTALL_LAYOUT_RELEASE` (1), which looks for bundled executables (ripgrep) beside the executable before `PATH`; a layout the process already resolved differently is `INVALID_ARGUMENT` |
| 80 | `signal_policy_code` | `SIGNAL_POLICY_DEFAULT` (0) or `SIGNAL_POLICY_SIGPIPE_IGNORED` (1): the Host declares SIGPIPE ignored for the process, and every `std.Io.Threaded` the library creates keeps it ignored instead of installing std's handler, and destroying a Runtime leaves it ignored. It must come with the first create: once the library has created I/O without it, the declaration is `INVALID_ARGUMENT`. It cannot be withdrawn |
| 84 | `telemetry_code` | `TELEMETRY_OFF` (0) records nothing. `TELEMETRY_ON` (1) does what the CLI does: each Run records its spans in the Session's transcript directory (`METACODES_SPANS=off` turns that off), and the process starts the OTLP exporter that the `OTEL_*` environment variables configure (no exporter when none is set) |
| 88 | `kg_service_executable` | empty never starts a knowledge-graph service. Otherwise the absolute path of an executable that serves `<exe> --state-dir <root> kgd`, as the `metacodes` CLI does: a Session that selected a KG tool and finds the install's TinyKG service down provisions and starts it with this executable, as the CLI starts it with its own. `METACODES_KG_AUTOSTART=0` and an explicit `METACODES_KG_URL` still turn it off. A relative path is `INVALID_ARGUMENT` |
| 104 | `writer_product` | empty defaults to `"metacodes-agentcore"`; otherwise UTF-8 product identifier of at most `MAX_WRITER_PRODUCT_BYTES_V1` (128) bytes without control characters, written to saved sessions' `meta.json` `writer_product` field ([doc/SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md)) |
| 120 | `sessions_dir` | empty resolves, in this order: `METACODES_SESSIONS_DIR`; `$METASK_HOME/sessions` when `METASK_HOME` is set (an absolute path; a relative or unsupported verbatim one leaves no sessions root); the state root when `state_dir` or `METACODES_HOME` names one; otherwise the shared default `~/.metask/sessions` (`%USERPROFILE%\.metask\sessions` on Windows), into which `runtime_create` copies the sessions under `<state root>/projects/` once, leaving the originals in place, and which falls back to the state root with one warning when it cannot be written ([SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md)). A non-empty value is the absolute root for saved sessions (`<sessions root>/projects/<cwd hash>/<session id>/`, including `meta.json`, `transcript.jsonl`, `session.lock`, `spans.jsonl`, active-run journals, and session `tool-results/` artifacts). A sessions root the process already resolved differently is `INVALID_ARGUMENT`. Product config, credentials, MCP settings, `models.toml`, learned context caps, TinyKG, and memdir remain under `state_dir` |

`ModelPriceV1` (72 bytes) is `{struct_size, reserved0, model, input_per_mtok,
output_per_mtok, cache_read_per_mtok, cache_write_per_mtok, reserved[2]}`
with the prices as IEEE doubles in USD per million tokens at offsets 24, 32,
40 and 48. `model` is non-empty UTF-8 of at most
`MAX_MODEL_PRICE_MODEL_BYTES_V1` (256) bytes, matched case-insensitively and
also against a model named with a leading `provider/` segment, as
`config.json`'s `model_prices` is. Every price is finite and non-negative.

An explicit `state_dir` also supplies the Session workspace's state root,
including team files and workspace-scoped durable stores. New and restored
Sessions use the same override. Without it, a Session workspace's state root is
`METACODES_HOME` only when the process root was itself resolved from
`METACODES_HOME`: the process resolves its root once, on first use, and a Session
does not re-read the variable. Otherwise, including when `METACODES_HOME` was set
after that first resolution, it is `workspace_home/.metacodes`. The install record
and `$HOME/.metacodes` fallbacks of the process root do not reach a Session: a Host
that wants a Session root other than these sets `RuntimeSettingsV1.state_dir`.
When `METACODES_HOME` is set and the process cannot resolve its state root from it
(a relative path, or a Windows verbatim path), Session creation and restore are
refused with
`STATUS_INVALID_STATE`, and the message names `METACODES_HOME` and the cause. No
Session falls back to `workspace_home/.metacodes` in that case.

After applying settings the library writes one `info` line for module
`agentcore`, `runtime settings applied`, so a Host can see its log
configuration take effect. `telemetry_code` is process-wide like the rest:
a Runtime created while it is `TELEMETRY_ON` holds the process exporter until
it is destroyed, as the CLI's App does, and its Sessions record spans only
when they persist a transcript (`persist_transcript = 1`); an ephemeral
Session has no directory to record into.

On POSIX Hosts, when the process starts with `SIGIO` set to its default or
ignored disposition, the library keeps a no-op `SIGIO` handler installed so
internal I/O cancellation stays active across overlapping Runtime lifetimes.
That handler remains installed after all Runtime instances are destroyed
(it is not restored to default or ignored), so Hosts must not unload the
dynamic library while the process continues running. A custom `SIGIO` handler
installed by the Host (including one with `SA_RESTART`) is preserved as-is;
do not set `SA_RESTART` on a Host-installed `SIGIO` handler, or cancellation
and connect timeouts will fail to wake blocking I/O reads and writes.

`SessionHostConfigV1.permission_mode_code` is the Session's default
permission mode. The header lists each code's canonical name (`default`,
`acceptEdits`, `auto`, `dontAsk`, `bypassPermissions`) and the spellings a
Host accepts from people: snake_case, hyphens for the underscores, the
historical `prompt` and `bypass`, and `full_access` (`full-access`) for code 5.
The Zig SDK's `PermissionMode.parseName` and `canonicalName`, Python's `permission_mode_code`, Node's
`permissionModeCode` and Rust's `permission_mode_code` implement those rules,
and shared contract cases hold the SDKs and CLI to the kernel's own parser.
Python and Node Session construction and permission-mode updates use the same
parser as their public lookup helper. The kernel's strict parser, `--permission`
and `permissions.defaultMode` accept `full_access` and `full-access` as well.
Unknown Session names raise `ValueError` in Python and `Error` in Node.

`tests/contract/abi/permission_modes.tsv` lists the name, kernel `parseName`
code, kernel `parseStrict` code, Python/Node code and canonical name; zero means rejection.
The kernel test checks the strict parser's string literals against this fixture
so a new alias requires new shared evidence. Python also checks its mirrored
constants, structure sizes, alignment and field offsets against
`tests/contract/abi/agentcore_h.txt`, including the Runtime table's spawn locks.

### Process-plugin Runtime configuration

Revision 32 uses one `runtime->create(runtime_config, plugin_config,
out_runtime, out_diagnostic)`. The Runtime config is required; the plugin
config is nullable. Null and an empty, well-formed `RuntimePluginConfigV1`
create equivalent no-extra-plugin generations. Descriptor arrays and path
bytes are borrowed only until the call returns. A successful Runtime owns an
immutable copy of all published plugin/tool state, while a failed call
publishes no Runtime.

`RuntimePluginConfigV1` accepts at most 64 `ProcessPluginSourceV1` records and
at most 1024 Host stream tools subject to the Runtime-wide tool ceiling. Each
source has an absolute UTF-8 package root and one exact layer code:
`BUILTIN`, `PERSONAL`, `PROJECT`, `SESSION`, or `MANAGED`. Higher layers win for
the same PluginId; duplicates at one layer, invalid dependencies, contribution
collisions, relative paths, symlinked package roots, malformed/reserved fields,
or any strict manifest/process/handshake failure reject Runtime creation. A
non-empty process source set fails closed on Windows in process protocol v1.

### Host byte-zero Tool Result streaming

`HostStreamToolV1` is a distinct descriptor rather than optional fields on
`HostToolV1`; one tool therefore cannot inhabit both the completed-buffer and
streaming states. The descriptor metadata is borrowed only during Runtime
creation and copied into the immutable Runtime. Its `ctx` remains Host-owned
until Runtime destruction succeeds.

For each admitted invocation AgentCore creates a private Session spool before
calling `execute_stream`. The callback receives one synchronous, borrowed,
write-only `HostResultSinkV1`. It may call `write` sequentially with arbitrary
byte slices, including empty slices, but must not retain the sink, use it from
another thread, or call it after `execute_stream` returns. AgentCore alone owns
commit and rollback authority. The sink reports exact `HOST_SINK_*` status:
aborted, over the 128 MiB artifact maximum, failed I/O, and closed are latched,
so later writes and an attempted successful return cannot hide an earlier
failure.

`HOST_OK` requires a known non-zero media code, canonical empty detail, and a
healthy sink. AgentCore spools even small results. After publication, the
Conversation receives the complete payload inline when it is valid UTF-8 and
fits both the per-result and turn budgets. Otherwise the model receives a
content-addressed envelope with the artifact ID, SHA-256, length, media type,
and a bounded preview. `ReadArtifact` returns the original bytes, using base64
for chunks that are not valid UTF-8. If publication fails and AgentCore can
retain the result inline, it replaces each invalid byte with U+FFFD before
applying the budgets. No temporary or machine-local path enters model input.
`ReadArtifact` is frozen into the Session tool directory before the first
provider request, preserving the prompt-cache prefix.

`HOST_FAILED`, `HOST_REJECTED`, `HOST_FATAL`, malformed status/media/detail,
callback errors, cancellation, and sink failures discard every partial byte
and publish no CAS object. Failure/rejection detail follows the existing
bounded UTF-8 ownership contract and is released exactly once; success detail
is illegal. A callback should stop producing immediately after a non-OK sink
status. `session_run_input` remains the callback quiescence boundary.

Each contributed provider name is the reversible namespaced global tool name,
is classified as native `execute`, and remains subject to Session selection,
Permission, budget and abort. Permission identity uses the existing public
`host` namespace plus a non-zero 32-byte binding derived from plugin id,
version, pinned executable SHA-256, global tool name and validated reserialized
input schema.
The binding—not the display name alone—enters Permission provenance and
checkpoint authority resolution. Process tools deliberately have no
`allow_session`/`deny_session` candidate in revision 40, so a Host may answer
only the offered one-shot choices unless an independent native rule decides
first. Changing executable/package/schema authority invalidates a restored
binding instead of silently reauthorizing the new implementation.

The child protocol, empty-environment behavior, entrypoint containment/hash
checks, handshake, framing, timeout/output caps, process-group cancellation and
reaping rules are normative in `PLUGIN_PROCESS_PROTOCOL.md`. This ABI is a
configuration path into that kernel-owned executor; it does not turn the child
into a Host callback or expose a raw kernel pointer.

One Session accepts one active Run at a time. A successful Run returns to idle
and the Host may start another Run on the same stateful Conversation. `Status`
describes whether the ABI call itself succeeded. `StopReason` is meaningful
only when `session_run_input` returns `METASK_AGENTCORE_STATUS_OK` and is one of `end_turn`,
`max_turns`, `aborted`, `tool_error`, `api_error`, `tool_loop`,
`checkpoint_budget_exhausted`, `checkpoint_resource_limit`, `budget`, or
`backgrounded`. `budget` (9) is a Run that reached the cost budget of the
Session's run policy and `backgrounded` (10) a Run the Host asked to stop
through `request_background` (see "Run policy, shell commands and hooks");
both leave the Session usable for the next Run. `checkpoint_budget_exhausted`
and `checkpoint_resource_limit` are
the public durable-budget terminals
`METASK_AGENTCORE_STOP_CHECKPOINT_BUDGET_EXHAUSTED` and
`METASK_AGENTCORE_STOP_CHECKPOINT_RESOURCE_LIMIT`; their detailed outcome is
also reported through `RunResultV1.checkpoint_outcome_code` and result flags.
The Core `stalled` stop (the stall gate ended a run whose tool rounds kept
returning nothing new) is a controlled breaker stop and is reported as
`tool_loop`. The Core `max_tokens_exhausted` stop (the provider still cut the
output at its max-token limit after the last allowed continuation, or cut the
arguments of its tool calls in four turns in a row) is a provider outcome and is reported as `api_error`. Its terminal RunState is
`failed`, text that was cut arrives as an output group that ends `partial`
(text before cut tool calls ends `commentary`, as before any tool call), and
the Session stays usable for the next Run. Internal `suspended`, `backgrounded`, and a raw unprojected Core `budget` stop
remain unrepresentable in v1. If one of those internal states reaches the
facade it is a contract failure, not an additional public stop code. Because
the stateful Run may already have committed Conversation changes, that failure
poisons the ABI facade and subsequent Run or abort calls return
`METASK_AGENTCORE_STATUS_INVALID_STATE`; destroy remains valid.

The synchronous `session_run_input` return is a quiescence boundary: every callback
started for that Run, and every paired release callback for its Host-owned
outputs, has completed before the call returns. Callbacks from the next Run on
the same Session therefore cannot overlap callbacks from the completed Run.
The facade keeps the Session call gate through result/diagnostic publication;
an overlapping Run or destroy returns `METASK_AGENTCORE_STATUS_BUSY`. Releasing that gate is
the completion linearization point, after which the completed call no longer
reads Session storage and destroy may free it. Matching `session_abort` bypasses
this gate so it can remain useful while the synchronous Run is active.
That exception permits overlap only with the matching Run. It does not permit
any later Session call to overlap an in-flight abort call.

`run_id` is a non-zero `uint64_t` Run identifier assigned by the Host and
scoped to one Session. Each admitted Run must have a `run_id` strictly greater
than that of the previously admitted Run in the same Session. Values need not
be contiguous, and different Sessions may use the same values. An admitted
`run_id` is consumed even if that Run is later aborted or fails during
execution; it must never be reused or wrapped. Rejection before admission never
advances the Session's last admitted `run_id`. An otherwise valid proposed
value strictly greater than the last admitted ID therefore remains available
for retry; zero and stale values do not become valid through retry. After
admitting `UINT64_MAX`, the Session cannot admit another Run and the Host must
create a new Session.

Every per-Run callback receives a borrowed `metask_agentcore_run_context_v1`. Its `session`
is the original public Session handle, its `run_id` is the admitted Run ID, and
its non-empty `session_id` is stable for that Session's lifetime and distinct
from every other live Session. The context and its `session_id` bytes are valid
only until that callback returns. A Host that retains identity must deep-copy
the bytes; pointer identity across callbacks is never promised. A shared Host
registry must bind the first observed ID and compare all later IDs atomically
under the same per-Session lock. A missing/invalid ID, unknown Session handle,
wrong active Run ID, or binding mismatch is a fatal callback-channel failure.

`RunContextV1.job_id` is a `bytes_view` at offset 40, after `session_id`. It is
empty for every callback except a Host tool `execute` (and
`execute_stream`) called by a background sub-agent: there it is the agent job's
`id`, the same string `jobs->list` reports for that job. Its bytes have the same
lifetime as the context. A Host that uses a Host tool's context for identity
treats an empty `job_id` as a call from the Run's own path.

Run admission is the `run_id` lifecycle boundary. Validation failures
(`METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` /
`METASK_AGENTCORE_STATUS_RESOURCE_LIMIT`) and admission failures
(`METASK_AGENTCORE_STATUS_BUSY` / `METASK_AGENTCORE_STATUS_STALE_RUN`) do not
mutate the Conversation or consume `run_id`. Skill materialization occurs
after admission but before Conversation mutation: failure there consumes
`run_id`, cleans the activation, and returns the Session to idle. Once
Conversation mutation or provider/tool execution begins,
`METASK_AGENTCORE_STATUS_OUT_OF_MEMORY`,
`METASK_AGENTCORE_STATUS_CORE_ERROR`,
`METASK_AGENTCORE_STATUS_CALLBACK_FAILED`, or
`METASK_AGENTCORE_STATUS_INTERNAL_ERROR` poisons the Session because execution
may have committed Conversation changes or external side effects. Subsequent
Run and abort calls then return `METASK_AGENTCORE_STATUS_INVALID_STATE`;
destroy remains valid. `METASK_AGENTCORE_STATUS_OK`, including a terminal
`METASK_AGENTCORE_STOP_ABORTED`, returns the Session to idle. A too-late abort
also leaves the already-idle Session reusable.

Durable pre-admission uses exact canonical records that are available without
effects: a Text prompt or a typed Skill invocation record. Skill body
rendering can read files or execute admitted shell injection, so it remains
after Run admission. Its exact durable delta is reconciled atomically before
Conversation mutation; input-cap excess becomes a resource-limit terminal and
insufficient durable capacity becomes budget-exhausted. AgentCore never moves
materialization or shell execution before admission merely to estimate bytes,
and it does not reserve the entire configured input cap for every Skill.

Given a valid Session handle, the poisoned-state check takes precedence over
remaining `session_run_input` and `session_abort` argument validation. ABI v1 does
not define status precedence when multiple other input or admission errors are
present in the same call.

ABI v1 provides no in-place recovery or mutation of a poisoned Session. The
Host must destroy that physical handle. Revision 32 checkpoint/restore creates
a new handle from a previously exported committed checkpoint; it does not
reconstruct state that was never successfully exported or resume an active
Run.

When facade poison occurs after Core has returned to an inspectable idle state,
`session_describe` succeeds and reports lifecycle `poisoned`; it must not report
`idle`. An active ordinary Session activity makes `session_describe` return
`METASK_AGENTCORE_STATUS_BUSY`, so a successful Revision 32 description does not
emit lifecycle `busy`.

An active background shell job alone does not block `session_describe`,
`goal->get` or `team->describe`. These reads retain the idle facade and
committed-state lease, so an overlapping Run, compact, mutation or checkpoint
still returns `BUSY`. They leave the jobs running and do not consume their
notifications. Explicit checkpoint export still refuses active shell jobs.
In-flight provider cancellation also retains its existing busy boundary.

A checkpoint is resumable model state, not a raw transcript archive. Before
compact it contains the complete Conversation. After compact it contains the
summary plus active messages and omits the hidden raw prefix already replaced
by that summary. Restore materializes the summary as a leading assistant
message of the Conversation, and requests send it as leading user text, exactly
as the live Session does after compaction, so continued Runs and later
compaction preserve the same model-visible state.
The checkpoint `max_messages` limit counts that materialized summary as one
message in addition to the encoded active-message count.

Conversation blocks are encoded with tag bytes `1=text`, `2=tool_use`,
`3=tool_result`, `4=thinking`, `5=image`, `6=reasoning_item`. An image block
carries two encoded strings, `media_type` then base64 `data`; raw image bytes
never enter the envelope, so every string still satisfies the UTF-8 validation
rule. A reasoning-item block also carries two encoded strings, the owning
`model` then the provider's verbatim item JSON (UTF-8 by construction: it is
the server's own wire text). Tags `5` and `6` are additive extensions:
checkpoints written before them decode unchanged, while an older reader that
encounters either fails closed with `Corrupt` instead of silently dropping
model-visible image content or provider reasoning continuity.

Tag `7` is permanently reserved and never written. It carried the document
block of the withdrawn first-class PDF input; a checkpoint containing one is
intact rather than damaged, so decoding reports `UNSUPPORTED` (schema this
build no longer supports) rather than `CORRUPT`, which would send a Host
hunting for storage faults. Integrity is established first: the block is
stepped over through the hasher in its revision-16 layout, the digest is
verified, and only then is `UNSUPPORTED` reported — a damaged file whose bytes
merely read as tag `7` still reports `CORRUPT`. The tag stays reserved because any build that ran
that revision could have written one, and reusing `7` for a different block
would silently misread those files.
Hosts that require verbatim historical audit must persist the event/transcript
stream separately. This projection is what allows compact to reduce durable
usage for a near-hard Session.

On a usable Session, `session_abort` requires a non-zero `run_id`; zero returns
`METASK_AGENTCORE_STATUS_INVALID_ARGUMENT`. While a Run is active, its exact `run_id`
requests cooperative abort and any other value returns
`METASK_AGENTCORE_STATUS_STALE_RUN`. While the Session is idle, the most recently admitted
`run_id` returns `METASK_AGENTCORE_STATUS_TOO_LATE` and any other value returns
`METASK_AGENTCORE_STATUS_STALE_RUN`. A poisoned Session returns
`METASK_AGENTCORE_STATUS_INVALID_STATE` regardless of the supplied ID.

### Model failure detail

`STATUS_OK`, `STOP_API_ERROR` and an empty diagnostic keep their meaning: the
call succeeded and the Run failed on the model. Every Run whose
`RunResultV1.stop_reason_code` is `STOP_API_ERROR` also delivers exactly one
`model_error` observation event, through its own `on_event` call and before its
terminal `run_state`, so a Host that has the result has the reason. No other Run
delivers one: a failed attempt that a retry recovered from reports nothing, and
a budget stop that outranks the loop's stop reports `STOP_CHECKPOINT_*` as
before. A Host that rejects the event fails the Run with `CALLBACK_FAILED`, like
any other observation.

`model_error` is an additive observation tag. It adds no C layout, function
slot or revision, and an older Host decodes it through the `unknown` path.

```json
{"model_error":{"run_id":7,"category":"rate_limited","code":"insufficient_quota",
 "type":"insufficient_quota","message":"You exceeded your current quota",
 "http_status":429,"request_id":"req_1","retry":"unknown","retry_after_ms":null,
 "attempts":1,"truncated":false,"synthetic_message":false,"elapsed_ms":340}}
```

| Field | Meaning |
| --- | --- |
| `run_id` | The Run, equal to the callback's `RunContextV1.run_id` |
| `category` | One of the closed set below |
| `code` | The upstream's most specific identifier, verbatim up to the limit: `error.code`, else Gemini's `error.status`, else a numeric code in decimal, else `error.type`. Null if it sent none |
| `type` | The upstream's `error.type`, or null |
| `message` | Safe to display (see below). Never empty |
| `http_status` | The final response's status: the failing one, or 200 for a failure inside an accepted stream. Null when no response head arrived |
| `request_id` | From `x-metask-request-id`, `request-id`, `x-request-id`, `x-goog-request-id`, `x-amzn-requestid` or `x-ms-request-id`, in that order, else the error body's `request_id`. Null if none |
| `retry` | `retryable`, `not_retryable` or `unknown` |
| `retry_after_ms` | The failing response's `Retry-After`, when it sent one |
| `attempts` | Physical attempts of the request that failed, AgentCore's own retries included: connection retries and same-turn re-issues alike (see "Stream retry budget"). 0 means nothing was sent to the model, and only with `http_status` null (an input left out for its size, see "Automatic compaction inside a Run") |
| `truncated` | A string above was cut at its size limit |
| `synthetic_message` | `true` when `message` was synthesized locally rather than taken from an upstream JSON `message` or non-empty plain-text body |
| `elapsed_ms` | Awake-clock milliseconds elapsed across the failing request and its retries (system sleep excluded) |

`category` describes the failure, from transport facts and the provider's
technical error types: `authentication` (401), `permission` (403),
`payment_required` (402), `not_found` (404), `invalid_request` (other 4xx and
3xx; redirects carry `code: "endpoint_redirect"`, and malformed endpoint URLs
rejected before sending carry `code: "invalid_endpoint_url"`), `context_window`,
`rate_limited` (429), `overloaded` (503, 529),
`server_error` (other 5xx), `timeout` (408, 504, 524, and AgentCore's own head and
body idle limits, carrying `code: "response_head_timeout"` and
`code: "response_body_timeout"`), `connection` (no response head),
`stream_interrupted` (an accepted stream dropped, died or ended without saying
how it stopped), `output_limit` (`max_tokens_exhausted`, the one
`STOP_API_ERROR` that is not a failed request), `unexpected_html` (an HTML web
page or captive portal returned where an API response was expected, carrying
`code: "html_response"` and zero automatic retries) and `unknown`.

When a request fails locally before any HTTP response head arrives, AgentCore
sets `http_status` to null and populates `model_error.code` with one of these
transport or setup identifiers (leaving ABI revision 40 unchanged):

| `code` | `category` | `retry` | Meaning |
| --- | --- | --- | --- |
| `dns_lookup_failed` | `connection` | `retryable` | DNS resolution failed for the endpoint host name |
| `connection_refused` | `connection` | `retryable` | The target address or port actively refused the TCP connection |
| `connection_blocked` | `connection` | `not_retryable` | Outbound socket or connection setup was blocked by OS permissions, a local firewall, or sandbox rules |
| `network_resources_exhausted` | `connection` | `not_retryable` | Local file descriptors or socket buffers were exhausted before opening the connection |
| `endpoint_unreachable` | `connection` | `retryable` or `not_retryable` | The endpoint could not be reached before a connection was established (routing, timeout, interrupted pending handshake, or unsupported address family/protocol) |
| `connection_interrupted` | `connection` | `retryable` | An established connection dropped while sending the request or waiting for response headers |
| `tls_handshake_dropped` | `connection` | `retryable` | The encrypted connection disconnected while TLS was being established (socket read/write error, peer close, or proxy `CONNECT` tunnel drop) |
| `tls_handshake_failed` | `connection` | `unknown` | TLS setup failed without a transport disconnect (network/proxy handshake interference or server X.509 certificate verification failure) |
| `tls_certificate_failed` | `connection` | `unknown` | Local trusted-certificate bundle loading or positively identified certificate verification failed |
| `proxy_unreachable` | `connection` | `retryable` or `not_retryable` | The HTTP proxy configured by `HTTPS_PROXY`, `HTTP_PROXY` or `ALL_PROXY` could not be reached (proxy URL and credentials redacted) |
| `invalid_proxy_url` | `connection` | `not_retryable` | The configured HTTP proxy address has an invalid format (proxy URL and credentials redacted) |
| `invalid_endpoint_url` | `invalid_request` | `not_retryable` | The endpoint URL syntax or scheme is invalid before sending |

A response the provider accepted (HTTP 200) and then ended without completing an
answer is a model failure too: a refusal, a safety or content filter, a paused
server turn, a context window that filled mid-answer, a malformed tool call or
output, or a cancelled response. Its Run stops with `STOP_API_ERROR`, its last
output segment is `partial`, nothing of that response enters the Conversation,
and none of its tool calls is committed or gets a result (a read-only call may
already have been prefetched). Its `model_error` reads:

- `code`: the provider's own stop identifier, verbatim (`refusal`,
  `content_filter`, `SAFETY`, `malformed_tool_use`, ...; [API.md](API.md#why-a-model-turn-failed)
  lists every identifier recognized per protocol). A refusal OpenAI sends
  through its dedicated refusal field has no such identifier and reports
  `refusal`. An unrecognized stop identifier is accepted as a completed answer,
  except when a tool call's arguments are not valid JSON: that reports
  `malformed_tool_call`. So does a Run whose model wrote an incomplete tool call
  into its reasoning or answer four replies in a row
  ([API.md](API.md#why-a-model-turn-failed)); those replies stay in the
  conversation.
- `message`: the provider's explanation when it sent one (OpenAI's refusal text,
  Anthropic's `stop_details.explanation`, Gemini's `finishMessage` or
  `blockReasonMessage`), else a sentence of AgentCore's own.
- `category`: `context_window` for a full context window, otherwise `unknown`;
  `retry` is `not_retryable` and `http_status` is 200.

A chat endpoint that names a failure of its own as the finish reason
(`insufficient_system_resource`, `aborted`, `network_error`, `error`) is handled
as a failure inside the stream instead, with that `code` and the usual retry rules.

AgentCore implements no billing, balance, quota or access rules. It does not
read meaning into `code`: the business answer is the Host's to draw from `code`
and `message`, and a code no release has seen passes through unchanged. Do not
branch on `category` for those decisions. An insufficient balance arrives as
402 on one provider, 429 on a second, and 400 or a stream frame on others, and
the category follows the status while `code` carries the fact.

`retry` is what AgentCore can stand behind for sending the same request again. A
server-sent `Retry-After` makes it `retryable`. A 408, 429 or 5xx is `retryable`
only when the upstream's code and type are absent or name a technical condition
(`rate_limit_error`, `overloaded_error`, `server_error` and the like); any other
code makes it `unknown`, because a 429 can be a burst limit or an exhausted
quota and only that code tells them apart. Other 4xx and 3xx are
`not_retryable`. An error frame is `retryable` or `not_retryable` when both its
identifiers are recognized and `unknown` otherwise.

All strings are bounded and sanitized before they reach the event: `code` and
`type` and `request_id` at 128 bytes, `message` at 1024, cut on a UTF-8 boundary
and flagged by `truncated`; control bytes, C1 codes and invalid UTF-8 are
flattened to spaces. The credential the request carried is masked wherever it
appears in `code`, `type`, `message` or `request_id`, including a redirect's URL
(a URL too long to keep whole is not reported at all), as are values
of recognizable shape (`sk-`, `AIza`, `eyJ`, `Bearer …`, and `api_key=`,
`token:`, `password=` and similar pairs), each replaced by `[REDACTED]`.
The patterns are defence in depth, not a proof that a provider's free text holds
no sensitive data. AgentCore keeps only the credential's length and hash for this
comparison, never a copy, so `update_credential`'s erasure guarantee holds.

The detail belongs to the Run that recorded it. Concurrent Runs on other
Sessions, other threads' subagents, and a subagent nested in this Run's tool call
each write their own, and a model-invoked fork's failure stays that tool's
result. A Skill invocation in its own context is the Run, so its failure is.

### Stream retry budget

A provider stream can break off after its response head was accepted: the
connection stalls past the body idle limit, drops, or ends before the stream
reports how it stopped. A reasoning model streams thinking first, so in
practice the failed attempt has nearly always shown something already.

**Every model request re-issues once by itself** (#461), whatever the
options: when its accepted stream broke off without an answer and the failed
response had not started a tool call, the Run discards everything the attempt
produced and sends the identical request again, to the same provider, wire,
model and binding. The allowance is the request's, not the Run's: each turn's
request has its own, so an earlier turn's re-issue never uses up a later
one's. A failed response that started a tool call, even one whose arguments
were still streaming when the connection ended, is not re-issued under it.

`RunOptionsV1.stream_retry_budget` (Revision 28, #452) lets the Host grant the
Run more: it is how many further times the Run may re-issue a request whose
accepted stream broke off without an answer, after output was shown and after
a started tool call too. Zero, the value of a zeroed `RunOptionsV1`, grants
nothing beyond each request's own re-issue. A value above
`MAX_STREAM_RETRY_BUDGET_V1` (8) is refused with `RESOURCE_LIMIT`, and a
nonzero `reserved0` beside it with `INVALID_ARGUMENT`, both before admission:
the Run id stays reusable and nothing is sent.

- **What qualifies.** Only a connection that gave no answer: a stalled stream,
  a dropped connection, or a stream that ended before its stop report. An
  error the server declared inside the stream (an Anthropic error frame, an
  OpenAI chat or Gemini `error` object, a Responses `response.failed`) is an
  answer, and a local failure to read the stream (such as a line past the
  16 MiB SSE line limit) would recur; neither is re-issued. Abort,
  a context-window refusal (its own recovery) and the checkpoint budget keep
  their paths.
- **How many.** A request uses its own re-issue first, then the budget. The
  budget is the Run's, across all its turns. A request whose own re-issue was
  spent on an attempt that showed nothing has no second one: a silent and a
  visible failure of the same request share it. Each re-issue is the
  identical request, byte for byte, with its own connection retries (the same
  limit and backoff as the first attempt's).
- **What the Host sees.** When an attempt is re-issued, its segment closes
  `discarded` as on any stream error; if it delivered thinking,
  `thinking_discarded` follows with that segment's `index`, `turn` and `group`
  and the thinking `bytes` it delivered; then `retry_notice` reports `attempt`
  as the number of this request's streams that broke off so far, this one
  included, `max` as the most attempts the request may make (the first, its
  own re-issue, and what is left of the budget), and `delay_ms` as the backoff
  (1000 ms before the first re-issue, then 3000 ms for later ones) the Run
  waits before sending the re-issue. An abort during that wait ends the Run
  `STOP_ABORTED`, and nothing more is sent. The `run_state` phase is
  `retrying` until the next attempt's stream opens, and its output arrives in
  a new segment (the next `index`, the same `group`). A Host removes or
  ignores everything the withdrawn attempt showed: the segment's text and the
  thinking `thinking_discarded` names. An attempt that showed nothing still
  emits `retry_notice`, transitions `run_state` to `retrying`, and waits the
  same 1000 ms / 3000 ms backoff (with no `thinking_discarded`). The last
  attempt, once the request's re-issue and the budget are spent, closes
  `discarded` and the Run ends with `STOP_API_ERROR` and its `model_error`.
- **What it does not show.** No tool call of a withdrawn attempt is announced
  or executed: `tool_start` follows a completed stream. A read-only call the
  loop may have started speculatively while the attempt streamed is joined
  and its result dropped. A provider's opaque reasoning item never crosses
  this ABI; one from a withdrawn attempt is dropped with it and is never sent
  back to the model. Results of tools that completed on earlier turns stay in
  the Conversation and in the re-issued request.
- **Accounting.** Every re-issue is another provider request: usage events
  report what each attempt consumed, the durable budget reserves and settles
  each request, and a durable Run journal records each with its own attempt
  identity. `model_error.attempts` counts every physical attempt of the
  request that failed, re-issues included. A re-issue that succeeds leaves no
  `model_error`.
- **Which Runs.** Each request's own re-issue applies to every model request
  the engine makes, a subagent's included. The budget covers the Run's own
  model requests: Text, multimodal and goal-continuation Runs, and a Skill
  invocation Run, inline or in its own context (that child is the Run). A
  subagent, or a Skill the model invokes in its own context, has none; its
  output is a tool result, not segments the Host shows.

Neither the request's own re-issue nor the budget ever enters a provider
request; a Run whose streams complete sends the same bytes whatever the
budget's value.

### Manual compact

`session_compact` runs the canonical default compact policy as a best-effort
Conversation maintenance operation. Revision 32 has no Host-supplied target
token budget and does not guarantee that the result fits the context window of
the current or a future model. A Host does not call it before `set_model` or
`set_route`: the next Run compacts for a smaller window itself, with the
previous model.

From Revision 31 it acts only when the context is past the manual compact
threshold, half the model's input window, the rule the CLI's `/compact` uses.
Below it `session_compact` returns `OK` with `METASK_AGENTCORE_COMPACT_NO_CHANGE`,
`before_context_tokens` equal to `after_context_tokens`, zero usage, and no
provider request. The context is measured as the CLI measures it: the input the
last response reported, plus an estimate of every message after it. The
window is the one the Host declares for the model (`ModelProfileV1.max_input_tokens`,
see "Model token limits"), then the model's in `<state root>/models.toml` (the
CLI's table; fresh installs read the built-in table in memory without writing a
file, unmodified stock files from earlier releases follow the built-in table in
memory without modifying disk, and `extends = "builtin"` checks user overrides
before the built-in table), then the provider's listing where the Host loads one (the Metask session routes), then, at
the provider's official endpoint only, the built-in profile's window (OpenAI-compatible
and Gemini routes), then the route's default (200000 on Messages); a Runtime reads that table once, at
creation.
`CompactResultV1.window_tokens` and `manual_compact_threshold` report the two
numbers, and `describe`'s `context` object reports the same readings at any
idle moment: `{"estimated_tokens","window_tokens","manual_compact_threshold"}`.
The CLI's `/compact` drops the older half without a summary;
`session_compact` keeps writing one.

On `METASK_AGENTCORE_STATUS_OK`, `CompactResultV1.before_context_tokens` and
`after_context_tokens` are context-size estimates for UI and policy decisions;
they are not provider billing values. The four provider usage-delta fields are
semantically separate.

A manual compact that cannot make its summary changes nothing: the
Conversation, the saved transcript and its compact boundary stay as they
were, and `session_compact` never returns `METASK_AGENTCORE_COMPACT_DEGRADED`
(automatic compaction still reports a degraded replacement, see below). It
returns `METASK_AGENTCORE_STATUS_OK` with `METASK_AGENTCORE_COMPACT_ABORTED`,
the code that means "nothing was replaced", in each of these cases:

- the summary request failed: an HTTP error, a dropped stream, or an answer
  with no text;
- the model declined to write it (stop reason `refusal` or
  `content_filtered`) or stopped it abnormally;
- the durable budget refused the request, its result or the replacement;
- the Host cancelled it with `abort_compact`.

Only the cancel leaves the diagnostic empty. In every other case
`session_compact` writes a diagnostic even though it returns
`METASK_AGENTCORE_STATUS_OK`: it names the cause and ends with "the
Conversation is unchanged". An HTTP failure gives the status and the
provider's message, masked as `model_error.message` is; a refusal gives the
stop reason. It never carries Conversation text or a credential. A Host
releases the diagnostic whatever the status, as with every call. The rest of
`CompactResultV1` is filled in as usual: `after_context_tokens` equals
`before_context_tokens`, and the usage fields report what the failed summary
request consumed (the durable budget is charged for it as for any request).
The Session stays usable: the next Run, compact or mutation proceeds as
usual, and the Host may retry the compact. Internal failures keep their error
statuses.

### Automatic compaction inside a Run

A Run compacts its own Conversation when context pressure that compaction can
relieve would otherwise stop it, and then continues: the same Run ID, the same
turn, no Host replay of the instruction. It uses the same compact kernel as
`session_compact`, at the shared loop's safe boundaries — before a sampling
request and after a turn's tool results are committed — never in the middle
of a tool batch. Three pressures start it:

| Pressure | When | `auto_compact.cause` |
|---|---|---|
| Model window | The pending request reaches the auto-compact threshold derived from the model's real input window and output reservation | `pre_sampling_pending_turn_threshold`, `post_tool_follow_up_threshold` |
| Provider refusal | The provider rejects the request as exceeding its context window. A window that fills while the answer is streaming does not start one: that Run ends (see "Model failure detail") | `context_window_exceeded_recovery` |
| Checkpoint capacity | The durable estimate reaches `soft_bytes` (what `RUN_RESULT_COMPACTION_RECOMMENDED` reports), or the next sampling request would not fit under `hard_bytes` (or `provider_request_cap_bytes`) beside the durable state | `durable_capacity_threshold`, `durable_capacity_recovery` |

For inline images on budgeted Runs, AgentCore forwards
`provider_request_cap_bytes` into the agent loop's separate
`provider_request_bytes_cap` (leaving `image_request_bytes_cap` for image bytes
only). Only when `provider_request_cap_bytes` is explicitly set below 16 MiB
does the loop replace over-budget undelivered new images on a vision-capable
model with descriptive text placeholders (emitting a `notification` event) and
refuse the request if cleared stubs still exceed the cap. At the default 16 MiB
cap or larger, undelivered new images are left untouched and sent as provided,
matching delivered-image clearing behavior.

`summary_fallback` and `tool_result_pressure` replace the cause when the
summary request failed (the kernel's degraded replacement, which keeps the
user's own requests) or oversized tool results had to be cut as well. A
degraded replacement also sends one `notification` event saying the older
messages were dropped from the model's context without a summary, why
(the request failed, or the model declined to write it), and that their full
text is still in the session transcript: the Conversation keeps every
message, and only the compact boundary moves. A summary
the provider cut at its output token limit is kept, with a note saying so. The cause
set is open; a Host must accept one it does not know. While a compaction runs,
`run_state.phase` is `compacting`.

Compaction answers to the Run's durable budget:

- The summary request goes through the Run's budgeted Provider. Its request and
  result caps, the audit reserve, every live reservation and the terminal
  reserve apply, it is charged to usage accounting (`usage` events and the
  Session goal) like any request, and it counts as a provider operation. It is
  admitted as maintenance: against the caps and the live reservations, not
  against the Conversation it may replace, so a near-hard Session can compact.
  A capacity refusal is deferred before any network I/O; the request is
  re-issued after the compaction.
- The replacement commits only if its exact checkpoint, every live
  reservation (unfinished operations, input accepted by `submit_input` and not
  yet adopted) and the terminal reserve fit under `hard_bytes`. After the
  commit the Run's durable estimate is re-measured from the resulting state;
  reservations are untouched.
- A summary that exceeds `provider_result_cap_bytes`, a request over a cap, or
  a refused replacement ends the Run with the ordinary budget terminal
  (`STOP_CHECKPOINT_RESOURCE_LIMIT` / `STOP_CHECKPOINT_BUDGET_EXHAUSTED` with
  `required_checkpoint_bytes`, and the matching `checkpoint_outcome_code`); the
  Conversation is not replaced. The terminal `run_state.phase` is `failed`. A
  refusal is never reported as `aborted`, which only a cancellation
  (`session_abort`) produces.

An input that compaction can never make fit is left out instead. Before the
Run appends its input and before any request, AgentCore estimates the input
(text, image and context parts) with the system prompt and tools, against the
model's local blocking limit (the window minus the output reservation and a
small buffer). The Run then returns `STATUS_OK` with `STOP_API_ERROR`,
`turns` 0, and one `model_error` with `category` `context_window`, `retry`
`not_retryable`, `http_status` null and `attempts` 0, in two cases:

| `code` | When | What the Host does |
|---|---|---|
| `message_exceeds_context_window` | The input by itself reaches the limit | Give the text back to the user: shorten it, or use a model with a larger window |
| `pending_message_exceeds_context_window` | The input fits, but a user message after the last assistant reply already in the Conversation reaches the limit by itself (a session an earlier release saved) | Rewind: `rewind_to_user_message` at the first user message after the last assistant reply always removes it. Give the new text back too |

In both cases the input does not enter the Conversation and is not saved:
nothing is appended, no compaction runs, the transcript is not written
(`transcript.jsonl` and `meta.json` stay byte for byte) and
`RunResultV1.transcript_outcome_code` is `TRANSCRIPT_OUTCOME_NONE`. A
`STATUS_OK` result with either code never means the input was kept. The Run
itself was admitted: its `run_id` is consumed like that of any admitted Run
(`describe`'s and a checkpoint's `last_run_id` name it), so a Host counts it
when it checks `last_run_id`, and a compact or checkpoint export right after
it succeeds as after any other Run. The
`message` says how large the message is and how much room the model leaves
for a message once the system prompt and tools are counted ("about 402K
tokens", "at most 150K tokens for a message", K = 1000, rounded), and for the second
code the message's 1-based position (`(position N)`) as `rewind_to_user_message`
counts it. These are display text; a Host must not parse them, and finds the
position by the rule above. A large history with an input that fits is not
affected: it compacts as described above.

There is no preflight for a given text and no single call that replaces a
user message and runs: an edit-and-rerun Host rewinds first, so when the
edited input is then left out, the rewound turn does not come back.

Recovery is bounded and stops with an actionable reason:

- A provider refusal is answered with at most one compaction per turn and one
  re-issue of that turn. When nothing older than the retained suffix exists,
  when the kernel's savings gate refuses (one oversized message, typically the
  newest, dominates the request), or when the re-issued request is refused
  again, the Run stops with `STOP_API_ERROR` and its `model_error` category is
  `context_window`. AgentCore never trims history to make a request fit, and
  never clears or truncates committed tool results in place (the stale
  tool-result clearing a CLI Run applies below the compaction threshold does
  not run). The only tool-result reduction is the compact kernel's own, applied
  to the replacement before its guarded commit (`tool_result_pressure`).
- Checkpoint capacity starts at most three compactions per Run, and an attempt
  that relieved nothing (or found nothing to compact) is not repeated until
  the durable estimate has grown. When capacity is still short the Run stops
  with `STOP_CHECKPOINT_BUDGET_EXHAUSTED` and the bytes it would have needed:
  whether the re-issued request is refused, or the recovery gives up without
  re-issuing it (its compaction failed, or the turn's recovery bound is
  spent), `required_checkpoint_bytes` is what the deferred request needed.

`session_abort` during a compaction cancels its summary request. Nothing is
replaced; tool calls already executed keep their committed results and are
never re-executed; tool calls and results stay paired; Permission state is
unchanged; input accepted during the compaction and not yet adopted is
released and counted in `input_accepted_count` but not in
`input_adopted_count`. The Run stops with `STOP_ABORTED`.

Assistant text and other execution output are delivered through `on_event`.
`RunResultV1` is a terminal summary containing stop reason, turns, and tool
calls; it is not an output buffer. Its fields are defined only when
`session_run_input` returns `METASK_AGENTCORE_STATUS_OK`. On any non-OK status
their contents are unspecified and the Host must not inspect them — with three
exceptions: the budget fields on `CHECKPOINT_BUDGET_REQUIRED` (see durable
budget), `input_accepted_count` / `input_adopted_count` (see "Active-Run
input"), and `transcript_outcome_code` / `transcript_error_code`, which are
defined on every status (zero when no Run was admitted or persistence is off).

Relative paths supplied to `Read`, `Write`, `Edit`, `Glob`, and `Grep` resolve
against `workspace_root`; Bash also runs with that directory as its cwd.
`workspace_root` is an execution context, not a filesystem jail: absolute
paths remain usable unless the Host selects and configures a separate sandbox
policy. Invalid workspace paths, unavailable/duplicate selected tools, and a
shell tool selected under the disabled shell policy fail Session creation with
`METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` and do not publish a Session handle.
`workspace_home` may be empty, in which case it defaults to the canonicalized
`workspace_root`; a non-empty value must be absolute.

### Host paths in Windows verbatim form

A Host path may arrive in the Windows verbatim form that `realpath` and
`GetFinalPathNameByHandleW` produce. The library uses it under its plain
spelling, which it also reports back: `\\?\C:\work` is `C:\work`, and
`\\?\UNC\srv\share\work` is `\\srv\share\work`. A verbatim path with no
plain spelling is `INVALID_ARGUMENT`, and the diagnostic names the field: a
volume GUID path (`\\?\Volume{...}\`), any other device path, a drive or UNC
path without a root, share or component, and one with an empty, `.` or `..`
component, a component that ends in `.` or a space, a `/`, or a DOS device
name (`CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`, `COM0`-`COM9`,
`LPT0`-`LPT9` and the `¹²³` variants, in any case, with or without an
extension). Under its plain spelling such a path would name another file or
none. So is a verbatim path whose plain spelling is longer than `MAX_PATH`
(259 UTF-16 code units): the library opens plain paths without long-path
support. This holds for `RuntimeSettingsV1.state_dir`, `sessions_dir`, `log_file` and
`kg_service_executable`, `ProcessPluginSourceV1.root`, `SkillSourceV1.root`,
the `workspace_root` and `workspace_home` of `SkillCatalogQueryV1` and
`SessionHostConfigV1` (create and restore), and the `workspace_root`, `cwd`, `directories`,
`additional_directories`, `path` and `dest_dir` members of the JSON requests
of the MCP, Skill override, agent, transcript, knowledge-graph and session
control calls, and for a `METACODES_HOME`, `METACODES_SESSIONS_DIR` or `METASK_HOME` the library resolves the state
or sessions root from. The rule is the same on every platform; outside Windows neither
spelling is an absolute path.

`SHELL_SANDBOXED` eagerly verifies the platform executor at Session creation:
Seatbelt on macOS, or bubblewrap with seccomp on Linux. An unavailable backend
returns `METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` without publishing a handle.
The diagnostic says whether bubblewrap is missing or is installed and cannot
create a sandbox, and what the user can do; show it as it is. On Linux and macOS the bundle also includes `bin/metacodes-fs-helper`, listed
and hashed in `files`. Native file operations under an enabled sandbox use
that helper. The trusted Host environment variable `METACODES_SANDBOX_HELPER`
names it by absolute path; a relative value refuses the operation. Without the
variable the library takes the first `metacodes-fs-helper` that exists in the
directory of the loaded AgentCore shared library, the directory of the Host
executable, and `<library dir>/../bin`, each resolved through symbolic links.
The bundle, the Python wheel and the Node package ship it in one of those
places, so a Host that loads the library from them deploys nothing more. A Host
that links the static library has no library directory and keeps the helper
beside its executable. There is
no PATH/project-config/working-directory lookup and no unsandboxed file-operation fallback. The
helper is an implementation dependency; its private fd-passing protocol adds
no ABI table, struct field or negotiated capability. Windows currently cannot
admit a sandboxed shell Session. See [sandbox execution](SANDBOX_DESIGN.md).

A tool call the sandbox refuses does not fail the Run. The model gets a tool
result `{"error":{"code","category","detail","recoverable"}}`, and the Host
reads the same text in the tool's events. `detail` is written for the user and
the model; show it as it is and do not match on its words.

| When | `code` | `recoverable` | What the Host does |
| :- | :- | :- | :- |
| `CodeMap` or `FindSymbol` is called: language servers run outside the sandbox | `capability_unsupported` | `false` | Nothing. Do not select them for a sandboxed Session |
| `ApplyPatch` cannot read, write or remove one of its files | `other` | `true` | Nothing. `detail` names the file; when the patch had started, it also lists the files already changed |
| The executor or `metacodes-fs-helper` cannot be started for a call | `other` | `true` | Check that the helper is where the bundle puts it. No call falls back to running outside the sandbox |

### Provider protocol selection

`SessionHostConfigV1` defines one provider connection as
`provider_kind_code + protocol_kind_code + base_url`; the model remains in the
fresh-create input or restored checkpoint. `protocol_kind_code` occupies byte
offset 140 in the unchanged 168-byte Host config and accepts:

- `METASK_AGENTCORE_PROTOCOL_DEFAULT` (`0`): use the selected provider's
  existing default. In Revision 32 that means Anthropic Messages, OpenAI Chat
  Completions, Gemini GenerateContent, or Bedrock Converse;
- `METASK_AGENTCORE_OPENAI_PROTOCOL_RESPONSES` (`1`): valid only with
  `METASK_AGENTCORE_PROVIDER_OPENAI`; serialize `POST /v1/responses` request
  bodies and parse the typed Responses SSE event stream.

`METASK_AGENTCORE_PROVIDER_BEDROCK` (`4`) is Amazon Bedrock as the CLI drives
it: `api_key` is a Bedrock API key sent as `authorization: Bearer` (no SigV4
signing, AWS profiles or SSO), each request is `POST
{base_url}/model/{model}/converse-stream`, and an empty `base_url` is
`https://bedrock-runtime.us-east-1.amazonaws.com`. Create, restore and
`set_route` all take it.

Anthropic, Gemini and Bedrock reject every non-zero protocol code. OpenAI rejects every
code other than `0` and `1`. Unknown or mismatched codes return
`METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` during fresh creation or restore,
before any Provider request is attempted. AgentCore never infers a protocol
from `base_url` or the model name. For OpenAI, an empty `base_url` lets the
selected protocol choose its official endpoint; a non-empty `base_url` is the
complete endpoint override and does not alter the selected protocol.

A `base_url` whose path ends in another protocol's endpoint is refused rather
than sent the selected protocol's bodies. The path is the part after the
host, without its query, fragment or trailing slashes, compared ignoring
case: `/chat/completions` is OpenAI Chat Completions, `/responses` OpenAI
Responses, `/messages` Anthropic Messages, `:generateContent` or
`:streamGenerateContent` Gemini GenerateContent, and `/converse` or
`/converse-stream` Bedrock Converse. When `provider_kind_code` and
`protocol_kind_code` select a different protocol than the one the path ends
in, for example `OPENAI_PROTOCOL_RESPONSES` with `…/v1/chat/completions`
or `PROVIDER_ANTHROPIC` with `…/v1/responses`, fresh creation, restore and
`initialize` return `METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` with the
diagnostic `base_url ends in the <protocol> endpoint path, but
provider_kind_code and protocol_kind_code select <protocol>`, and no Session
is created. A `base_url` whose path ends in none of these, such as an origin
or `…/v1`, is used as before.

The selection holds until `session_control->set_route` replaces it. It is retained when `set_model` rebuilds the
Provider and inherited by Skill child Providers. Restore uses the current Host
protocol selection just as it uses the current Host provider, credential, and
endpoint; the checkpoint does not persist or override connection authority.

### Model capabilities

Whether a model takes image input is answered, strongest first, by:

1. the Host: `SessionHostConfigV1.model_capabilities`;
2. the provider's model catalog, when the Session has one (AgentCore
   Sessions do not fetch one);
3. the built-in model-family table, which knows some names to take images
   and some not to;
4. nobody: the model is treated as not taking images, and an image Run is
   refused as `IMAGE_INPUT_CAPABILITY_UNKNOWN` (29) rather than sent on a
   guess, since a route can drop an image without an error.

Each `ModelCapabilityV1` names one model (non-empty UTF-8, at most
`MAX_MODEL_CAPABILITY_MODEL_BYTES_V1` = 256 bytes, matched against the model
a request names ignoring case) and sets `image_input_code` to
`CAPABILITY_SUPPORTED` (1), `CAPABILITY_UNSUPPORTED` (2), or, from Revision
32, zero for no statement about image input. From Revision 32 an entry may
also point `profile` at a `ModelProfileV1` stating the model's token limits
(see "Model token limits" below); an entry must state something, so zero
`image_input_code` needs a profile with at least one nonzero limit. At most
`MAX_MODEL_CAPABILITIES_V1` = 256 entries; null with a zero count is none; a
pointer with a zero count, a count with a null pointer, two entries naming the
same model, an unknown code, an entry that states nothing, a wrong
`struct_size`, a nonzero `reserved1`, or an invalid profile are
`INVALID_ARGUMENT`; too many entries or too long a name is
`RESOURCE_LIMIT`; the model names count toward
`MAX_SESSION_METADATA_BYTES_V1`. Everything is validated before a Session
exists. The array is borrowed for `create` or `restore` and copied; the
declarations then hold for the Session's model, every `set_model` target, and
the Session's tool-scoped providers. Checkpoints carry none: a restore uses
the declarations of the Host config it is given.

A declaration is the Host's statement about its route, not a probe. A model
the Host declares able to take images still receives the request even if the
remote refuses it, and that refusal is the Provider's: the Run ends with
`STOP_API_ERROR`, never re-labelled as status 28 or 29.

`describe` reports the answer for the current model as
`"image_input":{"supported":<bool>,"source":"host"|"catalog"|"model_family"|"unknown"}`;
`source` is `unknown` only together with `supported:false`.

#### Model token limits

`ModelProfileV1` (Revision 32, 72 bytes) is borrowed through
`ModelCapabilityV1.profile` for the same call as the array:

| Offset | Field | Meaning |
|---|---|---|
| 0 | `uint32_t struct_size` | `sizeof(ModelProfileV1)` |
| 4 | `uint32_t reserved0` | zero |
| 8 | `uint64_t max_input_tokens` | the model's input window; 0 states none |
| 16 | `uint64_t max_tokens` | the model's output limit per request; 0 states none |
| 24 | `uint64_t reserved[6]` | zero |

A limit is a count that fits in 32 bits; a larger one is `INVALID_ARGUMENT`,
never truncated. A wrong `struct_size` or a nonzero `reserved0` or `reserved`
word is `INVALID_ARGUMENT`. A profile whose two limits are zero states
nothing: beside a nonzero `image_input_code` it is accepted and has no effect,
and with a zero `image_input_code` the entry is refused.

Where each limit comes from depends on the route, strongest first:

| Route | Window | Output limit |
|---|---|---|
| Messages (`PROVIDER_ANTHROPIC`) | Host declaration, `models.toml`, the provider's `/v1/models` listing (Metask session routes only, see below), 200000 | run policy `request_overrides.max_tokens`, Host declaration, the listing (Metask session routes only), the built-in table (at most half the window except for the run policy's value) |
| Bedrock | Host declaration, `models.toml`, 200000 | run policy `request_overrides.max_tokens`, Host declaration, the built-in table |
| OpenAI-compatible | Host declaration, `models.toml`, the built-in profile at its official endpoint, 128000 | run policy `request_overrides.max_tokens` on a route whose `dialect` has an output limit field (below), Host declaration, the built-in profile at its official endpoint (sent only when known), 4096 |
| Gemini | Host declaration, `models.toml`, the built-in profile at its official endpoint, 1048576 | run policy `request_overrides.max_tokens` on a route whose `dialect` has an output limit field (below), Host declaration, the built-in profile at its official endpoint (sent only when known), 8192 |

In the ABI only the Metask session routes read a provider listing (`loadMetaskCatalogForSession`); the other routes get a listing only from the Host declaration.
On the Messages and Bedrock routes the output limit is also the request's
`max_tokens`. On an OpenAI-compatible or Gemini route a Host declaration is
only the output the local checks reserve inside the window and is never sent.
The run policy's `max_tokens` is sent there, unchanged, and is then also the
output that request budgets count, only when the route's `dialect`
(`set_route`) names a vendor with an output limit field on that protocol:

| Route | `dialect` vendor | Field |
|---|---|---|
| Chat Completions | `openai`, `kimi`, `minimax`, `qwen`, `openrouter` | `max_completion_tokens` |
| Chat Completions | `deepseek`, `glm`, `mistral` | `max_tokens` |
| Responses | `openai`, without a `request_profile` | `max_output_tokens`, at least 16 |
| Gemini | `gemini` | `generation_config.maxOutputTokens` |

On every other OpenAI-compatible or Gemini route, a route without a `dialect`
and a `metask` one included, the run policy's `max_tokens` does not apply and
no output limit is sent.

The window checks on OpenAI-compatible and Gemini routes reserve the output
limit whole only inside a window the Host declares. Inside a `models.toml` or
default window they reserve at most half of it, so a limit as large as an
understated window leaves room for the input; the request still carries the
run policy's own value, and `describe`'s `max_tokens` reports it.

The window sets the local window check before each request, the
automatic and manual compaction thresholds (`describe`'s `context`,
`CompactResultV1.window_tokens` and `manual_compact_threshold`), the
tool-result inline budget, and the smaller window `set_model` or `set_route`
compacts for. Declaring an output limit without the window reserves it inside
whatever window applies (at most half of it on the routes above), so a Host that knows only the output limit of a model
whose window it cannot state usually declares neither.

The limits hold, like image input, for the Session's model, every
`set_model` target, a route `set_route` selects, the Session's tool-scoped
and sub-agent providers, and a restore, which uses the profiles of the Host
config it is given. A total window a provider states is remembered as such and reduced by
the output limit of each request, so lowering or clearing `max_tokens` gives
the input its room back. An output limit that leaves too little of the window for the system prompt and
tools is still sent, for the provider to judge. Once the provider has refused
it, the Run stops, and so does every later Run with the same limit, with a
`context_window` `model_error` that says so and names what to lower; it does
not compact.
When a provider rejection states a smaller limit for a
model the Host gave limits, that learned limit bounds the declared window for
the tool-result budget and for `describe`'s `max_input_tokens`; learned
limits already bound the compaction thresholds of every model.

`describe` reports, for the current model, `max_input_tokens` (the window, so
bounded), `max_tokens` (the output limit the next request uses), and
`per_result_bytes` and `per_turn_bytes`, the tool-result inline budget that
window gives.

### Time context

A model has no clock. By default each Run's context starts with a block the
runtime writes, labeled `currentDate`:

```text
# currentDate
Today's date is 2026-10-17 (Saturday). Time zone: Asia/Shanghai (UTC+08:00).
```

It is taken when the Run starts and joins that Run's user record with the
Host's context blocks (see "System prompt profiles and context blocks"): history
keeps each Run's own date, and the system prompt - the cached prefix - never
changes with the date. `RunOptionsV1.time_context_code` chooses the zone:

| Code | Meaning |
|---|---|
| `TIME_CONTEXT_SYSTEM` (0, default) | the AgentCore process's time zone (libc `localtime_r` on POSIX, the dynamic time-zone information on Windows). When the platform cannot tell, the date is in UTC and the block says the user's time zone is unknown. |
| `TIME_CONTEXT_UTC_OFFSET` (1) | `utc_offset_minutes` east of UTC, within `MIN_UTC_OFFSET_MINUTES_V1`..`MAX_UTC_OFFSET_MINUTES_V1` (UTC-14:00..UTC+14:00), named `UTC±hh:mm`. For a Host whose users are not where the process runs. |
| `TIME_CONTEXT_OFF` (2) | no block. |

`utc_offset_minutes` is zero under every code but `UTC_OFFSET`. A Host block
labeled `currentDate` is the Run's time context: under `SYSTEM` the runtime
adds none, and together with `UTC_OFFSET` it is two answers to one question
and the Run is refused. A Skill invocation takes the time context as a Text
Run does (#534): its context leads the invocation record, so under `SYSTEM`
and `UTC_OFFSET` the Skill's first request names the date. Every violation is
`INVALID_ARGUMENT` before admission: no `run_id` advances and nothing reaches
the Provider.

### Goals

A Session may have one goal: an objective its Runs work toward, with an
optional token budget (issue #277). AgentCore owns the goal's state, its
accounting and its status rules; the Host decides when to set it, when to run
toward it, and how to show it. The model cannot change the goal.

`goal->get` writes the goal as JSON, `{"goal":null}` or:

```json
{"goal":{"id":"7f3a…(24 hex)","objective":"Ship the importer","status":"active",
 "token_budget":200000,"tokens_used":51234,"time_used_ms":84012,
 "created_at_ms":1792000000000,"updated_at_ms":1792000084012}}
```

`token_budget` is null without a budget. `tokens_used` counts non-cached input
plus output tokens of every provider response (automatic compaction
included) of the Runs charged to the goal; `time_used_ms` is their wall time.
The typed SDKs decode it (`decodeGoalDocument` in Zig).

`goal->set(GoalSetV1)` replaces any goal with a new active one: a new id and
usage from zero. The objective is trimmed and must then be 1 to 4,000 code
points of UTF-8 (`MAX_GOAL_OBJECTIVE_CODEPOINTS_V1`; a view longer than
`MAX_GOAL_OBJECTIVE_BYTES_V1` is refused undecoded). `token_budget` zero means
no budget. `goal->update(GoalUpdateV1)` changes the current goal. Its `fields`
bits say which of `objective`, `token_budget` (zero clears the budget) and
`action_code` apply. A field without its bit must be zero. The changes apply
together or not at all, in that order. "Raise the budget and resume" is
therefore one update. `goal->clear` removes the goal; without one it changes
nothing.

| Action | From | To | Refused |
|---|---|---|---|
| `GOAL_ACTION_PAUSE` | `active`, `paused` | `paused` | any other status (`GoalNotActive`) |
| `GOAL_ACTION_ACTIVATE` | any | `active` | the budget is used up (`BudgetExhausted`): raise or clear it in the same update |
| `GOAL_ACTION_COMPLETE` | any | `complete` | never |
| `GOAL_ACTION_BLOCK` | any but `complete` | `blocked` | `complete` (`GoalComplete`): `ACTIVATE` reopens it |

The runtime reaches the other two statuses itself: `budget_limited` when
usage reaches the budget, and `usage_limited` is reserved for a provider
usage limit (Revision 32 never sets it). A new budget with room makes a
`budget_limited` goal active, and an active goal already past a lowered
budget becomes `budget_limited` at once.

A Run is charged to the goal only if the goal was `active` when the Run
began. It is charged from then to its end, however it ends. A Skill
invocation Run counts like any other, also when the Skill runs in its own
context. A Skill the model forks as a tool call is not charged: it may run
beside other tools. Its `usage` events still reach the Host. If the budget
runs out during the Run, the goal becomes `budget_limited`, a `goal_updated`
event reports it, and at the next turn boundary the model gets one reminder to
wrap up. The Run is not cut off. When the Run ends, another `goal_updated`
event reports the goal with the Run's usage and time.

`RUN_INPUT_GOAL_CONTINUATION` (4) is a Run whose input the runtime writes: a
reminder to keep working toward the objective (XML-escaped in an
`<objective>` element), with the usage so far against the budget, that tells
the model to say when the goal is complete or blocked rather than mark it.
Every `RunInputV1` field is empty; context blocks and time context apply as to
a text Run. Without an active goal the Run is refused before admission as
`GOAL_CONFLICT` (diagnostic `NoGoal` or `GoalNotActive`), and its `run_id`
stays unused. How many continuations to run, and when, is the Host's choice.

Every goal call is synchronous. `get` is BUSY while a Run, compact,
checkpoint or mutation is in progress, like `describe`. `set`, `update` and
`clear` are idle-Session mutations like `set_prompt_profile`, so BUSY during
any of those, and every refusal leaves the goal unchanged. Status 30
`GOAL_CONFLICT` covers a missing goal and a refused action; malformed requests
are `INVALID_ARGUMENT`.

The goal is durable state. A Session with a goal writes checkpoint marker 10:
the marker-9 envelope, whose prompt profile section may be empty, plus a goal
section whose length is in header bytes 164..168. Every field of that section
but the objective is fixed-width, so charging the goal never changes its
size. A new or edited objective, and clear, are admitted against the durable
budget before anything changes (`CHECKPOINT_BUDGET_REQUIRED`). A Session
without a goal keeps writing marker 8 or 9, readable by earlier libraries.
Restore brings the goal back with its id and usage.

### Teams

A Session may belong to a host-scheduled team (issue #277): a lead Session and
the member Sessions it delegates to. AgentCore owns the team directory, the
per-member mailboxes, the roster and the member leases, but runs no teammate
threads of its own. Delegation records a request; the embedding Host creates
and runs each member Session. Teams are opt-in and carry no checkpoint state —
membership is Host-supplied at every create and restore, like model
capabilities.

A Runtime admits the team tools only when `RuntimeConfigV1.enable_teams` is
non-zero: `TeamCreate`, `TeamDelete`, `SendMessage`, and the host-scheduled
`SpawnTeammate`. They are Session-owned builtins (unlike `Task`, a
process-level tool AgentCore does not expose), so a Session also lists the ones
it wants in `allowed_tools`. A Host must never name a team tool in the
Runtime's explicit `builtin_tools`; the flag is the only way in.

A Session joins through `SessionHostConfigV1.team`, a nullable `TeamConfigV1`
(88 bytes) borrowed for the call. Null is no team. `role_code` is
`TEAM_ROLE_LEAD` (1) or `TEAM_ROLE_MEMBER` (2). A lead leaves `team_name` empty
(its `TeamCreate` names the team) or names it, and leaves the member fields
empty. A member sets `team_name` (the team to join), `member_name` (its own
name, at most `MAX_TEAM_MEMBER_BYTES_V1` bytes), `lead_session_id` (the lead's
24-hex logical id) and `member_lease` (a fresh 24-hex per-spawn lease); joining
the roster is idempotent for the same identity. A team requires a workspace
home, under which the team directory lives.

`team->describe(session, out_team_json, out_error)` writes this Session's team
as JSON — BUSY while a Run, compact, checkpoint or mutation is in progress,
like `describe`:

```json
{"team":{"name":"crew","role":"lead","members":[{"name":"solver",
 "session_id":"…","lease_id":"…","status":"active"}],
 "pending_spawns":[{"name":"solver","prompt":"fix the parser",
 "agent_type":null,"effort":null,"model":null}]}}
```

It is `{"team":null}` when the Session has no team, a fresh lead before its
`TeamCreate` included. `pending_spawns` are the `SpawnTeammate` and
`Task(name=…)` requests the lead has recorded and the Host has not yet taken,
oldest first; `model` is the model `Task(model=…)` resolved to, null to
inherit the lead's. A second request for a pending name replaces it in place.

`team->take_spawn(session, request_json, out_result_json, out_error)`
(Revision 31) is how the Host says it has started one: it takes the oldest
pending request and forgets it, writing `{"spawn":null}` or
`{"spawn":{"name","prompt","agent_type","effort","model"}}`. `describe` no
longer lists it, and a later request for the same name, the same prompt
included, is a new pending request. `request_json` is `{}`. It is refused BUSY
like a mutation and `no_team` without a team.

`team->poll(session, out_input_json, out_error)` takes this Session's pending
inbox as the model input for its next Run, marks it read, and writes
`{"input":null}` or `{"input":"<text>"}`. It is idle-only; a team-less Session
always writes `{"input":null}`. On the lead it is the lead's mailbox. On a
member (Revision 31) it takes the member's plain messages, the lead's first
and then the others in the order they arrived, each in the form a CLI
teammate receives; a message whose sender is not the current lead or member
of that name is dropped, and protocol messages (a shutdown request, say) stay
unread. The Host drives a team by creating the member Sessions `describe`
lists as pending, running them, and feeding each Session's next Run its
`poll` input, a member's included whenever it is idle, until the inbox is
empty.

`team->deliver_message(session, request_json, out_result_json, out_error)`
sends `{"to","text","summary"}` from this Session to a teammate's inbox,
checked and written as the `SendMessage` tool does: `to` is a member of the
Session's own team, `team-lead`, or `*` for every member. It writes
`{"to","delivered"}`. From Revision 31 the lead may also send to a name it has
asked for and that has not joined yet (one in `pending_spawns`, the
`Task(name=…)` of the same Run included); the member finds the message in its
`poll` once it has joined. `team->read_inbox(session, request_json,
out_result_json, out_error)` writes this Session's unread mail,
`{"owner","messages":[{"from","text","summary","timestamp","session_id","lease_id"}]}`,
without marking it read: `poll` still takes it. `session_id` and `lease_id` are the sender's team session and per-spawn
lease (null in mail older than them): mail from an earlier spawn of a member
with the same name carries an older lease.
`deliver_message` waits for no Run and is refused BUSY like a mutation;
`read_inbox` is refused BUSY like `describe`. A Session without a team, or a
lead before its `TeamCreate`, is refused `no_team`; an unknown teammate is
`unknown_recipient`.

### Active-Run input

Revision 20 adds `session->submit_input(session, run_id, input, out_receipt,
out_error)`, which hands the active Run more user text (#270).

`metask_agentcore_submitted_input_v1` is 48 bytes: `struct_size`, a zero
`reserved0`, `input_id`, `text`, and two zero reserved words. `input_id` is the
Host's correlation id: non-zero and unique among the inputs this Run has
accepted (a later Run may use it again). `text` is non-empty UTF-8 with at
least one non-whitespace byte, borrowed for the call and appended to the
Conversation byte for byte. `out_receipt` is required and written only on
`STATUS_OK`: `metask_agentcore_input_receipt_v1.sequence` is the input's
1-based acceptance position in the Run.

| Situation | Status |
|---|---|
| `run_id` names the active Run and it takes input | `OK`: the input is queued |
| zero `run_id` or `input_id`, a malformed struct, a duplicate `input_id`, empty, all-whitespace, or invalid UTF-8 text | `INVALID_ARGUMENT` |
| text above `MAX_SUBMITTED_INPUT_BYTES_V1`, or a Run that already accepted `MAX_SUBMITTED_INPUTS_V1` inputs or that many text bytes in total | `RESOURCE_LIMIT` |
| text that by itself, or together with the inputs accepted and not yet adopted, would not fit one request of the Run's model (the room the Run's system prompt and tools leave under the local blocking limit; see "Automatic compaction inside a Run") | `RESOURCE_LIMIT` |
| the Run's durable budget cannot hold the input | `CHECKPOINT_BUDGET_REQUIRED` |
| another Run is active, or no Run with this id is active or most recent | `STALE_RUN` |
| the most recent Run has ended, or is ending (abort requested, a callback failed) — whatever the Session does after it, compact and checkpoint export included | `TOO_LATE` |
| a forked Skill Run that has started its child; a Session being destroyed | `INVALID_STATE` |
| a poisoned Session (checked before every argument) | `INVALID_STATE` |

A refusal changes nothing — it never ends, aborts, or poisons the Run — and
writes no receipt.

**Concurrency.** Like abort, `submit_input` bypasses the facade call gate. It
may overlap the matching synchronous Run from any thread, including from inside
that Run's `on_event`, `on_ui_request`, and Host tool callbacks, and it may
overlap abort and other `submit_input` calls. It never waits for the Run.
Calls are linearized: concurrent accepted inputs get distinct consecutive
sequences. The Host must let every call return before destroy or any later
call on the handle.

**Adoption.** An accepted input becomes its own user record, appended at the
Run's next turn boundary: after the previous turn's tool results and before
the next provider request is built — the boundary the source-level
`UiEvent.queue_message` seam uses. A boundary adopts every pending input, in
acceptance order, and emits one `input_adopted {input_id, sequence, turn}` per
input after appending it; `turn` is the 1-based turn whose request first
carries it, and sequences arrive strictly increasing. So:

- Input accepted before the Run's first request — from the starting
  `run_state` event, say — joins that first request, after the root input
  (`turn` 1).
- Input submitted while a provider stream is open is queued; the request
  already sent is not changed.
- Input submitted while a Permission or AskUserQuestion request waits is
  queued and never taken as the answer: the callback still answers, and the
  input follows that tool turn's results.
- A `max_tokens` continuation boundary adopts nothing, so a truncated answer
  stays one answer; pending input waits for the next ordinary boundary.
- A boundary is only reached when the Run sends another request. A Run that
  ends first — `end_turn`, `max_turns`, abort, a budget stop, an error —
  leaves pending input unadopted; input submitted during the final answer's
  stream is the common case. A Host submits it as the next Run's input.
- Adoption is not provider receipt: the request that carries it may still
  fail.
- Input does not undo actions already performed and does not stop the Run;
  `session_abort` stops it. Once the Run is aborting — an abort was
  requested, or a Host callback failed (an `input_adopted` the Host rejects
  included) — nothing more is adopted, even input accepted earlier, and the
  Run ends at that boundary without another request.
- A forked Skill Run (`RUN_INPUT_SKILL` with `context: fork`) runs on a child
  Conversation that is discarded when it returns: input accepted before the
  fork claims the Run is never adopted, and later input is refused with
  `INVALID_STATE`. Child agents (Task, model-invoked forks) never adopt Host
  input.

**Reconciliation.** Adoption follows acceptance order and each boundary adopts
everything pending, so the adopted inputs are always a prefix of the accepted
ones. `RunResultV1.input_accepted_count` and `input_adopted_count` are written
on every `session_run_input` return, `OK` or not — `CALLBACK_FAILED` and every
other poisoning status included — and are zero when no Run was admitted. The
inputs whose receipt sequence is at most `input_adopted_count` are in the
Conversation; the rest never will be. These counts are the authority: an
`input_adopted` event the Host did not receive (its callback failed, or the
event could not be delivered) proves nothing either way. A call that admitted
no Run reports zero, also when it reused the last admitted `run_id`. A submission that
overlaps the Run's completion either returns `OK` and is counted, or returns
`TOO_LATE` and is not.

**State and budget.** Adopted input is an ordinary user text record: it keeps
its Conversation position, is exported in checkpoints and restored with them,
and is sent in later Runs' requests. Unadopted input leaves no trace. On
acceptance the facade reserves the input's encoded checkpoint bytes: the Run's
host input — the root input and every accepted input together — stays within
`input_cap_bytes`, and what is left under `hard_bytes` must still hold one whole
provider operation at its configured caps (request, result payload, audit and
terminal reserve), so adopting it never makes the next request fail; otherwise
the input is refused with `CHECKPOINT_BUDGET_REQUIRED` and the Run continues. Adoption moves the
reservation into the Session's durable usage; the Run's end releases the
rest. Input passes no permission, sandbox, cancellation, or budget decision:
it only adds a user record.

Support is discovered through Revision 32 itself (the slot is mandatory);
`MAX_SUBMITTED_INPUTS_V1` (64) and `MAX_SUBMITTED_INPUT_BYTES_V1` (16 MiB) are
published constants; `session_describe` is unchanged.

### Credential updates

Revision 25 adds `session->update_credential(session, credential, out_error)`,
which replaces an existing Session's provider credential in place (#336). The
handle, the logical Session ID, the Conversation, permissions and grants, Skill
bindings, the goal, and an active Run stay as they are; checkpoint export,
destroy and restore are not needed, also not while a Run is going.

- **Only the credential.** Provider kind, protocol, authentication scheme (the
  header the credential travels in), `base_url` and model do not change;
  switching accounts or routes still takes a new Session. AgentCore does not
  check that the new credential belongs to the same account, refreshes nothing
  itself, and never asks the Host for a credential.
- **Input.** `credential` is borrowed for the call and copied: 1 to
  `MAX_CREDENTIAL_BYTES_V1` (16 KiB) bytes, each printable ASCII (0x21-0x7E).
  A control byte would split the request header, and no provider issues a key
  or token with a space or a non-ASCII byte.

  | Situation | Status |
  |---|---|
  | the credential is published | `OK` |
  | a null session; an empty credential, a byte outside 0x21-0x7E, or a null pointer with a non-zero length | `INVALID_ARGUMENT` |
  | a credential longer than `MAX_CREDENTIAL_BYTES_V1` | `RESOURCE_LIMIT` |
  | the copy cannot be allocated | `OUT_OF_MEMORY` |
  | a poisoned Session, or one being destroyed (checked before the credential) | `INVALID_STATE` |

  Every refusal leaves the previous credential in effect and never ends,
  aborts or poisons a Run. A diagnostic names the rule, never the bytes. There
  is no `BUSY`.

  Session create and restore apply the same rule to
  `SessionHostConfigV1.api_key`: empty or a refused byte is
  `INVALID_ARGUMENT`, longer than `MAX_CREDENTIAL_BYTES_V1` is
  `RESOURCE_LIMIT`, no handle is published, and the diagnostic names the rule.
  Earlier, create and restore took any UTF-8, and a credential with CR LF
  ended the process at the first request, in the HTTP client's header
  assertion.
- **Effective point.** A provider request reads the credential when it is
  sent: once it holds its connection slot, immediately before it opens the
  connection. Every request sent after the call returns `OK` carries the new
  credential, unless a later update has replaced it: the active Run's next
  turn, a retry of a request whose earlier attempt failed (each attempt is
  sent anew), a compaction summary, a Skill Run and its forked child, and a
  tool's own per-call provider such as `WebSearch`'s, including one built
  before the update, and a request that was already waiting for a connection
  slot when the update returned. A request already sent keeps the previous
  credential: AgentCore does not cancel, change, or replay a request already
  sent or a stream being read, and whether the provider still honors the
  previous credential is the provider's decision. A request that already
  failed authentication is not replayed.
- **Concurrency and order.** Like `abort` and `submit_input`,
  `update_credential` bypasses the facade call gate and never takes the
  callback lock. It may be called from any thread and from inside the
  Session's own callbacks (`on_event`, `on_ui_request`, Host tool `execute` and
  `execute_stream`), while the Session is idle or while a Run, a compaction or
  a checkpoint export is in progress, and concurrently with `abort`,
  `submit_input`, the Session Control calls, and other `update_credential`
  calls. It never waits for any of them. Updates are linearized: each one
  takes effect at a single instant before it returns, so updates that overlap
  take effect in some order, every request sent afterwards uses the last of
  them, and an update that returned before another began
  always takes effect first. A Host that updates from several threads and
  cares which credential wins orders those calls itself. The Host must let
  every `update_credential` call return before it destroys the handle.
- **The bytes.** The Session keeps one copy of its current credential, which
  every provider it builds reads under a lock as it sends a request, and each
  request keeps its own header copy until that request is set up, then erases
  it. The replaced copy is erased and released before
  `update_credential` returns; the last one is erased when the Session is
  destroyed. The Host may erase its own buffer once the call returns.
- **Never recorded.** Checkpoints, `describe`, events, diagnostics, and logs
  carry no credential, so an update changes none of them. Restore is
  unchanged: a restored Session uses the credential in its restore
  configuration (`SessionHostConfigV1.api_key`), never one published to the
  Session that exported the checkpoint.

Support is discovered through Revision 32 itself (the slot is mandatory);
`MAX_CREDENTIAL_BYTES_V1` (16 KiB) is a published constant.

### Retry

`session_control->rollback_for_retry(session, request_json, out_result_json,
out_error)` (extension profile, offset 160) is the history half of the CLI's
`/retry`, through the same `Conversation.rollbackToLastUser`: it keeps the last
record whose role is user, whatever wrote it (a prompt, a tool result, Host
text), and drops everything after it, clamping the compact boundary as
`/retry` does. The request is `{}`; the result is `{"message_count"}`. The Host
then calls `run_input` with `RUN_INPUT_CONTINUE_HISTORY`: the provider request
is byte for byte the one that produced the dropped answer, and a tool whose
result is that last record does not run again. A history without a user
record is `no_user_message` (`INVALID_STATE`) and changes nothing; it is an
idle mutation, BUSY otherwise. The must-read-first record is kept, as `/retry`
keeps it: only assistant records follow the kept one. The durable usage is
re-measured and a persisted transcript rewritten.

### Edit and rerun

Revision 27 adds `session_control->rewind_to_user_message(session, position,
out_error)`, edit-and-rerun's history change (#441). It is the kernel operation
the CLI's `/edit` and `SessionHost`'s `Submission.replaces` use (#432;
[API.md, Edit and rerun](API.md#edit-and-rerun)).

`position` is a 1-based count over the Session's full history: the compacted
prefix is included (compaction is a projection and never renumbers), and the
numbering is that of `describe`'s `conversation.message_count`. A Host learns a
Run's own position as `message_count + 1`, read while idle just before
`run_input`: the Run's input is the first record the Run appends (its context
blocks and time context lead that same record). An input adopted by
`submit_input` is its own user record, appended later in the Run. A restored
Session numbers the history its checkpoint carries; before any compaction that
is the exported one, position for position.

On `STATUS_OK` the user message at `position` and everything after it — later
prompts, replies, tool calls and tool results — are dropped and discarded, not
kept as a branch. The next Run's input then takes the dropped message's place,
after exactly the context that preceded it: the provider request is a
byte-identical prefix of the earlier requests plus the new input, so nothing
enters the cached prefix. The Host reruns by calling `run_input` with the
edited input, of any kind. Only the Conversation changes:

- files written, commands run and other effects of the dropped turns stay;
  the must-read-first record is cleared, since the rerun's context no longer
  shows what the dropped turns read;
- the model, permission mode, policy generation and Session grants, Skill
  binding, MCP selection, goal, prompt profile and `last_run_id` are
  unchanged; run ids keep increasing;
- the durable usage is re-measured, so `describe`'s `budget` shows the freed
  bytes; a checkpoint exported afterwards holds the edited Conversation and
  never the dropped one, and a Session restored from it continues from the
  edited history.

| Situation | Status |
|---|---|
| a user message at or after the compact boundary | `OK` |
| zero | `INVALID_ARGUMENT` |
| no message at `position` | `MESSAGE_POSITION_OUT_OF_RANGE` (31) |
| an assistant reply (the leading summary of a Session restored after a compaction included), a tool result, or text the runtime wrote itself | `NOT_USER_MESSAGE` (32) |
| a message behind the compact boundary, whose preceding context exists only as the summary | `MESSAGE_POSITION_COMPACTED` (33) |
| a Run, compact, checkpoint export or other facade call is active, including from the Session's own callbacks | `BUSY` |
| a poisoned Session (checked after the facade gate, before the position) | `INVALID_STATE` |

Every refusal changes nothing and writes a diagnostic. The three position
statuses name a position whose preceding context cannot be reconstructed as it
stood; a Host must not infer which by parsing the diagnostic. A message at the
compact boundary can be rewound: the summary stays its preceding context, as
in every request since the compaction.

### A rejected image

A provider can refuse a request because of an image in it (#1453). Neither
control above helps then: `rollback_for_retry` keeps a tool result that holds
the image, and `rewind_to_user_message` cannot name a tool result and drops
everything after the message it rewinds to. AgentCore therefore removes the
image itself when all of these hold: the provider answered HTTP 400, its error
body mentions `image` (in any case), and the request carried at least one image
no earlier accepted request had carried, a tool result image (a built-in `Read`
of a picture) or an image part of the Run's input (`RUN_INPUT_PART_IMAGE`).

Which image failed cannot be told, so every such image is replaced with a text
record that quotes the provider's message (at most about 200 bytes). An image
an earlier accepted request carried stays, and so do tool calls, their results'
pairing and the rest of the history. The text is written once and never
changes, so the cached prefix stays stable from there on. Like any other
history change it is re-measured into `describe`'s `budget`, held by a
checkpoint exported afterwards and written to a persisted transcript, so a
restored Session sends the text as well.

Which images an accepted request carried is durable too, so a restored Session
never mistakes one of them for an unseen image. A checkpoint message that holds
a delivered image (a user image of a delivered message, or a delivered image
tool result) lists those blocks in its message trailer under compatibility
marker 11; a restored Session, and the transcript it writes when it binds one,
marks exactly those images delivered. A checkpoint with no delivered image
keeps its marker 8, 9 or 10 bytes unchanged. A library that predates this
refuses a checkpoint carrying the list instead of restoring it without it:
AgentCore 0.22.0 rejects the unknown trailer flag with
`STATUS_CHECKPOINT_CORRUPT`, and 0.21 and older reject marker 11 with
`STATUS_CHECKPOINT_INCOMPATIBLE`. An incremental export does
not reuse a saved message prefix whose image delivery changed since it was
written. A full-state checkpoint of a persisted Session uses marker 12, which
adds the content id of the conversation it was saved with and carries the same
trailers; libraries of revision 37 and earlier refuse it with
`STATUS_CHECKPOINT_INCOMPATIBLE`.

- When only tool result images were replaced, the request is sent again once in
  the same Run. The model reads that it never saw the picture and continues.
  If that request is refused too, the Run ends with `STOP_API_ERROR` as before.
- When an image of the Run's input was among them, nothing is sent again: the
  Run ends with `STOP_API_ERROR`, and its `model_error` keeps the category,
  status and other fields of the 400 with the `message`
  `The provider rejected an image (<provider message>). It has been removed
  from this session; send your message again to continue.` The next Run of the
  Session no longer carries the image.

A 400 whose body does not mention an image, or one for a request that carried
no image without an accepted request behind it, is reported as before and
changes nothing.

Support is discovered through Revision 32 itself (the slot is mandatory).

### Active-Run intent/result journal

`SessionHostConfigV1.run_journal_mode_code` is part of the exact revision-23
wire contract and accepts only:

- `METASK_AGENTCORE_RUN_JOURNAL_EPHEMERAL` (`0`): the default, zero-journal-I/O
  embedded profile;
- `METASK_AGENTCORE_RUN_JOURNAL_DURABLE_WORKSPACE` (`1`): append and fsync the
  unified journal under `<workspace state root>/agentcore/sessions/<session_id>/`.
  The root is `RuntimeSettingsV1.state_dir` when set; otherwise `METACODES_HOME`
  when the process root was resolved from it; otherwise `<workspace_home>/.metacodes`. A saved Session
  (`persist_transcript = 1`) keeps it, from Revision 31, in the saved
  session's own directory, `<sessions root>/projects/<hash>/<session_id>/`
  (where `<sessions root>` is resolved as the `sessions_dir` row of the
  `RuntimeSettingsV1` table gives: `RuntimeSettingsV1.sessions_dir`, else
  `METACODES_SESSIONS_DIR`, else `$METASK_HOME/sessions`, else an explicit
  state root, else `~/.metask/sessions`),
  beside `transcript.jsonl`, where the CLI and `metacodes -p` keep theirs: one
  Run lease then guards a saved session whichever process runs it. A journal
  such a Session left at the earlier location is opened once more before its
  next Run, so a Run left open there is settled as below and a process still
  running there refuses the Run, then renamed aside to
  `tool-observations.<run_id>.moved.jsonl`.

The durable profile writes the Run start before provider/tool execution, one
intent/result pair for every physical provider attempt and actual tool
dispatch, then the terminal Run record. The Run start record carries the
manifest of the system prompt that Run sends (see "System prompt profiles and
context blocks"), so the journal alone attributes every request's prompt. Failed provider attempts remain
billable evidence even when no assistant message is committed; absence of a
provider usage object is encoded as unknown, not synthetic zero. Built-in,
Host, process-plugin, MCP, and fork-Skill tools converge on the same journal.
Replay classification is kernel-owned: read-only built-ins may be classified
safe, while Host/plugin declarations without an invocation-bound receipt are
downgraded to never.

The journal is outside Conversation and provider request projection. Enabling
it therefore does not insert prompt bytes, reorder history, or invalidate a
warm prompt-cache prefix. An unfinished pair fails closed, and so does a Run
whose process exited before its terminal record (the next Run reports
`UnfinishedRun`). A Run lease another live process holds, a CLI, `metacodes -p`
or another Host running the same saved session, refuses only this Run:
`STATUS_BUSY`, its diagnostic the CLI's own words with that process's pid and
since when (`Another metacodes process (pid N) has been running a turn in this
session since …`), no provider request made and the Session still usable; the
next Run after that process finishes goes ahead;
revision 40 does **not** expose in-place active-Run resume, automatic
tool replay, or exactly-once external effects. It provides durable evidence
and deterministic recovery classification for a later explicit recovery API,
not authority to guess whether an external side effect occurred.

### System prompt profiles and context blocks

AgentCore assembles each Run's system prompt from named kernel sections,
sorted by `(order, id)` and joined with a blank line:

| id | order | class |
|---|---:|---|
| `metacodes:identity` | -1000 | replaceable |
| `metacodes:safety-policy` | -900 | locked |
| `metacodes:system` | 100 | locked |
| `metacodes:doing-tasks` | 200 | replaceable |
| `metacodes:comment-guidance` | 250 | generated for preview Runs and subagents |
| `metacodes:validation` | 300 | replaceable |
| `metacodes:actions` | 400 | replaceable |
| `metacodes:using-tools` | 1000 | replaceable |
| `metacodes:deferred-tools` | 1100 | replaceable (rendered only while deferred tools exist) |
| `metacodes:tone` | 2000 | removable |
| `metacodes:output-efficiency` | 2100 | removable |
| `metacodes:progress` | 2200 | removable |
| `metacodes:env` | 9000 | generated |
| `metacodes:subagent` | -1000 | replaceable (the subagent prompt's opening, in place of identity) |

`locked` sections (the safety policy and the system rules: permission modes,
prompt-injection handling, `<system-reminder>` trust, compaction) and
`generated` sections (environment facts and preview comment guidance) are
controlled by the kernel. A `replaceable`
section takes new non-empty text and cannot be removed; a `removable` section
takes new text or is removed. With preview disabled and an empty profile,
the prompt is byte-identical to Revision 17.

A `PromptProfileV1` is an ordered list of `PromptSectionV1` edits:

- `PROMPT_OP_ADD` adds a `host:<name>` section with non-empty `text` at
  `order` (any signed value; equal orders are broken by id). Host sections
  between kernel orders interleave with them; the sparse kernel orders leave
  room on purpose.
- `PROMPT_OP_REPLACE` gives a replaceable or removable `metacodes:<name>`
  section non-empty `text`. A conditional section whose condition is off (no
  deferred tools) stays absent.
- `PROMPT_OP_REMOVE` drops a removable `metacodes:<name>` section; `text` is
  canonical empty and `interpolate` zero.

Ids are `metacodes:` or `host:` followed by 1-64 bytes of `[a-z0-9._-]`
starting with a letter or digit; `order` is zero except for `ADD`. With
`interpolate = 1`, `{{model}}`, `{{workspace_root}}`, and `{{platform}}` are
substituted with the Session's current model, workspace root, and the
`win32`/`linux`/`darwin` platform name at render time; any other `{{...}}` is
refused, and `}}` outside a variable is plain text. The whole profile is
validated before it is used: a locked or generated target, removing a
replaceable section, an unknown kernel id, a `metacodes:` id on `ADD`, a
duplicate id, empty text, invalid UTF-8, or a bad variable returns
`STATUS_INVALID_ARGUMENT` with a diagnostic naming the entry index, id, and
rule (human-readable, like every diagnostic); a wrong layout, unknown op code,
or non-canonical empty view also returns `STATUS_INVALID_ARGUMENT`; more than
64 entries, more than 64 KiB in one text, or more than 256 KiB across texts
returns `STATUS_RESOURCE_LIMIT`. Nothing is created or changed on refusal.

Replacing `metacodes:identity` also removes the sentences that belong to the
kernel's own identity: the environment section's product line and the
doing-tasks framing and help bullets. The rendered prompt then names neither
MetaCode nor software engineering, while the locked sections stay verbatim.

The profile is frozen into the Session at creation. `set_prompt_profile`
replaces it (null clears it) only on an idle, unpoisoned Session — an active
facade call returns `STATUS_BUSY` — and an equal profile changes nothing. The
next Run renders from the new profile, so each effective change is exactly one
prompt-cache boundary. The profile is durable Session state: its checkpoint
section counts toward the durable budget like any other replacement
(`STATUS_CHECKPOINT_BUDGET_REQUIRED` when it does not fit).

Subagent and fork-Skill prompts inherit the profile: they render
`metacodes:subagent` and `metacodes:env` (joined by one newline, as before)
plus every `host:` section; edits of sections those prompts do not have do
nothing there. An isolated Skill Run root sends exactly the subagent prompt the
Session recorded for it.

Each Run's journal `run_started` record (durable journal mode) and, when the
prompt differs from the previous Run's (the Session's first Run, a profile or
model change, a different tool surface), a `prompt_manifest` event before the
Run's first provider request report the rendered prompt:

```json
{"prompt_manifest":{"sha256":"<hex>","sections":[
  {"id":"metacodes:identity","order":-1000,"origin":"host","class":"replaceable","sha256":"<hex>"},
  {"id":"metacodes:safety-policy","order":-900,"origin":"kernel","class":"locked","sha256":"<hex>"}]}}
```

Sections appear in render order with the SHA-256 of their text; `origin` is
`host` for a Host section or a replaced kernel section. `describe` adds
`prompt.profile` (the effective entries, texts included) and
`prompt.manifest` (the latest Run's manifest, null before the first Run of
this Session handle).

A checkpoint of a Session without a profile keeps the compatibility-marker-8
envelope byte for byte. A Session with one writes marker 9: the same envelope
plus a seventh section holding the profile, whose length occupies header bytes
184..192. Earlier libraries refuse it as `CHECKPOINT_INCOMPATIBLE` rather than
misreading it. Restore uses the checkpoint's profile, never the Host's, so the
restored Session renders the same system prompt bytes for the same model,
workspace, and tools; a profile the current kernel refuses restores as
`CHECKPOINT_UNSUPPORTED`.

`RunOptionsV1.context_blocks` (with `context_block_count`, null with zero when
absent) carries up to 32 `ContextBlockV1` facts for one `RUN_INPUT_TEXT`,
`RUN_INPUT_MULTIMODAL` or `RUN_INPUT_SKILL` Run — the date, the state of the
Host's page or document, a file the user attached. Each has a label of 1-64 bytes of `[A-Za-z0-9 ._:/-]` starting with a
letter or digit and non-empty UTF-8 text of at most 64 KiB (256 KiB for labels
and texts together); a text may not contain a `<system-reminder>` tag. They are
rendered, in order, into one text part that leads the Run's user record:

```text
<system-reminder>
The host application provided the following context for this request:
# currentDate
Today's date is 2026/10/02.

      IMPORTANT: this context may or may not be relevant to your tasks. You should not respond to this context unless it is highly relevant to your task.
</system-reminder>
```

It is ordinary Conversation content: it enters the durable budget with the
user record, stays in later requests' history (the cached prefix only grows),
and checkpoints keep it. A `RUN_INPUT_SKILL` Run takes the same blocks under
the same rules (#534): the text part leads its invocation record, the user
record that precedes the Skill body, so the Skill's first request carries the
context before the body. A Skill with `context: fork` runs in a child
Conversation whose one user record is the context and the Skill body, in
that order; the Session Conversation keeps the context leading the
invocation record either way. Volatile facts belong here rather than in profile
text, which would move the system prompt and its cache prefix on every change.

The process-wide `METACODES_PROMPT_OVERRIDE_USING_TOOLS` experiment slot sets
the kernel text of `metacodes:using-tools`, so a profile `REPLACE` of that
section takes precedence over it; provider dialect rewrites apply to the
rendered prompt afterwards. Neither is Session customization or part of this
contract.

### Skill catalog and typed input

`runtime_query_skill_catalog` is independent of Session lifetime so a Host may
render a Skill menu before creating its first Task or Session. It resolves one
Workspace authority; it is not a directory-scan mode switch. The safe Zig SDK
therefore deliberately aliases this raw table slot as
`resolveWorkspaceSkillCatalog`. `bind_policy` takes a catalog resolved for the
Session's own workspace root and home, or for another checkout of the same git
repository with the same home: both roots hold their own `.git` and lead to
the same git directory (a main checkout and its linked worktrees, as
`git worktree add` makes them). A teammate in its own worktree binds the
lead's catalog; it reads the Skills from there and still runs its tools in
its own worktree. Any other catalog is refused.

A successful query returns both an immutable catalog handle and a
library-owned descriptor using schema `metask.skill-catalog/v1`. The descriptor
contains a Runtime-local `catalog_scope_id`, content-derived
`catalog_revision`, health, valid `skills[]`, and typed `issues[]`; it never
contains Skill bodies, physical paths, policy internals, or execution mode.
Isolated invalid slots produce `OK + degraded`. Failure to prove the whole
snapshot complete returns `SKILL_CATALOG_INCOMPLETE`, a null handle, and an
empty descriptor. Structural/resource-limit failures use their dedicated
statuses and likewise publish no partial snapshot.

Every issue carries `kind = invalid | unavailable | conflict`, its typed code,
logical `skill_policy_key`, and provider/source provenance. An
`invalid_resource` issue always carries a typed `reason`; every other issue
code carries `reason: null`. The resource reasons are `file_too_large`,
`skill_too_large`, `too_many_files`, `too_many_entries`,
`directory_too_deep`, `path_too_long`, `unsupported_entry`,
`resource_unavailable`, and `resource_changed`. A failing selected Skill never
falls back to a lower-priority candidate with the same invocation name.

An absent source root contributes no candidates. Any other failure to open,
enumerate, or prove the stability of a source root is a catalog-global
discovery failure. Failure to open or stably inspect one entry below that root
is a failed candidate: it remains subject to normal
invocation-name precedence and, if selected, produces a local resource issue.
An uncertain higher-priority candidate therefore never silently exposes a
lower-priority Skill with the same invocation name.

`SkillCatalogQueryV1.reserved0` must be zero. Default discovery merges exactly
`<workspace_home>/.agents/skills` as User scope (`source_instance_id`
`agents.user.default`) and `<workspace_root>/.agents/skills` as Workspace
scope (`agents.workspace.default`); Workspace wins across scopes. If the
canonical paths are equal, AgentCore registers only the Workspace
contribution, avoiding a synthetic self-conflict.

The Host may add at most 64 `SkillSourceV1` local directories. Each source has
scope `SKILL_SOURCE_USER` or `SKILL_SOURCE_WORKSPACE` and a 1..128 byte stable
ASCII `source_instance_id` using letters, digits, `.`, `_`, `:`, or `-`.
Duplicate canonical roots or source ids are invalid. `SkillSourceV1.reserved0`
must be zero.

`SkillSourceV1.skill_namespace` is empty or one name segment (letters, digits,
`_` and `-`, starting with a letter, digit or `_`, no `:`; anything else is
`INVALID_ARGUMENT`). A namespaced source publishes every Skill as
`<namespace>:<name>`, the invocation name the CLI gives a plugin's Skills, and
that full name is what ranks, conflicts, appears to the model and is run: two
plugins' `deploy` Skills and the Workspace's `deploy` coexist as
`alpha:deploy`, `beta:deploy` and `deploy`. Which plugins are enabled and where
their Skills live is the Host's to read; AgentCore takes the source list.

Every source, default or additional, has a signed 32-bit source priority
(Revision 26, #390). `SkillSourceV1.priority` sets it for an additional
source; `SkillCatalogQueryV1.default_user_source_priority` and
`default_workspace_source_priority` set it for the User and Workspace
`.agents/skills` sources (the User value is unused when the canonical home and
root are equal). Every value is valid, higher ranks higher, and 0 is the
priority of every source the Host leaves unconfigured. For each invocation
name AgentCore selects one candidate:

1. Scope first: a Workspace candidate beats every User candidate, whatever
   their source priorities.
2. Within the remaining scope, the highest source priority wins. The selection
   is a normal result: it adds no issue and leaves the catalog `healthy`.
3. Two or more candidates tied at that highest priority are a
   `source_conflict`; the name is not published. Ties among lower-priority
   candidates never affect a unique winner.
4. A selected candidate whose definition or resources fail reports that issue;
   AgentCore never falls back to a lower-priority candidate.
5. Registration order, root paths, and `source_instance_id` order never choose
   a winner.

Names that only a lower-priority source defines stay available. The
`skills[]` entry, its `source_instance_id` and `skill_id`, policy binding, and
execution all name the selected candidate. A query whose priorities are all
zero (a zero-initialized struct) resolves exactly as Revision 25 did:
same-scope candidates with one invocation name conflict.
For example, a Host that registers `<root>/.codex/skills` (priority 0) and
`<root>/.claude/skills` (priority 10) as Workspace sources gets the `.claude`
version of a `review` Skill both define, while a `zig` Skill only `.codex`
has and a `release` Skill only `.claude` has both stay available. AgentCore
has no built-in ranking of directory names; the Host chooses the order.

Resource accounting includes every regular file below the selected Skill root,
including `SKILL.md` and hidden files; no ignore file is applied. Every regular
file counts toward entry, traversal, file, and content limits. Directories and
special entries count only toward the per-Skill entry and catalog traversal
limits. Symlinks and other special entries produce `unsupported_entry`.
Relative paths use UTF-8 bytes, `/` separators, no Unicode normalization, and
no case folding. MiB means `1024 * 1024` bytes. The initial source enumeration
defines the candidates for one query; later additions are observed by a
subsequent query. Atomicity means that the completed immutable snapshot is
published once, not that the Host filesystem is transactional.

AgentCore does not implicitly read `/etc/metacodes/skills`, `.claude/skills`,
`.codex/skills`, or `.metacodes/skills`. A Host may explicitly register any
local directory only when its contents already use the canonical Agent Skill
format. Directory names do not select a parser; Revision 32 has no Claude/Codex
format adapter or public Provider Registry. The projected provider id is
`agents.directory`.

Each valid `skills[]` entry exposes separate identities:

- `skill_policy_key`: the logical invocation slot, equal to
  `invocation_name` in Revision 32;
- `provider_id`, `source_scope`, `source_instance_id`, and `contribution_id`:
  source identity;
- `content_revision`: body/resources identity;
- `skill_id`: the concrete source + contribution + content execution identity.

`skill_id`, `contribution_id`, `content_revision`, and `catalog_revision` are
64-character lowercase hexadecimal digests. A content change creates a new
`content_revision` and `skill_id`. Policy and execution never authorize a bare
logical name.

Each valid `skills[]` entry contains this fixed argument-schema shape:

```json
{
  "argument_schema": {
    "schema": "metask.skill-arguments/v1",
    "max_values": 64,
    "names": ["target", "scope"]
  }
}
```

Each entry also carries `argument_hint`, the Skill's own argument hint ("" when
it declares none), and `user_invocable`, false for a Skill that declares
`user-invocable: false`, so a Host builds its `/` completion from the
descriptor alone.

`names[]` supplies ordered positional labels for consumer UI:
`arguments_json.values[i]` corresponds to `names[i]`. Names do not declare
required arity. A caller may submit zero through `max_values` strings, including
values beyond `names.len`; `max_values` is the wire upper bound.

`workspace_epoch` is an opaque byte token supplied by the Host. It is compared
only for byte equality inside one canonical Workspace scope and need not be
parseable, monotonic, or comparable across Hosts. Canonical empty `{NULL,0}`
means that the Host has no external Workspace generation. The Host changes the
token when its external Workspace binding generation changes. The token enters
the catalog-revision hash, so changing it produces a new revision and may make
an input prepared for a differently bound Session return `STALE_CATALOG`.

The Host releases its catalog handle exactly once with
`skill_catalog_release`. Session create and idle-only rebind retain their own
reference, so the Host may release its handle immediately after either call
succeeds. A catalog must belong to the same Runtime and canonical Workspace
binding.

`SkillPolicyV1` is default-deny and lists only granted concrete `skill_id`
values. Empty means deny all. `granted_skill_states` (offset 24, the first
former reserved word) is null or points at one state per granted id, the
CLI's `skillOverrides` states; null grants every listed Skill
`METASK_AGENTCORE_SKILL_STATE_ON`:

| State | Model listing | Model `Skill` call | `RUN_INPUT_SKILL` |
|---|---|---|---|
| `SKILL_STATE_ON` (0) | name and description | yes | yes |
| `SKILL_STATE_NAME_ONLY` (1) | name only | yes | yes |
| `SKILL_STATE_USER_INVOCABLE_ONLY` (2) | not listed | refused | yes |
| `SKILL_STATE_OFF` (3) | not listed | refused | refused |

Any other value is `INVALID_ARGUMENT`. The `Skill` tool's description and the
system prompt's `# Available skills` section are built by the same functions
the CLI uses for `skillOverrides`, so one state gives the model the same text
on both. The Host still reads the settings files; AgentCore takes only each
Skill's state. Session create/restore require Catalog and Policy
to be both present or both absent. The raw `session_update_skills` slot (safe
SDK alias `sessionBindSkillPolicy`) jointly validates the replacement Catalog
and Policy and atomically commits them only while idle. Any failure preserves
the complete previous binding; it never partially disables exceptions or
unbinds the old catalog. Rebind does not modify Conversation or `run_id`.

`session_run_input` accepts exactly one tagged input. Every kind populates
only its own fields; every other view stays canonical empty, and the
`parts`/`part_count` pair is null/zero except for the multimodal kind:

- `RUN_INPUT_TEXT`: only `text` is non-empty; it is bounded to 16 MiB before
  pointer access or UTF-8 decoding. Slash-looking text has no special meaning.
- `RUN_INPUT_SKILL`: `text` is canonical empty and the Session must have a
  bound catalog. `skill_id`, `catalog_revision`, and `arguments_json` identify
  an explicit Host invocation. Arguments are canonical empty or
  `{"values":["..."]}`, with at most 64 values and 1 MiB encoded JSON.
- `RUN_INPUT_CONTINUE_HISTORY`: all payloads are canonical empty, and context
  blocks are absent. It runs the current history without adding a user record;
  empty history or unanswered tool calls are refused before admission.
- `RUN_INPUT_MULTIMODAL`: `text` and the Skill fields are canonical empty;
  `parts` points at 1..64 (`MAX_RUN_INPUT_PARTS_V1`) ordered `RunInputPartV1`
  elements borrowed for the synchronous call. The parts become one user record
  preserving Host order. Each element carries `struct_size` exactly 72, zero
  reserved words, and exactly the fields of its kind:
  - `RUN_INPUT_PART_TEXT`: non-empty UTF-8 `text`; `media_type` and `data`
    canonical empty.
  - `RUN_INPUT_PART_IMAGE`: `media_type` equal to one of `image/png`,
    `image/jpeg`, `image/gif`, or `image/webp` (the same allowlist the
    built-in Read tool derives from file extensions), plus non-empty `data` in
    standard base64 with `=` padding and no whitespace whose decoded header
    bytes match the declared `media_type` signature (PNG, JPEG, GIF87a/GIF89a,
    or WebP; mismatched or non-image payloads are rejected with
    `METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` and a diagnostic naming the part
    index, without relabeling); `text` canonical empty. One image payload is
    bounded to `MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1` (5,000,000 bytes — exactly
    the base64 encoding of the Read tool's 3.75 MB raw-image cap). Raw image
    bytes never cross the ABI.

  Every declared part length is bounded before the matching payload pointer is
  dereferenced, and the summed part payload (text, media type, and base64
  bytes) is bounded by the same 16 MiB input cap as `RUN_INPUT_TEXT`. Count,
  per-image, and total-payload violations return
  `METASK_AGENTCORE_STATUS_RESOURCE_LIMIT`; every other malformed part is
  `METASK_AGENTCORE_STATUS_INVALID_ARGUMENT`.

  After wire validation, and before admission or any Provider request, a
  multimodal input containing at least one image part is preflighted against
  the Session's current model's image input (the same answer the provider
  serializers enforce; see "Model capabilities"). A refused input returns
  `METASK_AGENTCORE_STATUS_IMAGE_INPUT_UNSUPPORTED` (28) when a source - the
  Host's declaration, the provider catalog, or the built-in model-family
  table - says the model does not take images, and
  `METASK_AGENTCORE_STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN` (29) when none of
  them says anything about the model. Either way nothing advances `run_id`,
  mutates Conversation, or reaches the Provider — the same pre-Provider
  discipline as the provider-protocol codes above. After 28 the Host may
  retry the same `run_id` after `session_set_model`, or resubmit without
  images; after 29 it may also declare the model in
  `SessionHostConfigV1.model_capabilities` (a new Session or a restore). A
  parts array with no image part needs no image capability. Images in user
  input are never silently dropped, OCR'd, or replaced with placeholder text.

Observable validation order is fixed: malformed wire/identity is
`INVALID_ARGUMENT`; mismatched pinned revision is `STALE_CATALOG`; an unknown
concrete id is `SKILL_NOT_FOUND`; an ungranted concrete id is
`SKILL_POLICY_VIOLATION`; malformed values are `INVALID_SKILL_ARGUMENTS`; and
unavailable execution is `SKILL_UNAVAILABLE`. These failures occur before Run
admission and do not advance `run_id` or mutate Conversation.
Materialization begins only after admission, is private to that activation,
and is removed before terminal return. A Skill can only narrow the Session's
tool, shell, and permission authority.

Text, multimodal, and typed Skill input share one root-record admission
invariant. Text and multimodal reserve their exact encoded root record —
for multimodal that is the checkpoint-encoded ordered text/image user record —
and Skill reserves its exact canonical invocation record before admission.
Skill body rendering may read referenced files or run declared shell
injection, so it remains inside the admitted Run. Before Conversation
mutation, AgentCore atomically replaces the invocation-only estimate with the
exact generated root records. Input-cap failure becomes a bounded
resource-limit outcome and durable-budget shortage becomes a budget-exhausted
outcome. AgentCore neither reserves the entire input cap as a fictional Skill
payload nor moves effectful materialization before admission. An admitted
multimodal record persists through `session_export_checkpoint` as ordered
block tags 1/5, so a restored Session resends the original image bytes; unknown
saved-session extension blocks persist through checkpoint block tag 8 so
restore preserves them verbatim without projecting them to providers.

The Session configuration owns the provider model binding. Skill metadata
cannot replace it: inline Skills ignore `model`, fork Skills with an empty
model or `inherit` use the Session model, and any other fork model is
unavailable in AgentCore. An explicit typed invocation returns
`SKILL_UNAVAILABLE` before admission, so it does not consume `run_id`,
materialize, mutate Conversation, or send a provider request. The Run-local
`Skill` tool reports the same condition as an ordinary structured tool error
with code `ModelOverrideUnavailable`; it does not create a child Run or poison
the outer Run. Every admitted fork child therefore sends the Session model.

A consumer normally uses the Skill ABI in this order:

1. During draft creation, resolve a complete Workspace catalog and render its
   descriptor. On `SKILL_CATALOG_INCOMPLETE`, retain the last-good result.
2. Build a default-deny Policy from concrete descriptor ids and create a
   Session bound to Catalog + Policy.
3. Release the Host's catalog handle; the Session retains its own reference.
4. Submit `RUN_INPUT_SKILL` with an identity and revision from that descriptor.
5. On `STALE_CATALOG`, query again, re-resolve and re-authorize the concrete
   identity from the new descriptor, wait until the Session is idle, atomically
   rebind Catalog + Policy, release the new Host handle, and retry with the same
   `run_id` because the rejected Run was never admitted.

Changing source files alone does not mutate a Session's immutable snapshot;
the old body and resources remain pinned and executable until rebind.
`STALE_CATALOG` means that the input revision differs from the revision
currently bound to the Session. If the new descriptor removes the Skill or
reports it as an issue, the consumer must not blindly retry.

The internal Workspace scope-identity domain remains
`metask-agentcore/abi-v1/revision-5`. It identifies the scope algorithm first
introduced in Revision 5 and is intentionally independent of the current ABI
revision so compatible checkpoint Workspace bindings remain stable.

When a bound snapshot contains at least one model-invocable Skill, AgentCore
adds one Run-local provider tool named `Skill` to both Text Runs and explicit
Skill Runs. It is an internal projection, not another ABI entry point. Its
input is exactly `{"name":"<invocation_name>","values":["..."]}`; `values` is
optional, `origin` and all other fields are invalid, and names resolve only in
the snapshot pinned by that Session. The tool schema and description omit
`disable-model-invocation` Skills. Guessing such a name still fails closed as
an ordinary tool result and never falls back to prompt text.

An inline Skill's body record, from the `Skill` tool or `RUN_INPUT_SKILL`,
starts with `Base directory for this skill: <dir>` and a blank line, as the
CLI's and a fork's do, so relative paths in the body (`scripts/`, references)
resolve. `<dir>` is the activation's materialized tree, which lives until the
Run ends.

Inline and fork calls reuse the same typed activation, materialization, and
immutable PolicyFrame lineage as explicit input. Nested activation starts
from the current frame and therefore cannot restore authority removed by an
outer Skill. `Skill` is a serialization boundary: no later tool call in the
same provider response may be speculatively executed before its policy change.
Inline materializations live until Run quiescence; fork execution is
synchronous within the same Host Run and projects its public text and usage
through the ordinary event stream. The provider tool name `Skill` is reserved:
Runtime creation rejects a Host tool with that name.

Fork children cannot suspend for Host UI interaction in Revision 32. Their UI
requester is unavailable, so a child question or permission request fails
closed as an ordinary fork/tool failure attributed to the outer Run. Inline
execution may use the outer Run's synchronous UI callback.

AgentCore exposes no slash parser, Command registry, route field, or
product-specific command. A consumer resolves its own Commands first, maps a
catalog hit to typed Skill input, and treats an unresolved slash as its own
product decision.

### MCP Runtime catalog and Session view

Revision 32 supports exact MCP `2026-07-28`, `2025-11-25`, and `2025-06-18`
connections. Public negotiation codes preserve Revision 6 meanings:
`auto=1`, `modern_only=2`, and exact `legacy_only=3`; exact
`legacy_2025_06_only=4` is appended. Runtime owns negotiation,
transport, canonical catalogs, cache expiry, and immutable generations;
Session owns only a filtered selection, while each Run pins an admitted Tool
environment. Credentials, live connections, and request state never enter a
Session checkpoint.

`auto` probes Modern first. A validated `MethodNotFound` may enter Classic;
stdio probe timeout or child exit may also enter Classic. For Streamable HTTP,
a completed response is reported as `MCP_EXCHANGE_RESPONSE` with its final HTTP
status and body. A bare HTTP 400 from the disposable `server/discover` probe is
Classic evidence; a complete, request-id-matching JSON-RPC response overrides
that default. Strictly valid `-32022` data contributes its `supported` versions,
and malformed typed `-32022`, other JSON-RPC errors, 401/403, every status other
than 2xx/400, and transport failures do not downgrade. No body-shape or string
heuristic is used. Classic starts with an exact 2025-11 request. If that response
selects 2025-06, Runtime closes the connection and reopens exact 2025-06 once.
Only the final exact-era handshake may publish capabilities or create the
operational client. The client is the repository's one MCP implementation
([MCP_ARCHITECTURE.md](MCP_ARCHITECTURE.md)); these rules are its strict profile.

The Host-owned Connector is also the MCP transport compliance boundary. Every
successful `open` must create a connection context permanently bound to the
provided purpose and exact `requested_era_code`. For Streamable HTTP, the Host
must retain response headers and attach the exact era as
`MCP-Protocol-Version` to every request after successful initialization; when
the server returns `MCP-Session-Id`, the Host must retain it in that connection
context and send it on subsequent HTTP requests. Disposable probes, actual
connections, and connections reopened for another era must not share
`MCP-Session-Id` values or other connection-scoped mutable protocol state.
Host-configured credentials, including authentication cookies, may be reused
only within the same authentication context. The Host must never change an
existing connection's era after inspecting an initialize response: AgentCore
closes a mismatch and performs the exact-era reopen itself.

The `metask_agentcore_mcp_cancellation_v1` descriptor, its `ctx`, and its poll
callback are borrowed only for the synchronous request or notification callback
invocation. A Host must not retain the descriptor or poll it after that callback
returns.

| Responsibility | Owner |
|---|---|
| Candidate selection and validation of the server-selected protocol | AgentCore |
| Closing a mismatch and performing an exact-era reopen | AgentCore |
| JSON-RPC request bodies and Classic lifecycle ordering | AgentCore |
| Probe HTTP status gate, JSON-RPC validation, and era selection | AgentCore |
| HTTP headers, authentication, cookies, session IDs, and connection pooling | Host Connector |
| Reporting every completed HTTP response's final status and body | Host Connector |
| Binding one connection context to `purpose_code` and `requested_era_code` | Host Connector |

Revision 32 separates MCP control and result traffic in the type system.
`McpConnectorV1.request` writes a 40-byte `McpResponseV1` only for bounded
discovery/initialize/catalog control frames. Stdio responses use
`http_status == 0`; Streamable HTTP completed responses use their final status
in the range 200..599. Non-response outcomes use status zero and an empty body.
`release_response` keeps its signature: canonical `{NULL,0}` is never released;
for every other body token AgentCore calls it exactly once with
`&response.body`, including an invalid `{ ptr != NULL, len == 0 }` token. On
actual connections, stdio and HTTP 2xx enter the era parser, HTTP 401/403 map
to `auth_error`, and every other HTTP status maps to `server_error` before
protocol parsing. These failures never switch era or replay `tools/call`.
`MCP_EXCHANGE_FATAL` permanently retires the connection from dispatch; a later
catalog refresh must open a replacement.

`request_tool_stream` is the sole `tools/call` operation: AgentCore creates a
private Session capture before the callback, lends a synchronous
`HostResultSinkV1`, and requires the Host to write the complete JSON-RPC
response from byte zero. The sink advertises a 129MiB response-frame ceiling;
the final model-visible result remains subject to the 128MiB artifact ceiling.

After the callback returns `MCP_EXCHANGE_RESPONSE`, AgentCore seals the private
capture and performs streaming UTF-8/JSON, depth, node, duplicate-key,
JSON-RPC version/id, exact-era result, `content`, `isError`, `_meta`, and
`structuredContent` checks. Only the exact successful top-level `result` byte
range is copied into CAS; the JSON-RPC wrapper is not model-visible. Small
results remain inline. Large successful results become the same path-free,
content-addressed envelope used by Host/process/native tools and are recovered
with `ReadArtifact`. Remote JSON-RPC errors, `isError=true` business results,
malformed frames, cancellation, overflow, and partial connector failures are
bounded structured errors or typed call failures and never publish the private
capture. A connector must not retain the borrowed sink or call it after return.

`metask_agentcore_mcp_notify_fn_v1` has only two outcomes:
`MCP_NOTIFY_OK` means the notification was committed, and `MCP_NOTIFY_FAILED`
means it was not. AgentCore does not branch on a Host-side failure category and
does not retry or replay a failed notification; detailed transport outcomes
belong to `open` and `request`, where AgentCore can act on them.

`runtime_describe_mcp` returns `agentcore.mcp-catalog/v1`. Every server entry
contains `server_binding_identity`, namespace, negotiated protocol,
fingerprint, `cache_scope`, `fresh`, `ttl_remaining_ms`, and its Tool range.
`fresh` and `ttl_remaining_ms` follow the MCP caching contract: `ttlMs` says
how long a listing may be reused before it is fetched again, like HTTP
`max-age`, so `ttlMs: 0` is stale on arrival and a negative value counts as
`0`. Modern TTL is capped by Runtime policy; Classic adapters receive a
conservative default TTL. Staleness never removes Tools: Session selection,
`update_selection`, restore and Run admission all use the latest published
catalog whether or not its servers are fresh. A stale server is fetched again
by the next `refresh`, and by `apply_configuration` even when its
configuration is unchanged. An already admitted Run keeps its immutable
environment until terminal completion.

`McpServerV1.configuration_fingerprint` is the Host's nonzero, non-secret name
for the connection a server binding reaches: its endpoint, transport target
and the principal it authenticates as, as the Host defines them. AgentCore
never sees the endpoint, so this value is the connection identity it trusts.
Each MCP Tool's permission binding (`permission_binding` in
`runtime_describe_mcp` and Session `describe`, `tool.binding` in Permission
requests and `permission_provenance`) binds the server binding, the MCP Tool
name, the semantic schema and that fingerprint, and Session grants match on
it (#389):

- **Endpoint moved.** When `apply_configuration` keeps a server binding, Tool
  name and schema but changes the fingerprint, a Session that selected the
  Tool keeps it, and its next call asks again or falls back to the
  permission mode. An `allow_session` or `deny_session` answer given over the
  old connection never decides for the new one. A Host allow or deny rule
  names a Tool, not a connection, so it decides on either.
- **Same connection.** A change that keeps the fingerprint (namespace, client
  information, timeout, negotiation policy, protocol limits) is the same
  connection. The Runtime may reconnect, and grants keep deciding.
- **Host duty.** A Host changes the fingerprint whenever the endpoint, the
  transport target or the authenticated principal changes, and keeps it when
  only a credential for the same principal rotates; secret bytes and digests
  of them never go into it. A fingerprint that hides a move lets grants
  follow it; one that changes on every token refresh asks again each time.
- **Old grants are dropped.** A grant bound to a connection its server has
  left can never decide again, so the Session drops it at the first point
  that sees the change, and reports it:

  | Where | Dropped grants are reported as |
  |---|---|
  | The next Run call, before admission | Session `describe`: `restore.invalidated_mcp_bindings`, `restore.health` `degraded`; no issue |
  | `update_selection` | The same |
  | Restore | Restore report `permission.invalidated_rules` with a `permission` issue (reason `unavailable`, the grant's binding); health `degraded` |

  A change undone before any of these sees it changes nothing. Session
  `describe` reports each Tool's binding for the connection the Session last
  saw: at create, `update_selection`, restore or that Run.

One server's transport, protocol, or catalog resource-limit failure produces a
server-scoped issue and does not suppress healthy servers in the same refresh.
Only Runtime-local failures such as allocation exhaustion abort the refresh.
Modern `tools/list` cache metadata is required; `server/discover` may omit both
cache fields. Each server TTL starts when that server's discovery completes,
not when the multi-server refresh began.

A Host tool's `input_schema_json` root accepts `type` (which must be
`"object"`), `properties`, `required`, and a boolean `additionalProperties`.
Any other root keyword is `STATUS_INVALID_ARGUMENT` with an `InvalidSchema`
diagnostic, because AgentCore refuses to accept a constraint it cannot then
preserve through tool storage, catalog cloning, and Provider request
construction. A boolean `additionalProperties` is preserved end to end and
appears in the Provider request; the schema-valued form
(`"additionalProperties": {...}`) has no internal representation and is
therefore still rejected rather than silently dropped. Nothing here validates
tool arguments against the schema: the constraint is declaration forwarded to
the model provider, which remains the authority on JSON Schema semantics.

Canonical MCP schemas are retained losslessly and dialect-transparently.
Absent `$schema`, explicit JSON Schema 2020-12, explicit Draft-07, and any
other string dialect declaration do not by themselves affect Tool
availability. AgentCore validates bounded JSON structure and the MCP input
object envelope, then projects the common `type`/`properties`/`required` shape
to model providers, plus a boolean root `additionalProperties`; root `$schema`
and non-projected root keywords remain only in the canonical record. A
schema-valued `additionalProperties` is one of those non-projected keywords —
retained canonically, not forwarded, and never a reason a Tool becomes
unavailable.

Forwarding the boolean form is a deliberate behavior change (issue #35): it was
previously dropped, so a server that closed its argument object advertised an
open one to the model. Tools whose schema declares it therefore serialize
differently than they did before, which invalidates the provider prefix cache
for those Sessions once. Tools that never declared it are byte-identical. This is not a claim that AgentCore implements any
complete JSON Schema dialect.

Provider projection must nevertheless be structurally complete. A `$ref` or
`$dynamicRef` inside the projected `properties` tree is unavailable with
`provider_critical_projection_loss`, because the common Provider Tool shape
does not carry the canonical root `$defs`; AgentCore does not silently emit a
dangling reference or resolve it locally. Root `required` entries must be
unique and name projected properties. These are projection-integrity checks,
not JSON Schema instance validation.

Before `tools/call`, AgentCore validates that arguments are a bounded JSON
object and applies Permission, Skill restrictions, and canonical Tool identity.
The MCP server remains authoritative for JSON Schema semantics. AgentCore does
not locally reject an invocation for `required`, property type, `enum`/`const`,
reference, or other schema-constraint mismatch. When `outputSchema` is present,
a successful result must still carry `structuredContent`, but its schema
semantics are server-owned. An `isError=true` Tool business error may omit
`structuredContent` without losing its typed content.

For Host-supplied MCP connectors, Catalog is the sole executable admission
authority. Configuration-file connections use the separately enabled
`connect_configured` path below. A Snapshot stores only a
canonical Tool and stable model alias for each admitted entry. Structurally
invalid, over-budget, or projection-incomplete schemas and tools requiring MCP
Tasks are visible only as catalog issues and cannot be found or selected;
dialect and semantic keywords alone never create such an issue. Session
materializes a provider
`PreparedTool` only for selected admitted entries; a non-allocation disagreement
with the recorded envelope admission is an invariant violation. View
destruction releases materialized tools before releasing the retained
Snapshot. MCP Tasks, notification pumping, and automatic request replay remain
outside Revision 32.

The value-only MCP checkpoint section has one current `MCPSEL` format and no
independent revision axis. Its decoder rejects every earlier `R6MCP`/`R7MCP`
encoding. Era remains provenance rather than a selection fingerprint input.
The section records no configuration fingerprint: restore binds the selected
Tools to the current catalog's, and the permission section's grants restore
only where their binding names that connection. MCP grants in checkpoints
exported before #389 carry the earlier connection-free binding, so restore
invalidates them.
The outer AgentCore ABI Revision 40 remains the sole compatibility boundary.

### Model-visible MCP diagnostics

MCP Tool failures currently reach the model as compact JSON with `code`,
`phase`, and nullable `rpc_code`. These strings are diagnostic output, not C ABI
`Status` values or a stable ABI control vocabulary; Hosts must not branch
on their spelling or use them to broaden Tool authority. The current uncertain
delivery code is `indeterminate`. Stabilizing this vocabulary requires a later
explicit contract decision rather than treating leaked enum names as wire API.

The diagnostic is the `detail` of the tool error the model reads; the error
around it says whether calling again within the Run can help. A failure the
Run cannot recover from is a `system_error` with `recoverable: false`:

| Diagnostic `code` | What happened | `recoverable` |
|---|---|---|
| `instance_unavailable` | The instance was retired (a connector answered `MCP_EXCHANGE_FATAL`, or the instance was replaced or removed). Nothing is sent until the Host publishes a replacement through a catalog refresh or Apply | `false` |
| `indeterminate` | The request left and no answer came (`MCP_EXCHANGE_INDETERMINATE`, or the `MCP_EXCHANGE_FATAL` that retires the instance). The server may have executed the call | `false` |
| `auth_error` | The server or the connector refused the credentials (`MCP_EXCHANGE_AUTH_ERROR`, HTTP 401 or 403) | `false` |
| `child_exit` | The server process exited (`MCP_EXCHANGE_CHILD_EXIT`) | `false` |
| `timeout`, `network_error`, `server_error`, `resource_limit`, `cancelled`, or a protocol diagnostic such as `invalid_field` | The next call may succeed | `true` |

A result the server itself marks `isError` is the tool's answer, not a failure
of the call: the model reads its content unchanged.

Each `recoverable: false` result counts toward the environment-fault stop. It
is reported as an `environment_fault` event (with
`CALLBACK_FLAG_EXTENDED_EVENTS`), and the third one in a Run ends it with
`tool_loop` after the results are in the Conversation, so an unattended Run
does not keep calling a server it has lost. Before #1319 every MCP failure
reached the model as `recoverable: true` and none of them counted.

### Permission rules

A Host states standing policy as three lists of rule strings,
`permission_rule_set_v1.allow`, `.ask` and `.deny`: at Session creation
(`permission_rules` in the Session configuration) and later through
`session_control.update_permission_rules`. An update replaces the whole set
atomically at the idle boundary (`BUSY` while any facade call, Run or
background sub-agent is active, `INVALID_STATE` on a poisoned Session), starts a new policy generation
and so clears every Session grant. A set holds at most 1024 rules, each 1 to
65,536 bytes of UTF-8 and 1 MiB in total; exceeding a limit returns
`RESOURCE_LIMIT` and any rule that does not parse returns `INVALID_ARGUMENT`,
in both cases with nothing published. AgentCore reads no settings file: these
lists are the only Host-imported rules.

**Syntax.** Tool names are exact and case-sensitive, and a rule names one Tool:
`Edit(...)` does not cover `Write`, so a Host that means both writes both.

| Rule | Matches |
|---|---|
| `Tool`, `Tool(*)`, `Tool()` | every call of that Tool |
| `Bash(pattern)` | the shell command (below) |
| `Read(path)`, `Edit(path)`, `Write(path)` | that Tool's target path (below), read from `file_path`, else `notebook_path`, else `path` |
| `WebFetch(domain:example.com)` | a `url` whose host is exactly `example.com`; `domain:*.example.com` matches its subdomains only |
| `Skill(name)`, `Skill(prefix *)` | the Skill tool's `name` argument, exactly or by prefix |
| `mcp__server`, `mcp__server__*`, `mcp__server__tool` | MCP Tools of that server, or one Tool (below) |

Every other Tool takes only the bare form. A specifier on any other name parses
but is read as a Bash pattern over a `command` argument, which no other
built-in has, so such a rule never matches (and on a Host Tool it would match
an unrelated `command` argument). `Glob` and `Grep` in particular take no path
specifier. `WebFetch(...)` without `domain:` and an opening `(` without a final
`)` do not parse.

**Bash patterns** describe one command. `git status` matches exactly;
`npm run *` and `npm run:*` match `npm run` or anything starting with
`npm run ` (a word boundary); `*` anywhere else matches any characters,
spaces included. Compound commands (`&&`, `||`, `;`, `|`, `|&`, `&`, newline)
are split: an allow rule must match every segment, a deny or ask rule any
segment, so `Bash(git *)` does not allow `git status && rm x` and `Bash(rm *)`
denies it. Benign wrappers (`timeout`, `nice`, `nohup`, ...) are seen through
by every rule; other wrappers (`env`, `xargs`, ...) only by deny and ask rules.

**Path patterns** start with an anchor:

| Prefix | Base in AgentCore |
|---|---|
| `//` | the filesystem root; on Windows, the root of the target path's own drive, written without the drive letter (`//Users/me/out/**`) |
| `~/` | the Workspace home |
| `/` | the **Workspace root**, not the filesystem root |
| `./` or none | the Workspace root as well: a Session has no process cwd, so both "project root" and "cwd" are `workspace_root` |

After the anchor, `*` matches within one path segment and `**` across
segments (`**/` also matches zero segments); a pattern without `/` matches a
basename at any depth below the base. There is no `?` or character class. The
target is first made what the tool will open: JSON-unescaped, relative paths
joined to the Workspace root, `~/` to the Workspace home, `.`/`..` folded. On
POSIX an existing path is also resolved through symlinks: an allow rule must
match both the written path and its target, a deny or ask rule either. On
Windows comparison is case-insensitive, `\` equals `/`, and symlinks are not
resolved.

**MCP and Host Tool names.** An MCP rule uses the server's namespace and the
MCP tool name the server reports: `mcp__weather__get_forecast`. It never uses
the opaque model-facing alias (`mcp__weather__` plus a digest) that appears in
Tool events. A Host Tool (`host_tool_v1` or a stream tool) is named exactly as
registered, with nothing added (`open_tab`, not `host__open_tab`); a
process-package contribution is named by its namespaced global tool name, the
name the model sees.

**Evaluation order.** For each call the first step that decides wins; the
`permission_provenance.source` it records is shown in parentheses.

1. An active Skill's tool policy (`active_skill`): a call outside it is denied.
   A Skill only narrows; it never allows.
2. Any matching **deny** rule (`explicit_deny`).
3. Core safety (`core_safety`): a `Write`, `Edit` or `NotebookEdit` of a
   protected path (`.git/`, `.ssh/`, `.aws/`, `.gnupg/`, `.env`, shell
   profiles, ...), however it is spelled (either separator, any case or canonical form;
   [doc/API.md](API.md#permission-modes-at-startup)), asks, one through a
   symbolic link whose target does not exist denies, a
   `Bash` or `Monitor` command that writes a stored password out (a
   credential read whose output goes to a file other than `/dev/null`, a
   `tee`, `-o`, `dd of=`, `Export-Clixml`, `Out-File` or a heredoc in the same
   command, `security export`, `security dump-keychain -d`) asks in every
   permission mode, and MCP arguments that fail the tool's schema deny. Such
   a prompt never offers `allow_session`. A command that only reads a stored
   password (`security find-generic-password -w`, `secret-tool lookup`,
   `Get-StoredCredential`) asks in every mode except full access, and its
   output is hidden from every Host. Classes are judged after quote removal
   and on the subcommand the shell computes; a subcommand or argument taken
   from a variable or a substitution counts as a read. A `source`, `.` or
   `eval` of a variable or a substitution, or a `bash -c` or `python3 -c`
   whose script holds one, counts as a read only when the command's text
   names a credential tool somewhere.
4. A matching Session deny grant (`session_deny`).
5. Any matching **ask** rule (`explicit_ask`).
6. Any matching **allow** rule (`explicit_allow`).
7. A matching Session allow grant (`session_allow`).
8. The permission mode. Built-ins use Core's classification
   (`builtin_classification`): `Write` and `Edit` edit, `Bash` executes, and
   every other built-in reads. `full_access` and `auto` allow everything the
   earlier steps leave open, and `dont_ask` denies everything. `default` allows
   reads and asks the rest; `accept_edits` also allows `Write` and `Edit`
   inside the Workspace root and asks for them outside it. In `default` and
   `accept_edits` a read-only Bash command (or one the Workspace sandbox really
   confines, when it is set to auto-allow them) is allowed. Host, process and
   MCP Tools (`mode_fallback`) ask in `default` and `accept_edits`; `dont_ask`
   denies them and `auto` and `full_access` allow them.

The settings disable bits do not enter the ABI: `disableBypassPermissionsMode` and
`disableAutoMode` from a settings file have no effect on an ABI Session, and a Host that
wants them to hold must not offer those modes itself. The deny, ask and allow rules that a
Host passes in apply as before. Which modes a Host offers, and what it does with a mode
update, is the Host's own policy. `auto` (code 3) is an
allow-everything mode for every Tool kind: built-in, Host and MCP Tools run without a
prompt, while the earlier steps (deny and ask rules, protected paths, the credential-store
guard) still decide first. This changes the behavior of code 3 for ABI Hosts that
previously received a prompt for each Tool call under `auto`.

Under `dont_ask` a call that would ask is denied without calling the Host. A
call that does ask calls the Host and records `callback` with its response.

The lists are not ranked by specificity: any matching deny beats every allow,
and any matching ask beats every allow. A bare `ask: ["Write"]` therefore
overrides `allow: ["Write(/outputs/**)"]`. To allow one directory and ask for
everything else, write only the allow rule and let step 8 ask.

**Example.** Workspace root `/Users/me/MetaBrowser`, mode `default`. Writes and
edits under `/Users/me/MetaBrowser/outputs` need no prompt, every other write
still asks, and the Read tool may not open anything under `secrets`:

```json
{
  "allow": ["Write(//Users/me/MetaBrowser/outputs/**)",
            "Edit(//Users/me/MetaBrowser/outputs/**)"],
  "ask": [],
  "deny": ["Read(//Users/me/MetaBrowser/secrets/**)"]
}
```

Because both directories are inside the Workspace, `Write(/outputs/**)`,
`Edit(/outputs/**)` and `Read(/secrets/**)` are equivalent. Writing
`Write(/Users/me/MetaBrowser/outputs/**)` is a valid rule that never matches:
it names `<workspace_root>/Users/me/...`. Path rules govern only the named file
Tool: `Glob` and `Grep` still list `secrets`, and Bash reads whatever its own
rules allow, so a Host that must keep a directory unreadable also denies
`Glob`, `Grep` and the Bash commands concerned, or keeps the directory outside
the Workspace.

### Permission mode updates

`session_control->update_permission_mode(session, permission_mode_code,
out_error)` changes an existing Session's permission mode in place. The
handle, the logical Session ID, the Conversation and every other Session
setting stay as they are; checkpoint export, destroy and restore are not
needed.

- **Boundary.** Idle, or during a Run, from any thread, including a callback of
  that Run, as the CLI's Shift+Tab changes the mode of a running turn. While a
  compaction, a checkpoint export or another mutation is active it returns
  `BUSY`. A poisoned Session returns `INVALID_STATE`, and a code that is not
  one of the five `METASK_AGENTCORE_PERMISSION_*` values returns
  `INVALID_ARGUMENT` with a diagnostic. A mode the Session's settings disable
  (`disableBypassPermissionsMode`, `disableAutoMode`) would also return
  `INVALID_ARGUMENT`, diagnostic `PermissionModeDisabled`; a Session's
  settings are the Host-imported rules, which cannot disable a mode, so this
  does not occur in revision 40. None of these changes anything.
- **Effective point.** The first permission decision after the call returns
  `OK`: the first Tool call of the next Run, or, during a Run, the next Tool
  call that Run decides. A Tool call already decided runs to completion under
  the decision it got, and a Permission request already sent to the Host is
  answered under the generation it carries. Sub-agents and forked Skills keep
  the mode they started with, as the CLI's scoped copies do.
- **Grants.** A new mode is a new policy. The call starts a new policy
  generation and revokes every Session grant, `allow_session` and
  `deny_session` alike (`allow_tool` and `deny_tool` stay), as
  `update_permission_rules` does: an answer the Host
  gave under one mode is not carried into another, whether the new mode is
  stricter or looser. A Host that needs a call blocked under every mode states
  it as a deny rule, which a mode change does not touch. Setting the mode the
  Session already has is a no-op that keeps the generation and the grants.
- **Atomicity.** The new policy fingerprint, the replacement permission state
  and its durable budget admission are prepared before anything is published.
  A failure, including `CHECKPOINT_BUDGET_REQUIRED` from that admission, leaves
  mode, generation, grants and fingerprint as they were. During a Run the call
  sets the mode at once and the Run publishes the new generation, fingerprint
  and revoked grants at its next permission decision, or when it ends if it
  decides nothing more; the durable size is then counted in the Run's own
  end-of-Run measurement. Changing the mode back before that publication
  keeps the generation and the grants. The `config_changed` event for the new
  mode comes from the Run when it publishes, never from inside the call, so
  calling from the Run's `on_event` callback does not re-enter it, and a mode
  changed back before publication is not announced. One published when the
  Run ends arrives as an idle observation, with no `RunContextV1`, before the
  Run's call returns. A publication that fails during the
  Run denies that Tool call and fails the Run (`OUT_OF_MEMORY` or
  `RESOURCE_LIMIT`); one that fails when the Run ends restores the previous
  mode and reports it with `config_changed`.
- **Observability.** `describe` reports `permission_mode` (`default`,
  `accept_edits`, `auto`, `dont_ask` or `full_access`) beside the
  `policy_generation` it belongs to. Permission requests and
  `permission_provenance` events carry the same generation.
- **Checkpoints.** The policy fingerprint after a change is the one a Session
  created with the new mode and the same Host authority has. Export records
  the new mode, fingerprint and generation and holds no revoked grant, so no
  restore can bring one back. A restore under the same mode and authority
  keeps the generation; a restore under a different policy advances it and
  discards the grants, as for any restore. The restore report and `describe`
  count each discarded grant as invalidated, with an issue for it. Restore
  health is `degraded` exactly when some Skill, Permission or MCP grant was
  invalidated: a different policy over a checkpoint without Session rules
  advances the generation and restores `complete` (#334).
- **Other layers.** Explicit rules, Core safety (protected paths), an active
  Skill's narrowing, `allowed_tools` and the Workspace sandbox are separate
  from the mode and keep applying after a change.

### Permission authority and provenance

A tool call reaches the permission decision only with admissible arguments
(#494): one JSON object that names no key twice at any level. Anything else
runs nothing, calls no Permission callback, and its result is the ordinary
tool error `invalid_args` (`category` `user_error`, `recoverable` true), so
the model can send the call again. The PreToolUse hook, the permission
decision and the tool all read the arguments in one canonical spelling;
whitespace around a colon or a different escape does not change what any
of them sees.

A tool call whose `tool_call_id` is empty or exceeds 1024 bytes is rejected at
admission before any permission check, Permission callback, `policy_decision`
event, `permission_provenance` event, or speculative prefetch (#1585). Its
result is the ordinary tool error `invalid_args` (`category` `user_error`,
`recoverable` true, `detail` naming `InvalidToolCallId`), and the Run and
Session keep working with no `STATUS_INTERNAL_ERROR`. An `ExecuteCode` inner
call whose derived `<id>/js/<index>` exceeds 1024 bytes is rejected the same
way. A valid `tool_call_id` of 1 to 1024 bytes, including the 1024-byte
boundary, is admitted, checked, and audited as before.

A Permission callback request names the call it asks about in `tool_call_id`.
A foreground sub-agent that runs on the Run's thread asks through the same
callback, and then `tool_call_id` is the sub-agent's own call: it appears in
no `tool_use`, `tool_result` or `permission_provenance` event the Host sees,
so a Host must not require it to match one. The Run's call that started the
sub-agent is the `Task` or `Agent` call still running.

A Permission callback request carries a `candidate`
(`{"rule_id","scope","target"}`, or null) whenever a Session answer can take
part in later decisions; `deny_session`/`allow_session` echo its `rule_id`.
`scope` says how far the answer reaches:

- `exact_arguments` (every eligible Tool; `target` is null): later calls of
  the same Tool identity with the same canonical argument value. An MCP Tool
  identity includes the connection the call reaches; see [MCP Runtime catalog
  and Session view](#mcp-runtime-catalog-and-session-view).
- `file_target` (built-in `Write` and `Edit` only): later calls of the same
  Tool on the same canonical file, whatever their content or edit strings.
  `target` is that file's canonical path, for the Host to show the user.

AgentCore derives `target` exactly as the tool derives the file it opens: the
tool's own reading of its path argument (`file_path`; `Write` also accepts the
historical `path`), JSON unescaping, `~` against the Workspace home, relative
paths against the Workspace root, then lexical normalization. During a Run,
when the call's target was resolved before its permission decision, `target`
and the grant key are that resolved physical path instead (symlinks and Windows
junctions followed), so a grant never covers a path that now leads to another
file through a link; a target whose link has no existing file offers no
`file_target`. Because `target` is that resolved physical path (links followed,
Windows short names expanded), a Host should not compare it as a string with
the spelling it passed in; resolve its own path the same way first (for example
`fs.realpathSync.native` in Node or `os.path.realpath` in Python). The tool reads only the top-level member, so a nested object or
an escaped key carrying a second `file_path` names nothing. It offers
`file_target` only when a strict JSON parse of the arguments finds the same
top-level path string; arguments that do not name a file the tool could open
get `exact_arguments`. A file grant is
bound to its Tool (a `Write` grant does not cover `Edit`) and to the logical
Session, and ranks where `session_allow`/`session_deny` always rank: explicit
deny, Core safety, active Skill narrowing, and explicit ask still decide first.
Checkpoints record each grant's scope. A checkpoint holding a file grant is
refused by an AgentCore older than Revision 17; one without file grants is
byte-identical to before.

Permission response tokens are `deny_once`, `deny_session`, `allow_once`,
`allow_session`, and, from Revision 31, `deny_tool` and `allow_tool`; Session
grants never mean cross-Session persistence.

`deny_tool` and `allow_tool` answer for the whole Tool: every later call of
that Tool name in this Session, whatever its arguments, including calls in
the same Run and those of the Session's background sub-agents. They echo no
`rule_id`. A request lists them after the other tokens when they may be
given: `deny_tool` for every built-in and Host Tool with a `candidate`, and
`allow_tool` where `allow_session` is offered as well (not for an explicit ask
or a Core safety prompt). MCP Tools do not get them, since one name can reach
another connection. They are kept in the Session's name-level memory, apart
from the generation-bound grants above: `update_permission_rules` and
`update_permission_mode` leave them in place, and checkpoints do not carry
them, so a Host that wants them in a new Session states them as rules there.
A `deny_tool` is a ceiling like an explicit deny, under every mode. An
`allow_tool` ranks where `session_allow` does: explicit deny, Core safety
(protected paths, credential stores, hooks), active Skill narrowing and
explicit ask still decide first. The kernel writes no settings file; keeping
an answer beyond the Session is the Host's. Every
final decision about a call of the Run's own carries its canonical source,
matching rule when present, logical Session/Run/tool identity, canonical
argument digest, policy generation, and typed callback outcome in a
`permission_provenance` event. A sub-agent's calls are the exception: the
decisions inside a `Task`, `Agent`, `TaskBatch` or background sub-agent emit
no `permission_provenance`, since the sub-agent's tool calls are not events
of the Run.
The exact source vocabulary is `core_safety`, `active_skill`, `explicit_deny`,
`session_deny`, `explicit_ask`, `explicit_allow`, `session_allow`,
`builtin_classification`, `mode_fallback`, and `callback`. Explicit settings
deny, shared Core safety, active Skill narrowing, and existing shared Session denial are authority
ceilings: the AgentCore Session seam observes them for provenance but cannot
replace their result.
When an earlier call in the same batch moves the Session's working root
(`EnterWorktree` or `ExitWorktree`), each `Write`, `Edit`, `NotebookEdit` and
`ApplyPatch` call that has not run yet is decided again under the new root
before it runs, so the Host's decision seam and, when that decision asks,
`on_ui_request` can see a second request with the same `tool_call_id`; the last
decision is the one that counts. PreToolUse hooks do not run a second time.
Host callback response and final authorization are separate facts. Audit
storage is prepared before a Session grant can be added, then the same receipt
is committed only when the authoritative `policy_decision` event supplies the
actual execution result. If durable grant reservation fails, provenance keeps
the Host response but records the final deny; an audit allow/public deny split
is forbidden. Receipt commit performs no allocation.
Publication uses the same Run EventSink as all other public events. If the Host
returns an event-fatal result, the Run terminates with callback failure and the
Session is poisoned; AgentCore must not silently convert that failure into a
permission deny.

AgentCore sets `no_interactive_prompt` as an absolute input-ownership boundary.
After an unavailable, cancelled, or failed UI callback it never reads a process
answer queue or stdin. Public provenance preserves the typed callback outcome.
The Tool result the model reads tells a non-answer from a person's deny
([WIRE_PROTOCOL.md](WIRE_PROTOCOL.md#14-requests-nobody-answered), #463): a
permission request with no `on_ui_request`, or answered
`METASK_AGENTCORE_UI_UNAVAILABLE`, reads *"'\<tool\>' was denied without
asking: this session has no way to ask for permission and wait for the
answer. …"*, while a Host's `deny_once`/`deny_session` response still reads
*"user declined '\<tool\>' via prompt"*. Both keep `code` `permission_denied`
and `recoverable: false`. `permission_provenance` remains the typed record of
the callback outcome.

A Host whose frontend is connected but has declared that it does not render
this kind of request answers `METASK_AGENTCORE_UI_UNRENDERABLE` with the
canonical empty response. Nobody saw the request, and the model is told so
with the `unrenderable` wording of
[WIRE_PROTOCOL.md §2.2](WIRE_PROTOCOL.md#22-routing):
a permission request is denied *"… the frontend connected to this session
cannot render permission prompts …"*, and `AskUserQuestion` fails with
`FrontendCannotRender`, which asks the model to put the question in its reply.
`METASK_AGENTCORE_UI_UNAVAILABLE` keeps meaning that the Host has no way to
ask at all. `permission_provenance` records both as `unavailable`, and both
leave the Session reusable.

### Completion boundary

Revision 32 exposes no Completion handle, DTO, status, or function slot.
Independent title, summary, classification, and other product-level model calls
belong to the Host or a product plugin. If the Agent itself must invoke such a
capability, the Host exposes a semantically bounded Tool; a generic Completion
Tool is not an AgentCore escape hatch. No internal Completion facade remains;
governed Runtime paths such as compact summary call the neutral Provider
interface directly and define no consumer plugin contract.

ABI v1 has three ownership classes:

| Value | Owner and lifetime | Release |
|---|---|---|
| `metask_agentcore_bytes_view_v1` inputs and event/request views | Borrowed for the current synchronous call or callback | Never released |
| Host tool results and UI responses | Host-owned callback output | Canonical `{NULL,0}` is never released; every other descriptor is passed to its paired Host release callback exactly once, independent of status |
| MCP response bodies | Host-owned callback output inside `metask_agentcore_mcp_response_v1` | Canonical `{NULL,0}` is never released; every other body is passed as `&response.body` to `release_response` exactly once, independent of exchange status or descriptor validity |
| AgentCore catalog descriptors and API diagnostics | Library-owned output | Released only with the discovered `buffer_release` function, which zeroes the bytes before freeing them |

Status controls whether callback output is consumed, not whether it is
released. `METASK_AGENTCORE_HOST_OK` consumes success text. `METASK_AGENTCORE_HOST_FAILED` and
`METASK_AGENTCORE_HOST_REJECTED` may consume UTF-8 detail for a model-visible ordinary tool
error; `METASK_AGENTCORE_HOST_FATAL` and unknown Host status codes ignore output after its
mandatory release and poison the Session. Only `METASK_AGENTCORE_UI_ANSWERED` consumes UI
response JSON. No callback or release callback has thread affinity.

The final `metask_agentcore_owned_bytes_v1 *` argument on AgentCore API calls is an optional,
write-only diagnostic output. AgentCore never reads or releases its previous
value; a Host must call `buffer_release` before reusing a variable that still
contains a diagnostic from an earlier call. Successful calls return canonical
empty. Diagnostic allocation is best-effort and never changes the primary
operation status. Diagnostic text is human-readable, non-normative, and
unstable; consumers must not parse it or branch on its wording. Host-owned
callback output must never be passed to `buffer_release`.

Host tool `execute` receives a borrowed `RunContext` and the provider-produced
tool arguments JSON. The context, its `session_id` view, and arguments view do
not remain valid after the callback returns.

### Child-process serial lock

A process that forks while another thread has a pipe open without
close-on-exec hands that pipe's end to the child; a long-lived child then
holds a write end its reader waits on, and that reader never sees EOF. The
library avoids this for its own children by holding one serial lock from
creating the pipes (or, on Windows, the inheritable handles) a child receives
until the parent has closed its copies of the child's ends, since macOS has no
`pipe2` and creating a pipe and marking it close-on-exec are two steps. A Host
that creates child processes itself, or that carries its own copy of the
library's `base` package, has a lock of its own the library cannot see.

Revision 30's Runtime table ends with `lock_process_spawn` and
`unlock_process_spawn`, both `void (*)(void)`. They take and release the
library's serial lock: process-wide, no Runtime needed, callable from any
thread, never re-entrant, and never held across a call into the library or
from inside a library callback. A Host holds it around the same window as the
library does, from creating a child's pipes or inheritable handles until it
has closed its copies of the child's ends, and releases it before it waits for
or talks to the child. A Host built on the Zig `base` package passes them to
`platform.process.shareSpawnLock`, after which every spawn of that copy takes
the library's lock instead of its own.

The Windows stdin named pipes the library creates are named after the process,
the address of the copy's counter and the counter, so two copies of `base` in
one process never create the same name.

### Sign-in and stored credentials

The `auth` table lets a Host sign the user in, see what is stored and sign
out, with the same code and files the `metacodes` CLI uses. Every call takes
a Runtime only as proof that the Runtime settings were applied: the files are
the state root's (`RuntimeSettingsV1.state_dir`, else `METACODES_HOME` and the
CLI's other sources), and a process without one gets `INVALID_STATE`. Requests
and results are UTF-8 JSON; a request is at most `MAX_AUTH_REQUEST_BYTES_V1`,
an empty request takes every default, and an unknown field or provider is
`INVALID_ARGUMENT`. No result, poll, diagnostic or log line carries a token, a
key, a device code or a PKCE verifier.

| Slot | Request | Result |
|---|---|---|
| `status(runtime, out_status_json, out_error)` | none | `{"config_warning","shadowed_notice","state_root", "metask": {"session": null \| {"path","gateway","expires_at"}, "auth_file": {"path","state": "absent"\|"stored"\|"unreadable", "model","effort","api_key","browser_sign_in"}, "api_key_env", "site", "gateway_override"}, "providers": [{"id","label","aliases","sign_in": null \| {"path","expires_at"}, "key": null \| {"state","path","obtained","label","expires_at","stored_at","described","limit_usd","free_tier","manage_url"}, "oauth", "oauth_support", "key_grant": null \| {"origin"}, "key_setup": null \| {"note","default_page","pages": [{"id","label","url"}]}, "methods": ["browser","device_code","api_key"]}]}` |
| `begin_login(runtime, request_json, out_login, out_error)` | `{"provider": "metask", "method": "browser"\|"device_code"\|"api_key"\|"token_response"\|"stored_session", "open_browser": true, "client_id": null, "key_page": null, "port": null, "paste_prompt": false, "check": true, "timeout_ms": null, "progress": true, "list_models": true}` | a login handle |
| `poll_login(login, out_state_json, out_error)` | none | `{"provider","method","state","transcript","accepts_pasted_address","paste_refusal","failure","failure_cause","failure_step","account","gateway","models_json","verification_uri","user_code","models": null \| [{"id","max_input_tokens","max_output_tokens","efforts","effort_vocabulary"}]}` |
| `submit_login_input(login, input, out_error)` | the pasted callback address, the API key, a key grant's code, or a Metask token response | none |
| `complete_login(login, request_json, out_result_json, out_error)` | `{"model": "<id>"\|null, "effort": "<level>"\|null, "action": "complete"\|"store"\|"choose"\|"finish"\|"rollback"}` | `{"provider":"metask","replaced","default_forgotten","default_error","default_unreadable"}`; a sign-in whose `auth.json` cannot be read, is a dangling link or is not a regular file is refused with step `auth_file_read` before anything is stored, and the session it would have replaced is not revoked; a refusal after the checks also writes `{"error","step": "session"\|"auth_file_read"\|"auth_file_write"}` |
| `cancel_login(login, out_error)` | none | none |
| `release_login(login)` | none | none |
| `logout(runtime, request_json, out_result_json, out_error)` | `{"provider": "metask"}` | Metask: `{"provider","known": true,"session_path","auth_file_path","removed": {"session","auth_file","key"}, "revocation", "default_cleared", "default_error", "api_key_env"}`; another provider: `{"provider","known": true,"label","key_grant","accepts": {"key","sign_in"},"removed": {"key","sign_in"}, "revocation", "key_manage_url"}`; a provider no profile defines: `{"provider","known": false}`, nothing removed. A Metask logout whose `auth.json` is not a regular file or a link to one, or whose link target cannot be reached, fails with status 7 and a message saying the session was not revoked, before anything is revoked or removed; a symlinked `auth.json` is followed (its target, then the link), and a dangling link is removed alone on POSIX; on Windows a link target cannot be read here, so a dangling link is refused instead, with nothing removed. Every logout result also carries `config_warning` (why part of `config.json` did not apply, or null) and `shadowed_notice` (a configured provider a built-in one now replaces, or null), which the CLI prints as warnings |
| `import_token_response(runtime, request_json, token_response, out_result_json, out_error)` | `{"provider": "metask", "client_id": null}` plus the token endpoint's answer | `{"config_warning","shadowed_notice","provider","replaced"}`; a refusal also writes `{"config_warning","shadowed_notice","provider","error","cause"}`, where `error` is `UnknownProvider`, `ProviderHasNoTokenEndpoint`, `ProviderAcceptsNoOAuthKind`, `InvalidTokenResponse`, `MissingRefreshToken`, `MetaskGatewayMissing`, `MetaskGatewayNotOrigin`, `StoreOpenFailed`, `ClientRecordFailed` or `TokenStoreFailed` and `cause` names the failing step's own error or is null; Metask ignores `client_id` |

In `status`, `metask.site` is the Metask site the library signs in with and
renews against (`METASK_SITE_URL`, else the built-in site) and
`metask.gateway_override` is the gateway `METASK_GATEWAY_URL` names, or null.
Both are the address alone, without user name, password, query or fragment,
and both follow a value the Host sets while the library runs, as
`providers[].key_grant.origin` follows `METACODES_OPENROUTER_URL`.

The Zig SDK exposes `decodeAuthLogoutResult` and `decodeAuthImportResult`,
each returning an owned `std.json.Parsed` value that the caller releases with
`deinit`. Logout distinguishes `.metask`, `.provider` and `.unknown` outcomes;
import distinguishes `.stored` (`AuthReplaced`) and `.refused`
(`AuthImportRefusal`, with `AuthImportErrorKind` and a nullable cause).
Both carry `AuthHostNotices`. Required fields, including nullable fields,
must be present; unknown enum values and duplicate fields fail decoding.
Additive fields are ignored. `AuthRevocation` includes `not_offered` for a
provider that has no revocation endpoint, as well as `revoked`,
`nothing_stored`, `failed` and `timed_out`.

`begin_login` starts the sign-in on a library thread and returns at once: the
browser sign-in with PKCE on a loopback port (`port` replaces the registered
one; 0 lets the system choose), the device code, or, for `api_key`, a handle
that waits for the key. Metask takes `browser` and `device_code`; `api_key`
is for a provider whose `status` lists it among its `methods`, and `check`
false stores its key without asking the provider. A provider whose site
creates the key (`key_grant`) takes `browser`, and `device_code` for another
device: the sign-in waits in `awaiting_input` with the page to open in
`verification_uri`, and `submit_login_input` takes the code that page shows.
A sign-in the provider's declaration cannot start (no token endpoint, no
OAuth credential kind, no authorization endpoint for the method, no client
id) begins anyway and is `failed` at once, `failure` naming why
(`ProviderHasNoTokenEndpoint`, `ProviderAcceptsNoOAuthKind`,
`FlowUnavailable`, `ClientIdMissing`, `ClientIdFixed`). `status` says which
way a provider signs in before anything starts: `oauth` (it stores an OAuth
sign-in), `oauth_support` (`documented`, or `unofficial` for a sign-in that
reuses another client's and may stop working), `key_grant`, `key_setup` (the pages a key is created on, and the
one the provider's default channel uses) and `methods`; a stored key's
`manage_url` is the page where a key the provider's site created is deleted.
Nothing in the table blocks on the user. The Host
polls: `state` is `running`, `awaiting_input` (an `api_key` sign-in without
its key), `awaiting_completion` (a Metask sign-in that has its token and its
gateway's model list), `succeeded`, `failed` (with `failure` and, for a
failed store, `failure_cause`) or `cancelled`. `transcript` holds the lines to
show the user: the address to open or the code to enter; `paste_prompt` adds
the line that asks a line-based Host's user to paste the address. While
`accepts_pasted_address` is true, `submit_login_input` takes the address the
browser on another computer ended on; a refused one is named in
`paste_refusal`. In `awaiting_input` it takes the key, which is checked with
the provider and stored. Input in any other state is `INVALID_STATE`.

A provider's sign-in stores its own result. A Metask sign-in with a model stores
the session and the choice only once `complete_login` names a model and a level
that the sign-in's list offers (`models_json`, served on `/v1/messages`), with
any other choice being `INVALID_ARGUMENT` and the sign-in still waiting. A
sign-in with a null `model` stores only the session (see below). A sign-in
cancelled while it waits is `cancelled` and stores nothing. A completed sign-in
forgets a stored `/model` default only when it stores a choice or is a new
sign-in (`default_unreadable` says the stored default could not be read,
rather than cleared), and revokes the Metask session it replaced, reporting the
outcome as `replaced` (`nothing_replaced`, `revoked`, `failed`, `timed_out`,
`other_site`). `cancel_login` may be called from any thread and ends the wait
at its next check; `release_login` cancels and frees the handle, after which
the handle is invalid. Calls on one handle are otherwise serialized by the
Host. `logout` first checks that `auth.json` can be removed (a refusal
revokes nothing), then revokes at the server, then removes the stored files;
`revocation` is `revoked`, `nothing_stored`, `not_offered`, `failed` or
`timed_out`. `import_token_response` stores a token response obtained
elsewhere for a provider that signs in with OAuth.

A Metask sign-in also lists the models the Host chooses from: once it is
`awaiting_completion`, `models` holds each model `complete_login` takes, in
the gateway's order, with its limits, the reasoning levels it offers
(`efforts`) and how the route names them (`effort_vocabulary`: `neutral`,
`max` when its top level is called max, `on_off` when it only switches
reasoning). `timeout_ms` bounds the browser wait (`failure`
`CallbackTimedOut`); `progress` false leaves the progress line out of the
transcript; `list_models` false keeps the token response without asking the
gateway for models or the account (`models` is null, so only a null `model`
completes it); `verification_uri` and `user_code` carry the device code's page
and code once they are shown. A failed Metask sign-in names its
`failure_step`: `sign_in` (getting the token), `token_response` (a token
response the session cannot keep), `models` (listing the models) or
`credentials` (an `auth.json` that cannot be read). `token_response` starts
from a token response obtained elsewhere, taken by `submit_login_input`.
`api_key` takes a Metask key, lists the models its endpoint
(`METACODES_BASE_URL`, else Metask's) answers, and `complete_login` stores
the key with the choice in `auth.json`, without a session. `complete_login`
with a null `model` stores only the session: no choice. A new sign-in (no Metask
session stored before it) also drops `api_key`, `oauth`, `selected_model` and
`reasoning_effort` from `auth.json` and forgets a stored `/model` default; a
re-sign-in while a session is stored (`--reauth`) drops `api_key` and `oauth`
and keeps the chosen model. `begin_login` with `method: "stored_session"` lists
the models of the stored Metask sign-in without OAuth; when a model list is
already kept on this machine it makes no request, and when none is kept yet it
returns at once and fetches the gateway's listing once on a library thread
(renewing the access token if needed), keeping it and settling to
`awaiting_completion`. Wait with `poll_login` and cancel with `cancel_login`; a
cancelled fetch keeps nothing, and a failed fetch settles to `failed` with
`failure_step` `models` and `failure` naming the error. `complete_login` with `{"action":"choose","model","effort"}` writes only
`selected_model` and `reasoning_effort` to `auth.json`, atomically (a temporary
file, then a rename), keeps every other field, and sends nothing; a write that
fails leaves the stored file as it was.

### Deferred Metask completion

`auth.complete_login` accepts an optional `action` in its JSON request. The
omitted action, `complete`, keeps the single-call behavior. `store` requires
a Metask token session and an offered model/effort, stores both files with
rollback snapshots, and leaves the login in `awaiting_completion`. It does not
revoke the previous session or clear the stored model default. A host can now
bind its live session. It then calls `{"action":"finish"}` to revoke the
previous session (bounded to 5000 ms), forget the default, and mark the login
`succeeded`, or `{"action":"rollback"}` to restore both original files.
These two actions take no model or effort. A second store/complete while one
is pending is refused with `INVALID_STATE`. Cancel and release also roll back
a pending store. An explicit rollback reports restoration errors through the
existing `error`/`step` refusal result. Hosts should use explicit rollback
when they need to observe restoration errors; cancel/release are best effort.
The response shape and the C table layout are unchanged.

Before a delayed rollback or finish, the transaction checks both saved files'
identity, timestamps and content digest against its completed writes. A later
key login, token import or logout therefore takes precedence: explicit rollback
or finish returns `CORE_ERROR` with `error: "SignInChanged"` and `step: "session"`,
without restoring either file, clearing the default or revoking the old session.
Cancel/release silently abandon the stale snapshots. A valid auth-file symlink
is retained: save and restore address its resolved target; an unresolved auth
link is refused before the token or auth file is written.

All completion paths share `packages/ai/src/api/stored_sign_in.zig`. A failed
model-choice write restores the exact previous bytes of `auth.json` and
`oauth/metask.json`, including when a partial write already truncated the auth
file. It leaves the previous session unrevoked and completion retryable.

### Provider configuration

The `provider` table lets a Host see which providers the state root offers and
change the ones the user defined, with the code and files `metacodes
providers` uses: `custom_providers.<id>` and the stored default in
`<state root>/config.json`, the key in `keys/<id>.json`. As in the `auth`
table, a Runtime only proves the Runtime settings were applied, a process
without a state root gets `INVALID_STATE`, and requests and results are UTF-8
JSON. A request is at most `MAX_JSON_REQUEST_BYTES_V1`, an unknown field is
`INVALID_ARGUMENT`, and an `api_key` argument is at most
`MAX_CREDENTIAL_BYTES_V1`; empty means none. No result or diagnostic carries a
key. `sdk/fixtures/agentcore-json-tables-v1.json` holds one document of every
result and the fields of every refusal; the contract tests compare the
library's output with it.

A provider is named on the ABI by its id, the lowercase slug the registry and
`config.json` use (`deepseek`, `my-relay`). A request that names a provider
also takes one of its aliases (`google` for `gemini`); every result names it
by its id. A model is named by its provider's id and its request id, as
`set_default` takes it.

| Slot | Request | Result |
|---|---|---|
| `list(runtime, out_list_json, out_error)` | none | `{"config_warning","shadowed_notice","state_root","config_path","config_revision","custom_providers_error","default","providers":[…],"leftovers":[{"id","key_path","login_path"}]}`; each provider is `{"id","display_name","custom","enabled","subscription_plan","aliases","auth","credential_kinds","channels":[{"id","display_name","base_url","routes":[{"protocol","wire","dialect"}]}],"models":[{"id","display_name","dialect"}],"key":{"env":[{"name","kind","set"}],"stored_path"},"login_path"}` |
| `describe(runtime, request_json, out_result_json, out_error)` | `{"provider": "<id or alias>"}` | `list`'s head with `"provider"`, one entry of `providers` |
| `add_custom(runtime, request_json, api_key, out_result_json, out_error)` | `{"id","replace":false,"dry_run":false,"display_name","subscription_plan","auth":"bearer"\|"header:<name>"\|"header:<name>:<prefix>","key_env","dialect","base_url","channels":[{"protocol","base_url"}],"models":[{"id","display_name","context_window","max_output_tokens"}],"expected_revision"}` | `{"dry_run":false,"id","replaced","config_path","config_revision","channels","models","key_stored","key_error","key_path","had_stored_key"}`; a dry run `{"dry_run":true,"id","config_path","existing","stored_key","auth","probe_target","channels","models"}` |
| `remove_custom(runtime, request_json, out_result_json, out_error)` | `{"provider","expected_revision"}` | `{"provider","config_path","config_revision","definition","settings","default_forgotten","key":{"path","removed","left"},"login":{"path","removed","left"}}` |
| `set_default(runtime, request_json, out_result_json, out_error)` | `{"provider","model","effort","expected_revision"}`; a null `provider` clears it | `{"config_path","config_revision","cleared","default": null \| {"provider","model","effort","resolved"}}` |
| `probe(runtime, request_json, api_key, out_result_json, out_error)` | `{"provider","base_url","channels":[{"protocol","base_url"}],"auth"}` | `{"auth","key_from","results":[{"label","protocol","base_url","url","outcome","status","cause","models":[{"id","name","context_window","max_output_tokens"}],"dropped"}]}` |

`list` reports every provider the registry offers: the built-in ones, the
user's own (`custom`), and those `provider_catalogs` adds. `default` is the
stored `/model` default, resolved to its provider and model when the catalog
still has the route. `custom_providers_error` names why `custom_providers`
does not load; the built-in providers are listed all the same. `key.env`
names the variables a provider reads its key from and whether the process
environment sets them: the `<state root>/.env` file stays the Host's
(`state_env`), so a Host that reads it reports and passes those keys itself.
`leftovers` are ids with only a stored key or login and no definition.

`add_custom` writes one `custom_providers.<id>` the way `metacodes providers
add` does, after checking that the whole document still loads. A channel per
protocol (`openai_chat`, `openai_responses`, `anthropic_messages`,
`gemini_generate_content`, `bedrock_converse`), each with its own `base_url`
or the request's; https, or http to this machine only. `replace` changes only
what the request gives and keeps what was written by hand; the id is
permanent. A non-empty `api_key` is stored as the provider's key once the
definition is written. `dry_run` runs every check and writes nothing; its
`probe_target` is the channel the CLI asks for a model list before it picks
the models. A definition with a key stored for it does not move to a new
origin (`key_would_move`): the key would go to an address it was not stored
for. `remove_custom` removes the definition, its `providers.<id>` settings, a
default on one of its models, its stored key and its stored login (not
revoked); a built-in provider is `builtin_id`.

`set_default` stores the `/model` default on one of the provider's models,
with `effort` as its `reasoning_effort`, after the catalog accepts the choice.
It changes no running Session: a Session reads the default when it starts,
and `session_control.set_model` changes a running one.

`probe` asks endpoints which models they serve and stores nothing: the named
provider's channels, or the given ones. The key is `api_key` when given, else
the named provider's (an environment variable it reads, then its stored key),
reported as `key_from`: `given`, `env:<NAME>`, `stored` or null. A provider's
own key goes only to its own origins. `probe` blocks for the requests, each
bounded by the listing's timeout. Built-in providers are not probed: their
models come with them.

The writes are serialized by `config.json`'s lock, so two Hosts or threads
that write at once both land, and each write keeps what the other wrote and
what a person edited by hand. `expected_revision` makes a write conditional:
when another write moved `config_revision` past it, the call returns
`CONFIG_CONFLICT` and writes nothing, and the Host re-reads with `list`. A
lock another writer holds too long is `BUSY`. A refusal writes
`{"error": "<kind>", …}` to the result as well as the diagnostic; the kinds
and their fields are listed in the fixture.

### Model offers

The `models` table answers what the provider table's providers offer, from the
same state root and catalog a Session starts with: the built-in models, the
user's own providers, `provider_catalogs`, OpenRouter's kept listing and,
when asked, Metask's gateway. Requests and results follow the `provider`
table's rules; `sdk/fixtures/agentcore-json-tables-v1.json` holds one result of
each slot.

An offer is one route to a model: a provider, a channel, a protocol and the
model's request id, named by its `offer_id` (`offer-` and 32 hex digits) and
by its provider id plus request id. `session_control.set_model` changes a
running Session's model; this table only reads and checks.

| Slot | Request | Result |
|---|---|---|
| `list_offers(runtime, request_json, out_result_json, out_error)` | `{"provider","search","protocol","capability","offset","limit","refresh":false,"metask": null \| {"via":"session"} \| {"via":"key","api_key","base_url": null \| "…"}}` | `{"config_warning","shadowed_notice","catalog_revision","refresh": null \| {"provider":"metask","outcome","reason"},"total","truncated","offers":[…]}`; each offer is `{"offer_id","offer_revision","provider","channel","model","display_name","canonical_model","upstream_model","protocol","endpoint","region","plan","availability","health","default","start_candidate","limits":{"context_window","max_input_tokens","max_output_tokens"},"capabilities":{…},"price","controls":[{"id","label","kind","values","min","max","default","confirmation_required","warning"}]}` |
| `validate_selection(runtime, request_json, out_result_json, out_error)` | `{"provider","model","effort"}` | `{"valid","reason","control","offer","effective_controls","cleared","warnings","requires_confirmation"}` |
| `resolve_selection(runtime, request_json, out_result_json, out_error)` | `{"input","provider"}` | `{"input","tier","model","effort","resolved","ambiguous","matches"}` |
| `usage_quota(runtime, request_json, out_result_json, out_error)` | `{"status","body","offset_minutes"}` | `{"refusal","resets_at","wait_ms","kind","detail"}` |

`list_offers` filters by provider (id or alias), a substring of the model's
names (`search`), protocol and a capability every offer must support
(`tools`, `vision`, `reasoning`, …), and pages with `offset` and `limit` (0 is
no limit; `truncated` says more remain). `default` marks the offer of the
stored `/model` default. The reasoning efforts an offer takes are its `reasoning_effort` control's
`values` (and `default`, when declared and allowed); for Metask gateway models
the control is emitted only when `capabilities.reasoning` has both
`supported: true` and `translated: true` (an empty `efforts: []` with
`disable.supported: true` yields `label: "Thinking"` with `values: ["none", "medium"]`,
and a missing `efforts` field with `disable.supported: true` yields `values: ["none"]`).
`refresh: true` asks Metask's gateway
for its models with the stored sign-in first, renewing it when it is stale;
`refresh.outcome` is `listed`, `not_signed_in` or `failed`, and a failed
refresh still lists everything else.

`metask` names the credential Metask's list is read with (#1276).
`{"via":"session"}` reads it with the stored Metask session: with `refresh`
it asks the session's gateway, renewing the session first when it is stale;
without `refresh`, or when that fails, it takes the copy of that gateway's
list kept on this machine; with no session `refresh.outcome` is
`not_signed_in` and no Metask list is taken. `{"via":"key","api_key",
"base_url"}` reads it with a Metask key: with `refresh` it sends
`GET <gateway>/v1/models` with `Bearer <api_key>` to the gateway of the
Metask address `base_url` would route to (null: the compiled one), and keeps
the answer under that address and key; without `refresh`, or when that fails,
it takes that copy. A key the gateway refuses (401, 403) gives `failed` with
the reason `the Metask key was refused`. An empty or too long `api_key`, one
with bytes a header cannot carry, a `base_url` the Metask profile refuses for
`--base-url`, or a session route given either field is `INVALID_ARGUMENT`.
The key reaches no result, diagnostic, log line or kept file. A call that
names a route takes only that route's list, and forgets one of the other
route this process holds; each fetch is bounded by one 5 s deadline for the
whole list, pages included (a name lookup that hangs ends at the deadline
too, #1285). Without `metask`, a call reads the last Metask list this process
has, as before, and a session `refresh` also keeps its answer on this
machine.

Every offer object, in `list_offers` and in the `offer`, `resolved` and
`matches` of `validate_selection` and `resolve_selection`, carries
`start_candidate`: whether a start that chose no model may bind it. It is
false for the Metask Claude entries compiled into the kernel, which serve
only a model the user names, and true for every offer a gateway listed and
for every other provider's offer. A request whose `provider` is the
`anthropic` alias of Metask is answered as a start that names that alias:
the compiled entries are start candidates there, as the CLI binds the first
of them for `--provider anthropic` with no model.

Every slot that reads offers reads the same catalog: `list_offers`,
`validate_selection`, `resolve_selection`, the provider table's `list`,
`describe` and `set_default`, and the `auth` table's Metask `logout`, which
forgets a stored Metask default. It holds OpenRouter's kept listing and the
last Metask listing this process has: the one a `refresh` fetched or the one
a Metask sign-in (`complete_login`) listed. A model a Host shows from
`list_offers` is therefore one it can validate, resolve and store as the
default. A Metask `logout` drops that listing.

`validate_selection` checks a provider's model and a reasoning effort the way
a commit would: `valid` false with `reason` `unknown_model`, an unavailable
route's reason, or `unsupported_by_offer` / `invalid_value` naming the
`control`. A valid choice reports the controls in effect, the ones the offer
dropped, its warnings and whether it wants the user's confirmation.

`resolve_selection` turns what a user typed into offers: an `offer_id`, a
`provider/model` pair, a model's request, canonical or variant id, or a tier
name (`low`/`haiku`, `mid`/`sonnet`, `high`/`opus`) that the state root's tier
table maps to a model and effort for the provider named in the request, the
rule a sub-agent's `model` follows. With `provider`, only that provider's
offers match, an `offer_id` included. `resolved` is the only match,
`ambiguous` says there were several (Metask serves a model on both the
Messages and Chat routes) and `matches` lists them all.

`usage_quota` reads a failed request's answer: a Codex usage refusal
(`limit_reached` with its reset time, or `not_included`) and the text the CLI
shows for it, in the zone `offset_minutes` east of UTC (the local zone when
absent). Any other answer has a null `refusal`.

### MCP, Skill and agent management

These slots change the configuration a Runtime starts from; a running
Runtime's MCP view still changes only through `apply_configuration` and
`refresh`. Every request may name a `workspace_root` (an absolute path; the
project whose `.mcp.json`, `.claude/settings*.json` and `.claude/agents` are
read); without it only the user's files count.

| Slot | Request | Result |
|---|---|---|
| `mcp->list_configuration(runtime, request_json, out_result_json, out_error)` | `{"workspace_root"}` | `{"config_path","servers":[{"name","origin","origin_label","origin_path","startup_timeout_ms","tool_timeout_ms","enabled_tools","disabled_tools","transport","url","command","args","auth","login_path"}],"disabled","pending":[{"name","origin_path","reason"}],"problems":[{"origin","origin_path","server","message"}]}` |
| `mcp->edit_configuration(runtime, request_json, out_result_json, out_error)` | `{"action":"add","name","entry":{…},"replace":false,"workspace_root"}` or `{"action":"remove","name","workspace_root"}` | add: `{"action","name","config_path","replaced","disabled","transport","shadows_legacy","shadows","problems"}`; remove: `{"action","name","config_path","still_configured","login_removed"}` |
| `mcp->begin_login(runtime, request_json, out_login, out_error)` | `{"name","workspace_root","open_browser":true}` | an MCP login handle |
| `mcp->poll_login(login, out_state_json, out_error)` | none | `{"name","state","transcript","accepts_pasted_address","paste_refusal","failure","failure_text","result": null \| {"login_path","issuer","scope","expires_at","verification","status"}}` |
| `mcp->submit_login_input(login, input, out_error)` | the address the browser ended on | none |
| `mcp->cancel_login(login, out_error)`, `mcp->release_login(login)` | none | none |
| `mcp->logout(runtime, request_json, out_result_json, out_error)` | `{"name","workspace_root"}` | `{"name","login_path","removed"}` |
| `mcp->connect_configured(runtime, request_json, out_result_json, out_error)` | `{"workspace_root","cwd","server","mode","additional_directories","reconnect_command"}` | the `configured` object below |
| `skill->set_overrides(runtime, request_json, out_result_json, out_error)` | `{"workspace_root","changes":[{"name","state"}],"names":[…]}` | `{"settings_path","states":[{"name","state","model_invocable","user_invocable"}]}` |
| `agents->list(runtime, request_json, out_result_json, out_error)` | `{"workspace_root"}` | `{"agents":[{"name","description","origin","source_path","model","effort","permission_mode","tools","disallowed_tools","background","color","missing_description"}],"load_failures":[{"path","reason"}]}` |

`edit_configuration` writes `mcpServers.<name>` of `<state root>/config.json`
the way `metacodes mcp add` and `remove` do: `entry` is the server's JSON
object as it is written there (`type` `http` or `sse` with `url`, or
`command` with `args`), checked as a session would read it first; an entry
no session could use is `invalid_entry`. A name another source configures
(`~/.claude.json`, a project's `.mcp.json`, Codex) is
`configured_elsewhere` unless `replace`, which then defines it here, where it
takes precedence. Removing a server forgets its stored login unless another
source still configures the same URL. A server is offered to the model as
`METASK_AGENTCORE_MCP_TOOL_PREFIX` + server + `METASK_AGENTCORE_MCP_TOOL_SEPARATOR`
+ tool (`mcp__docs__search`).

`begin_login` runs the server's OAuth login on a library thread, as `metacodes
mcp login` does: discovery, a browser with PKCE on a loopback callback, the
token exchange, and a check of the token against the server, which is stored
for every later session. It is refused for a stdio server
(`stdio_server`) and for one whose configuration already sends an
Authorization header (`sends_authorization`). The Host polls; `state` is
`running`, `succeeded`, `failed` (with `failure` and its text) or `cancelled`.
`transcript` holds the address to open. While `running`, `submit_login_input`
takes the address a browser on another computer ended on. `cancel_login` ends
the wait; `release_login` cancels, waits for the thread and frees the handle.

`connect_configured` connects the servers the configuration declares, as
the CLI does at start: the same sources (`<state root>/config.json`,
`~/.claude.json`, the project's `.mcp.json`, Codex), each server on a
library thread under its startup timeout, a stdio server's stderr in
`<state root>/logs/mcp/<server>.log`, an HTTP server with its configured
headers or its stored login. The call returns at once. `workspace_root` is
required and absolute; `cwd` (absolute, default `workspace_root`) is where a
stdio server starts. While connection work is pending, another call is
`BUSY`. After it settles, another call rereads configuration and retries
unconnected or changed servers; optional `server` forces one named server
to reconnect. An unknown, disabled or unapproved target is `INVALID_ARGUMENT`.
The project root cannot change within a Runtime. Unchanged connected servers
are reused, including their state. A Run retains its entire connection and
tool snapshot: changes become available only to subsequent Runs, and old
connections close after their last Run or background user releases them.
Destroying the Runtime closes its remaining connections.

`mode` is `"reconnect"` (the default, everything above) or `"auto"`, the
follow-up the CLI makes before each request, for a Host to call before each
Run. AgentCore watches nothing itself: an `auto` call compares the
configuration and the stored logins with what the last generation read. A
first call, with no generation yet, is the same as the explicit connect: it
connects every configured server, as the CLI does at start; the rule below
for the working directories applies to what changes after that.
When nothing changed it starts nothing and returns the current description,
`"state":"ready"`, at once. Otherwise:

- a server added or changed in a file outside the working directories
  connects (a changed one anew), as does one that needed a login and now has
  one stored;
- a server added or changed in a file inside them is not connected
  automatically: an added one is `not_loaded`, a changed one keeps its
  current connection, until the Host reconnects it by name (mode
  `reconnect` with `server`). This keeps a configuration the model itself
  wrote in the workspace from taking effect by itself;
- a removed server is disconnected and its process reaped once no Run uses
  it;
- a connected server that announced `notifications/tools/list_changed` has
  its tools listed again over the same connection; its process and state
  stay. The list must arrive within the server's startup timeout
  (`startup_timeout_ms`, 30 seconds by default); a server that does not
  answer in time keeps its connection and the tools it had, and the
  generation settles without its new list, so later `connect_configured`
  calls and Runs are not held up by it. The `notifications/cancelled` sent
  to a stdio or HTTP+SSE server for the timed-out list has at most one
  second more, whether or not the server takes it. When that leaves a
  partial message on a stdio server's input, its connection is closed
  rather than kept, and the server's tools are gone until it is
  reconnected.

The working directories are `workspace_root`, `cwd` and
`additional_directories`, absolute paths; `connect_configured` belongs to the
Runtime, so the Host passes the Session's additional directories here.
`server` is refused in `auto` mode. Each Session that uses configured
servers is told, at the start of its next Run, what the new generation did,
in the CLI's words: `'<name>' connected (<n> tools).`, `'<name>' was removed
from the configuration; its tools are gone.`, `'<name>' changed its tools.`,
`'<name>' announced changed tools but did not list them (<error>); its
previous tools stay.` (`McpRequestTimeout` when the startup timeout ran out),
`'<name>' announced changed tools but did not list them (<error>), and its
connection could not be kept; its tools are gone.`,
and `'<name>' was added in <file>, inside this session's working
directories, so it was not connected automatically; the user loads it with
`<reconnect_command> <name>`.` (`changed in` for a changed one).
`reconnect_command` is the Host's own command for that, `/mcp reconnect` in
the CLI; without it the notice ends after "automatically". A Session without
`ToolSearch` gets these lines too, in the same `MCP tools changed during this
session.` reminder.
These servers do not enter the catalog of `apply_configuration`:
their tools carry the CLI's names (`mcp__<server>__<tool>`), schemas and
`enabled_tools`/`disabled_tools`, and a permission rule names them as it
does on the CLI. They are admitted through the Run's composed tool surface,
including Skill restrictions. A tool colliding with a Runtime builtin or Host
tool is not installed; the server reports `ConfiguredToolNameConflict`.
Session grants bind to a canonical schema and a kernel-computed connection
fingerprint: stdio command, arguments and launch directory, or HTTP URL.
Environment values, header values and credentials and their digests are not
part of this permission fingerprint. A replacement endpoint cannot reuse an
old grant. Restoring a checkpoint conservatively invalidates configuration
MCP grants; the Host reconnects and enables this path explicitly again.

`mcp->describe` then carries a `configured` object, also when the Runtime
has no refreshed catalog (the catalog fields are then empty, generation 0):
`{"state","total","settled","failed","needs_auth","servers":[{"name","origin","state","detail","tool_count"}],"pending":[{"name","reason"}],"disabled","problems":[{"server","message"}]}`.
`state` is `connecting` until every server has reported and `ready` after;
a server is `connecting`, `connected`, `failed`, `needs_auth` or `not_loaded`, with the
reason in `detail` as the CLI's `/mcp` gives it.
Counters describe the current connection attempt; reused connections remain
listed while other servers connect. A server outside a targeted first attempt
is `not_loaded` until it is explicitly connected.

A Session uses them with the run policy `configured_mcp`
("Run policy, shell commands and hooks"). Its first Run with it on waits
until every server has reported, as the CLI's first request does. Waiting can
be aborted without sending a model request or publishing a partial tool set.
The Run's
tools are the Session's own, then the connected servers' tools sorted by
name. With `defer_mcp_tools` on, the CLI's 30-tool rule applies to these
tools, decided once for the Runtime; reconnection preserves the original
resident names and newly added names stay deferred. Off, they are all in the request. A
server that did not connect is told to the model where the CLI tells it,
in `ToolSearch` results and tool errors. Explicit reconnection uses the CLI's
`tool_changes` notices for connected, removed, failed and unauthenticated
servers. The initial deferred listing remains the prompt baseline, with the
CLI's shared execution projection hiding removed or no longer deferred entries.
Newly available tools are announced in subsequent messages.

Configuration MCP is Runtime-owned: Sessions in the same Runtime share a
server's state. Hosts requiring separate server state create separate Runtimes.

`set_overrides` writes `skillOverrides` of the project's
`.claude/settings.local.json`, Claude Code's per-Skill visibility: `on`,
`name-only`, `user-invocable-only` or `off`. A state equal to what the user
and project layers already give drops the entry. `states` reports the state
in effect for every changed name and every name in `names`.

`agents->list` reads the built-in agents, the user's (`~/.claude/agents`,
`<state root>/agents`) and the project's (`.metacodes/agents`,
`.claude/agents` up to the repository root) as a session does; plugin agents
come from the Runtime's plugins and are not listed here. `load_failures`
names the files that did not parse.

### Saved sessions

The `transcript` table reads the sessions the CLI and AgentCore Hosts save
under `<sessions root>/projects/<cwd hash>/<session id>/` (`transcript.jsonl`,
`meta.json`, and `tool-results/sha256/<hex>.blob` artifacts read by
`ReadArtifact`). A Session is named by its 24-hex logical id, a byte string on
the ABI; anything else is `session_not_found`, so an id never becomes a path.
Every request names the working directory `cwd` the sessions were saved for:
an absolute path to an existing directory, resolved the way a Session resolves
its `workspace_root` (symbolic links followed), so a link and its target name
the same sessions; anything else is `invalid_cwd`.

A Session created through the ABI saves itself there when
`SessionCreateConfigV1.persist_transcript` is 1: under its logical id and its
canonical `workspace_root` as `cwd`, in the sessions root the Runtime resolved
(`RuntimeSettingsV1.sessions_dir`, else `METACODES_SESSIONS_DIR`, else
`$METASK_HOME/sessions`, else the state root `RuntimeSettingsV1.state_dir` /
`METACODES_HOME` names, else `~/.metask/sessions`, falling back to the state
root when that cannot be written; none is `INVALID_STATE`). Saved sessions also store their tool-result artifacts under
`<session dir>/tool-results/sha256/` so another product with a separate
`state_dir` sharing the same `sessions_dir` can resume the session and read
its tool-result artifacts via `ReadArtifact` and `Grep`. Sessions upgraded in
place from ABI revision `<= 33` under the same `state_dir` fall back read-only
to `<state root>/agentcore/sessions/<session id>/tool-results/sha256/` on
`ArtifactNotFound`; when migrating pre-rev-34 sessions into a shared
`sessions_dir` for cross-product use with a different `state_dir`, copy/merge
those legacy blobs as regular single-link files into
`<session dir>/tool-results/sha256/` (preserving private POSIX permissions
`0700` on `tool-results/` and `tool-results/sha256/` and `0600` on each
`<hex>.blob`) as part of the
migration ([doc/SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md#product-onboarding-and-migration-prerequisites-metawork--multi-host-rollout)). It
writes the committed Conversation during a Run, before each request and before
the tools of an answer start, and after every Run, compact and
`rewind_to_user_message`, also while a background job it started is still
running, and a `set_model` changes the model the listing shows; a Session the
CLI saved and one a Host saved are the same kind of record, and each side
lists, reads and continues the other's.

A save during a Run waits at most 300 ms for the session file and is left to
the next one when that is in use; after one that fails, the Run saves again
only when it ends. Messages with an image are saved once a request that carries
them was accepted. A process that is killed leaves what was saved: a tool call
without a result is answered in the next request with a note that no result was
recorded and that the call may have run.

The save that ends a Run, compact or rewind reports its outcome without
failing it:

- `RunResultV1.transcript_outcome_code` (offset 48) and
  `CompactResultV1.transcript_outcome_code` (offset 72) report
  `TRANSCRIPT_OUTCOME_NONE` (`0`, persistence off or no operation admitted),
  `TRANSCRIPT_OUTCOME_WRITTEN` (`1`, the turn is in `transcript.jsonl`, synced
  to disk; `meta.json` is too, unless `transcript_error_code` names why not),
  or `TRANSCRIPT_OUTCOME_FAILED` (`2`, write failed: the files are put back to
  what they were before this save, and the next save writes every turn that is
  missing. Where they cannot be put back, the next save replaces the file from
  memory). The Host tells the user that the turn is not in the session. It does
  not say so for `WRITTEN` with an error code: the turn is kept, and the next
  save, or closing the Session, brings `meta.json` up to date. Until then the
  boundary and the summary of a compaction are not saved, because only
  `meta.json` holds them: a Session opened again before that has every message
  and may have to be compacted once more. `initialize`
  with `restore_config` and
  `restore_transcript = 1` reports in `describe.transcript.last_outcome`
  `written` when it wrote `transcript.jsonl` and `meta.json` (no saved
  session), appended the checkpoint's records not yet on disk and
  `meta.json`, or wrote only a missing, unreadable or stale `meta.json`;
  `none` when both files already matched the checkpoint; any other result
  fails the restore and returns no Session.
- When `transcript_outcome_code` is `TRANSCRIPT_OUTCOME_FAILED`,
  `transcript_error_code` (offset 52 in `RunResultV1`, offset 76 in
  `CompactResultV1`) names the error category: `TRANSCRIPT_ERROR_PERMISSION_DENIED`
  (`1`), `TRANSCRIPT_ERROR_NO_SPACE` (`2`), `TRANSCRIPT_ERROR_PATH_NOT_FOUND`
  (`3`), `TRANSCRIPT_ERROR_PATH_TOO_LONG` (`4`), `TRANSCRIPT_ERROR_LOCK_BUSY`
  (`5`), `TRANSCRIPT_ERROR_OUT_OF_MEMORY` (`6`), `TRANSCRIPT_ERROR_IO` (`7`),
  or `TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT` (`8`);
  with `TRANSCRIPT_OUTCOME_WRITTEN` it names in the same way why only
  `meta.json` was not written; otherwise it is `TRANSCRIPT_ERROR_NONE` (`0`).
- `session_control->describe` also reports the latest persistence state under
  `transcript`: `{"persisting": bool, "last_outcome": "none"|"written"|"failed", "last_error": null|"<category>", "content_id": null|"<id>"}`,
  covering `rewind_to_user_message`, `append_input`, `run_shell`, `initialize`,
  `compact`, and `run_input` alike. A
non-empty `saved_session_id` (which needs `persist_transcript = 1`) makes
`session->create` open that saved Session instead of a fresh one: the
Session checks the saved session's `format_version` before creating or
acquiring `<session_dir>/session.lock` — if `format_version` exceeds the
kernel's supported format version (`1`), `session->create` fails closed with
`TRANSCRIPT_FORMAT_UNSUPPORTED` (`36`), an upgrade hint in `out_error`, and
zero disk mutations ([doc/SAVED_SESSION_CONTRACT.md](SAVED_SESSION_CONTRACT.md)).
Otherwise the Session takes the saved id, acquires the OS-level exclusive lock on
`<session_dir>/session.lock` before loading the transcript, reads its
Conversation and compact state from the transcript (preserving unknown `meta.json`
fields, unknown message/block fields, unknown `origin` values, and unknown block
types verbatim across append, compact, and `rewind_to_user_message`, while
omitting unknown blocks and fields from provider requests), and appends later Runs to
it. An id that is not a session id, or names no saved session for that
`workspace_root`, is `INVALID_ARGUMENT`; one a live Session already holds —
in this Runtime, another Runtime, or another process, including while idle
between Runs — is `LOGICAL_SESSION_CONFLICT` with the holding process ID in
`out_error` when available. One that is still in the legacy location while
another process moves the saved sessions is waited for up to 2 seconds and
then is `BUSY`, with `saved sessions are being moved to the shared directory;
try again in a moment` in `out_error`: no Session is created and neither copy
is written, so the Host repeats the call later. `session_control->initialize`
with a `create_config` answers the same way. A process killed in the middle of
a save leaves `transcript.jsonl.lock` behind, which counts as abandoned once it
is older than 10 seconds; opening waits up to 12 seconds for that lock, so the
first call after such an end opens the session. Other values of `persist_transcript` are
`INVALID_ARGUMENT`. `persist_transcript = 0` (the default) saves nothing and
takes no session lock, as before.

Every persisted Session (`persist_transcript = 1`, whether opened via
`saved_session_id`, `new_session_id`, a generated id, or
`session_control->initialize` with `restore_transcript = 1`) holds its
`<session_dir>/session.lock` handle non-blockingly for the full open-to-close
lifetime (`session->destroy`). On POSIX, the owner explicitly unlocks before closing so a child
between fork and exec cannot delay normal handoff. After a crash, the OS
releases the lock when the last descriptor closes (including on exec or exit
of such a child). On Windows the handle is non-inheritable and the OS
releases the lock on close or process exit. Read-only `transcript` operations (`list_sessions`,
`resolve_session_id`, `read_messages`, `export_session`) and `import_session`
(which copies into a new session id) remain allowed while a session is open.
Listing and message reads recover legacy text and incomplete tails in memory.
A writable resume holds the session lock while backing up and repairing the files.

A non-empty `new_session_id` creates a fresh Session under that id instead of
a generated one, with or without `persist_transcript`; it is checked like
`saved_session_id`, and giving both is `INVALID_ARGUMENT`. An id a live
Session of this Runtime already holds is `LOGICAL_SESSION_CONFLICT`, and the
Host picks the id again rather than the Runtime. With
`persist_transcript = 1` the id is registered first and
`<session_dir>/session.lock` is acquired exclusively before checking the
transcript directory, in the order `saved_session_id` uses: an id already
occupied by another Runtime or process is `LOGICAL_SESSION_CONFLICT`, an id
that already has a `transcript.jsonl` for that `workspace_root` is
`INVALID_ARGUMENT`, and a refused create leaves no registration and no
session directory behind. For one id with a transcript and no live holder,
exactly one of `new_session_id` and `saved_session_id` succeeds.
A checkpoint `session_control->restore`
does not save a transcript; it restores the checkpoint's own state.

| Slot | Request | Result |
|---|---|---|
| `transcript->list_sessions(runtime, request_json, out_result_json, out_error)` | `{"cwd","scope":"project","query":"","match_mode":"picker","source":"all","sort":"updated_desc","include_archived":false}` (`"scope":"project"` requires `"cwd"` and rejects `"scope":"all"`-only filter fields with `invalid_filter_for_scope`); with `"scope":"all"`, `"cwd"` is optional (omitting it sets `"in_current_folder":false` on every entry), and optional `"modified_after_ms"`, `"modified_before_ms"`, `"only_archived"`, and `"limit"` (`1..=1000`, default `1000`) are supported | With `"scope":"project"` (or omitted): `{"project_dir","sessions":[{"session_id","display_label","title","title_guess","auto_title","custom_title","title_source","model","created_at_ms","last_modified_ns","message_count","byte_size","archived","format_version","writer_product","creator_product","kernel_version","diverged"}]}` (`"diverged"` is `true` when an unmerged older copy with different content remains on disk in a legacy state directory, `false` otherwise). With `"scope":"all"`: each session entry adds `"folder"` (real path, on Windows with backslashes such as `C:\Users\dev\repo`, or `null`), `"folder_source"` (`"recorded"`, `"metawork_automatic"`, or `"unknown"`), and `"in_current_folder"` (`bool`) alongside `"diverged"` (`bool`), and the top-level object adds `"truncated"` (`bool`) and `"unreadable_folders"` (count of skipped unreadable folder directories). Sorted by recency across all folders; never checks whether listed folders still exist on disk; omits folder paths from logs and diagnostics; fails only if the sessions root itself is unreadable |
| `transcript->resolve_session_id(runtime, request_json, out_result_json, out_error)` | `{"cwd","query":"","latest":false,"include_archived":false}` (`latest: true` and non-empty `query` are mutually exclusive) | exact match by `latest`, silent full 24-hex id, exact effective title, `display_label`, or `[<source>]` qualifier as one `sessions` entry; failures return `INVALID_ARGUMENT` with structured JSON (`ambiguous_session` with `cross_source`, `candidates`, `truncated_count`; `no_matching_session`; `no_sessions`; `empty_query`) and ID-free diagnostic text |
| `transcript->read_messages(runtime, request_json, out_result_json, out_error)` | `{"cwd","session_id","offset":0,"limit":100,"include_image_data":true}` (`false` leaves out the `data` of image blocks and of image tool results); resolves by lexical `cwd` hash first without opening `cwd` on disk, falling back to canonical `cwd` (`invalid_cwd` when unreadable) only on miss | `{"session_id","content_id","total","offset","next_offset","compact_boundary","compact_summary","messages":[{"index","role","origin","blocks":[…]}]}` |
| `transcript->import_session(runtime, request_json, out_result_json, out_error)` | `{"cwd","source","path"}`, optionally `"copy_id"`, and `"report_id"` with the `metacodes` source | the new saved session, as one `sessions` entry with `"tool_results"`: `{"referenced","copied","missing","failed","bytes"}` for the `metacodes` source, null for any other |
| `transcript->import_progress(runtime, request_json, out_result_json, out_error)` | `{"copy_id"}` | `{"state":"running","files_done","files_total","bytes_done","bytes_total"}`, or `{"state":"none"}` when no `import_session` of this Runtime runs under that id |
| `transcript->delete_session(runtime, request_json, out_result_json, out_error)` | `{"cwd","session_id"}`, optionally `"expected_content_id"`; resolves by lexical `cwd` hash first without opening `cwd`, falling back to canonical `cwd` (`invalid_cwd`) on miss | `{"session_id","deleted":true}`, plus `"legacy_retained"` (revision 37) only when a copy stays on disk behind a deletion marker |
| `transcript->export_session(runtime, request_json, out_result_json, out_error)` | `{"cwd","session_id","dest_dir"}` | `{"session_id","dest_dir","total_bytes","files":[{"name","bytes","masked_lines"}]}` |
| `transcript->rename_session(runtime, request_json, out_result_json, out_error)` | `{"cwd","session_id","custom_title"}` (`""` clears `custom_title`, falling back `auto_title` -> `title_guess`); resolves by lexical `cwd` hash first without opening `cwd`, falling back to canonical `cwd` (`invalid_cwd`) on miss | `{"session_id","title","custom_title","auto_title","title_source","display_label"}`; a session only the merged legacy state root holds is first moved into the sessions root; active/locked sessions return `LOGICAL_SESSION_CONFLICT`, newer formats return `TRANSCRIPT_FORMAT_UNSUPPORTED` without mutating disk, and a failed move returns the same codes (`session_open` or `transcript_rename_failed`) with the reason as message |
| `transcript->set_archived(runtime, request_json, out_result_json, out_error)` | `{"cwd","session_id","archived":true}`; resolves by lexical `cwd` hash first without opening `cwd`, falling back to canonical `cwd` (`invalid_cwd`) on miss | `{"session_id","archived":true}`; a legacy-only session is first moved as for `rename_session`; active/locked sessions return `LOGICAL_SESSION_CONFLICT`, newer formats return `TRANSCRIPT_FORMAT_UNSUPPORTED` without mutating disk, and a failed move returns `session_open` or `transcript_archive_failed` with the reason as message |
| `transcript->migrate_sessions(runtime, request_json, out_result_json, out_error)` | `{"source_state_dir","legacy_blobs_only":false,"session_cwd_map":[{"session_id","cwd"}],"dry_run":false}` | `{"outcome","migrated":[{"session_id","blobs_copied","bytes_copied"}],"missing_meta":[],"skipped_locked":[],"unmapped_orphans":[],"failed":[{"session_id","reason"}]}`; `dry_run: true` performs zero disk writes. `outcome` is `completed` when the whole source could be read and was gone through; `source_unreadable` when a directory in it could not be opened, was cut short while listing, or could not be looked at: the rest was moved and is in the lists, and the Host calls again later; `lock_contended` when another process was moving sessions, and `target_unwritable` when the sessions root cannot be written: then nothing was moved, the lists are empty, and the Host calls again later. A Host takes any `outcome` it does not know as not finished. The lists do not name every session: one that was already there, was brought up to date, was changed in both places (neither copy is touched), was deleted, or whose directory holds no conversation is not reported. So `completed` alone is no reason to delete the source, and with `dry_run` it means only that the source was gone through: nothing was moved |
| `session_control->rename_session(session, request_json, out_result_json, out_error)` | `{"custom_title"}` (`""` falls back `auto_title` -> `title_guess`) | `{"session_id","title","custom_title","auto_title","title_source","display_label"}`; cancels in-flight auto-title, writes atomically under `Writer.flush_mutex`, bumps `title_revision`, and queues `session_title_updated`. Returns `BUSY` during an active Run/compact, `INVALID_STATE` when non-persistent, and `TRANSCRIPT_FORMAT_UNSUPPORTED` on newer formats |

`display_label` is display text: the effective title with terminal escape
sequences, control characters, zero-width and bidirectional controls removed
and runs of whitespace collapsed, while `title`, `title_guess`, `auto_title`
and `custom_title` keep the stored text. A session with no title has the
`display_label` `(untitled session)` in `list_sessions`, `resolve_session_id`,
both `rename_session` calls and `session_title_updated`; that placeholder is
never matched as a query.

Duplicate titles within the same `(cwd_hash, effective_source)` group receive a
local-time suffix in `display_label` (`MM-DD HH:MM`, upgrading to `:SS` or
`YYYY-MM-DD` when needed; underlying `created_at_ms` remains UTC). On POSIX,
local timezone conversion uses the historical offset at `created_at_ms`; on
Windows, `platform.timezone.local` uses the current timezone offset only, so
historical sessions created across a DST transition may display a timestamp
shifted by 1 hour.

`SessionCreateConfigV1.auto_title_code` (offset 80, followed by zero
`reserved1` at offset 84) controls background one-shot auto-title for persisted
root sessions: `METASK_AGENTCORE_AUTO_TITLE_DEFAULT` (0) means the Host did not
opt in, so background auto-title stays off (no title request and no auto-title
`request_gate` preflight); `METASK_AGENTCORE_AUTO_TITLE_ON` (1) opts in to
background auto-title, still subject to `config.json` `"auto_title": false`,
`METACODES_AUTO_TITLE=0`, `TTY_SKIP_MODEL=1`, `cost_budget_usd` /
`request_gate`, and the low-cost provider matrix;
`METASK_AGENTCORE_AUTO_TITLE_OFF` (2) explicitly disables it; any other code or
non-zero `reserved1` returns `INVALID_ARGUMENT`. Checkpoint-restored sessions
(`session_control->restore`) never enable auto-title. `METACODES_AUTO_TITLE=1`
and `config.json` `"auto_title": true` cannot turn auto-title on for `DEFAULT`
(0) or `OFF` (2). For `ON` (1), the Run that ends with `end_turn` reads
`TTY_SKIP_MODEL`, `METACODES_AUTO_TITLE` and `config.json` once, before the
`request_gate` preflight, and the background title request follows that
decision; a configuration change after it applies from the next Run.

A session's `title` is the first text the user typed, cut to at most 80
bytes: the rendered context envelope a Run's context blocks lead its record
with and host text the runtime writes are skipped, and a Skill invocation is
titled `/<invocation_name> <arguments>`. A session saved with an envelope or
an invocation record as its title is titled from the start of its transcript, read within a fixed byte budget, and keeps
its saved title when that read finds none.

Read-only transcript operations (`list_sessions`, `resolve_session_id`,
`read_messages`, and `export_session`) succeed even when a session's
`format_version` exceeds the kernel's supported version (`1`), and never mutate
the session directory on disk. `read_messages` preserves unknown message and
block fields as well as unknown block objects, and on `format_version > 1`
retains unrecognized JSON object records in position so `total` and message
`index` stay aligned. `writer_product` and `kernel_version` are empty strings
for legacy sessions whose `meta.json` omits them, and missing `format_version`
is reported as `1`.

`read_messages` waits up to 12 seconds for the transcript lock, as opening the
session does, so it also reads a session whose process was just killed in the
middle of a save. The call does not return while it waits: a Host must not make
it on the thread that runs its interface. Each page is a call of its own and
waits for itself. A lock that stays in use for the whole 12 seconds is refused
with `CORE_ERROR` (`transcript_unreadable`, `cause` `LockBusy`), and nothing is
written.

`delete_session` validates `cwd` and `session_id` with the same rules as
`read_messages` (an id that is not 24 lowercase hex digits, or is the sentinel
id, is `session_not_found`, so an id can never construct a path). If a live
Session in this Runtime currently holds `session_id`, `delete_session` refuses
with `LOGICAL_SESSION_CONFLICT` (`session_open`) and removes nothing; while the
deletion runs, concurrent Session creation on the same id in this Runtime is
also refused with `LOGICAL_SESSION_CONFLICT`. It also takes the saved
session's `<session_dir>/session.lock` exclusive lock non-blockingly, so
while another Runtime or process holds the session open — including while
idle between Runs — it refuses the same way (`session_open`) and removes
nothing. With the transcript lock and `session.lock` held it moves the
session directory aside under a name `list_sessions` never shows, so another
writer cannot recreate a partial session. On Windows a directory cannot be
moved while a file in it is open, so the handles are closed just before the
move: another process that opens the session in that moment keeps it, and the
delete fails with `CORE_ERROR` (`transcript_delete_failed`), having removed
nothing. If the move fails for any reason, the session stays whole and
listed, and no lock file the delete created is left behind. Once the
directory is moved, the session is deleted: the call reports `"deleted":true`
even if removing the moved directory fails part way (a file another process
holds open, a permission change inside it), and the next `delete_session` in
the same `cwd` removes whatever it left. When the Runtime merges a legacy
state root with a shared sessions root (revision 37), `delete_session` removes
the session from both: the shared copy and the legacy original. If another
process holds the legacy original open it refuses with `session_open` and
removes nothing. Every deletion leaves a marker
`<sessions root>/.deleted-sessions/<session id>`, written once the session's
locks are held and nothing speaks against the deletion, and before the first
copy is removed. It holds the id and the time, no title and no content. It
keeps a legacy original, this application's or the one another application
that shares the sessions root has in its own state root, out of
`list_sessions`, `resolve_session_id`, `read_messages`, resume and migration;
an application never touches the state root of another. metacodes 0.18.2 and
earlier do not know the marker and still show their own original. What is
written there with such a version after the deletion stays in that directory,
but a version that knows the marker does not list it. When the marker's content
does not fit on a full disk an empty marker is left instead. When no marker can
be written nothing is deleted (`transcript_delete_failed`, with `cause`
`NoSpace` on a full disk), and when
the first copy cannot be removed the marker is taken back. A deletion cut
off in between leaves a session stored under its canonical CWD hash listed, to
be deleted again. Creating a
Session under a deleted id, or restoring a checkpoint that starts its files
over, removes the marker first and fails where it cannot (`CORE_ERROR` or
`CHECKPOINT_IO`, `StillMarkedDeleted`), leaving no session directory. When the
Session cannot be created after all, the marker is put back. An import
always gets an id of its own. If the legacy
original, or a second shared copy under a legacy CWD hash, cannot be removed
after the first copy is gone (a read-only directory), the result adds
`"legacy_retained"`, the path of the copy left on disk; otherwise the result is exactly
`{"session_id","deleted":true}`. When no saved session directory
exists for that id in `cwd`, it returns `INVALID_ARGUMENT`
(`session_not_found`); filesystem errors or a non-directory entry (including a
symlink, which is never followed) return `CORE_ERROR`
(`transcript_delete_failed`).

With `expected_content_id` the session is deleted only while it is still that
version (see "Content ids"), compared after its locks are held, so nothing can
be written between the comparison and the delete. When it is another version
the call is refused with `LOGICAL_SESSION_CONFLICT` (`content_changed`, with
`session_id` and the `content_id` now on disk) and nothing on disk changes; a
session in use is `session_open` as always, a version that cannot be computed
is `transcript_delete_failed`, and text that is no content id is
`INVALID_ARGUMENT` (`invalid_content_id`). What the id is compared with is the
copy `read_messages` reads. Another copy, in the legacy state root or under a
legacy CWD hash, goes with it only while that copy is the start of the one
compared: the same records, or fewer of them, and no compaction the compared
one does not have or has gone past. Every copy is locked and compared before
the first is removed. When the other copy is longer or differs, neither is
removed and the answer is `content_changed`; its `content_id` is the one of the
compared copy, so an answer that repeats the id the request named means the
other copy holds something else. When the other copy is in use the answer is
`session_open`, and when it cannot be read or compared it is `CORE_ERROR`
(`transcript_delete_failed`); again neither is removed. A delete without
`expected_content_id` still removes them all.

`import_session` reads another agent's saved session file at the absolute
`path` and saves it as a new session of `cwd`, the same conversion
`metacodes import` does (doc/API.md): `source` is `claude-code`, `codex`,
`workbuddy` or `dsh`. The entry's `model` is `imported:<source>`; open it with
`saved_session_id`. It is refused, storing nothing, as `invalid_source`,
`invalid_path` (not absolute), `file_not_readable`, `file_too_large` (over
256 MiB), `not_a_session`, `empty_session` or `session_too_large` (more than a
saved session can hold, 128 MiB in all and 16 MiB for one text, tool input or
result), each with `source` and `path`.

The source `metacodes` restores a session MetaCodes itself saved: `path` is a
`transcript.jsonl`, such as the one `export_session` or the CLI's `/bug`
writes, and a `meta.json` beside it is used when present. This is the restore
`metacodes feedback reproduce` does. The records are copied as they are, so
delivery marks, reasoning items and the compaction state in `meta.json`
(`compact_boundary`, `compact_summary`) come back as the report had them;
the session gets a new id, a `message_count` counted from the records the
loader accepted and the current time. The optional `report_id` (1 to 128
bytes of UTF-8 without control characters, otherwise `invalid_report_id`)
prefixes the title as `[<report_id>] <title>`; with any other source it is
`report_id_unsupported`. A `metacodes` bundle whose `meta.json` declares
`format_version > 1` is refused with `TRANSCRIPT_FORMAT_UNSUPPORTED`
(`unsupported_transcript_format`) and stores nothing. A transcript the loader
cannot read back is `not_a_session`, one without messages `empty_session`, and
nothing is stored.

This is also how a Host copies a saved session into a new one, whoever has the
original: it takes no session lock on it and changes no file of it. The copy is
made from the complete records on disk at that moment; a record still being
written is left out. The tool results the copied records name as an
`artifact_id` come along, and so do the images they refer to with an
`image_ref`, but no other file of the original's `tool-results/`.
They are looked for beside `path` and, when `path` is in a session's own
directory, where versions before revision 34 kept them, and each is checked
against its hash. Large ones share storage with the original where the
filesystem can (`clonefile` on macOS, a reflink on Linux) and are copied
otherwise. `tool_results` counts them: `missing` are gone from the original,
`failed` are there but could not be read, do not match their hash or could not
be written. The copy is complete when `copied` equals `referenced`; when it is
not, the call still succeeds and the Host tells the user how many are missing.
Running out of disk space is different: the unfinished copy is removed and the
call is refused with `CORE_ERROR` (`insufficient_space`).

An `image_ref` is an extra member of a `text` or `tool_result` block that
stands for an image kept as a file of the session. Copying looks only at its
`artifact_id`, `sha256:` and 64 lowercase hexadecimal digits; every other key
is ignored and kept, and the conversation is copied byte for byte. When the
conversation has any, `tool_results` also has
`"images":{"referenced","copied","missing","failed"}`, which counts them alone;
otherwise `images` is absent. They are part of the totals beside it, where a
file that is both an image and a tool result counts once. An `image_ref`
without a well-formed `artifact_id` names no file: each one counts as
`referenced` and `failed`, in both places, and is not in the `files_total` of
`import_progress`. In both, `referenced` is `copied` plus `missing` plus
`failed`.

A copy is not listed until it is complete. What a crash leaves is removed by
the next copy into the same project or the next move of saved sessions, which
tell it from a copy still being made by its session lock, never by its age.

`copy_id` (1 to 64 visible ASCII characters, chosen by the Host, otherwise
`invalid_copy_id`; `copy_id_in_use` while another call of the Runtime uses it)
lets another thread ask `import_progress` how far the call is. It answers at
once, whatever `import_session` is doing. `files_total` and `bytes_total` are
null until they are known, and `bytes_total` stays null when the size of one
of the files cannot be read. `runtime->destroy` returns `BUSY` while an
`import_session` runs, which uses the Runtime until it returns.

`import_progress` is the last slot of the table and may be absent: read it only
when the table's own `struct_size` covers it, and treat a shorter table, or a
null slot, as a library without progress. Do not decide it by revision. The
header's `metask_agentcore_table_covers(struct_size, offsetof(table type,
slot))` is that check, and every binding has one like it.

`export_session` writes the files of a saved session into `dest_dir`, masked
for leaving the machine: `transcript.jsonl`, `meta.json` and `spans.jsonl`,
each only when the session has it. They are the files, and the bytes, the
CLI's `/bug` attaches: one implementation reads them under the transcript's
lock and masks them with the secret shapes `model_error` masks (doc/API.md,
"Feedback"), so a Host's report and the CLI's agree byte for byte. Each
`files` entry gives the file's `name`, its masked size in `bytes` and
`masked_lines`, the number of lines in which a secret was masked;
`total_bytes` is the sum, for a preview before upload. The session may be
open in this Runtime; the export holds what its last Run, compact or rewind
saved. `cwd` and `session_id` are validated as `read_messages` validates
them, so an id never constructs a path, and an id without a saved transcript
is `session_not_found`. `dest_dir` is an absolute path to an existing
directory, otherwise `invalid_dest_dir`. An export never replaces a file:
when `dest_dir` already holds any of the three names it is refused as
`dest_dir_occupied` and writes nothing, which also keeps a session directory
from being overwritten by its own masked copy. Files are created with mode
0600. A read failure is `CORE_ERROR` (`transcript_unreadable`), a write
failure `CORE_ERROR` (`export_unwritable`) after the files already written
are removed.

`limit` is 1 to 1000. `next_offset` is null on the last page. `origin` is
`participant` or `host`; a `text` block's `host_injected` is true for text the
Host or the harness added (a `host` message, the context a Run started with,
today's date included, or the progress, delivery and test-integrity notes older
records carry without `origin`), which a viewer hides. A Run's context is the
first block of a `participant` message whose own input follows it, in the exact
form the runtime writes. The same text typed by the user is not marked when it
is the whole input or comes after the Run's context. The saved record does not
tell the two apart when it is the first of several `parts` of a Run that had no
context of its own; it is then marked. Blocks are `text`, `tool_use` (`id`, `name`, `input` as a JSON
string), `tool_result` (`tool_use_id`, `content`, `is_error`), `thinking`,
`image` (`media_type`, base64 `data`) and `reasoning_item` (`model` only; the
item stays opaque). Messages before `compact_boundary` were summarized into
`compact_summary` for the model and are still listed.

### State initialization and restored recording

The explicit extension discovery profile exposes optional
`session_control->initialize(runtime, config, callbacks, out_session,
out_restore_report_json, out_error)` at offset 144 of the 176-byte Session
Control table. Discovery argument 1 still exposes exactly 144 bytes; an old
library can omit the new slot. Probe its size before reading it. The 64-byte
`SessionRestoreConfigV1` carries `run_control_flags` for both entry points,
and default restore's lack of transcript writes is unchanged. The other optional tail slots are `export_state`, at offset 152,
with the existing checkpoint export signature, config, result and sink
ownership, and the JSON slot `rollback_for_retry` at offset 160 ("Retry").

`export_checkpoint` retains schema 1 byte for byte: it deliberately saves the
model projection, folding the compact summary into a message and omitting hidden
raw history. `export_state` uses the same bounded streaming codec with schema 2:
it saves every committed message and the separate compact boundary/summary.
Model, Goal, authority sections, logical IDs and run/compact IDs are unchanged.
Both exporters share the active-work BUSY barrier and all sink/limit validation.
Full history must fit both the caller's limits and the existing Session profile;
oversized exports are refused before any sink write. The ordinary Run budget
continues to measure the canonical model projection; exporting an archive does
not change that accounting representation. New libraries read both schemas;
older libraries refuse schema 2 as unsupported. Hosts still store opaque bytes.

Hosts saving after each Run can probe the optional `export_increment` slot at
offset 168. Pass the usual full-state export config with a sink for metadata,
a second sink for encoded messages, and the last **durably published** result
digest (or null for a baseline). On success, retain the first `reused_bytes`
of the previous message stream and append the message sink output. A zero
offset starts a new message stream. Replace the metadata on every save,
including saves with no new messages. Publish the metadata, committed message
length and returned digest together. A failed call or failed publication can
be retried with the last published digest. A changed history prefix, compaction
boundary, limit profile or unrecognized digest causes a new baseline; a
`rewind_to_user_message` changes the history prefix, so the save after it is
one.

Supply metadata, the committed message stream and the 32-byte result digest
in that order to the existing restore source. Schema 3 verifies
`SHA256(metadata || SHA256(messages))`. Its full logical length is
`result.total_bytes`, including the digest and reused bytes. Both sinks are
borrowed synchronously. The same full-state limits, busy barrier and restore
authority checks apply, and `SessionRestoreConfigV1.run_control_flags`
chooses the restored Session's run controls as for any other restore; the
restored Session continues the same message stream. Hosts requiring a file
readable by earlier libraries can use `export_state`.

`SessionInitializeConfigV1` is a separate, strict 48-byte descriptor:

| Offset | Field | Contract |
|---|---|---|
| 0 | `struct_size`, `reserved0` | 48; zero reserved word |
| 8 | `create_config` | Existing SessionCreateConfigV1, or null |
| 16 | `restore_config` | Existing SessionRestoreConfigV1, or null |
| 24 | `initial_goal_json` | BytesViewV1; empty inherits existing state |
| 40 | `restore_transcript` | 0 or 1; creation requires 0 |
| 44 | `sync_gate_code` | 0 or 1 with `restore_config`; 0 with `create_config`, whose own `sync_gate_code` decides |

Exactly one config pointer is non-null. Both paths use the original internal
create/restore implementation and its current Host permission, tool, workspace,
provider and resource validation. Creation keeps `create_config.persist_transcript`;
restoration binds recording only when `restore_transcript` is 1. Such binding
requires schema 2 from `export_state`; schema 1 is `CHECKPOINT_UNSUPPORTED`,
because its hidden history/positions cannot be recovered reliably. It never
silently rewrites full recording files from a projection. Non-recording restore
continues to accept schema 1. Creation leaves
an optional report output empty; restoration requires it and returns the existing
restore report. Descriptor, config, source and input bytes are borrowed until the
synchronous call returns. The Session owns a validated copy of the initial Goal.
The original Session callback lifetime still applies; initialization adds no
background callback or borrowed Goal storage.

Nonempty `initial_goal_json` is the public `{"goal":{...}}` document, with every
Goal field present: `id`, `objective`, `status`, `token_budget`, `tokens_used`,
`time_used_ms`, `created_at_ms`, `updated_at_ms`. ID is 24 lowercase hex digits;
objective is already trimmed, nonempty UTF-8, at most 4000 code points; status is
one of the existing six values; budget is null or positive; usage is unsigned
64-bit and timestamps signed 64-bit. Unknown/duplicate/missing fields, a null
Goal and invalid values are refused. The document is bounded by
`MAX_METADATA_STRING_BYTES_V1`. No ID is generated for the Goal and no usage or
timestamp is reset. If a checkpoint already has a Goal, an explicit initial Goal
must match every field; otherwise initialization is refused. Use the normal Goal
update operations after restoring to edit it. The Host discovers, reads and
converts old App files; this descriptor accepts no product file path or format.

Malformed descriptors/Goals or conflicting initial state return `INVALID_ARGUMENT`;
limits/budget return `RESOURCE_LIMIT`, allocation failure `OUT_OF_MEMORY`, an
already-open logical ID `LOGICAL_SESSION_CONFLICT`, and initial recording-directory
binding failure `CHECKPOINT_IO`. Checkpoint source, schema, corruption and authority
refusals retain restore's existing statuses. Refusal publishes no Session handle,
rolls back its ID registration and leaves existing recording contents unchanged;
a caller can retry with a fresh checkpoint source. No alternative ID is tried.

Recording binds the restored committed Conversation, logical Session ID and
compact/rewind positions to the existing Writer and transcript paging service.
Before it builds the Session, restore takes the saved session's exclusive
session lock (`session.lock`, the one every process that opens the session
holds) and then the transcript lock once, and reads `transcript.jsonl` and
`meta.json` without writing either. When the session is open elsewhere, in
another process or another Runtime, restore is `LOGICAL_SESSION_CONFLICT`,
naming the holder's process, before it reads or writes the transcript; the
Session it builds keeps the session lock for its life.
Whether the checkpoint may still write to the saved conversation is decided by
its content id (see "Content ids"): a full-state checkpoint of a persisted
Session records the id of the version that Session last saved successfully.

| The checkpoint's id | On disk | Result |
|---|---|---|
| the id of what is on disk | a conversation | nobody else wrote: the checkpoint decides |
| another id, but what follows that version is this Host's own unfinished save (below) | a conversation | the checkpoint decides |
| `none`, but what is there is this Host's own unfinished first save (below) | a conversation | the checkpoint decides |
| another id, `none` or no id | a conversation | `CHECKPOINT_SUPERSEDED` (35) |
| a version | no conversation | `CHECKPOINT_SUPERSEDED`: it was deleted, and is not rebuilt |
| `none`, or no id | no conversation | the checkpoint's records are written, then `meta.json` |

Checkpoints of Revision 37 and earlier, projected checkpoints and checkpoints
of a Session that saves nothing carry no id. An unfinished save is recognized
when the bytes of the recorded version are still in place with its compact
state, and every complete record after them equals, in order, the
checkpoint's next record (role, blocks, unknown origin and preserved fields;
delivery marks and origin are not compared). An incomplete last record counts
as no record. Under `none` every complete record is compared from the first
one, and only when the directory has no `meta.json` and no `.corrupt` backup of
either file: every save that succeeds writes `meta.json`, so without it the
conversation was never saved. A `meta.json` that is there but cannot be read
does not count as missing.

Known limitation: two failed saves in a row, in two processes, cannot be told
apart from one. If this Host's first save writes the transcript but not
`meta.json`, and another application then opens the conversation, rewinds it,
and also fails or crashes after replacing the transcript but before writing
`meta.json`, restoring the `none` checkpoint adds back what was rewound.
Nothing is lost, but the withdrawn records reappear.

When the checkpoint decides, both its records and its compact state are used,
and the least is written: nothing when both files already match; only
`meta.json` when the compact state or another recorded field differs; only the
missing records, then `meta.json`, when the records on disk are its prefix;
otherwise the transcript is copied to `transcript.jsonl.corrupt` and replaced
as a whole. An incomplete last record is dropped after the same backup.
`meta.json` keeps the title, its source, the archive mark and unknown fields
already on disk.

A Host must ask `transcript->session_occupancy` before it restores a checkpoint
of a saved session that carries no content id or `none`, and not restore it
when the answer has `deleted` true. Such a checkpoint does not say that its
conversation was once on disk, so the last row of the table applies: the
restore takes the deletion marker away and writes the whole conversation back,
and a session somebody deleted returns in every application that shares the
sessions root.

`CHECKPOINT_SUPERSEDED` leaves no Session, no report, and nothing written to
the transcript, `meta.json`, the Run journal or the checkpoint. The Host then
opens the conversation from disk with `saved_session_id`; the checkpoint is
only a backup, and its goal does not come back by itself. Another process holding the transcript
lock for more than 12 seconds is `BUSY`; a write that fails is `CHECKPOINT_IO`, and
an append that fails leaves the transcript as it was, so a retry with the
same checkpoint completes it. `meta.json` is written after the records: when
it fails, the restore is `CHECKPOINT_IO` with the records of `transcript.jsonl`
already on disk, and a retry with the same checkpoint finds them equal and
writes only `meta.json`. A recording restore of a session with no saved
directory creates that directory before it inspects it (the session and
transcript locks live there); a check that fails after that, such as an
unsupported prompt profile, permission or MCP state, or run controls without
a durable Run journal, leaves the directory behind with only its
`session.lock`. After a successful restore an idle close loses
no pending records. Later Runs append to that same service: two original messages followed
by another ordinary Run produce four, with no extra model request or input.
Writer flush errors keep its existing warning/`needs_repair` retry behavior;
they do not turn executed tools into rolled-back effects. Transcript/meta writes
are not a cross-file transaction; cross-process exclusive occupancy is enforced
by `<session_dir>/session.lock` for the Session's open-to-close lifetime.

Full checkpoint export still refuses active background work. Initialization,
reading and saving do not stop other Sessions' work. A Host closing an active
Session still awaits Run/abort, explicitly stops/joins work, then saves and destroys.
Zig exposes `sessionControl().initialize()`, Rust `session_control().initialize()`;
both return an absent function for the original table; `exportState()` /
`export_state()` likewise probes the optional full-state exporter. Python declares the raw
descriptor/slot and accepts creation `initial_goal_json`; Node's C binding and
creation `initialGoalJson` use the same slot. Node also wraps
`export_checkpoint`, `export_state` and `restore`, without recording; Python
has no checkpoint convenience API, and the opaque checkpoint control surface
remains available to low-level hosts.

### Sharing saved sessions between applications

Applications that resolve the same sessions root share the saved sessions of a
folder. Any of them can look at a session at any time; one at a time can
change it, the one holding `session.lock`.

**A Host that meets a status it does not know treats the session as in use:**
it shows the conversation read-only and does not retry the write.

#### Content ids

A content id names one version of a conversation. It is `none` before the first
save, otherwise `<bytes>:<sha256>:<sha256>`: the length and digest of the
complete records in `transcript.jsonl`, and the digest of the compact boundary
and summary. Hosts compare it and pass it on; they do not take it apart.
It changes with every save, rewind and compaction, whichever version of
metacodes made it, and with the repair of a record that was not UTF-8. A Run is
saved as it goes, before each request and before the tools of an answer start,
so the id changes several times while the holder is `busy`; an earlier version
saved once, when the Run ended. It does not change with a rename, an archive
mark or an incomplete last record.
`read_messages` returns the id of the whole version it read, whatever page was
asked for: pages belong together when their ids are equal.

#### Who has a session

`transcript->session_occupancy(runtime, request_json, out_result_json,
out_error)` takes `{"cwd","session_ids":[…]}`, at most 200 ids
(`too_many_sessions`), and answers in their order:

```json
{"sessions":[{"session_id":"…","exists":true,"deleted":false,
  "occupancy":{"state":"held","self":false,"product":"metawork","pid":4821,
    "phase":"busy","busy_reason":"run","phase_since_ms":1766400000000,
    "wakeups":0,"handoff":"supported"},
  "handoff_request":null,"handoff_reply":null,
  "message_count":4,"last_modified_ns":0,"transcript_bytes":0,"compact_boundary":0,
  "title":"…","title_source":"guess","archived":false,"format_version":1,
  "writer_product":"metawork"}]}
```

- `occupancy` is `{"state":"free"}` when nobody holds the session. `self` is
  true when a Session of this Runtime does.
- `phase` is `syncing`, `idle`, `busy`, `yielding` or `unknown`; `busy_reason`
  is `run`, `compact`, `awaiting_user`, `background_job` or `migrating`, and
  null unless `busy`. A holder that says nothing about itself, such as an
  earlier metacodes, has a null `product`, the phase `unknown` and the
  hand-over `unsupported`; its `pid` is known.
- `wakeups` counts the scheduled prompts that end when the holder closes.
- `message_count`, `last_modified_ns`, `transcript_bytes` (of
  `transcript.jsonl` alone) and `compact_boundary` are hints that something
  changed. The content id is the proof.
- `writer_product` is the application that last wrote the session's
  `meta.json`, by a turn, a rename or archiving, exactly as it named itself
  there: a Host decides which names it knows, and removes control characters
  before it shows one. It is null when the file does not say, where
  `list_sessions` has an empty string, when the name is longer than
  `MAX_WRITER_PRODUCT_BYTES_V1` (128 bytes), and when the file cannot be read.
  It may differ from the `product` that holds the session now.
- A session that does not exist, or an id that is not one, is
  `{"session_id":"…","exists":false,"deleted":false}`. `deleted` is true only
  when the sessions root holds the session's deletion marker and its shared
  copy in `cwd` is gone: somebody deleted it. A deletion that was cut off
  leaves a session that exists, with `deleted` false. One exception: a copy
  under a legacy CWD hash that a deletion was cut off from, or could not remove
  (`legacy_retained`), is hidden by the marker and still counts as a copy, so
  the answer is `exists` false and `deleted` false. Without a marker, or with
  one that cannot be read, a missing session has `deleted` false: its directory
  may only be out of reach, and the Host tries again instead of treating it as
  deleted. A Runtime without the field says nothing about it: read that as
  false.
- `handoff_request` is `{"request_id","requester_product","requested_at_ms","mine"}`
  and `handoff_reply` is `{"request_id","reason"}`. Ones older than 15 seconds
  are not reported.

The record behind `phase` is a hint. Whether a session is held is decided by
the operating system's lock alone, and a holder saves a turn before it reports
`idle`: whoever sees `idle` or `free` reads the whole turn.

#### Handing a session over

`transcript->request_handoff(…)` takes
`{"cwd","session_id","action":"request"}` or
`{"cwd","session_id","action":"cancel","request_id"}`. It answers
`{"outcome":"free"}`, `{"outcome":"requested","request_id","holder"}` or
`{"outcome":"cancelled"}`. A request is refused with `BUSY` (`holder_busy`,
with `phase` and `busy_reason`), `INVALID_STATE` (`handoff_unsupported`),
`SESSION_HANDOFF_IN_PROGRESS` (`request_pending`), `LOGICAL_SESSION_CONFLICT`
(`session_open`), `INVALID_ARGUMENT` (`session_not_found`) or
`TRANSCRIPT_FORMAT_UNSUPPORTED`. The requester cancels whenever it stops
waiting without having opened the session.

Asking again while the holder is `yielding` is `request_pending` and leaves the
request, with its id, in place: the hand-over goes on. In any other phase the
Runtime takes its earlier request back first, so `requested` names a new
request, and after `free`, `holder_busy` or `handoff_unsupported` none of its
requests waits any more.

`session_control->handoff(session, request_json, out_result_json, out_error)`
is the holder's side:

| `action` | Request | Result |
|---|---|---|
| `poll` | `host_wakeups`: how many loops the Host itself runs for the session | `{"request":null}` or `{"request":{"request_id","requester_product","requested_at_ms"}}` |
| `decline` | `request_id`, `reason`: `host_queue` or `host_busy` | `{}` |
| `prepare_yield` | `request_id`, or null when the Host lets go by itself | `{"ready":true,"wakeups","content_id"}`, or `{"ready":false,"reason"}` with `run`, `compact`, `awaiting_user`, `background_job`, `share_copy_unsaved`, `retry_later` or `request_cancelled` (optional `"turn_unsaved":true` when `reason` is `background_job` and a retry of the pending transcript save still fails) |
| `abort_yield` | `reason` | `{}` |
| `confirm_synced` | `content_id` | see "The sync gate" |

The first `poll` makes the hand-over `supported`; a Host that never polls is
never asked. Poll once a second while idle. After `ready` the Host finishes,
for instance by exporting a checkpoint, and calls `session->destroy`. For up to
15 seconds only the requester can then take the session: opening, renaming,
archiving or deleting it elsewhere is `SESSION_HANDOFF_IN_PROGRESS`
(`handoff_in_progress`). A Run or compaction that starts first answers a
waiting request with `run` or `compact`. `share_copy_unsaved` means the last
turn could not be saved, and could not be saved now either;
`session->destroy` tries once more and closes in any case.

#### The sync gate

With `sync_gate_code` 1 a Session opens without being able to change the
conversation, and without having written to `transcript.jsonl` or `meta.json`:
repairs, the first save of `initialize` and records of the Host's own that were
missing on disk all wait. The Host reads and shows what the user must see, then
calls `handoff` with `{"action":"confirm_synced","content_id":"…"}`, the id of
what it shows:

- `{"synced":true,"wrote":"none"|"repaired"|"appended_own"|"initial","content_id"}`:
  what waited is written, the Session is open for changes, and `content_id`
  names the version now on disk;
- `{"synced":false,"reason":"changed_elsewhere","content_id"}`: somebody wrote
  since the Host read. It reads again and confirms again.

A write that fails is `CHECKPOINT_IO` and the gate stays shut; destroy the
Session and open it again. Closing without a confirmation leaves both files as
they were.

What each state lets through:

| Calls on the Session | Gate shut | Being handed over |
|---|---|---|
| `describe`, `export_checkpoint`, `export_state`, `export_increment`, `handoff` `poll`, `session->destroy` | yes | yes |
| `goal->get`, `team->describe`, `team->read_inbox`, `jobs->list`, `jobs->describe`, `jobs->list_tasks` | yes | no |
| `abort`, `update_credential`, `request_background`, `abort_shell`, `set_model`, `update_permission_rules`, `abort_compact`, `set_prompt_profile`, `update_permission_mode`, `set_run_policy`, `reload_hooks`, `set_reasoning_effort`, `set_route`, `set_additional_directories`, `poll_events`, `handoff` `decline`, `skill->bind_policy`, `mcp->update_selection`, `team->poll`, `jobs->cancel`, `jobs->stop_all`, `teamwork->prepare`, `teamwork->abort_interview` | yes | no |
| `run_input`, `run_input_constrained`, `submit_input`, `run_shell`, `compact`, `rewind_to_user_message`, `append_input`, `rollback_for_retry`, `rename_session`, `goal->set`, `goal->update`, `goal->clear`, `team->deliver_message`, `team->take_spawn`, `jobs->take_due`, `teamwork->interview`, `teamwork->start` | `BUSY` | no |
| `handoff` `confirm_synced` | yes | no |
| `handoff` `prepare_yield` | `retry_later` | no |
| `handoff` `abort_yield` | `BUSY` | yes |

"No" is `SESSION_HANDOFF_IN_PROGRESS`; this includes `update_credential`,
which never returns `BUSY`.

#### Directories

`runtime->describe_directories(runtime, request_json, out_result_json,
out_error)` accepts a null `runtime`, so a Host can ask before it creates one.
The request is `{}`:

```json
{"shared_sessions_root":{"path":"/home/me/.metask/sessions","source":"default_shared","error":null},
 "metacodes_sessions_root":{"path":"/home/me/.metask/sessions","source":"default_shared","error":null},
 "metacodes_sessions_in_use":{"state":"unverified","path":"/home/me/.metask/sessions","basis":"permissions","reason":null},
 "unmoved_legacy_sessions":"none"}
```

- `shared_sessions_root` looks only at `METASK_HOME` (`metask_home`) and the
  default place (`default_shared`).
- `metacodes_sessions_root` is the directory the configuration names for a
  metacodes started without `--state-dir` or `--sessions-dir` in this
  environment. It does not say that metacodes really uses it: that is
  `metacodes_sessions_in_use`, below. Its `source` is also `env` (`METACODES_SESSIONS_DIR`), `state_env`
  (`METACODES_HOME`) or `state_install` (the install record).
- A root that cannot be resolved has a null `path` and `source` and its reason
  in `error`; the call still succeeds.
- `unmoved_legacy_sessions` tells whether metacodes' earlier directory holds
  sessions that are not in the shared one: `some`, `none` or `unknown`. It
  compares directory names for at most 100 ms and answers `unknown` when that
  is not enough or a directory cannot be read.

The call creates, moves and locks nothing, and a Host can still name its own
`sessions_dir` afterwards. It reads the environment of the process it runs in:
an application started from the desktop does not see a variable set only in a
terminal. It knows only the install record beside the calling program, not the
one of an installed metacodes. A metacodes installed with `--state-dir` keeps
its earlier sessions in the directory named there, so called from another
application a `fallback` can name `~/.metacodes` instead of that directory, and
`unmoved_legacy_sessions` does not count what is in it. Whether to share
sessions does not depend on either.

metacodes keeps its sessions in its earlier directory when it starts and the
shared one cannot be written. `metacodes_sessions_in_use` tells which of the
two it uses; to share sessions with metacodes, go by this field and compare its
`path` with `shared_sessions_root`:

| `state` | Meaning | What the Host does with new sessions |
|---|---|---|
| `confirmed` | metacodes uses `path`, the configured directory: this process has decided so (`basis` `this_process`), or nothing can fall back in this configuration (`configuration`) | Shares them when `path` is the shared directory; otherwise does not, and tells the user why and which directory metacodes uses |
| `unverified` | Permissions allow writing to `path`, the configured directory, but nothing was written to find out (`basis` `permissions`); only a start of metacodes decides | As for `confirmed` |
| `fallback` | metacodes uses `path`, its earlier directory, because the shared one cannot be written (`reason` `not_writable`): this process has decided so (`this_process`), or permissions refuse it (`permissions`) | Does not share them, and tells the user why |
| `unknown` | It could not be told; `path`, `basis` and `reason` are null. Nothing says that metacodes uses another directory | Shares them in the default shared directory |

With `unverified` and `unknown`, a Host whose own first write to the shared
directory fails goes on as with `fallback`.

A process that has started with the same two directories, by creating a Runtime
for example, answers with that decision. Any other process checks the
permissions the start would need, for up to about a second, and creates
nothing. Only an outright refusal is `fallback`; an error while checking, or
running out of time, is `unknown`. A full disk, a network volume without locks
and a sandbox are not seen this way, which is why the answer is `unverified`
and never `confirmed`. A call to a network volume that does not answer can
block for longer than that, so make this call from a background thread.
`confirmed` says which directory is used, not that it can be written. The
terminal interface does not ask: the program that starts it has decided and
passes the directory on. `metacodes doctor` reports the same answer.

A Runtime given `RuntimeSettingsV1.sessions_dir` does not move metacodes'
earlier sessions and does not look for them, except when `METACODES_SESSIONS_DIR`,
`METASK_HOME` and `METACODES_HOME` are all unset, the directory is the default
shared one and the Runtime's state directory is the default one too.

### Background jobs

`jobs->stop_all(session, out_error)` stops and joins this Session's background
agents, detaches its team, stops its background shell processes and closes its
teamwork work. It reuses the core's existing shutdown operations. It does not
destroy the Session, unregister its id or free its conversation, task ledger,
job records or output files. On a usable Session these remain readable until `session->destroy`.
Other Sessions are unaffected. Repeating the call is allowed; background agent
admission stays closed after stopping, as in the CLI shutdown operation. Once
`jobs->stop_all` closes the Session's sub-agent registry, a subsequent
`set_run_policy` that changes `request_overrides` (including `max_tokens`)
returns `STATUS_INVALID_STATE` and leaves the Session's policy unchanged.

Call it after the Session's synchronous work and abort calls have returned.
A Run, compact, checkpoint or other mutation in progress returns `BUSY`,
including a call made from that Run's callbacks. Cleanup remains available
after a poisoned Run. A successful call does not clear poison. The call returns
a status and optional diagnostic, without allocating a JSON result. The Jobs
table appends this slot at offset 48 and is 56 bytes in Revision 30. Zig exposes
`jobs().stopAll()`, Rust `jobs().stop_all()`, Python
`Session.stop_background_work()` and Node `Session.stopBackgroundWork()`.

The `jobs` table lists, reads and stops one Session's background work: the
shell commands its `Bash` tool started with `run_in_background` (`shell`), its
cron jobs (`scheduled`) and its sub-agents (`agent`, see "Sub-agents and
tasks"). A Session sees only its own jobs.

Revision 30 also appends `list_tasks(session, request_json, out_result_json,
out_error)` to this table. The request is `{}` and the response is
`{"tasks":[...]}`. These are the Session's task ledger rows, distinct from its
background jobs. Rows appear in creation order and include `id`, `subject`,
`description`, nullable `active_form` and `owner`, `status`, `completed_ms`,
`claim_seq`, nullable `claimed_by`, `claimed_at_ms`, and the `blocks` and
`blocked_by` ID arrays. Status is `pending`, `in_progress` or `completed`;
deleted tasks are absent. `completed_ms` uses the kernel's monotonic millisecond
clock, and `claimed_at_ms` uses Unix milliseconds. A completed task has zero
`claim_seq`; among tasks in progress a larger sequence means a more recent claim.

This read is available while a Run executes and from that Session's callbacks.
It copies the entire local ledger under its own lock, then releases the lock
before encoding. The caller owns the returned JSON until `buffer_release`,
regardless of later task changes. It does not start a Run, call a provider,
change permissions or refresh KG or file mirrors. It reads the same local
projection the CLI renders. Each call reads only that Session's local
projection; configured KG or file mirroring retains its existing sharing
semantics. A host may refresh after `tasks_changed` when it enables the extended
event projection.

| Slot | Request | Result |
|---|---|---|
| `jobs->list(session, request_json, out_result_json, out_error)` | `{"if_changed_from"}` (optional) | `{"revision","changed":true,"shell":[…],"scheduled":[…],"agent":[…],"teamwork":{…}}`, or `{"revision","changed":false}` when `revision` equals `if_changed_from` |
| `jobs->describe(session, request_json, out_result_json, out_error)` | `{"kind","id","max_output_bytes":16384}` | `{"job":{…},"stdout":{"total_bytes","tail"},"stderr":{…}}` for `shell`, `{"job":{…}}` for `scheduled`, `{"job":{…},"output":{"total_bytes","tail"}}` for `agent` |
| `jobs->cancel(session, request_json, out_result_json, out_error)` | `{"kind","id"}` | `{"job":{…}}` after it stopped |
| `jobs->take_due(session, request_json, out_result_json, out_error)` | `{"limit":16}` | `{"prompts":[…]}` |

The `teamwork` object contains a nullable `pending_run_id` and a `runs` array.
Each entry records a `run_id` started by this Session and a boolean `running`
read from the worker. Exited workers remain listed until Session destruction,
including workers that exited before publishing a final event. This projection
reads only memory and participates in the existing list revision. A pending
proposal has no worker entry until start succeeds. To refresh while an interview
is in progress, call `jobs->list` with `{}` for an unconditional snapshot.
Wait for the query to return before destroying the Session.

A `shell` job is `{"kind":"shell","id","monitor","status","exit_code","started_ms","ended_ms","command"}`
with `status` `running`, `exited`, `killed` or `failed`. A Windows shell job that exits with a negative code is `exited` with that code in `exit_code`; a POSIX shell job ended by a signal remains `killed` with its negative signal number in `exit_code`. A `scheduled` job is
`{"kind":"scheduled","id","next_fire_unix","recurring","dynamic_wakeup"}`,
`recurring` being its cron expression or null for a one-shot job.
`dynamic_wakeup` is always a boolean in this library, copied from the scheduler:
true only for the current `ScheduleWakeup` job, false for ordinary one-shot and
recurring jobs. The same projection appears in list, describe and cancel results;
it exposes no prompt. Cancel that ID through the existing `jobs->cancel` slot.
Replacement, cancellation and due collection update the list digest normally.
An older library can omit the field: preserve that as unknown, never false or
proof that no wakeup exists. The Zig `protocol.ScheduledJob` codec uses `?bool`
with null for unknown; raw Rust, Python and Node JSON consumers must likewise
preserve absence (`Option<bool>`, `None`, or `undefined`). An `agent` job is
`{"kind":"agent","id","status","description","agent_type","foreground","turns","tool_calls","tokens","started_ms","current_tool","current_tool_input"}`
with `status` `running`, `done`, `failed` or `killed`, and its `output` is
what the sub-agent wrote so far. `current_tool` and `current_tool_input` are
the registry's bounded, UTF-8-safe snapshots (32 and 96 bytes). This library
always supplies strings, including empty strings before a known first action.
The input is a preview and can be truncated JSON. A finished job retains its
last action; renderers must use status before showing a running action. List,
describe and cancel share this projection, and action changes affect revision.
Older libraries omit these fields; preserve absence as unknown rather than an
empty action or proof that initialization is underway. Zig's
`protocol.decodeAgentJob` uses optional strings; raw Rust, Python and Node
consumers likewise preserve absence. Session-scoped snapshots retain their
existing locking and ownership, with no new prompt or event correlation.
Cancelling an agent requests its existing nonblocking abort; the worker publishes
`killed` at its next checkpoint. The returned snapshot can still be `running`;
poll status or use the existing `stop_all` operation when joining is required.
`revision` is a digest of the
listed jobs below 2^53: a Host polls `list` with the last `revision` and
redraws only when `changed`. Shell jobs are listed and stopped while a Run is
in progress; cron jobs belong to the Session's Run, so while one runs
`scheduled` is null and `describe` or `cancel` of a scheduled job is BUSY.
`describe` returns the last `max_output_bytes` (at most 1 MiB) of each output
stream, null once its spool is gone. Stopping a shell job uses the same
process-group stop as `KillShell`; a job that already ended is `job_finished`
and an unknown one `job_not_found`.

A Runtime that names any of the cron tools `CronCreate`, `CronDelete`,
`CronList` and `ScheduleWakeup` in `builtin_tools` admits all four; a
Session that selects one keeps its cron jobs as long as it lives, outside its
checkpoint. The library never fires a prompt on its own:
the Host calls `take_due` while the Session is idle (BUSY otherwise), which
returns the prompts due now, oldest job first, at most `limit` (1 to 256), and
reschedules a recurring job or removes a one-shot one; the Host then runs each
prompt as a Run, as `metacodes` does between turns. A prompt beyond `limit`
stays due for the next call.

Scheduled cancellation prepares its complete response before removing the job.
Due collection prepares all selected prompts and the complete response before
removing one-shots or rescheduling recurring jobs under the Session lock.
BUSY, invalid input and allocation/response preparation failures leave those jobs
unchanged. This preparation is internal serialization, not a Host callback.

### Sub-agents and tasks

A Runtime that names them in `builtin_tools` offers a Session's model the
CLI's sub-agent and task tools: `Task` (a sub-agent, in the foreground or with
`run_in_background`) and its alias `Agent`, `TaskBatch` (one prompt template
fanned out over a list of items, up to eight sub-agents at once), `TaskOutput`
and `TaskStop` for background sub-agents, and the task ledger `TaskCreate`,
`TaskGet`, `TaskList` and `TaskUpdate`. A Runtime that does not name them is
unchanged, its requests carry the same bytes. A sub-agent runs on
the Session's route: its model, endpoint and credential, including a
credential replaced with `update_credential`, and its sandbox and workspace.
A Session's task ledger lives as
long as the Session and is not part of its checkpoint.

A Session that offers `Task`, `Agent` or `TaskBatch` loads the custom agents
the CLI loads, in the CLI's order: the built-in agents, the Runtime's plugin
agents, `<home>/.claude/agents`, `<state directory>/agents`, then
`.claude/agents` and `.metacodes/agents` from the repository root down to the
workspace root. Its system prompt lists them under `# Available subagents`, and
a `subagent_type` names one of them. An agent file that cannot be read is
skipped and logged.

A background sub-agent is a `jobs` entry of kind `agent`. Neither it nor a
`TaskBatch` sub-agent reaches the Host's `on_ui_request`: that callback belongs
to the Run's own path, and these sub-agents run on threads of their own (a
background one outlives the Run that started it), so a tool call they would
have to ask about is denied. A foreground `Task` or `Agent` sub-agent that
runs in parallel with other calls of the same model turn runs on a thread of
its own as well, so a call it would have to ask about is likewise denied
without asking the Host. These sub-agents decide under the Session's mode,
rules and Core safety exactly as the Run does, and only an ask becomes a
deny: under `auto` or `full_access` a `TaskBatch` or foreground sub-agent's
Host Tool call runs, under `default` a `TaskBatch` sub-agent's is denied. A
background sub-agent calls a Host Tool only when the Session has
`CALLBACK_FLAG_BACKGROUND_HOST_TOOLS`, and then the call outlives the Run that
started the job. Its callback gets that Run's `run_id` (the Run may have
returned already) and the job's `id` in `RunContextV1.job_id`, which is the `id`
`jobs->list` reports for it. The sub-agent decides under the Session's mode as
it was when the job was spawned, and an ask is denied without asking the Host,
as for a `TaskBatch` sub-agent; the mode is not followed while the job runs.
Without the flag the Host tools are left out of a background sub-agent's tool
list, so the model never sees them and its provider requests carry different
bytes. A Host tool that returns `HOST_FATAL` ends its job `failed` and poisons
the Session. `destroy` and `stop_all` first abort every background job, so no
new Host call starts and the sub-agent gets an aborted result, then wait for
each job's thread. A Host callback already running cannot be interrupted, so
`destroy` returns only after it has returned. Called from a background Host
callback of the same Session, `destroy` and `stop_all` return `BUSY`. A
teammate cannot call a Host Tool: AgentCore runs no in-process teammate, since a
Session is pinned to the host scheduler (`packages/session/src/core/agent_session.zig`).
Teams members are the Host's own Sessions, and their Runs can call Host tools
as any Run does. A Teamwork seat gets only the built-in tools of its role
(`toolsFor` in `packages/teamwork/src/drivers/write_scope.zig`, `seatToolDefs`
in `packages/teamwork/src/drivers/metacodes.zig`).
While one runs, `set_model`, changing
the route, `update_permission_rules` and `reload_hooks` are BUSY, since the
sub-agent runs on that model and route and decides with those rules and
hooks; stop it with `jobs->cancel` or wait for it. A finished sub-agent stays
in `jobs->list` across `set_model` and a route change, and the next one runs on
the new model and route. Destroying the Session stops every sub-agent it
started.

A `destroy` or `stop_all` that AgentCore admits, while the Session has a background
job that is starting or running, sends a closing notice before it waits for the
background jobs' threads. Admission and the count of active jobs are one step in
the job registry: the registry refuses any new job, aborts the running ones, and
reports how many jobs were active, under one lock, so a job that is being
published at that moment is either counted or refused. A Session with no active
background job sends no notice. AgentCore then calls the Session's `on_event` on the
thread that made the call, with a null `RunContextV1` and the JSON
`{"background_host_calls_closing":{"reason":"destroy"}}` (or
`{"background_host_calls_closing":{"reason":"stop_background"}}` for `stop_all`).
A refused call notifies nothing, so no pending call is answered by a refused
request. The notice is the last point at which a Host can answer its
pending background Host calls: the wait for the job threads cannot finish while a
callback is still blocked, so a Host whose callback thread waits for that wait to
end (a JavaScript thread blocked inside `destroy`, for example) must answer those
calls in `on_event` on this notice. The Node addon does that on the calling
thread and refuses later calls with `session closing`. A Host with no such calls
ignores the notice, but must not call `destroy` or `stop_all` while holding a
lock that its callbacks take: the notice reaches `on_event` on that thread, and
the call waits for the job threads whose background Host tools run there, so a
callback that takes the lock waits for the call that waits for it. The Python
package answers as the Node addon does: it runs a background sub-agent's Host
tool handler on a thread of its own, answers the pending calls `session
closing` (or `background jobs stopped`) on the notice and refuses later ones
with the same text until `destroy` or `stop_all` returns, keeps the notice
from its listeners, and calls `destroy` and `stop_all` without holding a lock
that its other methods take. The C, Rust and Zig SDKs leave callbacks and
locking to the Host and change nothing. The notice
does not depend on any callback flag and does not go through `poll_events`.
If the Host's `on_event` returns anything other than `EVENT_CONTINUE` for the
notice, the cleanup still runs to its end. `stop_all` then returns
`STATUS_CALLBACK_FAILED` and the Session is poisoned, as for any failed callback.
`destroy` is the one exception: it was admitted and its cleanup has run, so it
returns `STATUS_OK` and the handle is gone; the failed callback is not reported by
`destroy`.

### Knowledge graph

The `kg` table reads the project's TinyKG through the same client the CLI
uses. Every request names an absolute `cwd`; the project is its git root (or
`cwd` outside a repository) and the graph domain is the project's, or
`METACODES_KG_DOMAIN`. The table starts no TinyKG service: it reaches one
already configured under `<state root>/kg` or through the `METACODES_KG_*`
variables.

| Slot | Request | Result |
|---|---|---|
| `kg->status(runtime, request_json, out_result_json, out_error)` | `{"cwd"}` | `{"domain","project_root","transport","ready","plan_root_id","degraded": null \| {"kind","message","hint"}}` |
| `kg->plan_view(runtime, request_json, out_result_json, out_error)` | `{"cwd","root_id"}` | `{"root_id","markdown"}` |
| `kg->sync(runtime, request_json, out_result_json, out_error)` | `{"cwd"}` | `{"memory_dir","synced","failed","skipped"}` |

`status` probes once and reports a graph that cannot be reached as
`ready:false` with the reason and the fix (`kind` as in `metacodes doctor`).
`plan_view` renders the plan rooted at `root_id`, or at the project's saved
plan root when it is omitted (`no_plan` without one), as `/kg plan` does.
`sync` re-imports the project's auto-memory files into the graph, as `/kg sync`
does. Both are refused `kg_unavailable` with the same `kind`, `message` and
`hint` when the graph is not ready. The table has no recall slot: what a Run
recalls is the Session's concern, not the Host's.

A Runtime that names any of `KgRemember`, `KgRecall`, `KgContext` and
`FormalAuditTask` in `builtin_tools` gives each Session that selects one the
project's graph, opened as `kg` opens it: the workspace root's git root is the
project and the Runtime's state root holds the graph. The Session probes the
graph in the background from its creation and waits for that probe before its
first Run or Skill invocation, and a forked Skill's child uses the same graph.
It starts the install's TinyKG service only when the Host named an executable
in `RuntimeSettingsV1.kg_service_executable`: a Session that finds the
service down, or not yet provisioned, then provisions and starts it as
`<executable> --state-dir <root> kgd`, through the same autostart the CLI
uses with its own executable. Without one, a graph that is not reachable
leaves the tools reporting it unavailable.
With a ready graph every Run's first request carries what the CLI's carries:
the graph's startup summary and the auto-memory index as user context, and the
memories the BM25 recall gate finds for the prompt; the learning turn
(`set_run_policy`) can store lessons, named by the Run's journal id when the
Session has a durable run journal. A Runtime that names none of them is
unchanged, its requests carry the same bytes.

### Run policy, shell commands and hooks

These slots give an embedding Host the run controls the CLI gives its own
Session. Each takes a JSON request (at most `MAX_JSON_REQUEST_BYTES_V1`) and,
except `request_background`, writes a JSON result; a refusal writes
`{"error":"<kind>",…}` as the other JSON tables do.

| Slot | Request | Result |
|---|---|---|
| `session_control->set_run_policy(session, request_json, out_result_json, out_error)` | `{"cost_budget_usd","check_gate":{"command","mode","max_continuations","timeout_ms"},"isolated_verifier":{"mode","model"},"learning_turn":{"mode","task_hint"},"test_integrity":{"mode"},"stall_gate":{"mode","repeat_rounds","repeat_calls","stale_rounds"},"delivery_cadence":{"observe","first","second"},"progress_updates_observe","background_job_notifications","project_instructions","session_start_date","defer_mcp_tools","harnessmm","rsi","rsi_policy","model_tiers":{"low","mid","high"},"configured_mcp","request_overrides":{"temperature","top_p","max_tokens","prompt_cache_key","parallel_tool_calls","response_format"},"host_command"}` | the policy in effect, every field present |
| `session_control->reload_hooks(session, request_json, out_result_json, out_error)` | `{}` | `{"pre_tool_use","post_tool_use","stop","pre_compact","post_compact","problems":[{"kind","source","location","message"}]}` |
| `session->run_shell(session, request_json, out_result_json, out_error)` | `{"command","operation_id"?}` | `{"result","message_position","interrupted"?}` |
| `session->request_background(session, run_id, out_error)` | none | none |

### Per-Run constraints (Revision 32)

`session->run_input_constrained(session, run_id, input, options, constraints,
out_result, out_error)` adds an optional descriptor to the same execution path
as `run_input`. `RunOptionsV1` remains 40 bytes and `SessionCallbacksV1` remains
88 bytes. `SessionApiV1` is 88 bytes: its original 72-byte prefix is required,
the optional `run_input_constrained` pointer is at offset 72 and the optional
`abort_shell` pointer (see "Shell abort") at offset 80. Consumers check each
slot against its own end offset (80 and 88) before reading it, and treat a
null slot as unavailable. A null descriptor has the old
entry's behavior. Source names such as prompt, Skill and macro stay in the Host.

Existing callers keep the original entry, table size and input layouts through
discovery argument 1. The explicit extension discovery profile exposes this
88-byte table. Current SDKs negotiate that profile and accept the original
72-byte Revision 32 table on fallback, reporting the extension unavailable.
Revision checks remain strict.

`RunConstraintsV1` is 72 bytes: `struct_size`, zero `reserved0`,
`policy_json` at 8, `ctx` at 24, `on_request` at 32, `retain` at 40,
`release` at 48, and two zero reserved words at 56. The JSON bytes are copied
and validated before Run admission. Empty bytes mean `{}`. Invalid layout,
JSON, callbacks, tools or policy return `INVALID_ARGUMENT` before consuming a
Run id; size/count limits return `RESOURCE_LIMIT`. Ordinary BUSY/STALE_RUN,
input reconciliation, transcript, restore and permission contracts still apply.

The JSON object has only these optional fields:

| Field | Omitted or null | Explicit value |
|---|---|---|
| `policy` | inherit the Session policy | merge the supplied fields into a copied policy for this Run |
| `journal` | use the Session journal mode | enable/disable the journal for this Run |
| `project_rules` | inherit the Session flag | enforce/ignore project rules for this Run |
| `progress_updates` | inherit the Runtime flag | enable/disable progress obligations for this Run |
| `allowed_tools` | no additional ceiling | exact, case-sensitive tool names; `[]` denies every tool |

`policy` accepts only `cost_budget_usd`, `check_gate`, `isolated_verifier`,
`learning_turn`, `test_integrity`, `stall_gate`, `delivery_cadence` and
`progress_updates_observe`, using `set_run_policy`'s field shapes. An omitted
field inherits; null clears a nullable gate or cost budget, and false disables
`progress_updates_observe`. Dependencies are validated after merging. Account,
routing, project context, MCP configuration and research selections are not
accepted here. The canonical Session policy never changes, so the next Run
inherits the original settings. A journal cannot be enabled in an ephemeral
Session, and effective project rules require a journal. The existing refusal
of enforced project rules for an isolated/fork Skill Run still applies.

The tool list is an execution ceiling, intersected with plugin, Skill/MCP and
permission policy. It grants no permission. Agent, TaskBatch and in-process
teammate children inherit the ceiling and request gate. ABI Sessions do not
select the CLI's out-of-process teammate backend. Process obligations remain
root-Run policy; model-tool children retain their existing defaults.

`on_request(ctx, run_context, request_bound)` runs once before each semantic
provider request at the existing Gate's boundary (including compaction, context
recovery and same-turn re-issues that restart the request, such as
rejected-image, mid-stream (including overload) and stream-turn retries). A Run
request's connection retries (including connect-phase HTTP 503/529 retries),
its replay after a token refresh, and its resend after dropping
`cache_control` do not ask the gate again.
`RequestBoundV1` is 24 bytes: size, zero reserved word, then the two u64 token
bounds (`max_input_tokens`, `max_output_tokens`). These are the serializer's
reservation and model output ceiling, rather than actual usage. Inputs are
read-only borrows valid only during the callback. Identity is the originating
Session/Run, also for background children. Return `REQUEST_GATE_ALLOW` (1),
`REQUEST_GATE_DENY` (0, original budget stop before network), or
`REQUEST_GATE_FAILED` (2); every other return is also callback failure. Failure
poisons the Session under the existing callback-failed contract. A background
failure after its parent returns poisons later operations rather than silently
allowing another request.

The built-in `WebSearch` tool is the exception: it sends a provider request of
its own, to the search backend `set_route` named when there is one, and the
gate is asked before every physical attempt of it, each connection retry
included, with that request's bounds: the serializer's reservation of the search
request and the output ceiling of the model it is sent to. Within a single
attempt of that request, a replay after a token refresh and a resend after
dropping `cache_control` still do not ask the gate again. A denied attempt is
not sent and does not stop the Run with `budget`: the tool call returns an
error result that says the request gate refused the search, and the model's
next request goes through the gate as usual. By contrast, each semantic request
of the Run itself (and each compaction summary request) asks the gate once,
and not again before its connection retries, token-refresh replay or
`cache_control` fallback resend (#1568). A `WebSearch` request's bounds cover
what the request sends and the answer it may write; they do not include the
search results the server adds to the conversation it runs, nor what the
provider charges per search.

The callback may run on any core worker, serialized per retained descriptor,
without holding the Session lifecycle mutex. Blocking re-entry into that
Session is unsupported; the existing abort and credential callback exceptions
remain. `retain(ctx)` must return `STATUS_OK` and acquire one context reference;
a failed retain acquires nothing and has no paired release. After a successful
retain, `release(ctx)` runs exactly once, possibly on a worker, after the parent
and all leased background work release their references. No host callback
means all context/retain/release fields must be null. Core-owned copies and
ResourceLease forks keep policies alive through cancellation, stop/join and
Session destruction; descriptors and JSON may be freed after the entry returns,
but a raw C context must survive until release. Constraints are not checkpointed.
Retain/release perform reference ownership work without re-entering the Session
or Runtime. The Zig lease takes ownership of its `ctx` through the supplied
destroy function; that context and allocator remain valid until final release.

Zig `RequestGateLease` and Rust `RunConstraints` own the context lease; keep the
Zig lease/Rust descriptor owner until the entry returns, then release/drop it.
Zig context destruction is explicit and its allocator must support worker
threads. Rust closures are `Send + Sync + 'static`; an error or panic returns
callback failure. Python `request_gate` and Node `requestGate` must return a
synchronous bool; exceptions and other values fail closed. Python runs them
with the GIL; Node marshals them to the JS event loop. For Node background
callbacks use `await session.stopBackgroundWorkAsync()` or
`await session.closeAsync()` to keep that event loop available during join.
Synchronous lifecycle calls with outstanding callback leases return BUSY.
Other Session calls during an asynchronous lifecycle operation also return
BUSY; the handle remains protected until the worker has joined.

`set_run_policy` replaces the whole policy (`{}` clears it) and holds for every
later Run until the next call. Each gate is off when its field is absent or
null and on in the given `mode` (`enforce` or `observe`) otherwise; omitted
members take the CLI's defaults. A check gate needs a non-blank `command`, and
the isolated verifier and the learning turn need the check gate; a missing
gate, a non-positive or non-finite cost budget, or delivery-cadence
thresholds that do not rise is `invalid_run_policy` with the field in
`problem`. The cost budget is the Run's charge at the rates of
`RuntimeSettingsV1.model_prices`; a Run that reaches it ends with `budget` at
the next turn. The cost budget holds for every Run, a Skill invocation that
runs in its own context included; the gates hold for text Runs, as the CLI
arms them only for a prompt. `background_job_notifications` (off by default)
makes a Run, as the CLI's does, wait at its end for every background shell
command this Session started whose end has not yet been reported, those
started before the switch was turned on included, and tell the model when
each ends, so a Run may last until they finish; off, the Run ends as soon as
the model does and the jobs keep running. The call is a mutation: BUSY while a Run,
compact, checkpoint or other mutation is in progress.

`project_instructions` (off by default) puts the workspace's project
instructions in the first user-context message, as the CLI does: every
`CLAUDE.md`, `.claude/CLAUDE.md` and `CLAUDE.local.md` from the workspace root
up to the filesystem root, the workspace home's `.claude/CLAUDE.md` and the
Session state directory's `AGENTS.md`, with their `@` imports, joined with the
knowledge graph's summary and memory index when the Session has a graph.
`CLAUDE_CODE_DISABLE_CLAUDE_MDS=1` leaves them out, as in the CLI. The Session builds that message once and keeps it for
every later Run, so the provider's prompt cache stays valid; changing
`project_instructions` builds it again for the next Run. Off, the request
carries no project instructions.

`session_start_date` (off by default) dates the Session as the CLI does: the
first user-context message states the date the Session was created on, in the
process's time zone, and is not built again for a later date; the first Run on
a later local date carries one notice of the new date, and the runtime adds no
`currentDate` block to the Run's context ("Time context"). A Run that names
`TIME_CONTEXT_UTC_OFFSET` while it is on is `INVALID_ARGUMENT`. Off, each Run
carries its own `currentDate` block.

`host_command` (absent by default) is the command name the user runs the
Host by, such as `metacodes`. Given, the Session's main system prompt ends its
environment section with the CLI's lines that name that command for help
about itself and for adding, logging in to and listing MCP servers; a
sub-agent's prompt does not change. It is a bare name of at most 64 bytes, of
letters, digits and `._+-`, not starting with `-` or `.`; any other value is
`invalid_run_policy` with `problem` `host_command`. Absent, null or empty, the
prompt carries neither line.

`defer_mcp_tools` (off by default) defers the Session's MCP tools as the CLI
does: at the first Run with it on, when the schemas of the selected MCP tools
come to at most 27,500 estimated tokens they all stay in the request for the
Session's life, otherwise none do, and a tool selected later is deferred. A deferred tool is left out of the
request's tools and listed by name under `# Deferred tools` in the system
prompt; the model fetches its schema with `ToolSearch` and calls it through
`CallTool`. After a compaction, every deferred tool that `ToolSearch` returned
or `CallTool` called before it is in the request's tools from the next request
on, within the same budget, as in the CLI; the tools stay fixed until the
following compaction. It needs the Session to offer both, else it is
`invalid_run_policy` with `problem` `defer_mcp_tools`.

`configured_mcp` (off by default) offers the servers
`mcp->connect_configured` connected ("MCP, Skill and agent management");
before that call it is `invalid_run_policy` with `problem`
`configured_mcp`.
Enabling it for a Session with a different workspace root is
`invalid_run_policy`, another checkout of the same repository included: the
configured servers run in the workspace they were connected for, so a
teammate in its own worktree would change the lead's checkout through them.
It is mutually exclusive with a nonempty catalog MCP
selection, whichever is set first; neither path can extend the other's authority.

`request_overrides` carries the CLI's request parameter flags
(`--temperature`, `--top-p`, `--max-tokens`, `--prompt-cache-key`,
`--parallel-tool-calls`, `--response-format`), each null by default, which
sends what it sent before. `temperature` is 0 to 2, `top_p` 0 to 1,
`max_tokens` positive (0 is refused; null or leaving it out means unset) and
sent as given, however large, so a limit the model does not allow comes back as
the provider's own `model_error`; `prompt_cache_key` non-empty, `response_format`
`json_object` or `json_schema`; anything else is `invalid_run_policy` with
`problem` `request_overrides`. They reach the Session's provider through the
same client fields the CLI sets, so each provider dialect sends the ones it
takes, as the CLI does (on OpenAI-compatible and Gemini routes `max_tokens`
is sent only where [Model token limits](#model-token-limits) says).
An override the route leaves out is named in a `request_overrides_unsent`
event: `{"fields":[...],"protocol":"<protocol>","message":"Not sent on <route>: <fields>."}`,
where `fields` lists, in this order, which of `temperature`, `top_p`,
`prompt_cache_key`, `parallel_tool_calls` and `response_format` the next
request goes without, and `protocol` is the route's (`anthropic_messages`,
`openai_chat`, `openai_responses`, `gemini_generate_content`,
`bedrock_converse`). Anthropic Messages leaves out all five; Bedrock Converse
leaves out `prompt_cache_key`, `parallel_tool_calls` and `response_format`, and
`temperature` and `top_p` too for a Claude model whose thinking cannot share a
request with them; Gemini leaves out `prompt_cache_key` and
`parallel_tool_calls`; OpenAI Chat Completions leaves out what the model's
dialect does not take (`prompt_cache_key` outside Kimi, `parallel_tool_calls`
outside Mistral, `temperature` and `top_p` for a model with fixed sampling);
OpenAI Responses sends them all. The event reaches `on_event` with the Run's
context after the Run is admitted and before its first provider request, for
a text, multimodal, continued and Skill Run alike, and only when the set
differs from the one the Session last reported: a Session reports a set once,
an empty set sends nothing and is remembered, so a policy cleared and set
again, or a route moved away and back, reports it again. It is not behind a
callback flag. A Host that does not know the tag ignores it. A change
rebuilds the Session's provider while idle; a later `set_model` or `set_route`
and the Session's sub-agents keep them. Propagating changed `request_overrides`
(including `max_tokens`) to the Session's sub-agent registry is atomic with
committing the policy: once `jobs->stop_all` has closed that registry, a
`set_run_policy` that changes `request_overrides` returns
`STATUS_INVALID_STATE` and leaves the Session's policy unchanged, and an
out-of-memory failure during registry propagation returns
`STATUS_OUT_OF_MEMORY` with both the Session's policy and the sub-agent
registry unchanged.

`harnessmm`, `rsi` and `rsi_policy` are the CLI's `--harnessmm`, `--rsi` and
`--rsi-policy`: `rsi_policy` is the absolute path of a frozen procedural-skill
policy, read when the policy is set; `rsi` needs it, and a missing, relative,
unreadable or invalid policy is `invalid_run_policy` with `problem`
`rsi_policy`.

`model_tiers` (null by default) names what a sub-agent's tier stands for:
each of `low`, `mid` and `high` is `{"model","effort"}`, both optional, and
`Task`, `Agent` and `TaskBatch` resolve a `model` of `low`, `mid` or `high`
(or `haiku`, `sonnet`, `opus`) through it, as the CLI resolves them through
its provider's tiers. A tier the policy does not name, and every tier without
`model_tiers`, keeps the sub-agent on the parent's model. A blank `model` is
`invalid_run_policy` with `problem` `model_tiers`.

`request_background` names the active Run by `run_id`, a Skill invocation
Run included. The Run ends with `backgrounded` at its next turn start, before
any further provider request; a request never carries over to a later Run;
what it did so far stays in the Conversation. Like `abort` it may be called
from another thread or from inside the Run's own callbacks. A different run id
is `STALE_RUN`, the Run that just finished `TOO_LATE`, and zero
`INVALID_ARGUMENT`. Input submitted to a Run through `submit_input` ends a
background-job wait early; no Host action is needed for that.

`run_shell` is the CLI's `!command`: while the Session is idle it runs the
command through the Session's `Bash` tool, in the workspace root and under the
Session's sandbox, and appends `[shell] $ <command>` and the tool result to the
Conversation as a user message at `message_position`. `result` is the tool's
result JSON as a string. The explicit request is the user's authorization, so
no permission request is raised. A Session without a shell tool is
`shell_unavailable`, a blank command `empty_command`. When the record would
exceed the Session's durable budget it is taken back and the call fails with
`CHECKPOINT_BUDGET_REQUIRED`. A request without `operation_id` is unaddressed:
it cannot be stopped by `abort_shell`, and its result has no `interrupted`
key. `operation_id` addresses the command for `abort_shell`; zero is
`invalid_operation_id`, and an id not greater than every id the Session handle
has admitted is `stale_operation_id`, both `INVALID_ARGUMENT`.

### Shell abort (Revision 32)

`session->abort_shell(session, operation_id, out_error)` is the extension
profile's slot at offset 80. It stops the `run_shell` call that is running
with that `operation_id`, the way `abort_compact` stops a compact. Ids are
per Session handle; the Host picks them, nonzero and increasing, and a refused
`run_shell` admission consumes none.

| Case | Status |
|---|---|
| `operation_id` zero | `INVALID_ARGUMENT` |
| the command with this id is running | `OK`; repeating it is `OK` too |
| a command with this id was admitted and has returned, is recording its result, or was auto-backgrounded | `TOO_LATE` |
| no command with this id has been admitted yet | `INVALID_STATE` |
| the Session is poisoned or being destroyed | `INVALID_STATE` |

`abort_shell` may run on any thread while `run_shell` blocks on another. It
never takes the Session's mutation gate. An abort that arrives before the
command is admitted is refused and not remembered, so it never stops a later
command; a Host that wants to stop the command retries while its own stop flag
is set and its `run_shell` call has not returned.

`OK` only means the signal reached the running command. The `run_shell`
result alone decides how the command ended:

- `"interrupted":true`, with `result` `{"interrupted":true}`, when the Bash
  tool saw the signal before the process exited and before the
  auto-background point. The command's process tree is stopped through the
  shared stop routine, and its partial output is dropped. The Conversation
  records `[shell] $ <command>` and `{"interrupted":true}` at
  `message_position`, because the command may already have changed the
  workspace; the record passes the same durable-budget check and transcript
  persistence as a completed one.
- the command's own result when it exited first.
- `{"auto_backgrounded":true,"job_id",…}` when it reached the 15 s
  auto-background point first. The job keeps running; `jobs->cancel` stops it,
  and `abort_shell` answers `TOO_LATE`.

A Host shows the `run_shell` result, never the abort status, and does not
cancel an auto-backgrounded job on its own. `abort_shell` does not change
`run_shell`'s other rules: it is `BUSY` unless the Session is idle, and
`destroy` stays `BUSY` while it runs.

A Session runs no Claude Code hooks until the Host calls `reload_hooks`, so a
Host that does not use them sees no change. Each call reads the `hooks` of
`<workspace root>/.claude/settings.json` and `<workspace home>/.claude/settings.json`
again and replaces the Session's set; the counts are the entries now in
effect. It is `BUSY` while a background sub-agent runs. `problems` reports what was skipped, such as hooks declared in
`.claude/settings.local.json`, which are never run. The hooks run as they do in
the CLI: `PreToolUse` before a tool call, `PostToolUse` after it, `Stop` at the
end of a Run's final turn and `PreCompact`/`PostCompact` around a compaction
inside a Run; a Host's own `session_control->compact` runs none.
A `PreToolUse` hook that gives no complete verdict (it times out, ends by a
POSIX signal or a Windows error status such as `0xC0000005` (an NTSTATUS value
of error severity; ordinary negative exit codes such as `-1` do not count),
the call's hooks run out of their shared time, its shell or program cannot
start, PowerShell cannot parse it, its `shell` or `args` value is invalid,
its output passes 1 MiB, or the Run is stopped while it runs) blocks the call,
unlike Claude Code,
and the Session sends a `notification` event that names the hook and the
cause ([API.md](API.md#pretooluse-hooks-that-give-no-complete-verdict)).
`additionalContext` returned by `PostToolUse`, `PreCompact`, or `PostCompact`
hooks (single or accumulated across multiple hooks on the same event) is
repaired with U+FFFD if it contains invalid UTF-8 bytes and then capped at
16 KiB (16384 UTF-8 bytes) on a valid UTF-8 codepoint boundary with a
truncation trailer stating the omitted and total repaired UTF-8 byte counts;
`updatedInput` is not truncated.

`describe` reports `run_control`: `project_rules` is `ignored` or `enforced`
(whether a project's active rule bundle gates the Session's Runs),
`abandoned_run` is `fail_closed` or `record_abandoned`, and
`abandoned_notice` is null or the description of the last Run that was
closed as abandoned. `SessionCreateConfigV1.run_control_flags` chooses them
at creation: 0 is `ignored` and `fail_closed`; `RUN_CONTROL_RECORD_ABANDONED`
(1) makes a Run whose process died, found when the next Run opens the durable
journal, be closed as abandoned and the next Run proceed, as the CLI does,
and keeps its description for `abandoned_notice`; `RUN_CONTROL_ENFORCE_PROJECT_RULES`
(2) gates each Run by the project's rule bundle. Any bit needs a durable Run
journal, and an unknown bit is `INVALID_ARGUMENT`.
`SessionRestoreConfigV1.run_control_flags` (offset 32) chooses them for a
restored Session, through `session_control->restore` and through
`session_control->initialize` with `restore_config`, under the same rules;
its `reserved1` (offset 36) and `reserved` words must be zero. Checkpoints
carry no run controls: they are current Host configuration on restore, and
0 keeps the defaults. On a recording restore the durable journal is the saved
session's, and the first Run settles an earlier Run left in it under the
restored policy.

### Route, reasoning effort and additional directories

| Slot | Request | Result |
|---|---|---|
| `session_control->set_reasoning_effort(session, request_json, out_result_json, out_error)` | `{"reasoning_effort"}`: `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max` or null | `{"reasoning_effort"}` |
| `session_control->set_route(session, request_json, out_result_json, out_error)` | `{"provider_kind_code","protocol_kind_code","base_url","api_key","model","auth_scheme","dialect","web_search":{"base_url","model","api_key","auth_scheme"}}` | `{"provider_kind_code","protocol_kind_code","base_url","model","auth_scheme","dialect","web_search":{"base_url","model","auth_scheme","credential"}}` |
| `session_control->set_additional_directories(session, request_json, out_result_json, out_error)` | `{"directories":[…]}` | `{"directories":[…]}` |

Each is a mutation: BUSY while a Run, compact, checkpoint or other mutation is
in progress, and a refusal changes nothing. `set_reasoning_effort` sets the
effort later provider requests carry, null returns the provider to its
default; a provider that takes none is `effort_unsupported`. On a Metask
route, when the session's synced Metask catalog gives a model no reasoning
options (no `capabilities.reasoning` or supported legacy `effort` options,
`supported` or `translated` not `true`, or no selectable levels and
`disable.supported` not `true`), requests omit all reasoning fields whatever
effort is set.

`set_route` moves the Session to another provider connection, the TUI's
provider switch: the provider, protocol, endpoint, credential and model change
together, with the codes and rules of `SessionHostConfigV1` (an empty or
missing `base_url` lets the protocol choose its official endpoint, or Metask's
`https://www.metask-ai.com/v1/messages` for Anthropic Messages). The
conversation, task ledger, permission grants, background work and the
reasoning effort stay; an effort the new provider cannot take is
`effort_unsupported`, so a Host clears it with `set_reasoning_effort` first.
The previous credential is erased; the result never contains a credential.
An unknown provider or protocol is `unknown_provider` or `unknown_protocol`.
A `base_url` that ends in another protocol's endpoint path (see
[Provider protocol selection](#provider-protocol-selection)) is
`invalid_base_url` with `"problem":"protocol_mismatch"` and the refused
`base_url`; the diagnostic names both protocols, and the Session keeps its
route.
`auth_scheme` is how the credential is presented: `bearer`, `header:<name>`,
`header:<name>:<prefix>` or `signed:<adapter>` (`invalid_auth_scheme`
otherwise); absent keeps the historical `authorization: Bearer` bytes.
`dialect` is the vendor declaration of the route and its model,
`{"route","model","request_profile"}`; absent declares none, except on a
Metask route, which binds the `metask` dialect as at creation (below). A route
without either sends the bytes it sent before.

`web_search` gives the built-in `WebSearch` tool a search backend of its own;
null or absent is none. `base_url` is the full Anthropic Messages endpoint
(`…/v1/messages`) the search request goes to, https or a loopback http
address (`invalid_web_search` with `"field":"base_url"` otherwise). With a
backend every provider offers `WebSearch`, OpenAI Chat Completions and
Responses, Gemini and Bedrock included, and the search request goes to the
backend, on an Anthropic route too. Without one an Anthropic Session searches
on its own route and a Session on any other provider leaves `WebSearch` out of
its requests, as before. The backend is spoken to as Anthropic Messages with
the built-in dialect for its model; the route's `dialect` does not apply to it.

A backend on the route's origin may leave out `model` and `api_key`: the
search then carries the Session's model, following `set_model`, and the
route's credential with the route's `auth_scheme`, renewed and replaced with
it by `update_credential`. Origins are compared on scheme, host and port: the
scheme and host ignoring case, a written default port (443 for https, 80 for
http) the same as none, and a route without `base_url` at the endpoint it
then uses. A backend on another origin must name both
(`web_search_credential_required`, `web_search_model_required`), so the
route's credential never goes to another origin. A key of its own follows the
route credential's rules (`invalid_web_search` with `"field":"api_key"`;
`RESOURCE_LIMIT` past `MAX_CREDENTIAL_BYTES_V1`) and is presented with the
backend's `auth_scheme`, which takes the values above; without one the key is
presented as the Messages client presents a key by default,
`authorization: Bearer`. `model` is not empty (`invalid_web_search` with
`"field":"model"`) and, like the route's `model`, at most
`MAX_METADATA_STRING_BYTES_V1` bytes (`RESOURCE_LIMIT`). An unknown field in the object is `INVALID_ARGUMENT`, as
anywhere in the request, so a library older than `web_search` refuses it
instead of ignoring it. The backend belongs to the route: a `set_route`
without it removes it, and a key of its own is erased with the route. The
result echoes it as `{"base_url","model","auth_scheme","credential"}`, where
`credential` is `own` or `route` and the key never appears, and `describe`
reports the same object as `web_search`, null without one. It is not saved in
checkpoints; after a restore the Host calls `set_route` again. Sub-agents
(`Task`, `Agent`, `TaskBatch`, in the foreground and in the background) search
at the same backend: with one, a sub-agent on any route offers `WebSearch` and
sends its search there with the backend's key, or with the route's credential
when the backend has none. A backend without `model` searches with the
sub-agent's model: its `model` override when it has one, otherwise the
Session's. A sub-agent takes the backend in force when it starts; `set_route`
is refused while one runs, and a sub-agent started after a `set_route`
without `web_search` has no backend. A teammate is a Session of its own: the
Host gives a teammate Session its backend with that Session's `set_route`. A
Zig `SessionHost` member opened through `InheritLead` takes its lead's backend
with its lead's route, and has none when the lead's route has none.

`SessionHostConfigV1` carries none of `auth_scheme`, `dialect` and
`web_search`. A Host that creates or restores a Session on a route that needs
a custom `auth_scheme`, another `dialect` or a search backend calls
`set_route` with the full route before the Session's first Run; the Session is
idle then, and the first request already carries the header, the dialect and
the tool list. A Session whose `base_url` matches the Metask gateway (the stored
Metask sign-in's gateway, the Metask key gateway — including an Anthropic
session with no `base_url`, which defaults to it — or a route with a stored
Metask catalog) binds the `metask` dialect and loads its Metask catalog at
creation without calling `set_route`. A `set_route` to such a route without
`dialect` binds it by the same rule, so adding a search backend keeps the
dialect and the catalog; a `dialect` the Host names is used as given. A Host
that wants no dialect on such a route passes `"dialect":{}`, which clears the
`metask` dialect and its catalog. The catalog is refreshed before runs and on `set_route` when its generation
changes, and cleared when leaving the `metask` dialect.

A route whose `base_url` is the model gateway of the stored Metask sign-in
(`<state root>/oauth/metask.json`), given at `create` or by `set_route`, keeps
that sign-in's access token valid through a Run, as the CLI does
([API.md](API.md)). Before each model request of the Session, its subagents
and its tools, a token within two minutes of its expiry is renewed through
the stored sign-in, and a pre-stream `401` whose error code is
`token_expired`, `invalid_api_key` or `invalid_token` refreshes it once and
replays the request. The renewed pair is saved to the store. Only the
sign-in's own token is replaced: a credential the Host passed that is not
the stored access token is sent as it is, and a route on any other endpoint
renews nothing.

The same sign-in route on the Messages wire follows the gateway when a model
moves off Messages (#1571). A Host may bind the route from the list kept on
this machine (`list_offers` without `refresh`), so the list can be older than
the gateway. When a model request of a Run is refused with the error code
`unsupported_endpoint`, AgentCore asks the gateway for its current model list
once (`GET <gateway>/v1/models`, kept as a `refresh` would keep it). If that
list offers the model on Chat Completions and not on Messages, the request is
sent once more to the model's `<gateway>/v1/chat/completions`, the Run carries
on there, a `notification` event says the session now sends the model to Chat
Completions, and after the Run the Session's route is that Chat Completions
route, with the Session's search backend (`web_search`) kept. A Session that
offered WebSearch through Messages and has no search backend has no WebSearch
there; the `notification` then says so and that a search backend brings it
back. The Session moves to it even when the retry on Chat Completions fails;
the Run then ends with that retry's refusal. The move is made inside AgentCore,
not through `set_route`: nothing reports it to the Host except the
`notification`, the durable-size and transcript records that `set_route`
updates are not touched, and a Host that keeps its own copy of the route still
holds the Messages one. A Host that calls `set_route` with that copy moves the
Session back to Messages, and the next refusal moves it again. A list the
gateway does not give, or a list that still offers the model on Messages, ends
the Run with the refusal it got, as before; a Run retries at most once. A
credential that is not the stored access token, a subagent's model, and every
other route are never moved.

`set_additional_directories` replaces the directories beside the workspace
root that the Session may edit without asking (the CLI's `--add-dir` and
`/add-dir`), at any idle point, before the first Run included. Each must be an
absolute directory (`invalid_directory`); a Session that decides with another
Session's permissions is `permissions_inherited`.

The CLI reads a few more things through internal modules that have no slot
here: the process shutdown flag (a Host stops its own Sessions with `abort`),
the `suspend.json` file of a suspended CLI Run (AgentCore suspends and resumes
through `AdmittedRun` results), the goal continuation prompt (the
`RUN_INPUT_GOAL_CONTINUATION` input kind already renders it), and a spawned
process's progress tick. Model-attempt boundaries are the
`output_segment_begin`/`output_segment_end` events and retries `retry_notice`.

### Workspace and code-navigation tools

A Runtime that names them in `builtin_tools` offers a Session's model the
CLI's workspace tools: `ApplyPatch` (adds, updates and deletes files with one
patch), `NotebookEdit` (replaces, inserts or deletes a Jupyter cell) and
`Monitor` (starts a command in the background; it is a `shell` entry of the
`jobs` table, and with `PREVIEW_MONITOR_EVENTS` its output lines reach the
model as they arrive). Their relative paths resolve against the workspace
root and they write under the Session's sandbox, as `Write` and `Edit` do;
`ApplyPatch` reads and removes files under it as well.
`ApplyPatch` asks for each file it writes as a `Write` would: the Session's
rules and the Host's `on_ui_request` see `Write` with the file's path, even
when the Session does not offer `Write` itself.

`CodeMap` and `FindSymbol` give the model the CLI's code navigation. A
Session that selects either starts its own language-server service in the
workspace root, as the CLI starts one for its process, and stops it when the
Session is destroyed. For a file type with no language server installed the
tools say that no server is registered for it. Language servers run outside
the sandbox, so in a Session with a sandboxed shell both tools return the
error code `capability_unsupported`.
A Runtime that names none of these five tools is unchanged, its requests
carry the same bytes.

`EnterWorktree` and `ExitWorktree` are also available by name. They change the
Session's working root, permission cwd and subsequent environment prompts,
without changing the process cwd or another Session. Relative file operations
and Bash use the current working root, including calls later in the same batch.
The stack persists across Runs; `keep` and `remove` both restore the previous
root, and `remove` reports whether Git removed the worktree. In a Session with
a sandboxed shell, Git creates and removes the worktree inside the sandbox and
runs none of the repository's hooks or filters. The CLI keeps its
process-cwd behavior.

The registry coverage test in `abi_cli_parity_test.zig` enumerates every
registered CLI builtin and selects it through a real ABI Session. There are
no builtin exclusions. Team tools are admitted by `enable_teams`, cron tools
by naming them, and preview tools additionally require their preview bits.
Compile-time disabled registry entries are not offered by the CLI either.

### Defaults compared with the CLI

An ABI Session starts with the conservative choice wherever the CLI does more
on its own. Each such difference has one switch, so a Host that wants the
CLI's behavior asks for it:

| Behavior | ABI default | CLI | How a Host gets the CLI's behavior |
|---|---|---|---|
| Project instructions (`CLAUDE.md` chain) in the first message | off | on | `set_run_policy` `project_instructions` |
| Span recording and OTLP export | off | on | `RuntimeSettingsV1.telemetry_code` = `TELEMETRY_ON` |
| Starting the TinyKG service a graph needs | never | with its own executable | `RuntimeSettingsV1.kg_service_executable` |
| Claude Code hooks | none | loaded at start | `session_control->reload_hooks` |
| Diagnostic observations | off | handled by CLI diagnostics | `SessionCallbacksV1.flags` `CALLBACK_FLAG_DIAGNOSTIC_EVENTS` |
| Extended kernel observations | off | available to the CLI backend | `SessionCallbacksV1.flags` `CALLBACK_FLAG_EXTENDED_EVENTS`; call `poll_events` while idle |
| Telling the model when background commands end | off | on | `set_run_policy` `background_job_notifications` |
| Ending the background wait for pending Host commands | no Host probe | peeks at the input queue | optional synchronous `SessionCallbacksV1.on_pending_input`; the accepted text queue is still checked first |
| Progress-update reminder during silent tool rounds | off | on | `RuntimeConfigV1.progress_updates` |
| Sub-agent tier names (`low`/`mid`/`high`) | the parent's model | the provider's configured tiers | `set_run_policy` `model_tiers` |
| Preview features | none | per `--preview` | `RuntimeConfigV1.preview` |
| Team tools | not admitted | with `--agent-teams` | `RuntimeConfigV1.enable_teams` |
| Cron tools | not admitted | offered | naming them in `builtin_tools` |
| The date | each Run's `currentDate` block | the session's start date in the first message, a notice on a later day | `set_run_policy` `session_start_date` |
| MCP tools whose schemas exceed 27,500 estimated tokens | all in the request | deferred behind `ToolSearch` and `CallTool` | `set_run_policy` `defer_mcp_tools`, offering both tools |
| MCP servers in the configuration files | not connected | connected at start | `mcp->connect_configured`, then `set_run_policy` `configured_mcp` |
| Following configuration, login and `tools/list_changed` changes | not followed | before every request, between the requests of one Run too | `mcp->connect_configured` with `"mode":"auto"` before each Run; it takes effect from the next Run, since a Run keeps the connections and tools it started with |
| HarnessMM and procedural-skill RSI | off | per `--harnessmm`, `--rsi`, `--rsi-policy` | `set_run_policy` `harnessmm`, `rsi`, `rsi_policy` |
| The lines naming the user's command in the system prompt | none | the command it was run by | `set_run_policy` `host_command` |
| A call matching an explicit `ask` rule after "always allow" for its Tool | asks: the rule decides first, as for `allow_session` | allowed by the remembered answer | none by design: a standing ask rule is not overridden by one answer; a Host drops or narrows the rule instead |

Some CLI behaviors need no switch, because the kernel decides them or an ABI
mechanism already covers them: a Session whose `base_url` is under the Metask
model gateway (the one the stored Metask sign-in or `METASK_GATEWAY_URL`
names) appends each request to the Metask ledger. The ABI and `metacodes -p`
share this address-based rule, regardless of the provider profile's name;
a Session that offers `Task`, `Agent` or `TaskBatch` lists the custom agents
of the workspace, the home and the state directory as the CLI does; file changes are
the `file_changes` observation; the CLI's `/loop` steering is the Host's next
Run; `WebSearch` searches with the server-side `web_search` tool on both
paths, on an Anthropic Session's own route or at the search backend: the CLI
derives one for an OpenAI route from its provider catalog, and a Host names
one with `set_route` `web_search`; and after `set_model` or
`set_route` moves to a model with a smaller input window, the next Run
compacts with the previous model before its first request when the context is
past the new model's automatic threshold, as the CLI does. After `set_route`
that compaction goes to the previous route with the previous credential, which
the Session keeps until that compaction settles. The step is dropped after a
Run whose compaction with the previous model compacted, saved too little to
apply or was not needed. A Run that ends before it, or whose compaction is
aborted, refused by the request gate or the durable owner, or ends in an API
error, keeps the step, the previous route and its credential for the next Run,
as the CLI keeps its queued compaction. A summary request the provider fails
still ends in a degraded summary, which counts as compacted.

The CLI's Run takes ten prompt options. This is what each is on an ABI
Session:

| Run option | On an ABI Session |
|---|---|
| `inject_user_context` | the Session's first user-context message: `project_instructions`, `session_start_date` and the knowledge graph |
| `synthetic_user_input` | the knowledge graph's recall for the prompt; the CLI's `/loop` steering is a Host Run |
| `model_tiers` | `set_run_policy` `model_tiers` |
| `metask_ledger_protocol` | the same rule as `metacodes -p`: enabled when `base_url` is under the Metask gateway, with the protocol name selected by provider kind |
| `model_switch_compact` | set by `set_model` or `set_route` to a smaller window, used by the next Run |
| `hide_deferred_tools` | `set_run_policy` `defer_mcp_tools` |
| `harnessmm`, `rsi`, `rsi_policy` | `set_run_policy` `harnessmm`, `rsi`, `rsi_policy` |
| `verbose` | removed from the Run's options: nothing read it |

These user-visible differences are retained for this migration:

| Behavior | ABI behavior | Reason and Host action |
|---|---|---|
| Approval in a background, `TaskBatch` or parallel foreground sub-agent | a call requiring approval is denied without asking the Host; already allowed calls still run, and under `auto` a Host or MCP Tool call is allowed (a background sub-agent calls a Host Tool only with `CALLBACK_FLAG_BACKGROUND_HOST_TOOLS`) | `on_ui_request` belongs to the synchronous Run stack; there is no asynchronous approval protocol. The Host can stop background jobs with `jobs->cancel`. |
| Background sub-agent Host tools with `CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` clear | the Host tools are absent from a background sub-agent's tool list, so its provider requests differ from Revision 35's; its Host tool calls fail as unknown tools if they are made anyway | the flag is part of the Session's callbacks. Set it (Python and Node do by default) to keep the Revision 35 behavior's Host Tool access. |
| Stateful configuration MCP servers | Sessions in one Runtime share connections | connection ownership belongs to the Runtime. A Host needing isolation uses one Runtime per isolated state boundary. |

### Teamwork

`teamwork->snapshot(runtime, request_json, out_result_json, out_error)` takes
`{"run_id"}` and writes the Teamwork run's durable state as
`metacodes teamwork status` prints it: `run_id`, `state`, `detail`, `repo`,
`dispatched`, `audits`, `last_audit`, `merge_conflicts`, `request_source`,
`budget` (`cap_usd`, `spent_usd`, `remaining_usd`, `charges`, `torn_tail`,
`pending`, `manager_hold`) and `seats`. It reads `<state root>/teamwork/<run_id>`
and repairs nothing. A run id that is not one is `invalid_run_id`, an unknown
run `run_not_found`, unreadable state `run_unreadable`.

A Session starts a Teamwork run in the three steps the CLI's `/teamwork` takes
in one: the interviewer drafts the task, the user approves, edits or rejects it,
and an approved run continues in the background. Each step is a Session-scoped
JSON slot that needs the Runtime's `PREVIEW_TEAMWORK` bit (`preview_disabled`
otherwise) and runs only while the Session is idle (`BUSY` otherwise).

| Slot | Request | Result |
|---|---|---|
| `teamwork->prepare(session, request_json, out_result_json, out_error)` | `{"request"}` | `{"run_id","request","skip_interview","terms"}` |
| `teamwork->interview(session, request_json, out_result_json, out_error)` | `{"run_id"}` | `{"run_id","outcome","proposal"}` |
| `teamwork->abort_interview(session, request_json, out_result_json, out_error)` | `{"run_id"}` | `{}` |
| `teamwork->start(session, request_json, out_result_json, out_error)` | `{"run_id","decision","text"}` | `{"run_id","outcome"}` |

`prepare` reads the request's `[skip-interview]` and `[seats=...]` segments,
merges the seats into the Teamwork configuration under the state root and the
workspace's repository, and returns the run id and the spending `terms` the
user approves; it spends nothing. The Session keeps this one pending proposal: a
second `prepare` discards the first. `interview` runs the interviewer seat on a
snapshot of the repository and returns `outcome` `drafted` with the
`proposal`, or `interview_failed`, `budget_exhausted` or `aborted` with
`proposal` null, which also discards the proposal; for a `[skip-interview]`
request it returns the request as the proposal and spends nothing. `start`
with `decision` `reject` records the decision and starts nothing (`outcome`
`rejected`); with `approve` it starts the run on the proposal, or on `text`
when the user edited it, and returns `outcome` `started`. A `run_id` that is
not the pending proposal's is `run_id_mismatch`, no pending proposal
`no_proposal`, `start` before `interview` `not_interviewed`. Teamwork seats
run outside the project rule gate, so on a Session whose `project_rules` is
enforced, `prepare`, `interview` and `start` return `INVALID_STATE` while the
project has active rules (the message names
`ProjectRulesUnsupportedForTeamwork` and the rules directory) or while the
rules lookup cannot check a location (the message names that path).

With the `teamwork` preview and `CALLBACK_FLAG_EXTENDED_EVENTS`, a Session
publishes two additional single-key JSON observations through `on_event`.
Both have a null RunContext. The payload of `teamwork_snapshot` is the
`data` of a v1 `teamwork.snapshot` line. The payload of `teamwork_event`
is the `data` of a v1 `teamwork.event` line, containing a change and the
complete snapshot after it. A board can redraw from either snapshot.
The four source-free examples in `sdk/fixtures/agentcore-teamwork-events-v1.jsonl`
preserve the payload bytes from `tests/fixtures/wire/v1/teamwork.jsonl`.

Interviewer seat changes arrive synchronously on the calling thread, including
the final transition when settling a proposal. For every approved start,
including a skipped interview, the Session copies one initial snapshot into
its queue before starting the worker. Subsequent worker changes enter the same
FIFO. An idle `poll_events` delivers these copies on its calling thread.
The queue holds at most 1 MiB of serialized observations per Session. If the
queue fills or copying fails, the next admitted poll returns `RESOURCE_LIMIT`
or `OUT_OF_MEMORY` and poisons the Session. The start queues the initial
snapshot before recording the approved request, persisting the resumable run,
or creating its worktree. A failure to queue that snapshot fails the start.
Web and daemon omit both tags from their v1
journals. The separate persisted `teamwork->snapshot` query retains its
existing field allowlist.

The seats run on the Session's model, route and credential, its permission
rules, hooks and sandbox, and are offered their role's tools among the
Session's built-ins. Their permission decisions go through the Session's own
decider: a Run the host starts while the team works does not lend them its
per-Run one. The Session owns the started run: `snapshot` reads its
progress, and destroying the Session stops it, as leaving the CLI does
(`metacodes --preview teamwork resume <run id> --approve` continues it). While a
proposal is pending or a run is going, `update_permission_rules` and
`reload_hooks` are BUSY. Any thread may call `teamwork->abort_interview`
with `{"run_id":"…"}` during the blocking interview. The call bypasses the Session mutation gate. A matching active
interview accepts repeated cancellation (`OK`, result `{}`). The interview
returns the `aborted` outcome when interrupted. A malformed ID returns
`INVALID_ARGUMENT`. A completed interview returns `TOO_LATE`. An unknown or
not-yet-interviewed ID, a poisoned Session or a Session being destroyed returns
`INVALID_STATE`. Early cancellation has no effect on a future interview.
Other teamwork workers keep their own cancellation signal. The host must keep
the Session alive until the interview and concurrent calls return. It can then
start an ordinary Run or prepare a new proposal on the same Session.

### Callback and concurrency matrix

| Path | Concurrency/ordering | Failure semantics |
|---|---|---|
| `on_event` | Serialized within one Session; different Sessions may call shared Host state concurrently; an idle observation has a null RunContext | Any value other than `METASK_AGENTCORE_EVENT_CONTINUE` poisons the Session and fails the driving Run, mutation or poll |
| Host tool `execute` | Different Sessions and parallel tool calls in one Session may invoke it concurrently. A background sub-agent's call comes from that job's own thread, outside any Run: `run_id` is the Run that started the job, which may already have returned, and a non-empty `job_id` marks the call | `METASK_AGENTCORE_HOST_FAILED`/`METASK_AGENTCORE_HOST_REJECTED` becomes a normal tool result; `METASK_AGENTCORE_HOST_FATAL` fails that background job and poisons the Session (the next call is refused) without a model-visible tool result, and in the Run's own path aborts and poisons as before |
| `on_ui_request` | Synchronous in the Run path | `METASK_AGENTCORE_UI_UNAVAILABLE` and `METASK_AGENTCORE_UI_UNRENDERABLE` are ordinary reusable outcomes; fatal/unknown status or invalid, mismatched, or oversized response aborts and poisons |
| release callbacks | Exactly once for every accepted Host-owned buffer; no thread affinity | Must not re-enter Run or destroy |
| `session_abort` | May run concurrently with the matching synchronous Run, including from a callback | Cooperative; callback or provider code that blocks can delay completion |
| `session_submit_input` | May run concurrently with the matching synchronous Run, with abort, and with other `submit_input` calls, including from a callback | Never blocks on the Run; a refusal changes nothing and never ends, aborts, or poisons the Run |
| `session_update_credential` | May run concurrently with any call on the same handle except `destroy`: a Run (also from inside its callbacks), compact, checkpoint export, mutations, `abort`, `submit_input`, and other updates, which are linearized | Never blocks and never returns `STATUS_BUSY`; a refusal keeps the previous credential and never ends, aborts, or poisons a Run |
| `jobs->list` during Teamwork | May overlap prepare, interview and start | Reads the current in-memory worker state and pending proposal |
| `teamwork->abort_interview` | May overlap the target interview, including from its callbacks | Only the matching interview receives cancellation |
| `jobs->list_tasks` | May overlap any call on the same handle except `destroy`, including a Run and its callbacks; copies the local task ledger under the task-store lock | A refusal changes no Session state; the returned JSON owns its bytes |
| `session_abort_compact` | May run concurrently only with the matching synchronous compact | Cancellation propagates to in-flight provider I/O |
| `session_abort_shell` | May run concurrently with the matching synchronous `run_shell`, from any thread | Stops the command's process tree; `run_shell`'s result decides the outcome |
| `set_prompt_profile` | An idle-Session mutation like `set_model`; never concurrent with a Run, compact, checkpoint, or another mutation | Busy Session returns `STATUS_BUSY`; refusal leaves the profile unchanged |
| `update_permission_mode` | Idle, or during a Run (including from its callbacks); never concurrent with compact, checkpoint, or another mutation | Validation or busy refusal leaves mode, policy generation and grants unchanged; during a Run the mode applies from the next permission decision and the generation is published there or when the Run ends; an enabled observation failure occurs after publication and poisons the Session |
| `poll_events` | Idle-only; callbacks are serialized with other observations | An admitted observation failure poisons the Session; busy refusal changes nothing |
| `append_input` | Idle-only; never overlaps a Run, compact, checkpoint or mutation | Validation, image-capability, allocation or budget refusal leaves history unchanged; accepted records follow ordinary transcript warning/repair semantics |
| `goal->get` | Like `describe`: never concurrent with a Run, compact, checkpoint, or mutation | Busy Session returns `STATUS_BUSY`; a Run reports goal changes as `goal_updated` events instead |
| `goal->set`, `update`, `clear` | Idle-Session mutations like `set_prompt_profile` | Busy Session returns `STATUS_BUSY`; every refusal leaves the goal unchanged |
| `transcript->read_messages`, `transcript->list_sessions` | Any thread, also while a Session of the same Runtime runs; `read_messages` waits for the save of the session it reads, up to 12 seconds without returning | Read-only; a refusal changes nothing |
| `transcript->session_occupancy` | Any thread, any time | Takes no lock another caller waits for and changes no file |
| `handoff` `poll` and `decline` | Any thread, also while the Session runs; they never make another call `BUSY` | A refusal changes nothing |
| `handoff` `prepare_yield`, `abort_yield` and `confirm_synced` | One at a time, not from a callback | See "Handing a session over" |
| `runtime->describe_directories` | Any thread, any time, with or without a Runtime | Changes no file and fixes no directory |
| `lock_process_spawn`, `unlock_process_spawn` | Any thread, any time, independent of Runtimes and Sessions; each lock is paired with one unlock on the same thread | Cannot fail; holding the lock across a library call or from a callback can deadlock the library's own spawns |

User input that arrives while a Run is active goes to that Run through
`session_submit_input` (see "Active-Run input"); a Host that wants it to start
a new Run instead still queues it and submits it once the Run returns, or
aborts and resubmits. The untyped in-process steering seam —
`UiBackend.poll` returning `UiEvent.queue_message` — remains a source-level
`metacodes-core` facility; the facade's backend poll always returns null.

Callbacks may request abort, submit input, update the credential, and read the
task ledger through `jobs->list_tasks`. A
callback attempt to re-enter Run or destroy on the same handle returns
`METASK_AGENTCORE_STATUS_BUSY`; callers must not spin or wait for that
operation from inside the callback. Matching abort, matching `submit_input`,
`update_credential`, `teamwork->abort_interview`, `jobs->list` during Teamwork,
and `jobs->list_tasks` are the concurrency exceptions to ordinary
Session operations. The Host must wait for every `session_abort`,
`session_submit_input`, `session_abort_compact`, and `session_abort_shell` call to return before
issuing any subsequent call on the same handle, including a new Run, compact,
mutation, or destroy; a `session_update_credential` call may overlap any of
them and must only return before destroy. Every `jobs->list_tasks` call must
also return before destroy. A successful destroy invalidates the handle; calling any API with that
pointer afterward is invalid Host behavior. C++ exceptions,
`longjmp`, and other non-local control transfers must never cross an AgentCore
callback or release-callback boundary.

ABI v1 UI response JSON is one of:

```json
{"answers":[{"values":["choice per question"]}]}
{"permission":"allow_once"}
```

Permission also accepts `allow_session`, `deny_once`, and
`deny_session`. An AskUserQuestion request carries at most
`METASK_AGENTCORE_MAX_ASK_QUESTIONS_V1` (9) questions. An answer value equal to
`METASK_AGENTCORE_ASK_CHAT_SENTINEL` (its first byte is NUL, so a C Host uses
`METASK_AGENTCORE_ASK_CHAT_SENTINEL_BYTES`, and JSON spells it
`"\u0000__cc_chat_about_this__"`) tells the model the user chose to talk the
question over instead of picking an option. A permission request carries
`hard_to_undo`: true for a `Bash` command that deletes, publishes, escalates,
formats a disk or reaches the network, through any wrapper or substitution. A
Host should not offer an "always allow" answer for it and should default to
deny. A `Bash` or `Monitor` command that writes a stored password to a file or exports
a keychain (`security find-generic-password -w > file`, `security export`, a
credential read piped to `tee`) also sets `hard_to_undo`, and carries
`"reason":"credential_to_file"`; the field is absent for every other request. A
Host should show that reason: this prompt asks in every permission mode. A
command that only reads a password does not prompt in full access, and the tool
result reports that its output was hidden, not the output. The kernel has no plan mode and no plan-approval request, so
ABI v1 has neither. KG counts and Workbench plan-progress state are likewise not part
of this protocol. There is no unversioned `custom` escape hatch. Host tool
input schemas use the AgentCore object-schema subset: `type`, `properties`,
and `required`.

A permission request's `tool` object carries an optional `server`: for an MCP tool
(`namespace` `"mcp"`) it is the MCP server's name, and the Tool's model name is
`mcp__<server>__<name>`. The field is absent for other namespaces. It is not part
of `binding`, of the request id or of a Session grant, so a grant earned before
Revision 36 still matches. A Host shows `mcp__<server>__<name>` from these two
fields and sanitizes both before it prints them.

Session permission modes are `default`, `accept_edits`, `auto`, `dont_ask`,
and `full_access`, represented by the corresponding public constants. A
Session starts with the mode in its Host configuration and changes it only
through `update_permission_mode` (see "Permission mode updates"). Which modes
a Host offers is the Host's policy: a Session's only settings are the
Host-imported allow/ask/deny rules, which cannot disable a mode.

ABI v1 supports these built-in tools: `Read`, `Write`, `Edit`, `Glob`, `Grep`,
`Bash`, `BashOutput`, `KillShell`, `WebSearch`, `WebFetch`, and
`AskUserQuestion`. The kernel-owned `ReadArtifact` recovery tool is also
present in every Runtime generation and is automatically selected for every
AgentCore Session; it is not a fallback that admits any other unselected
built-in. `allowed_tools` selects which of the Runtime catalog's built-in
and Host-registered tools a Session offers; `ReadArtifact` is offered
automatically, and separate selections such as `mcp_selection` and the Skill
catalog can offer further tools. No permission mode, `full_access` included,
adds a tool: a Session whose `allowed_tools` does not name `Read` has no
`Read`. A model call to a tool the Session does not offer never runs: its tool
result is an `unknown_tool` error, "tool 'Read' is not offered in this
session", without a permission request. `ApplyPatch` still checks its targets
against `Write` rules internally; that does not offer `Write` for direct calls.
`WebSearch` uses the Session's search backend (`set_route` `web_search`), or
else an Anthropic route's own endpoint; a Session with neither does not offer
it. It is an ordinary function tool rather than a
provider-specific server-tool descriptor. The Host may select `WebSearch` in
`builtin_tools`, but does not provide or register an executor callback for it.
Its internal search request is the only request that carries a server tool, so
it is the only one that can end in Anthropic's `pause_turn` (the server-side
search loop reached its iteration limit). `WebSearch` does not resume it: it
puts a note that the results may be incomplete in front of whatever arrived,
and when nothing arrived it fails as `WebSearchIncomplete` instead of reporting
an empty search. The Run's own requests carry no server tools.
`WebFetch` is also Session-available, but it currently uses the tool's direct
HTTP/subprocess implementation rather than the Session provider; its network
and redirect policy remains the owning tool's contract. Existing WebFetch
permission-rule and streaming-prefetch behavior also remains in force; Hosts
that need domain restriction must provide the corresponding `WebFetch(domain:…)`
rule. Runtime creation
rejects tools whose dependencies are not available through its Session or an
explicit Host capability. `ListMcpResourcesTool` and `ReadMcpResourceTool` are
available when named in `builtin_tools` and the Session's `allowed_tools`.
They use the same resource implementation as the CLI. For a Host-connector
catalog, they reach only servers represented by the Run's selected MCP tools,
after its Skill restrictions and execution policy, never other Runtime servers.
Each call retains the selected connections until its result is complete;
results use the tool call's allocator and artifact budget. With no connected
servers, listing reports `NoMcpSessions`; a read naming an unselected server
returns `server_not_found`. Remote read errors retain the connection's protocol
profile: a Host-connector catalog reports typed diagnostics such as
`remote_error`; configured connections preserve existing CLI error handling.

`Glob` and `Grep` execute through an external ripgrep executable (`rg`).
Selecting either tool makes its resolution part of Runtime creation: the
resolver probes `RG_BIN`, the directory containing the loaded AgentCore
shared library and its bundle's `bin/` (`<library dir>/rg`, then
`<library dir>/../bin/rg`), `PATH`, the directory containing the Host
executable, and the documented system fallback locations. The bundle's
`bin/rg[.exe]`, the Python wheel and the Node prebuild all ship ripgrep in one
of those places, so a Host that loads the library from them uses that pinned
ripgrep rather than one on `PATH`; `RG_BIN` selects a different executable.
A Host that links the static library has no library directory, so its search
starts at `PATH`. When no
executable resolves, `runtime_create` fails with
`METASK_AGENTCORE_STATUS_INVALID_ARGUMENT` and a `ToolDependencyUnavailable`
diagnostic naming the missing dependency and the accepted provisioning
options, instead of advertising tools whose first invocation would fail.

Model input never reaches ripgrep as an option (#460). `Grep` passes its
`pattern` only as the value of `--regexp=` and its search path only after
`--`. It joins every other value the model supplies to its flag in a single
argument: `--glob=`, `--type=`, and `--before-context=`, `--after-context=`
and `--context=` for `-B`/`-A`/`-C`. `Glob` passes its pattern as `--glob=`
and its path after `--`. A pattern that begins with `-`, such as
`--pre=<program>`, is searched as literal text and runs no program. That is
why both tools can stay read-only: `accept_edits` runs them without a prompt,
and `ShellPolicy.disabled` keeps them available.

The CLI and the Zig `AgentRuntime`'s default profiles add `Glob` and `Grep`
only on Windows when the Bash tool runs PowerShell or cmd and ripgrep
resolves; an ABI Runtime always names its tools, so it gets them only by
naming them. The minimal profile uses `Read`. Hosts that need workspace
search can select `Bash` and enable shell access, or name `CodeMap` and
`FindSymbol` (see "Workspace and code-navigation tools").

### Resource limits

V1 applies these limits to inputs or identities that amplify library
allocations or unbounded work:

| Limit | Value |
|---|---:|
| total Runtime tools; selected Session tools | 1024 |
| explicit process-plugin sources per Runtime | 64 |
| one Host tool schema | 1 MiB |
| Host tool schema nesting | 32 levels |
| top-level schema properties/required entries | 1024 |
| one synchronous UI response | 1 MiB |
| one raw Host callback success result or failure/rejection detail | 16 MiB |
| default durable Tool/MCP result cap before artifact promotion (canonical image results stay inline, see below) | 2 MiB |
| one Tool Result artifact / one Session artifact CAS | 128 MiB / 1 GiB |
| one `ReadArtifact` chunk | 32 KiB |
| one encoded model-visible Host tool error payload | 1 MiB |
| one Session ID | 64 bytes |
| one `tool_call_id` | 1024 bytes (non-empty) |
| one Runtime/Session metadata string | 1 MiB |
| total Runtime metadata | 16 MiB |
| total Session metadata | 4 MiB |
| one TextInput prompt; total multimodal part payload | 16 MiB |
| one `update_credential` credential | 16 KiB |
| parts per multimodal input | 64 |
| Host inputs accepted by one Run (`submit_input`) / their text bytes together | 64 / 16 MiB |
| one image part base64 payload | 5,000,000 bytes |
| Skill invocation slots per catalog | 1024 |
| one Skill argument array / JSON | 64 values / 1 MiB |
| one catalog descriptor | 4 MiB |
| one Skill file / total content per Skill | 16 MiB / 32 MiB |
| files / entries per Skill | 1024 / 4096 |
| total catalog content / files | 64 MiB / 16384 |
| catalog traversal entries | 65536 |
| Skill directory depth / relative path | 64 / 4096 UTF-8 bytes |
| retained Skill catalog snapshots per Runtime | 256 MiB resident bytes |
| active materializations per Runtime | 256 MiB |
| MCP Runtime servers / canonical tools | 64 / 1024 |
| MCP schema/arguments JSON container entries / admission work units | 256 / 65536 |
| MCP legacy default TTL / maximum accepted TTL | 30 s / 300 s |
| one Run | 1000 turns |
| one Run's stream retry budget (`RunOptionsV1.stream_retry_budget`) | 8 re-issues |
| one tool_result file_refs array / path / URI / title / kind | 32 / 4096 / 8192 / 256 / 64 bytes |
| one file_changes array / retained unified diff per file | 64 records / 256 KiB |
| prompt profile entries / one section text / all section texts | 64 / 64 KiB / 256 KiB |
| context blocks per Run / one label / one text / all labels and texts | 32 / 64 bytes / 64 KiB / 256 KiB |

MCP schema and invocation JSON cross the depth/node/container/work admission
gate before a dynamic JSON tree is allocated. Invocation JSON must have an
object root; AgentCore does not interpret its values against the retained JSON
Schema.

AgentCore releases every Host callback buffer exactly once. A successful
inline Tool or MCP result larger than its configured durable result cap is
first promoted into the Session CAS and only the bounded recovery envelope is
settled against the durable budget; the raw success is not discarded before
artifact projection. The one exception is a canonical image result (the
`{"type":"image","media_type":…,"data":…}` shape defined in
[doc/API.md](API.md)): it is never promoted, because an envelope would reach
the provider as text instead of a picture. It is settled against the
operation's payload cap at 6,400 payload-budget bytes
(`IMAGE_RESULT_BUDGET_BYTES`) and against the durable budget at its real
bytes. Two situations yield `checkpoint_payload_resource_limit`: a cap
below 6,400 (the per-operation cap check; `required_checkpoint_bytes` is then
the 6,400-byte payload charge that exceeded it), and a settle whose real
durable bytes, plus every live reservation and the terminal reserve, would
exceed `hard_bytes` — with or without sibling reservations
(`required_checkpoint_bytes` is then that full requirement, the same
convention as an admission refusal). The 16 MiB completed-buffer callback boundary remains an
ABI safety cap: legacy synchronous Host results beyond it cannot enter the
library and therefore cannot be recovered. Native/process tools and
`HostStreamToolV1` callbacks that use the byte-zero spool avoid constructing
that raw buffer at all; only their optional failure/rejection detail uses the
completed-buffer cap.

Every AgentCore Session stores artifacts under
`<state root>/agentcore/sessions/<logical_session_id>`, where the state root is
`RuntimeSettingsV1.state_dir` when set, else `METACODES_HOME` when the process
root was resolved from it, else `<workspace.home|root>/.metacodes`. A saved Session (`persist_transcript = 1`)
stores them in its saved-session directory instead.
Checkpoint restore preserves the logical Session ID and therefore resolves the
same CAS. `ReadArtifact` is frozen into the provider-visible tool directory
from request one, so a later spill changes neither system prompt nor tool
schema and does not invalidate the prompt-cache prefix.

Configuration and pre-admission Run limits return
`METASK_AGENTCORE_STATUS_RESOURCE_LIMIT`. An oversized UI response is released exactly once,
returns `METASK_AGENTCORE_STATUS_CALLBACK_FAILED`, and poisons the Session because the Host
UI transport violated its callback contract. An oversized Host callback result
at the 16 MiB ABI boundary is released exactly once and becomes an ordinary
Host tool failure. Events are never silently truncated. Event JSON has no
universal size cap.

Runtime metadata includes built-in names and Host tool names, descriptions, and
schemas. Session metadata includes credentials, model/base URL, workspace
paths, and selected tool names. These budgets bound copied configuration; they
do not classify the same-process Host as untrusted.

Completed-buffer Host tool results are UTF-8 text. Invalid UTF-8 is released exactly once and
becomes an ordinary Host tool failure. Binary output requires an explicit
textual encoding such as base64. `HostStreamToolV1` is the explicit exception:
it can declare binary media and stream arbitrary bytes into CAS without
smuggling them through a JSON string.

FAILED/REJECTED detail enters structured JSON only through AgentCore's
serializer. After decoding that JSON, the detail equals the Host's original
UTF-8 text, including quotes, backslashes, newlines, and control characters.
The 1 MiB error-payload limit is measured after escaping and serialization. If
the complete encoded payload would exceed it, AgentCore releases the Host
buffer and emits a bounded generic ordinary tool error instead; this does not
upgrade the outcome to fatal. Hosts must not place credentials in detail.
An encoded Host error payload is semantic model input: generic tool-result
persistence and per-message bulk-result budgets must not replace it with a
persisted or truncated envelope.

All empty `metask_agentcore_owned_bytes_v1` values use the canonical `{NULL, 0}` form. Host
UI fatal/invalid responses are infrastructure failures: they abort the active
Run, poison the Session, and surface as `METASK_AGENTCORE_STATUS_CALLBACK_FAILED` (or
`METASK_AGENTCORE_STATUS_OUT_OF_MEMORY` when response processing exhausts memory).

### Sensitive data

Provider credentials are copied into Session-owned storage and must never
appear in CoreEvent JSON, checkpoints, `describe`, diagnostics, or error
buffers. `update_credential` replaces that copy: the previous one is erased
before the call returns, and the current one when the Session is destroyed
(see "Credential updates"). A search backend's own key (`set_route`
`web_search.api_key`) is kept the same way and appears in none of those
either; it is erased when a later `set_route` replaces the route and when the
Session is destroyed. Prompts, assistant
text, tool inputs/results, and UI payloads are potentially sensitive by
default; the Host owns storage, logging, retention, and redaction. Diagnostic
buffers are human-readable, unstable text and must not be parsed as a machine
protocol. V1 deliberately does not add a `sensitive` boolean that would imply
reliable automatic classification.

### ABI evolution

All v1 POD descriptors and the API table require their exact documented
`struct_size`; every reserved field must be zero. While Revision 40 remains
unreleased and experimental, an explicitly approved hard cut may replace its
wire shape in place only when the library, headers, SDKs, consumers, tests, and
documentation move atomically; the replaced bundle is void and no compatibility
path is provided. Consumers must therefore pin the exact bundle they were built
against. After a revision is formally released, a later breaking v1 bundle must
increment `abi_revision`. Reserved storage is not permission to infer
compatibility. After v1 is genuinely stabilized, later layout, function-table,
or control-message extensions require `metask_agentcore_get_api(2)` and v2
types. Assigning a meaning or non-zero value to a reserved field is always an
explicit wire-contract decision, never an inferred compatible extension.

How revisions map to AgentCore versions and how a consumer pins a bundle
([RELEASE_AUTOMATION_DESIGN.md](RELEASE_AUTOMATION_DESIGN.md) §2b, which
names the script or test enforcing each rule):

- A patch version never changes `abi_revision`: a consumer upgrades within a
  minor by changing only its lock.
- A minor version may change it, and then `sdk/changelog.d/` carries a
  `*.migration.md` fragment (folded into `### Migration` in `sdk/CHANGELOG.md`
  at release cut).
- While v1 is experimental a consumer matches exactly. Its lock pins one
  bundle by SHA-256 and the revision that bundle implements; a development
  bundle (`X.Y.Z-dev+<commit12>`, published for every `main` commit) may
  replace an unreleased revision's wire shape in place, so only the digest
  identifies it. The Zig, Rust, Python and Node bindings refuse a library of
  another revision; a C or C++ consumer calls
  `metask_agentcore_api_v1_is_compatible` itself.
- A consumer's locked minor `X.Y` receives patch fixes on a `release/X.Y`
  branch (§4 of the release design).

Revision 40's published POD offsets and sizes require a 64-bit pointer ABI.
The header rejects 32-bit consumers at compile time; a future 32-bit contract
would need separately specified layouts and consumer gates.

Revision 40 has no root capability mask. The fifteen typed table pointers and
their exact layouts are the complete ABI surface and are all mandatory.
Concrete Runtime and Session configuration still determines which tools and
callbacks are active; that configuration is not ABI capability negotiation.

ABI v1 deliberately does not add a slash/Command ABI, in-place active-Run
resume, asynchronous UI continuations, ABI-level asynchronous operations other
than a sign-in's handle (see "Sign-in and stored credentials") and an MCP
login's (see "MCP, Skill and agent management"),
strict Workspace security, Workbench `Output`/`FileChange`/plan-progress models, or a
multi-platform universal bundle. Those are separate contracts, not hidden
behavior in the library facade. This does not remove Bash's existing
tool-managed background jobs, which remain reachable synchronously through
`Bash`, `BashOutput`, and `KillShell`.
