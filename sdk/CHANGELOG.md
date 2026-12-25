# AgentCore changelog

AgentCore's own release notes, apart from the main project's `CHANGELOG.md`. It
versions independently (`sdk/VERSION`, SemVer `MAJOR.MINOR.PATCH`), and
`sdk/agentcore-releases.json` maps each release to its binary ABI revision and to
the tag that built it. AgentCore is released on its own: `scripts/release_cut.py
--agentcore` opens its release PR and the release is tagged `agentcore-vX.Y.Z`.

Note a change a Host can see by adding a fragment file under `sdk/changelog.d/`
(`<pr-or-slug>.<category>.md`, where `<category>` is `security`, `added`,
`changed`, `deprecated`, `removed`, `fixed` or `migration` for what a Host must
do about it; see `sdk/changelog.d/README.md`). `scripts/release_cut.py
--agentcore` folds the fragments into the release's section and removes them,
and the release notes print the section. A cut refuses zero fragments or a
non-empty `## Unreleased` block, and one that moves the ABI revision refuses a
release without a `*.migration.md` fragment.

## Unreleased

## 0.24.0 — 2026-12-25

### Added

- A background sub-agent (`Task` or `Agent` with `run_in_background`) can call
  the Session's Host tools, and so can one that a model-invoked Skill or a
  forked Skill starts. The Session's callback flag
  `CALLBACK_FLAG_BACKGROUND_HOST_TOOLS` (4; `CALLBACK_FLAGS_ALL` is now 7)
  turns this on. Such a call's callback runs after the Run that started the
  job may have returned, with that Run's `run_id` and the job's id in the new
  `RunContextV1.job_id`. The job ends `failed` when a Host tool returns
  `HOST_FATAL`, and the Session is poisoned. Destroying the Session or calling
  `stop_all` from such a callback returns `BUSY`.
- Python: `metacodes.current_tool_context()` returns the `ToolContext`
  (`session_id`, `run_id`, `job_id`) of the Python tool handler running on the
  thread. The Python `Session` takes `background_host_tools`, default `True`.
- Node: a tool handler gets a second argument, the context `{ sessionId,
  runId, jobId }`. The Session option `backgroundHostTools` defaults to
  `true`. `session.close()` answers the Host calls still waiting for a handler
  with `session closing` before it destroys the Session, and only once AgentCore
  has admitted the close.
- A `destroy` or `stop_all` that AgentCore admits, while a background job is
  starting or running, calls `on_event` with the null-context JSON
  `{"background_host_calls_closing":{"reason":"destroy"}}` (or
  `"stop_background"`) on the calling thread, after it aborts the background jobs
  and before it waits for their threads. A Session with no active background job,
  and a refused call, send nothing. A non-`EVENT_CONTINUE` result makes `stop_all`
  return `STATUS_CALLBACK_FAILED` and poisons the Session; `destroy` returns OK
  (see the binary ABI document, the sub-agents section).
- A Run whose Session's route leaves out some of the `set_run_policy`
  `request_overrides` delivers one `request_overrides_unsent` event (tag
  constant `EVENT_TAG_REQUEST_OVERRIDES_UNSENT`) after admission and before its
  first provider request: `{"fields":[...],"protocol":"...","message":"Not sent
  on <route>: <fields>."}`. `fields` names which of `temperature`, `top_p`,
  `prompt_cache_key`, `parallel_tool_calls` and `response_format` the requests
  go without: all five on Anthropic Messages; `response_format`,
  `prompt_cache_key` and `parallel_tool_calls` on Bedrock Converse, with
  `temperature` and `top_p` for a Claude model whose thinking cannot share a
  request with them; `prompt_cache_key` and `parallel_tool_calls` on Gemini;
  what the model's dialect does not take on OpenAI Chat Completions; none on
  OpenAI Responses. Text, multimodal, continued and Skill Runs all report it,
  and a Session reports a set again only after it changed. Before, these
  overrides were left out without a word. The Zig SDK decodes it as
  `CoreEvent.request_overrides_unsent`; Node types it on `AgentEvent`.

- Ship the matching native AgentCore SDK under `bundle/` in the
  `@metask-labs/agentcore-<os>-<cpu>` npm packages so Node and C, Zig, and Rust
  hosts share one shared library, and export `resolve({ platform, arch })` from
  `@metask-labs/agentcore` to locate the installed bundle without loading
  native code (#1606).

- `METASK_HOME` names a saved-session root shared between products: when it is
  set to an absolute path, sessions go to `$METASK_HOME/sessions`. It comes
  after `RuntimeSettingsV1.sessions_dir` and `METACODES_SESSIONS_DIR` and
  before `RuntimeSettingsV1.state_dir` and `METACODES_HOME`. A relative value,
  or an unsupported Windows verbatim path, leaves no sessions root, so a call
  that needs one fails with `INVALID_STATE`; the refusal text now lists
  `METASK_HOME` among the ways to name a root.
- The model's `Write`, `Edit`, `NotebookEdit` and `ApplyPatch` calls can no
  longer write a saved session's `meta.json` or `session.lock` under
  `<sessions root>/projects/`, in every permission mode and whatever a Skill
  allows.

- A saved session's `meta.json` (still `format_version` 1) gains optional
  fields: `creator_product` (the product that first wrote the session, kept by
  later writers), `custom_title`, `auto_title`, `created_at_ms` and `archived`.
  Readers that do not know them ignore them, and every writer keeps them, as it
  keeps any other unknown `meta.json` field, across appends, flushes and bundle
  restores.

- Add the `aarch64-windows-msvc` target: releases now include the native SDK
  archive and the `win_arm64` Python wheel, and npm adds
  `@metask-labs/agentcore-win32-arm64`. The bundled BusyBox and Lean kernel are
  x86_64 and need Windows 11's x64 emulation (#1747).

- `auth->status` reports `metask.site` and `metask.gateway_override`: the Metask
  site and gateway override the library uses, as addresses without user info,
  query or fragment. On Windows the library now sees `METASK_SITE_URL`,
  `METASK_GATEWAY_URL` and `METACODES_OPENROUTER_URL` values a Host sets while
  it runs.

- `transcript->session_occupancy` tells for up to 200 sessions who has them,
  whether the holder is busy, what changed, which application wrote last
  (`writer_product`) and whether a missing one was deleted (`deleted`), without
  reading a transcript or writing any file.
- `transcript->request_handoff` and `session_control->handoff` pass a saved
  session from one application to another while its holder is idle.
- `sync_gate_code` in `SessionCreateConfigV1` (offset 84) and
  `SessionInitializeConfigV1` (offset 44) opens a session that cannot change
  the conversation, and has written nothing to it, until the Host confirms with
  `handoff` `confirm_synced` the version it shows.
- `read_messages` and `describe` report a `content_id` that names the version of
  a conversation; `read_messages` accepts `include_image_data: false`.
- `runtime->describe_directories`, callable without a Runtime, names the shared
  sessions root, the one metacodes uses by default, and whether earlier
  sessions still wait to be moved. Its `metacodes_sessions_in_use` tells whether
  metacodes keeps its sessions in the configured directory or in its earlier
  one because the shared directory cannot be written.
- `transcript->import_session` with the source `metacodes` brings along the
  tool results the copied conversation refers to and reports in `tool_results`
  how many were copied, missing or failed, with the images an `image_ref` names
  counted apart in `images` when there are any; a full disk is
  `insufficient_space` and leaves no copy. `copy_id` and
  `transcript->import_progress`, an optional slot at the end of the Transcript
  table, tell another thread how far a copy is. `metask_agentcore_table_covers`
  checks an optional slot against the table's own size.
- `transcript->delete_session` takes an optional `expected_content_id` and
  refuses with `LOGICAL_SESSION_CONFLICT` (`content_changed`), changing nothing,
  when the conversation is no longer that version, or when a copy of it in the
  legacy state root is not the start of that version.
- Python and Node bindings: `delete_session` / `deleteSession`, and errors of
  the Transcript, rename and hand-over calls carry the refusal the library
  answered as `refusal`, so `content_changed` can be told from `session_open`.
  Python also has `import_session` and `import_progress`.
- `transcript->migrate_sessions` says in `outcome` whether it went through the
  whole source (`completed`), could not read part of it (`source_unreadable`),
  or moved nothing because another process was moving sessions
  (`lock_contended`) or the sessions root cannot be written
  (`target_unwritable`). A Host takes a value it does not know as not finished.

- `RuntimeConfigV1.preview` has the bit `METASK_AGENTCORE_PREVIEW_TASK_EVIDENCE`
  (0x20) for the `task_evidence` preview feature, and
  `METASK_AGENTCORE_PREVIEW_ALL` includes it (ships in revision 39).

- `RuntimeConfigV1.preview` has the bit
  `METASK_AGENTCORE_PREVIEW_TASK_VERIFICATION` (0x40) for the
  `task_verification` preview feature, and `METASK_AGENTCORE_PREVIEW_ALL` is now
  0x7F (ships in revision 39).

### Changed

- The Zig SDK's `PermissionMode.parseName` accepts `full_access` and
  `full-access` for `PERMISSION_FULL_ACCESS`, as the kernel, the CLI and the
  Python, Node and Rust SDKs do.
- A metacodes install or `metacodes update` without an SDK now removes the
  AgentCore SDK an earlier install left in `<prefix>/sdk/agentcore`, unless a
  link or a running process uses it. The Node and Python SDKs' "library not
  found" error says how to install it again.
- Sub-agents (`Task`, `Agent`, `TaskBatch`, in the foreground and in the
  background) use the `web_search` backend `set_route` gives a Session: on
  any route they offer `WebSearch` and search at the backend with its key, or
  with the route's credential when it has none. A backend without `model`
  searches with the sub-agent's `model` override when it has one, otherwise
  with the Session's model. A sub-agent takes the backend in force when it
  starts; `set_route` is refused while one runs, so the backend never changes
  under it. Before, a sub-agent on an OpenAI, Gemini or Bedrock route had no
  `WebSearch`, and one on an Anthropic route searched on the route itself.
  Zig embedders: `AgentJobRegistry.makeProviderFor(model_override)`,
  `AgentJobRegistry.web_search_backend` and
  `types.WebSearchRoute.Backend.follows_model` are new.
- Session create, restore, `initialize` and `set_route` refuse a `base_url`
  whose path ends in another protocol's endpoint than the one
  `provider_kind_code` and `protocol_kind_code` select (`/chat/completions`,
  `/responses`, `/messages`, Gemini's `:generateContent` and
  `:streamGenerateContent`, Bedrock's `/converse` and `/converse-stream`;
  query, fragment and trailing slashes ignored, case ignored). Create,
  restore and `initialize` return `INVALID_ARGUMENT` with the diagnostic
  `base_url ends in the <protocol> endpoint path, but provider_kind_code and
  protocol_kind_code select <protocol>` and create no Session; `set_route`
  returns `INVALID_ARGUMENT` with `{"error":"invalid_base_url","base_url":…,
  "problem":"protocol_mismatch"}` and the Session keeps its route. Before, the
  request went out as given, for example a Responses body to
  `…/v1/chat/completions`. The Python SDK raises `AgentCoreError` and the Node
  SDK throws an `Error` with `code` `INVALID_ARGUMENT`, both carrying the
  diagnostic. A `base_url` without an endpoint path is used as before.

- Clarified the request-gate contract in `doc/AGENTCORE_BINARY_ABI.md` (#1568):
  each semantic provider request of a Run (and each compaction summary request)
  asks `on_request` / `requestGate` / `request_gate` once; its connection
  retries (including connect-phase HTTP 503/529 retries), token-refresh replay
  and `cache_control` fallback resend do not ask again, while same-turn
  re-issues that restart the request (compaction, context recovery,
  rejected-image, mid-stream (including overload) and stream-turn retries) do.
  Built-in `WebSearch` is the documented exception: it asks before every
  physical attempt, connection retries included (though a token-refresh replay
  or `cache_control` fallback within a single attempt still does not), and its
  bounds exclude server-injected search results and per-search charges. No
  runtime behavior changed.

- A Runtime that names no saved-session root (no `RuntimeSettingsV1.sessions_dir`,
  `METACODES_SESSIONS_DIR`, `METASK_HOME`, `RuntimeSettingsV1.state_dir` or
  `METACODES_HOME`) now saves sessions under `~/.metask/sessions`
  (`%USERPROFILE%\.metask\sessions` on Windows) instead of under the resolved
  state root (`~/.metacodes` or an install's state root). A Host that passes
  `state_dir`, or runs with `METACODES_HOME` set, keeps its sessions there as
  before. The first `runtime_create` under the new root copies the sessions
  from `<state root>/projects/` into it and leaves the originals in place; the
  `transcript` calls also find a session that has not been copied yet, and
  restoring such a session copies it before the first write. Opening a
  `saved_session_id` while another process is moving sessions waits up to 2
  seconds and then returns `METASK_AGENTCORE_STATUS_BUSY` with a displayable
  message, writing nothing so the call can be repeated. After taking the
  migration lock, `runtime->create` verifies write access by creating and
  removing `<sessions root>/projects/.migration-probe`; when
  `~/.metask/sessions` cannot be written or cannot hold sessions, the Runtime
  logs one warning and keeps saving under the state root. Sessions saved for a
  `cwd` spelled through a symbolic link, or with backslashes on Windows, are
  still listed and resumed under the canonical directory. No ABI layout changes
  ([doc/SAVED_SESSION_CONTRACT.md](../doc/SAVED_SESSION_CONTRACT.md)).

- A Session that enforces project rules (`RUN_CONTROL_ENFORCE_PROJECT_RULES`)
  needs the Lean kernel in a workspace whose project rules are active, and the
  Host supplies it: AgentCore packages pin no Lean archive and do not download
  the kernel. Run `metacodes lean install` with the metacodes version that
  activated the rules, then start the Host with both
  `METACODES_LEAN_KERNEL_PATH` and `METACODES_LEAN_KERNEL_SHA256` set to the
  `path` and `sha256` that `metacodes lean status --json` prints. A kernel in
  the CLI's own install directory is not found without the two variables. A
  Run that has no usable kernel fails with `STATUS_CORE_ERROR`; it never runs
  without the rules. A workspace without active project rules needs no kernel.
  No ABI layout changes.

- A `file_target` permission candidate's `target`, and the key of the grant it creates, is the call's resolved physical path when the target was resolved before the decision (symlinks and Windows junctions followed), so a grant does not cover a path that later reaches another file through a link; a target that is a link to no existing file offers no `file_target`. Because `target` is the resolved physical path (links followed, Windows short names expanded), compare it with your own path only after resolving that path the same way.
- When an earlier call in the same batch enters or leaves a worktree, each built-in `Write`, `Edit`, `NotebookEdit` and `ApplyPatch` call that has not run yet is decided again under the new working directory, so the Host can see a second permission decision, and a second `on_ui_request` when that decision asks, with the same `tool_call_id`. The last decision counts.

- **`session_compact` no longer replaces the Conversation when it cannot make
  the summary, and says why:** a failed summary request, an answer with no
  text, or a refusal (stop reason `refusal` or `content_filtered`) used to
  return `COMPACT_DEGRADED` after dropping the older messages without a
  summary. It now returns `STATUS_OK` with `COMPACT_ABORTED` and changes
  nothing: the Conversation, the saved transcript and the compact boundary
  stay as they were, and `CompactResultV1` still reports the usage the failed
  request consumed. A durable budget refusal, already `STATUS_OK` with
  `COMPACT_ABORTED`, keeps that code. In these cases the diagnostic is written
  even though the status is `STATUS_OK`: it names the cause, never carries
  Conversation text or a credential, and is empty only for a Host cancel
  through `abort_compact`. A Host releases it whatever the status. A manual
  compact no longer returns `COMPACT_DEGRADED`; an automatic compaction that
  falls back to the degraded replacement now also sends one `notification`
  event saying so
  ([doc/AGENTCORE_BINARY_ABI.md](../doc/AGENTCORE_BINARY_ABI.md#manual-compact)).

- Bundle the single stripped `libexec/metacodes/metacodes-lean-kernel[.exe]`
  binary and its `.provenance.json` / `.build-receipt.json` sidecars in
  AgentCore bundles (`-Dlean-kernel-sha256`, `Inputs.lean_kernel_sha256`),
  replacing the separate formal and project kernel binaries and pin options.

- **A run policy's `request_overrides.max_tokens` now takes effect on
  OpenAI-compatible and Gemini routes whose `set_route` `dialect` names a
  vendor with an output limit field.** Affected: a Host that both declares
  such a `dialect` and sets `max_tokens`. The value was ignored there before;
  now the request carries it (`max_completion_tokens`, `max_tokens`,
  `max_output_tokens` or `generation_config.maxOutputTokens`), `describe`
  reports it as `max_tokens`, and the local window checks reserve it, up
  to half of a window the Host did not declare. That bound also covers a
  Host-declared output limit without a declared window.
  Reasoning tokens count toward it, so a small value can end a reply before
  any visible text; leave `max_tokens` out to keep the vendor's default. A
  route without a `dialect`, or with `metask`, sends the bytes it sent before,
  and a Host-declared model output limit is still never sent on these routes.
  No C layout changes for this
  ([#1741](https://github.com/metask-ai/metacodes/issues/1741)).

- **A Run input that by itself does not fit the model's window is left out
  of the Conversation:** before any request, a Run whose input (with the
  system prompt and tools) reaches the model's local blocking limit returns
  `STATUS_OK` with `STOP_API_ERROR` and one `model_error` with `category`
  `context_window`, `retry` `not_retryable`, `http_status` null, `attempts` 0
  and `code` `message_exceeds_context_window`. The input does not enter the
  Conversation and is not saved: `RunResultV1.transcript_outcome_code` is
  `TRANSCRIPT_OUTCOME_NONE` and `transcript.jsonl` and `meta.json` are not
  written. A Host gives the text back to the user. Before, the input was kept,
  every later Run stopped on it, and it stayed in the saved session.
- When the Conversation already holds a user message after the last
  assistant reply that by itself does not fit (a session saved by an earlier
  release), a new Run's input is left out the same way with `code`
  `pending_message_exceeds_context_window`. That message stays; rewinding to
  the first user message after the last assistant reply
  (`rewind_to_user_message`) always removes it. The `message` names its
  position, as text only.
- `submit_input` refuses an input that by itself, or together with the inputs
  accepted and not yet adopted, does not fit one request with
  `STATUS_RESOURCE_LIMIT`. Nothing changes and the Run goes on.
  ([doc/AGENTCORE_BINARY_ABI.md](../doc/AGENTCORE_BINARY_ABI.md#automatic-compaction-inside-a-run)).

- Bumped AgentCore Binary ABI from revision 35 to revision 39
  (`METASK_AGENTCORE_ABI_REVISION == 39`): the Runtime, Transcript and Session
  Control tables grow to 48, 104 and 192 bytes (`describe_directories`,
  `rename_session`, `set_archived`, `migrate_sessions`, `import_progress`,
  `session_occupancy`, `request_handoff`, `handoff`),
  `SessionCreateConfigV1` grows to 88 bytes (`auto_title_code`,
  `sync_gate_code`), `SessionInitializeConfigV1` replaces its offset-44
  reserved word with `sync_gate_code`, `RunContextV1` stays 56 bytes with its
  trailing 16 bytes now `job_id`, and `SESSION_HANDOFF_IN_PROGRESS` (37) is
  added.
- In a Session with a sandboxed shell, `ApplyPatch`, the files a Skill
  includes and the Git commands behind worktrees and checks run inside the
  sandbox.
- In such a Session `CodeMap` and `FindSymbol` return a tool result with the
  code `capability_unsupported`, because language servers run outside the
  sandbox.
- The diagnostic of a Session whose sandboxed shell cannot start says what is
  missing and how to mend it.

- Extended `metask_agentcore_transcript_api_v1` (56 -> 104 bytes in revision 39) with `rename_session` (offset 56), `set_archived` (offset 64), and `migrate_sessions` (offset 72), and enriched `list_sessions` and `resolve_session_id` with `display_label`, `title_guess`, `auto_title`, `custom_title`, `title_source`, `creator_product`, `created_at_ms`, `byte_size`, `archived`, `latest`, and D20 `[<source>]` cross-source disambiguation.
- Extended `metask_agentcore_session_control_api_v1` (176 -> 192 bytes in revision 39) with `rename_session` (offset 176) for active persisted sessions, and extended `metask_agentcore_session_create_config_v1` (80 -> 88 bytes) with `auto_title_code` (`METASK_AGENTCORE_AUTO_TITLE_DEFAULT` 0 = off when Host does not opt in, `ON` 1 = opt in subject to `config.json` / `METACODES_AUTO_TITLE` / `TTY_SKIP_MODEL=1` / budget / low-cost matrix, `OFF` 2 = off; offset 80) and `sync_gate_code` (offset 84).
- Added `METASK_AGENTCORE_EVENT_TAG_SESSION_TITLE_UPDATED` (`"session_title_updated"`), delivered on the Host thread via `poll_events` or during a Run, and updated Zig, Rust, Python, and Node SDK bindings and tests.
- `transcript->delete_session` removes a session's legacy original under the merged legacy state root together with its shared copy, and refuses with `session_open` while another process holds the legacy original open. When a copy cannot be removed after the first one is gone, the result adds an optional `"legacy_retained"` key with its path and a deletion marker hides it from listing, reading and resume; otherwise the result stays byte-for-byte `{"session_id","deleted":true}`. `transcript->rename_session` and `transcript->set_archived` first move a session that only the legacy state root holds into the sessions root, and report a failed move with the existing `session_open` / `transcript_rename_failed` / `transcript_archive_failed` codes and the reason as message.

- `display_label` in `transcript->list_sessions`, `resolve_session_id`, both `rename_session` calls and `session_title_updated` is now sanitized display text (terminal escapes, control, zero-width and bidirectional characters removed, whitespace collapsed); `title` and the stored title fields keep the original text. A session with no title has the `display_label` `(untitled session)` everywhere, which is never matched as a query.

- `session_control->initialize` with `restore_transcript = 1` compares the
  content id the checkpoint carries with the saved conversation. Anything
  written elsewhere since, including a rewind, and a conversation that was
  deleted, is `CHECKPOINT_SUPERSEDED`; so is a checkpoint without an id when a
  conversation is on disk. A turn or compaction the Host itself failed to save
  comes back from the checkpoint.
- Opening, renaming, archiving and deleting a saved session wait up to 200 ms
  for its lock, and the diagnostic for a session in use names the application.
- `session->destroy` saves a turn once more when the last attempt failed.
- `runtime->destroy` returns `BUSY` while `transcript->import_session` runs on
  another thread; destroy the Runtime once it has returned. `import_session`
  now uses the Runtime it is given, where it only refused a null one before: a
  Runtime that is being destroyed is `INVALID_STATE`, and a handle that was
  destroyed may no longer be passed.
- `transcript->delete_session` always leaves a marker under
  `<sessions root>/.deleted-sessions/`, so a legacy original in the state root of
  another Host does not bring the session back. It deletes nothing when the
  marker cannot be written.

- `transcript_outcome_code` is `METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN`
  once the turn is in `transcript.jsonl`. When only `meta.json` could not be
  written, `transcript_error_code` names the reason; it was `FAILED` before,
  although the turn was kept.

- Hooks that a Session loads with `reload_hooks` take the `shell` and `args`
  fields, and on Windows run in Git Bash, the bundled BusyBox `sh` or
  PowerShell, never cmd (`doc/API.md`, "Hook shells and exec form").
  `problems` can now report the kinds `invalid_shell`, `invalid_args`,
  `unsupported_on_failure`, `powershell_without_shell` and
  `windows_syntax_without_shell`.

### Removed

- The Windows bundle no longer carries `bin/metacodes-fs-helper.exe`; nothing
  on Windows ever ran it (Windows has no sandbox backend).

- AgentCore releases no longer attach `metacodes-node-<version>-<target>.tgz`.
  Install the Node package from npm with `npm install @metask-labs/agentcore`
  and load it with `require('@metask-labs/agentcore')`.

### Fixed

- A Session's PreToolUse hooks (loaded with `reload_hooks`) refuse the tool
  call when the hook gives no complete verdict: it times out, the call's hooks
  use up their shared time, its shell cannot be started, its output passes
  4 KB and is cut off, or the Run is stopped while it runs. `on_event` then
  receives a `notification` that names the hook and the cause. A hook's time
  limit starts when its command starts; the time before the shell starts the
  command (such as starting PowerShell on Windows) counts only against the
  shared time of the call's hooks.
- `auth.begin_login` with `method: "stored_session"` now returns `STATUS_OK`
  at once and fetches and keeps the gateway's model list once on a library
  thread when no listing is cached under `cache/models/` (renewing an expired
  stored access token if needed), instead of refusing with
  `STATUS_INVALID_STATE` (`"no model list is kept for the stored Metask
  sign-in; sign in again"`). Wait with `poll_login` and cancel with
  `cancel_login`; a cancelled fetch keeps nothing, and a failed fetch settles to
  `failed` with `failure_step: "models"` and `failure` naming the error. When a
  listing is already cached it still makes no request. Not an ABI change:
  request/response shapes and the ABI revision are unchanged, and a Host needs
  no migration
  ([#1620](https://github.com/metask-ai/metacodes/issues/1620),
  [#1624](https://github.com/metask-ai/metacodes/issues/1624)).
- `set_route` zeroes its JSON parsing arena with `std.crypto.secureZero`
  before freeing it
  ([#1588](https://github.com/metask-ai/metacodes/issues/1588)). Detached
  providers (`OwnedRoute`) now own copies of both the route's and the
  `web_search` backend's `auth_scheme` header names and prefixes, preventing
  dangling header names after `set_route` replaces the Session's route
  ([#1589](https://github.com/metask-ai/metacodes/issues/1589)). Not an ABI
  change: the ABI revision is unchanged, and a Host needs no migration.

- `transcript->list_sessions` and `transcript->resolve_session_id` give a
  session's `title` as the first text the user typed. Before, a session whose
  first Run carried context blocks, including the date AgentCore adds by
  default, had the rendered `<system-reminder>` context as its title, and a
  Skill Run had its invocation record; now the title skips the context
  envelope and runtime-written host text, and a Skill invocation is titled
  `/<invocation_name> <arguments>`. A session saved before this fix gets the
  same title from the start of its transcript, read within a fixed byte
  budget; `meta.json` is not rewritten. Not an ABI change: the `title` field
  and the ABI revision are unchanged, and a Host needs no migration.

- A teammate a Zig `SessionHost` opens through `InheritLead` now takes its
  lead's `WebSearch` search backend with the lead's route (`Route.web_search`),
  so its searches go to that backend with the backend's model and key. A
  member of a lead without a backend still has none.

- A Bash or Monitor call that reads a stored password runs without a prompt in
  full access (`bypassPermissions`), asks in `default`, `acceptEdits` and `auto`,
  is denied in `dontAsk`, and has its output hidden in every mode. The commands
  include `security find-generic-password`, `find-internet-password` and
  `dump-keychain` (including attribute lookups without `-w` or `-d`), macOS
  `security -i` and `security -p`, `secret-tool`, and on Windows
  `Get-StoredCredential`, the CredentialManager module, `PasswordVault`
  `.RetrievePassword()` and `.GetNetworkCredential().Password`, in the PowerShell
  and cmd dialects.
  A subcommand or argument taken from a variable, a backquote, `$'...'` or
  `$(...)`, or a password read in a heredoc script, counts as a read too.
  The output reaches no Host callback, transcript, span or tool-result
  artifact: the tool result is `Output hidden: this command read a stored
  password. Exit code N. To use the password, pass it to the target program
  within the same command.` The hiding holds in every permission mode and
  after an approval. A hidden call reports no file change: no diff or path
  of a file it wrote, and the file-change contract says the report is
  incomplete, so a Host reads silence as unknown, not as no change; BashOutput and a background Monitor's end notice say the
  same. Other attribute queries (`security list-keychains`, `show-keychain-info`,
  `default-keychain`, `cmdkey /list`) are not hidden and do not ask in full
  access.

- A call that writes a stored password to a file, or exports a keychain,
  asks in every permission mode, including full access, and cannot be made
  "always allow": `security export`, `security dump-keychain -d`, and a read
  of a password in the same command as a redirection to a file other than
  `/dev/null`, a `tee`, `-o` or `--output`, `dd of=`, `Export-Clixml`,
  `Out-File`, or a heredoc.

- Permission requests carry an optional `reason`. It is
  `credential_to_file` for the calls above that write a password to a file or
  export a keychain, and absent otherwise.

- A permission request's `tool` carries an optional `server`, the MCP server's
  name, for an MCP tool (`namespace` `mcp`). The Tool is `mcp__<server>__<name>`;
  `binding`, the request id and the grants are unchanged.

- Permission path rules (`Read(...)`, `Edit(...)`, `Write(...)`) and the
  `acceptEdits` working-directory boundary now follow symbolic links and
  Windows junctions by physical path on every platform and fail closed on
  dangling links or unresolvable paths (#1567).

- `set_run_policy` now propagates sub-agent registry limit and override errors
  atomically instead of swallowing them: out-of-memory failures return
  `STATUS_OUT_OF_MEMORY` and calls changing `request_overrides` after
  `jobs->stop_all` closes the sub-agent registry return `STATUS_INVALID_STATE`,
  leaving both the Session policy and the sub-agent registry unchanged (#1570).

- Bash `file_changes` observation no longer reports `lost: true` in development
  builds when `PATH` contains no `rg` or when `RG_BIN` points to a relative
  path (#1592). `ripgrepResolution()` now resolves relative `RG_BIN`, `PATH`,
  and vendored fallback paths to absolute paths before caching so spawning `rg`
  with `.cwd` set to the session workspace succeeds. No C layout, status code,
  or ABI revision change.

- Foreground sub-agent (`depth > 0`), speculative prefetch, and internal tool
  permission checks no longer stage receipts into the parent Run's
  `staged_permission_provenance`. This prevents Session poisoning
  (`STATUS_INTERNAL_ERROR`) when a foreground sub-agent reuses a parent
  `tool_call_id`, when a fork Skill spawns a foreground `Task` grandchild, when
  one assistant message calls an unoffered tool before `Read`, or when a stream
  aborts between a speculative prefetch check and admission. Host-answered
  foreground sub-agent prompts commit directly to `permission_audit` without
  staging, and `ownsPermissionStaging()` now returns `false` when no Run thread
  is active (#1598).

- Teamwork seats and the completion auditor now evaluate explicit path rules and
  file-target grants against each seat's own worktree `cwd` (and never against
  the parent Session's live mutable `match_ctx` or `workingRoot`), never inherit
  a lead Session's `additional_dirs`, never stage root-Run provenance receipts,
  and never prompt interactive Host UI. Live fallback `match_ctx` reads use the
  atomic `workingRoot()` snapshot with `additional_dirs` cleared to prevent torn
  slices and dangling pointers across concurrent `EnterWorktree`/`ExitWorktree`
  and `set_additional_directories` calls (#1622).

- A tool call whose `tool_call_id` is empty or longer than 1024 bytes is now
  rejected at admission before any permission check, Permission callback,
  `policy_decision` event, `permission_provenance` event, or speculative
  prefetch (#1585). The model receives the recoverable tool error
  `invalid_args` (`category` `user_error`, `recoverable` true, `detail` naming
  `InvalidToolCallId`), and the Run and Session continue normally with no
  `STATUS_INTERNAL_ERROR` or `STATUS_INVALID_STATE`. An `ExecuteCode` inner
  call whose derived `<id>/js/<index>` exceeds 1024 bytes is rejected the same
  way. Valid `tool_call_id` values of 1 to 1024 bytes keep the existing
  permission checks and audit records. No C layout, status code, or ABI
  revision change of its own (ships in revision 39).

- A Session started with `RUN_CONTROL_ENFORCE_PROJECT_RULES` in a subdirectory
  of a git repository enforces the project rules activated for the
  repository root as well as those activated for the subdirectory, and finds
  rules left beside the session directory or in the old sessions root after
  the sessions moved. A rules location that cannot be checked refuses the Run
  with `ProjectRulesLookupUnavailable`.

- A Run whose provider response ends abnormally (refusal, safety or content
  filter, paused turn, context window filled mid-answer, malformed tool call, or
  cancelled response) now stops with `STOP_API_ERROR` and one
  `model_error` event instead of `STOP_END_TURN` with the fragment marked
  `final` (#1731, #1742). `code` is the provider's own stop identifier,
  `message` its explanation when it sent one, `http_status` 200 and `retry`
  `not_retryable`. The fragment's output segment is `partial` and nothing of the
  response enters the Conversation, so the next Run does not carry it. See
  "Model failure detail" in `doc/AGENTCORE_BINARY_ABI.md`. It adds no C layout,
  status code or category.
- A stream chunk that carries reasoning, text and tool calls together delivers
  all of them on OpenAI-compatible routes and Gemini. Gemini thought parts
  arrive as `thinking_chunk` instead of `text_chunk`, and Gemini usage includes
  thinking tokens and tool-use prompt tokens (#1742).
- After compaction, the first message of every request is a user message that
  carries the summary; it was an assistant message (#1742).

- A Session's `Bash` or `Monitor` call that runs `source`, `.` or `eval` on a
  variable or a command substitution, or `bash -c`, `python3 -c` and similar
  with a script that holds one, is no longer treated as reading a stored
  password unless its text names a credential tool. Its tool result carries
  the command's output, and when it also writes a file (`> build.log`,
  `| tee`, `gcc -o`) its permission request no longer carries
  `"reason":"credential_to_file"` or `hard_to_undo` for that reason.
- Fewer `Bash` and `Monitor` calls are treated as reading a stored
  password: a program taken from a variable counts only when its first
  non-option argument is a credential tool; `.RetrievePassword(` and
  `.GetNetworkCredential(` count as calls and `PasswordVault` only as a
  bracketed type or after `New-Object`, never in `rg`, `grep`, `git`, `ag`,
  `findstr` or `Select-String`; a credential tool named in another part of
  the command counts for an interpreter only when it reads its script from
  standard input or runs a script after that part wrote to a file. Any
  command that names a keychain read (`find-generic-password`,
  `find-internet-password`, `dump-keychain`, `secret-tool`, or `security`
  with one of those subcommands, `export`, `-i` or `-p`) is treated as a
  keychain read (including attribute lookups), or as a write when it also
  writes a file.

- Calling `session_abort` while a model request is blocked in DNS resolution or
  cancelable connection setup now ends the active Run promptly with
  `STOP_ABORTED` on all provider routes (Anthropic, OpenAI Chat Completions and
  Responses, Gemini, and Bedrock) without waiting for the OS resolver timeout,
  triggering retries, or poisoning the Session (#1285, metask-ai/metawork#458).
  No C layout, status code, or ABI revision change.

- With `RUN_CONTROL_ENFORCE_PROJECT_RULES`, a `context: fork` Skill a Host
  runs with `run_skill` now runs when the project has no active rules instead
  of failing with `ProjectRulesUnsupportedForIsolatedRun`. With active rules
  it still fails, and the error text names the rules directory; a location
  the rules lookup cannot check fails it with `ProjectRulesLookupUnavailable`
  and that path.
- On a Session that enforces project rules, `teamwork->prepare`, `interview`
  and `start` return `INVALID_STATE` while the project has active rules
  (`ProjectRulesUnsupportedForTeamwork` and the rules directory in the
  message) or while the rules lookup cannot check a location (the path in
  the message).

- A Run whose conversation holds images close to 16 MiB no longer ends with
  `STOP_CHECKPOINT_BUDGET_EXHAUSTED` because the request, with its system
  prompt, tool definitions and text, passes the default 16 MiB
  `provider_request_cap_bytes`. The images a request carries are held to the
  16 MiB less the rest of the request, with room to spare; the oldest images
  the model has already seen give way to a placeholder first, and a new
  tool result image that would not fit is kept as an artifact. A Session that
  failed this way continues with its next Run. A Host that sets
  `provider_request_cap_bytes` below 16 MiB is not covered: the image
  allowance is still measured against 16 MiB. Not an ABI change: the ABI
  revision is unchanged, and a Host needs no migration.

- A tool call written as text into reasoning (for any model, with no answer
  text and no real tool call) no longer ends the Run with `STOP_END_TURN` and
  an empty answer: a complete call to an offered tool is dispatched like any
  other, permission requests included, and an incomplete one is asked for
  again, with the fourth in a row stopping the Run with `STOP_API_ERROR` and
  `model_error` code `malformed_tool_call`. For DeepSeek models (the model name
  contains `deepseek` in any letter case, or the endpoint is DeepSeek's), a
  tool call written as text at the end of the answer (with no real tool call)
  is handled the same way instead of ending the Run with `STOP_END_TURN`;
  examples, code blocks (including indented code lines and longer code fences),
  list items, block quotes, answers quoting or explaining the syntax, and text
  that only ends a sentence with a closing `calls` or `invoke` tag end the Run
  as ordinary text, and any other model's answer is left untouched and ends the
  Run as ordinary text. The resend count and the output-limit continuation
  count do not reset each other; both reset only after a reply that is neither
  incomplete nor cut off at the output limit, and a reply whose call was
  recovered from text leaves both where they were. Text events already
  delivered are not withdrawn. No C layout, status code or ABI revision change.

- More provider stop identifiers end a Run with `STOP_API_ERROR` and `model_error`
  instead of `STOP_END_TURN`; "Why a model turn failed" in `doc/API.md` lists
  them. `message` now also carries Anthropic's `stop_details.explanation` and
  Gemini's `finishMessage` or `blockReasonMessage`. An identifier AgentCore does
  not recognize still counts as a finished answer, unless a tool call's
  arguments are not valid JSON: that Run stops with `malformed_tool_call` and
  runs no tool.
- A Chat Completions endpoint that finishes with `insufficient_system_resource`,
  `aborted`, `network_error` or `error` is a failure inside the stream with that
  `code`, under the usual retry rules, instead of a finished answer.
- The compaction summary is separated from the prompt that follows it. A Session
  restored from a checkpoint taken after compaction sends the same leading user
  message as the live one; before, its first message was an assistant message.
  The checkpoint format is unchanged, and checkpoints written by earlier versions
  restore the same way.
- `text_chunk`, `thinking_chunk` and tool arguments no longer carry replacement
  characters where a provider split a character between two stream chunks, and
  Gemini lines over 8 KB and events over several `data:` lines are read (#1741).
- Signed and redacted thinking on Anthropic Messages and `reasoning_details` on
  OpenRouter go back to the provider on later turns, a restored Session
  included. They are stored as opaque reasoning items in transcripts and
  checkpoints and are never delivered as text (#1740).

- Python: `Session.close()` and `stop_background_work()` no longer hang when an
  `on_event` listener or a background sub-agent's Host tool calls back into the
  Session (`list_jobs()`, `update_credential()` and the like) while they run.
  They call AgentCore's `destroy` and `stop_all` without holding the lock the
  other methods take, and `close()` waits for calls already made from other
  threads, `submit()`, `abort()` and `handoff()` included, before the Session is
  destroyed. While `close()` waits for those calls and while AgentCore destroys
  the Session, which comes after any active run has returned, the Session's
  methods raise `RuntimeError`; every method that reaches AgentCore also raises
  `RuntimeError` once the Session is closed. `close(timeout=...)` bounds the
  wait for those calls too. Neither `close()` nor `stop_background_work()` can
  be called from one of the Session's own callbacks.
- Python: `Runtime.close()` waits for calls other threads have made on the
  Runtime (`request_handoff()`, `import_session()`, `list_sessions()` and the
  like) before it destroys the Runtime, instead of raising `BUSY` or, when the
  call had not reached AgentCore yet, letting it use the destroyed Runtime. Its
  `timeout` bounds that wait as well. When such a call opened a new Session,
  `Runtime.close()` still raises `BUSY`; a second call closes that Session too.
- Python: Ctrl+C while AgentCore destroys a Session or Runtime no longer leaves
  the destroyed handle in place for the next `close()` to destroy again.
- Python: a background sub-agent's Host tool handler runs on a thread of its
  own. On AgentCore's `background_host_calls_closing` notice the package
  answers every pending call of that Session with the tool error
  `session closing` (or `background jobs stopped`) and answers new ones the
  same way until `destroy` or `stop_all` returns, as the Node package does; the
  handler keeps running and its result is dropped. So `close()`, and the
  interpreter's exit, no longer wait for a handler that never returns. The
  notice is not passed to `on_event`.
- Python: a `Runtime` dropped without `close()` is never collected: it stays
  alive, with its Sessions and the callbacks AgentCore holds, until the
  interpreter exits, so a background sub-agent that calls a Host tool later no
  longer crashes the process. Runtimes still open at exit are closed then; a
  forked child process leaves its parent's Runtimes alone.

- `transcript->read_messages` marks the context a Run started with, such as
  today's date, as `host_injected`, as its documentation says. It was reported
  as text the user typed. The same text typed by the user stays unmarked when it
  is the whole input or follows the Run's context.

- With `RUN_CONTROL_ENFORCE_PROJECT_RULES`, a `context: fork` Skill the model
  invokes now runs its tool calls under the parent Run's project rules and
  records them in the parent Run's journal, as a Task child already did.
- When a Run enforces the first active rules and another location holds
  different active rules, the Host now receives a `notification` event that
  names both; it is sent once per Session for the same pair of locations.
- A Run refused with `ProjectRulesLookupUnavailable` now returns the path that
  could not be checked in its error text. A parent of the workspace whose
  `.git` cannot be checked while looking for the repository root refuses the
  Run the same way.

- On Windows, files AgentCore opens are never inherited by a process the Host
  starts. A process started while a conversation was being saved kept the
  session's files open, and saving failed until it ended.

- An endpoint that refuses returned signed thinking, or OpenAI Responses'
  encrypted reasoning, in words metacodes does not know no longer leaves the
  Session failing on every request, including in a restored Session. The
  request is sent once more without them; they leave the Session only when that
  succeeds, otherwise they stay and the first error is reported.

- AgentCore restore (`saved_session_id`), `transcript->read_messages` and
  `transcript->import_session` read a saved session whose single message is
  longer than 16 MiB, up to the 128 MiB a saved session can hold, and a
  string inside it that passes 4 MiB once escaped. Before, restore and
  `read_messages` failed on such a session with `TranscriptLineTooLarge`, or
  with `ValueTooLong` on a tool result holding an image of more than about
  3 MiB that the model read; `import_session` refused it as
  `session_too_large`. One string is still bounded by the 16 MiB a Session
  checkpoint holds: restore refuses a saved session with a longer one with
  `STATUS_RESOURCE_LIMIT` and leaves it unchanged, and `import_session`
  refuses another tool's session with one as `session_too_large`, as before.
  Not an ABI change: the request and response shapes and the ABI revision are
  unchanged, and a Host needs no migration. Hosts built on an earlier
  AgentCore still refuse these sessions.

- A tool call whose arguments the provider cut at the output token limit is not
  dispatched any more (#1745). The model gets the recoverable tool error
  `invalid_args` (`detail` starts with `ToolArgumentsTruncated`); complete calls
  of the same turn, and calls of turns that ended normally, run as before. After
  four such turns in a row the Run stops with `STOP_API_ERROR` and a
  `model_error` of category `output_limit` that names the tool calls; before, it
  went on to the turn limit. No C layout, status code, category or ABI revision
  change.
- A context limit learned from a request with a large
  `request_overrides.max_tokens` follows the current value instead of staying
  (#1749), so lowering or clearing it gives the input its room back.
- A `request_overrides.max_tokens` as large as the model's window, or larger
  than the model allows, is sent as given instead of failing every Run locally,
  so `model_error` carries the provider's own message. Once the provider has
  refused a limit for filling the window, later Runs with the same limit stop
  with a `context_window` `model_error` that names the output limit, and the
  Conversation is not compacted.

### Migration

- A Host whose callback thread blocks until `destroy` or `stop_all` returns
  answers its pending background Host calls on `background_host_calls_closing`.
  A Host that answers them on its own threads ignores the notice, but must not
  call `destroy` or `stop_all` while holding a lock that its callbacks take.
  The Node and Python packages answer pending calls themselves; the C, Rust and
  Zig SDKs need no change.
- A Host that loads the library from a metacodes install
  (`~/.local/opt/metacodes/sdk/agentcore`, found by default by the Node and
  Python SDKs) sets `METACODES_AGENTCORE_LIB` or `METACODES_AGENTCORE_SDK` to
  an AgentCore bundle of its own, or reinstalls the SDK with
  `scripts/install.sh --sdk <AgentCore bundle>` and updates with
  `metacodes update --no-sdk`.
- ABI revision 39 (up from revision 35). The fixed size of
  `metask_agentcore_run_context_v1` stays 56 bytes, with its last 16 bytes
  (formerly `reserved[2]`) now the `job_id` `bytes_view`. Rebuild against the
  revision-39 header, bindings and SDK; a library from prior releases (revision
  35 and earlier) is refused at discovery.
- A background sub-agent's tool list changes when the Session lacks
  `CALLBACK_FLAG_BACKGROUND_HOST_TOOLS`: the Host tools are left out, so the
  provider requests of a background sub-agent carry different bytes than before.
  A Host that wants them back sets the flag. Zig, C and Rust set it in
  `SessionCallbacksV1.flags`. Python (`background_host_tools=False` to opt out)
  and Node (`backgroundHostTools: false`) set it by default.
- A Host tool that checks `RunContextV1` for identity must accept a non-empty
  `job_id` (a background sub-agent's call); an empty one is the Run's own path.
- Windows Hosts stop deploying `bin/metacodes-fs-helper.exe`.
- A Host that shows the request overrides it set (temperature, response
  format, ...) shows `request_overrides_unsent.message`, or reads `fields`, so
  its user knows the route does not carry them. A Host that does not know the
  tag ignores it; the Python, Node and Zig SDKs and the Rust TUI pass an unknown
  tag through without failing the Run.
- A Host that passes a full endpoint in `base_url` makes it agree with the
  protocol it selects: `…/v1/responses` with `OPENAI_PROTOCOL_RESPONSES`
  (Python `openai_protocol="responses"`, Node `openaiProtocol: 'responses'`),
  `…/v1/chat/completions` with OpenAI's default protocol, `…/v1/messages`
  with Anthropic, or a `base_url` without an endpoint path. A Host that
  handles a `set_route` refusal by its `error` treats `invalid_base_url`
  with `"problem":"protocol_mismatch"` as a route to correct, not a
  malformed URL.

- A Host that shows an MCP tool's permission request names it
  `mcp__<server>__<name>` from `tool.server` and `tool.name`.

- A Host that shows a permission request for `Bash` or `Monitor` shows the
  `reason` when it is present. The request still carries `hard_to_undo: true`
  for the file-writing calls, so a Host offers no "always allow" for it and
  defaults to deny.

- A Host that reads a Bash tool result for a password-reading command finds
  the hidden note instead of the command's output. It does not need the
  output to decide anything, and the password is no longer in the result.

- ABI revision 39 table and struct growth (from revision 35):
  `metask_agentcore_runtime_api_v1` grows from 40 to 48 bytes
  (`describe_directories`), `metask_agentcore_transcript_api_v1` from 56 to 104
  bytes (`rename_session`, `set_archived`, `migrate_sessions`,
  `import_progress`, `session_occupancy`, `request_handoff`),
  `metask_agentcore_session_control_api_v1` from 176 to 192 bytes
  (`rename_session`, `handoff`) and `metask_agentcore_session_create_config_v1`
  from 80 to 88 bytes (`auto_title_code`, `sync_gate_code`); a zeroed
  `auto_title_code` keeps auto-title off and a zeroed `sync_gate_code` keeps
  the prior sync behaviour.
- `resolve_session_id` no longer accepts an id prefix: an 8-character prefix
  that used to resolve now answers `no_matching_session`. Pass the full
  24-hex session id, or a title query.

- A `model_error` may now carry `attempts` 0, together with `http_status`
  null: the Run's input was left out for its size and nothing was sent to the
  model (`message_exceeds_context_window`,
  `pending_message_exceeds_context_window`). The Zig SDK accepts it and still
  refuses `attempts` 0 with an HTTP status; a Host with its own decoder that
  required `attempts` to be at least 1 accepts 0 the same way. Do not read
  such a stop as a failed request and do not retry it: give the text back to
  the user, or rewind for the second code.

- Rebuild against the revision 39 headers or bindings; a library from prior
  releases (revision 35 and earlier) is refused at discovery.
- Do not select `CodeMap` or `FindSymbol` for a Session with a sandboxed shell.
  Show the `detail` of a tool result as it is and decide by `code` and
  `recoverable`.

- Rebuild against the revision 39 headers or bindings. `sync_gate_code` occupies
  offset 84 of `SessionCreateConfigV1` and offset 44 (formerly `reserved1`) of
  `SessionInitializeConfigV1`; zero keeps the earlier behaviour.
- When `initialize` returns `CHECKPOINT_SUPERSEDED`, open the conversation with
  `saved_session_id`. Checkpoints exported by prior releases (revision 35 and
  earlier) carry no content id, so this is the normal way back for them once
  the conversation is on disk.
- Full-state checkpoints of saved sessions use compatibility marker 12.
  Libraries from prior releases (revision 35 and earlier) refuse them as
  `CHECKPOINT_INCOMPATIBLE`; going back to an earlier library needs the
  conversation on disk.
- Before you restore a checkpoint of a saved session that carries no content id
  or `none`, ask `transcript->session_occupancy` whether the session was
  deleted, and do not restore it when `deleted` is true: the restore would write
  the deleted conversation back for every application that shares the sessions
  root.
- `transcript_error_code` can now be set with
  `METASK_AGENTCORE_TRANSCRIPT_OUTCOME_WRITTEN` too. The turn is saved then, and
  only the session's title and other details are not up to date yet. Do not tell
  the user that it was not saved, and do not treat the pair as a broken library.
- Treat `SESSION_HANDOFF_IN_PROGRESS` (37), and any status the Host does not
  know, like a session that is in use: show it, do not retry the write.

## 0.23.0 — 2026-12-17

### Added

- With `defer_mcp_tools`, a compaction opens a new tool window: the deferred
  tools that `ToolSearch` returned or `CallTool` called before it are in the
  request's tools from the first request after it, within the 27,500-token
  budget, and the tools stay fixed until the next compaction.

- Hosts can cancel an active interview by proposal ID with
  `teamwork.abort_interview`. The Session's `jobs.list` snapshot now includes
  the pending proposal and each started teamwork worker's liveness.

- `session_control->set_route` takes an optional `web_search` object,
  `{"base_url","model","api_key","auth_scheme"}`: the Anthropic Messages
  endpoint the built-in `WebSearch` tool sends its search request to (#1551).
  With it a Session on any provider (OpenAI Chat Completions and Responses,
  Gemini, Bedrock, Anthropic) offers `WebSearch`; without it a non-Anthropic
  Session leaves `WebSearch` out, as before. On the route's origin `model` and
  `api_key` may be omitted and follow the Session's model and credential
  (through `set_model` and `update_credential`); on another origin both are
  required (`web_search_credential_required`, `web_search_model_required`).
  Other refusals: `invalid_web_search` with `field` (`base_url`, `model`,
  `api_key`), `invalid_auth_scheme`, and `RESOURCE_LIMIT` for an `api_key`
  past `MAX_CREDENTIAL_BYTES_V1` or a `model` past
  `MAX_METADATA_STRING_BYTES_V1`, the route `model`'s limit. The result and
  `describe` report `web_search` as
  `{"base_url","model","auth_scheme","credential":"own"|"route"}` without the
  key; it is not checkpointed, so a Host calls `set_route` again after a
  restore. Every `set_route` replaces it: a `set_route` without `web_search`
  removes the backend, so a Host that changes the route passes `web_search`
  again. The request gate is asked before every attempt of the backend's
  request with that request's bounds. No layout or revision change: a library
  without the field refuses it as an unknown field (`INVALID_ARGUMENT`).
  Node: `SessionOptions.webSearch`; Python:
  `web_search=metacodes.WebSearchBackend(...)`; Zig: `SetRouteRequest`,
  `WebSearchBackend`, `encodeSetRouteRequest`,
  `SessionDescription.web_search`. Zig embedders:
  `AgentSession.RouteMutationError` now includes `WebSearchBackendError`, and
  `checkWebSearchBackend` reports a model past 1 MiB as
  `InvalidWebSearchModel`. Sub-agents do not use the backend yet: on an
  Anthropic route they still search on the Anthropic route itself, and on any
  other route they have no `WebSearch`; a later release gives them the backend.

### Changed

- `defer_mcp_tools` decides residency by size: the selected MCP tools stay in
  the request when their serialized schemas come to at most 27,500 estimated
  tokens, and are all deferred otherwise. It used to be at most 30 tools,
  whatever their size.

- `auto` (code 3) runs every Tool without a prompt: built-in `Write`, `Edit`
  and `Bash` commands that are not read-only as well as host and MCP Tools
  (#1516). Before, `auto` asked for those calls as `default` does, so a Host
  received a permission prompt for each of them. Deny and ask rules, protected
  paths, the credential-store guard and the Host's own policy still decide
  first, and `default` (code 1) and `accept_edits` (code 2) still ask for host
  and MCP Tools
  ([doc/AGENTCORE_BINARY_ABI.md](../doc/AGENTCORE_BINARY_ABI.md)).

- `doc/AGENTCORE_BINARY_ABI.md` states that the first event of every admitted
  Run, a Text Run and a Skill's Run alike, is its `run_state` snapshot with
  `phase: "starting"` and `transition_seq` 1, delivered right after admission
  and before any provider request. A Host whose `session_abort` was answered
  `STALE_RUN` before admission can call it again from that callback, and the
  Run then ends `aborted` without sending a request (#1553).

- A `TaskBatch` sub-agent and a foreground `Task` sub-agent can call host
  Tools; before, such a call failed as `unknown_tool` under every mode. They
  decide as the Run does: under `auto` (code 3) and `bypass_permissions` (code
  5, the SDKs' `full_access`) a host or MCP Tool call runs, and a call that
  needs approval is asked of the Host by a single foreground sub-agent and
  denied in a `TaskBatch` sub-agent or a foreground sub-agent running in
  parallel with other calls. A background `Task` and a teammate cannot call a
  host Tool: the call fails as `unknown_tool` (#1626).

### Fixed

- Provider HTTP 400 rejections naming an image no longer break every following
  Run of the Session: undelivered tool-result images (retried once in the same
  Run) and undelivered `RUN_INPUT_PART_IMAGE` inputs (ending with
  `STOP_API_ERROR` and a `model_error` noting removal) are replaced with fixed
  text stubs quoting the provider's message while previously accepted images
  stay intact, persisted in both transcripts and marker-11 checkpoints
  (`ext_flag_delivered_images`), and reserved in Run durable-budget accounting
  (#1453).

- Node and Python: a stream's `abort()` stops only the Run that stream
  started; once that Run has ended, or when the Session refused to start it,
  `abort()` does nothing, so an old handle never stops a later Run of the
  Session (#1552).

- Node and Python: an `abort()` made right after `run()` or `stream()` is no
  longer lost. It used to be answered `STALE_RUN` and dropped when it came
  before AgentCore admitted the Run, and the Run went on and sent its request.
  The Run now ends `aborted` and sends nothing to the provider; the bindings
  send at most one abort per Run once AgentCore has accepted one (#1553). For
  a Python stream that has not been iterated yet, only the stream's own
  `abort()` applies (see Migration).

- A Run that asks the Host about two identical tool calls in one turn, or
  about a call made from `ExecuteCode`, now asks once per call under that
  call's own `tool_call_id`, instead of ending `CALLBACK_FAILED` or
  `INTERNAL_ERROR` and leaving the Session unusable (#1548). If a permission
  request still cannot be tied to one call, only that call is denied, as its
  tool result, and the Run and Session keep working. A call whose
  `tool_call_id` is empty or longer than 1024 bytes still ends the Run with
  `INTERNAL_ERROR` and leaves the Session unusable; that is tracked in #1585.

- A `Task`, `Agent` or `TaskBatch` sub-agent's tool call, including one from a
  sub-agent started inside an active Skill, no longer leaves a permission
  receipt staged in the parent Session. The parent's next refusal of a tool
  the Session does not offer no longer ends the Run with `INTERNAL_ERROR` and
  poisons the Session, and the parent's own call never carries the
  sub-agent's permission provenance (#1557). Background `Task` and
  `TaskBatch` sub-agents now always decide against a detached snapshot of the
  Run's permissions, as they already did when the Run had MCP servers, a
  Skill binding or constraints. A foreground sub-agent running in parallel
  with other tool calls denies a call that needs approval instead of asking
  the Host; a single foreground sub-agent still asks. A foreground `Task`
  started by a sub-agent that a forked Skill runs can still leave such a
  receipt; that is tracked in #1598.

- The built-in `WebSearch` tool now asks the Run's request gate (`on_request`
  / `requestGate` / `request_gate`) before every attempt of its own provider
  request, connection retries included, with that request's bounds. Before,
  none of them asked, so the search's provider request reached the provider
  without the gate's approval, and connection retries of it were never
  counted. A refused search is not sent and comes back to the model as a
  tool error; the Run continues (#1554).

- A `Task` / `Agent` sub-agent now sends the Session's `request_overrides`
  (`set_run_policy`) except `response_format`, with its agent definition's
  overrides on top, both in the foreground and with `run_in_background`
  (#1555). A provider without request-override support (Anthropic Messages)
  ignores them, as the Session's own does.

- A background sub-agent now uses the model catalog the Session and a
  foreground sub-agent use, so it sends the catalog's `max_tokens` instead of
  the built-in 32000 and keeps the catalog's context window (#1556).

- `RUN_INPUT_PART_IMAGE` parts are checked by content: `session_run_input` and
  `session_append_input` decode the start of every image part and require its
  bytes to match the declared `media_type`. A mismatched or non-image payload,
  such as plain text declared `image/png`, is refused with
  `INVALID_ARGUMENT` and a diagnostic naming the part index, instead of
  reaching the provider and failing the request (#1452). The built-in `Read`
  tool likewise sends an image by its bytes, relabels one whose extension
  disagrees, and refuses a non-image file instead of sending it as an image.
  No new status code or ABI revision.

- A Metask model the gateway serves only on Chat Completions (such as
  `GLM-5.3-Flash-Nice`) is sent to `/v1/chat/completions`, not
  `/v1/messages`, after signing in (#1559). A cold `list_offers` for Metask
  without `refresh` answers with the signed-in gateway's list kept on this
  machine, so a start finds the model's Chat Completions offer, and the
  sign-in's model list keeps models served on Messages or on Chat
  Completions, so a Chat-only model can be chosen. A model the gateway serves
  on both endpoints is listed as two offers, one for each; the sign-in
  resolves it to its Messages offer. A Session whose route still sends such a
  model to Messages moves to Chat Completions on its own (#1571, below).

- A Metask Session whose route still names Messages for a model the gateway
  now serves only on Chat Completions, for example one bound from a kept
  model list older than the gateway, no longer fails on it (#1571). When a
  model request of a Run on the sign-in gateway's Messages route is refused
  with `unsupported_endpoint`, AgentCore lists the gateway's models once. If
  the current list offers the model on Chat Completions and not on Messages,
  the same request is sent once more to `<gateway>/v1/chat/completions` and
  the rest of the Run goes there; after the Run the Session's route is that
  Chat Completions route, with the Session's search backend (`web_search`)
  kept, even when the retry there failed. A `notification` event says the
  Session now sends the model to Chat Completions, and when the Session
  offered `WebSearch` through Messages and has no search backend, it adds
  that `WebSearch` is not available there and that a search backend brings
  it back. A list the gateway does not give, a list that still offers the
  model on Messages, or a refused retry ends the Run with the refusal, as
  before; a Run retries at most once. A credential that is not the stored
  sign-in token, a sub-agent's model and every other route are never moved.
  Known gaps, to be handled in 0.23.1: the retry on Chat Completions does not
  ask the request gate; a Run can in rare cases be reported `aborted`; a
  search backend on the gateway's origin without its own `model` fails after
  the move; a refused move is tried again on every Run; and a Skill's Run and
  compaction requests are not moved.

- `session_control->set_route` without `dialect` on a Metask route (the
  stored sign-in's gateway, the Metask key gateway, or a route with a stored
  Metask catalog) now binds the `metask` dialect as `create` does, instead of
  clearing it (#1621). The Node, Python and Zig SDKs' `webSearch` /
  `web_search` option no longer drops the Session's Metask dialect and
  catalog, so requests keep the catalog's `max_tokens` and the chosen effort.
  A `dialect` the Host names is used as given, and `"dialect":{}` clears it.

- With the `teamwork` preview, a teamwork seat or auditor check that started
  while a Host Run was going no longer keeps that Run's permission decider and
  uses it after the Run has freed it; seats and the auditor now decide through
  the Session's own decider (#1623). The auditor now uses the permission mode
  the Session had at `prepare`: a mode the Host sets after `prepare`, such as
  `bypass_permissions`, no longer applies to the auditor's calls.

### Security

- Protected paths can no longer be written by spelling them differently
  (#1558). A Write, Edit or NotebookEdit of `.ENV`, `.git\config`,
  `.GIT/config`, `sub\.git\HEAD`, `.SSH\id_rsa`, `.env.`, `.env `,
  `.env::$DATA` or `C:.env` asks, as `.env` and `.git/config` do;
  `.docker/config.json` and `.kube/config` are protected for the first time.
  Protected built-ins are checked against the tool's normalized argument and
  the longest existing physical prefix. A write to a built-in protected target
  through a symbolic link, junction or Windows short name asks; when the
  physical path cannot be resolved, it also asks. On Windows, custom deny and
  ask path rules currently match only the lexical path and do not follow links
  (#1567). The check reads the tool's own path argument after the tool's own
  trimming and resolution, and `accept_edits` no longer treats `" /etc/x"` as a
  file in the working directory. Deny and ask path rules match both separators
  and any ASCII case on every platform; allow rules still compare exactly
  outside Windows, so a differently spelled path asks.

### Migration

- Rebuild hosts and bindings for ABI v1 revision 35. The Teamwork table (48 bytes)
  gains one slot at offset 40. Job listing decoders must accept the new `teamwork`
  object on changed listings. Wait for the interview to return before
  destroying the Session.

- A Host that offers `auto` no longer receives permission prompts under it
  after upgrading, for host and MCP Tools or for built-in `Write`, `Edit` and
  `Bash` commands that are not read-only. To keep every prompt, use `default`;
  `accept_edits` keeps them too, except for `Write` and `Edit` inside the
  Workspace root. Or pass `ask` rules for those Tools.

- Python: `Session.stream()` now starts its Run when the stream is first
  iterated, that is when `iter(stream)` is called, which a `for` loop does as
  it begins (#1553). Until then, `session.abort()` has no effect on it and
  `session.submit()` raises; a stream that is created but never iterated
  never runs. Between `stream()` and its first iteration the Session is idle,
  so another Run can start first, and it is then the stream that raises "a
  Run is already active on this session" when it begins iterating. To stop a
  particular stream, call `stream.abort()`: it works at any time.

- Node: `run()` and `stream()` start the native Run on the next microtask
  (#1553). An `abort()` in the same synchronous code ends the Run `aborted`
  before it starts: no events, `turns` 0, `transcriptOutcome` `none`.
  `close()` and `closeAsync()` refuse while a Run waits to start: await the
  Run, or `abort()` it and await it, before closing.

- Sub-agents send different request parameters (#1555, #1556): a `Task` or
  `Agent` sub-agent carries the Session's `request_overrides` except
  `response_format`, with its agent definition's on top, and a background
  sub-agent sends the catalog's `max_tokens` instead of 32000. A Host that
  relied on sub-agents leaving these out should review its `set_run_policy`
  overrides and agent definitions.

- A foreground sub-agent that runs in parallel with other tool calls no
  longer asks the Host about a call that needs approval: that call is denied,
  as its tool result (#1557). A single foreground sub-agent still asks. A Host
  that wants those calls to run passes `allow` rules for them, or keeps such
  sub-agents to one at a time.

- The #1571 move does not go through `set_route`, so nothing reports it to
  the Host except the `notification` event, and a Host's own copy of the
  route still names Messages. A Host that calls `set_route` with that copy
  moves the Session back to Messages, and the next refusal moves it again.
  After the notification, read the route or `list_offers` again, or do not
  set the old route back.

- A Metask `list_offers` can now return two offers for one model, one on
  Messages and one on Chat Completions (#1559). A Host that picks an offer by
  model name chooses one of them; the Messages offer keeps 0.22.0's behavior.

- The request gate is asked more often (#1554): each `WebSearch` attempt,
  connection retries included, asks it as well as each request of the Run. A
  gate that counts or bills the requests it allows sees more of them than
  with 0.22.0. Allow for these extra requests in such a gate's limits.

- A Host that sends a `RUN_INPUT_PART_IMAGE` whose bytes do not match its
  `media_type` now gets `INVALID_ARGUMENT` for the Run or append (#1452).
  Declare each image's `media_type` from its content. Recognized formats:
  PNG, JPEG, GIF and WebP.

- A checkpoint of a Session with delivered images carries a flag that 0.22.0
  does not know, and 0.22.0 refuses to restore it with `CHECKPOINT_CORRUPT`
  (#1453). Exchange checkpoints between processes
  only after all of them run 0.23.0; after a rollback to 0.22.0, such
  checkpoints cannot be restored.

- Metask sign-in (#1543): `begin_login` takes `method: "stored_session"`,
  which lists the models the stored sign-in kept on this machine without
  OAuth and without a request, and `complete_login` takes
  `{"action":"choose","model","effort"}`, which writes only `selected_model`
  and `reasoning_effort` to `auth.json`. `complete_login` with a null `model`
  on a new sign-in (no Metask session stored before it) also drops
  `api_key`, `oauth`, `selected_model` and `reasoning_effort` from
  `auth.json` and forgets a stored `/model` default. A sign-in whose
  `auth.json` cannot be read, is a dangling link or is not a regular file is
  refused with step `auth_file_read` before anything is stored. A Metask
  `logout` whose `auth.json` is not a regular file or a link to one, or whose
  link target cannot be reached, fails with `CORE_ERROR` (status 7) before
  anything is revoked or removed.

- Protected paths and path rules (#1558): deny and ask path rules now match
  both separators and any ASCII case on every platform, so on Linux a deny rule
  for `Write(secrets/**)` also matches `Secrets/x`. `.docker/config.json` and
  `.kube/config` are protected for the first time. Protected built-ins are
  checked against the tool's normalized argument and the longest existing
  physical prefix. A write to a built-in protected target through a symbolic
  link, junction or Windows short name asks; when the physical path cannot be
  resolved, it also asks. On Windows, custom deny and ask path rules currently
  match only the lexical path and do not follow links (#1567). A Host without
  `on_ui_request` sees these writes refused where they used to succeed.

- `session_control->set_route` without `dialect` on a Metask route now binds
  the `metask` dialect instead of clearing it (#1621). A Host that called it
  without `dialect` to drop the dialect passes `"dialect":{}` instead.

- A Host Tool can now be called by a `TaskBatch` or foreground `Task`
  sub-agent, within the Run as the Run's own parallel Host calls are. Such a
  call appears in no `tool_use` or `tool_result` event of the Run, and a
  permission request about it carries the sub-agent's own `tool_call_id`, so a
  Host must not require either to match an event. Under `auto` a sub-agent's
  host and MCP Tool calls run without a prompt; a Host that wants them asked
  passes `ask` rules, which a `TaskBatch` sub-agent turns into a deny.

- A Host that changes the permission mode for a prepared teamwork proposal
  prepares it again.

## 0.22.0 — 2026-12-13

### Added

- Sessions with teamwork preview and extended observations enabled deliver
  `teamwork_snapshot` and `teamwork_event` through the existing callback.
  Idle polling delivers a starting board even when the interview was skipped.
  The payloads match the corresponding v1 wire data byte for byte.

- Independent saved-session directory root (ABI v1 revision 34, #1327; see
  [doc/SAVED_SESSION_CONTRACT.md](../doc/SAVED_SESSION_CONTRACT.md)):
  - `RuntimeSettingsV1` grows from 120 to 136 bytes by appending `sessions_dir`
    (`BytesViewV1` at offset 120). When non-empty, saved sessions
    (`<sessions root>/projects/<cwd hash>/<session id>/`: `meta.json`,
    `transcript.jsonl`, `session.lock`, `spans.jsonl`, active-run journal, and
    session `tool-results/` artifacts read by `ReadArtifact`) live under
    `sessions_dir` while product configuration, credentials, MCP settings,
    `models.toml`, learned context caps, TinyKG, and memdir remain under
    `state_dir`. When empty, the library resolves `METACODES_SESSIONS_DIR` and
    otherwise falls back to the resolved state root.
  - Zig (`RuntimeSettingsV1.sessions_dir`), Rust (`RuntimeSettingsV1.sessions_dir`),
    Python (`Runtime(..., sessions_dir=...)`), and Node (`new Runtime({ sessionsDir })`)
    bindings expose the setting.
- Saved-session cross-version contract (ABI v1 revision 33; see
  [doc/SAVED_SESSION_CONTRACT.md](../doc/SAVED_SESSION_CONTRACT.md)):
  - `RuntimeSettingsV1` replaces its final `reserved[2]` words at offset 104
    with `writer_product` (`BytesViewV1`, up to
    `METASK_AGENTCORE_MAX_WRITER_PRODUCT_BYTES_V1` = 128 bytes of UTF-8 without
    control characters; defaults to `"metacodes-agentcore"` when empty),
    recorded in `meta.json` alongside `format_version` (`1`) and
    `kernel_version`.
  - `transcript->list_sessions` and `transcript->resolve_session_id` now return
    `format_version`, `writer_product`, and `kernel_version` on each session
    entry.
  - Added `METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED` (`36`),
    `METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT` (`8`), and
    `transcript->import_session` error kind `"unsupported_transcript_format"`
    when attempting to open for writing or import a saved session whose
    `format_version` exceeds the kernel's supported maximum (`1`), leaving the
    session directory untouched on disk while listing, read-only message reads,
    and export remain allowed.
  - Unknown `meta.json` fields, unknown message/block fields, unknown `origin`
    values, and unknown block types (`Block.unknown`, checkpoint block tag `8`,
    checkpoint compatibility marker `11`) are preserved verbatim across append,
    compaction, `rewind_to_user_message` rewrites, and checkpoint export/restore
    while filtered out of provider requests.
- `SessionRestoreConfigV1.run_control_flags` (offset 32, from a reserved
  word; the struct stays 64 bytes) chooses a restored Session's
  `RUN_CONTROL_*` run controls, for `restore` and for `initialize` with
  `restore_config`, under the same rules as `SessionCreateConfigV1`: any bit
  needs a durable Run journal and an unknown bit is `INVALID_ARGUMENT`.
  Checkpoints carry no run controls; 0 keeps the defaults (#1240).
- `session.abort_shell` stops a running `run_shell` addressed by
  `operation_id` (#1243). `run_shell` accepts an optional `operation_id`; a
  command stopped this way answers `"interrupted":true` and is recorded as
  `{"interrupted":true}`. `OK` from `abort_shell` only means the signal
  reached the running command: the `run_shell` result still decides whether
  it was interrupted, completed or auto-backgrounded. A request without
  `operation_id` behaves and answers as before. The Zig, Rust, Python and Node
  bindings expose it as `abortShell` / `abort_shell`.
- `list_offers` takes `metask`, the credential Metask's model list is read
  with: `{"via":"session"}` for the stored session, or
  `{"via":"key","api_key","base_url"}` for a Metask key, whose list comes
  from that key's own gateway and is kept on the machine under that address
  and key (#1276). Each listing has one 5 s deadline for the whole list. Every
  offer object, in `list_offers`, `validate_selection` and
  `resolve_selection`, carries `start_candidate`: false for the Metask Claude
  entries compiled into the kernel, which serve only a model the user names,
  true for listed offers and every other provider's. A Host that starts with
  no chosen model binds the first `start_candidate` offer and reads a missing
  field as true. Without `metask` a call behaves as before. A request whose
  `provider` is the `anthropic` alias marks the compiled entries
  `start_candidate: true`: a start that names that alias keeps binding the
  first of them, `claude-opus-4-6`, and lists nothing.
- `ModelCapabilityV1.profile` (offset 24, from the first reserved word; the
  struct stays 40 bytes, the second word is `reserved1`) points at a 72-byte
  `ModelProfileV1` stating a model's `max_input_tokens` and `max_tokens` (0
  states none; a value over 32 bits is `INVALID_ARGUMENT`). A declared window
  outranks `<state root>/models.toml`, the provider's listing (read on the
  Messages route only) and the route's default; it sets the local window
  check, the automatic and manual compaction thresholds and the tool-result
  inline budget for the Session's model, every `set_model` target, a
  `set_route` model, tool-scoped and sub-agent providers and a restore. A
  declared output limit outranks the listing and the built-in table; on the
  Messages and Bedrock routes the run policy's `request_overrides.max_tokens`
  outranks it, and on the OpenAI-compatible and Gemini routes, which send no
  output limit, it is only the output reserved inside the window.
  `image_input_code` may be 0, no statement about image input, when the
  profile states a limit. `describe` adds `max_input_tokens`, `max_tokens`,
  `per_result_bytes` and `per_turn_bytes` for the current model. The Python
  (`model_capabilities=`) and Node (`modelCapabilities`) clients take the
  declarations, image input included. The layout and meaning are those of the
  `zogien/agent` fork's 0.20.0-fork.1 (#1300); the precedence differs (see
  Changed).
- The negotiated Session Control table exposes `export_increment`. Hosts can
  reuse the previously committed message bytes across saves and stream the
  resulting full session into the existing restore API.

### Changed

- The Windows x64 SDK is built for the MSVC ABI; 0.21.1 and earlier were
  built for the GNU (MinGW) ABI (#1341). The archive is
  `metask-agentcore-<version>-x86_64-windows-msvc.zip` (was
  `-x86_64-windows-gnu.zip`), the manifest's `target.id` is
  `x86_64-windows-msvc`, and the Node addon archive is
  `metacodes-node-<version>-x86_64-windows-msvc.tgz`; development bundles
  follow. `lib/metask_agentcore.lib` holds MSVC-ABI objects, and
  `lib/metask_agentcore.dll` needs the Visual C++ runtime
  (`VCRUNTIME140.dll`) besides Windows system DLLs, as the manifest's
  `shared_library.needed` lists. The C API, the ABI revision, the Node API
  and the npm names are unchanged: `@metask-labs/agentcore` still installs
  `@metask-labs/agentcore-win32-x64`, whose addon and DLL are now the MSVC
  builds.
- The bundle's `bin/rg[.exe]` is ripgrep 16.0.0 (was 15.2.0), and
  `runtime_assets` names version `16.0.0`, revision `669cb4c755`. An
  `aarch64-windows` bundle gets ripgrep's native ARM64 `rg.exe`, which links
  its C runtime statically, instead of the x86_64 one through Windows' x64
  emulation.
- A recording restore (`initialize` with `restore_config` and
  `restore_transcript = 1`) no longer replaces `transcript.jsonl` with an
  older checkpoint's conversation. When the saved transcript is neither the
  checkpoint's conversation nor a complete prefix of it, for example because
  turns were added after the checkpoint, restore is refused with
  `CHECKPOINT_SUPERSEDED` (35) and writes nothing. When it is the same,
  restore no longer rewrites it; when it is a prefix, only the checkpoint's
  records not yet on disk are appended (#1240).
- A Host's declared window and output limit outrank `<state root>/models.toml`
  (#1300). The `zogien/agent` fork read `models.toml` first, so a declaration
  for a model in the table the kernel writes when it is missing was
  overridden; here the order is the run policy's `request_overrides.max_tokens`
  (output limit only), the Host declaration, `models.toml`, the provider's
  listing, then the route's default.

### Fixed

- A Host path in the Windows verbatim form (`\\?\C:\work`,
  `\\?\UNC\srv\share\work`) is used, and reported back, under its plain
  spelling (`C:\work`, `\\srv\share\work`) instead of failing later with
  `MkdirFailed`. This covers `RuntimeSettingsV1.state_dir`, `log_file` and
  `kg_service_executable`, `ProcessPluginSourceV1.root`, `SkillSourceV1.root`,
  the `workspace_root` and `workspace_home` of `SkillCatalogQueryV1` and
  `SessionHostConfigV1`, the path members of the JSON control requests, and a
  `METACODES_HOME` the library resolves the state root from. A verbatim path
  with no equivalent plain spelling (a volume GUID or other device path, a
  missing root, server or share, an empty, `.`, `..`, dot- or space-terminated
  or `/`-carrying component, a DOS device name such as `CON` or `COM1.txt`,
  or a plain spelling longer than `MAX_PATH`) is
  `METASK_AGENTCORE_STATUS_INVALID_ARGUMENT`, and the diagnostic names the
  field. This fix leaves the ABI layout unchanged (#1273).
- An MCP Tool call that fails in a way the Run cannot recover from now reaches
  the model as `system_error` with `recoverable: false` and counts toward the
  environment-fault stop: each one is an `environment_fault` event (with
  `CALLBACK_FLAG_EXTENDED_EVENTS`) and the third one in a Run ends it with
  `tool_loop`. This covers the diagnostic codes `instance_unavailable` (the
  instance was retired, for example after `MCP_EXCHANGE_FATAL`, or replaced),
  `indeterminate`, `auth_error` and `child_exit`. Before, every MCP failure
  read `recoverable: true`, so an unattended Run kept calling a retired
  instance until it was cancelled. `timeout`, `network_error`, `server_error`,
  `resource_limit` and protocol diagnostics stay recoverable, and a result the
  server marks `isError` is unchanged. The diagnostic JSON in `detail` (`code`,
  `phase`, `rpc_code`) is unchanged; the outer `code` of the four
  non-recoverable results changes from `other` to `capability_unsupported`
  (`instance_unavailable`, `auth_error`) or `io_error` (`indeterminate`,
  `child_exit`). This fix leaves the ABI layout unchanged (#1319).
- A Session whose model has a small input window can run. The local window
  check reserved at least 20,000 tokens for output, so a window of at most
  20,000 tokens (declared in `ModelProfileV1.max_input_tokens`, read from
  `models.toml` or listed by the provider) left no room for input: every Run
  ended with `STOP_API_ERROR` and a `context_window` model error before any
  request was sent. The reserve beyond the requested output is now at most
  half the window. Automatic compaction, whose threshold had a 32,000-token
  floor, now runs at the latest when a request reaches the local blocking
  limit instead of the Run stopping there; this also holds when a limit the
  server stated leaves less than about 35,000 tokens of input. This fix
  leaves the ABI layout unchanged (#1295).
- A provider rejection teaches the kernel a context limit only from a number
  the message states as the limit. A number that merely followed the words
  `context length`, such as the ID in `context length exceeded. Request ID:
  987654`, was read as the model's limit and stored under the state root for
  that endpoint and model. When it was below the real limit, every later
  Session there compacted or stopped early, and for a model with a declared
  `ModelProfileV1` the tool-result budget and `describe`'s `max_input_tokens`
  shrank with it, until another rejection replaced it. A wrong limit stored
  by an earlier version stays until then; deleting
  `<state root>/context_caps.json` clears it. `Input exceeds the context
  limit (N tokens)` is now read: it does not say whether N bounds the input
  or the input plus the output, so N less the request's output limit is
  learned. A model name of 129 to 256 bytes, which `ModelCapabilityV1`
  accepts, keeps its learned limit; before, every rejection on such a model
  was answered from scratch. This fix leaves the ABI layout unchanged
  (#1296).
- A Session with no `RuntimeSettingsV1.state_dir` keeps its per-Session files
  (tool-output artifacts, run journal, team, agents, memdir, user `AGENTS.md`)
  under `METACODES_HOME` when the process root was resolved from that variable,
  and under `<workspace_home>/.metacodes` otherwise (#1291). Before this change
  they went to `<workspace_home>/.metacodes` even with `METACODES_HOME` set. A
  `METACODES_HOME` that the process cannot resolve (a relative path, or a
  Windows verbatim path) refuses session creation and restore with
  `STATUS_INVALID_STATE`, and the message names `METACODES_HOME`; it no longer
  falls back silently.

### Migration

- **ABI v1 revision 34:** Rebuild against the updated header and SDK bindings
  (`METASK_AGENTCORE_ABI_REVISION == 34`). `RuntimeSettingsV1` grows from 120 to
  136 bytes by appending `sessions_dir` (`BytesViewV1` at offset 120). Update
  `RuntimeSettingsV1.struct_size` to `sizeof(metask_agentcore_runtime_settings_v1)`
  (`136`); a zero-filled `sessions_dir` resolves `METACODES_SESSIONS_DIR` and
  otherwise falls back to the resolved state root. A revision-33 library rejects
  a revision-34 Host at discovery and rejects a 136-byte `RuntimeSettingsV1`.
- **ABI v1 revision 33:** Rebuild against the updated header and SDK bindings
  (`METASK_AGENTCORE_ABI_REVISION == 33`). A revision-32 library rejects a
  revision-33 Host at discovery (and rejects non-zero `writer_product` as a
  reserved word). `RuntimeSettingsV1` stays 120 bytes and replaces
  `reserved[2]` at offset 104 with `writer_product` (a zero-filled
  `BytesViewV1` selects the default `"metacodes-agentcore"`). Handle the new
  status `METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED` (`36`) and
  transcript error `METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT` (`8`)
  with an upgrade prompt when opening or importing a session written by a newer
  `format_version`.
- ABI revision 32. Revision 31 shipped in 0.21.0 and 0.21.1, and a library
  of either rejects a revision-32 Host at discovery: `abi_revision` is 32 in
  the header (`METASK_AGENTCORE_ABI_REVISION`), the Zig, Rust, Python and Node
  bindings and the bundle manifest. Rebuild against the header, SDK and
  library of one revision-32 bundle and update the lock together.
- `SessionRestoreConfigV1` replaces `reserved[0]` with `run_control_flags`
  (u32, offset 32) and `reserved1` (u32, offset 36, zero); `reserved` is
  three words at offset 40. A revision-31 library rejects a nonzero
  `run_control_flags` as a nonzero reserved word. A Host that zeroes the
  struct keeps today's run controls. A Zig Host that writes the struct as a
  literal names `run_control_flags` and `reserved1` and gives `reserved`
  three words: `SessionRestoreConfigV1` has no field defaults.
- A recording restore (`initialize` with `restore_config` and
  `restore_transcript = 1`) can now answer `BUSY`: another process held the
  saved session's transcript lock past the retries. Nothing was written;
  retry later. It answers `LOGICAL_SESSION_CONFLICT`, naming the holder's
  process, when the session is open elsewhere (another process or Runtime
  holds its exclusive session lock), before it reads or writes the
  transcript; close the session there and retry. `STATUS_CHECKPOINT_SUPERSEDED` (35) is new: the saved
  transcript is neither the checkpoint's conversation nor a prefix of it,
  usually because the session went on after the checkpoint (more turns, a
  rewind and a turn, a compaction), or because its last record is incomplete
  or a record does not parse. The restore wrote nothing. Open the saved
  session instead (`session->create` with `saved_session_id`), or restore
  the checkpoint without recording (`restore_transcript = 0`), which leaves
  the transcript alone.
- The extension-profile Session table is 88 bytes and appends `abort_shell`
  at offset 80; `run_input_constrained` stays at offset 72, and discovery
  argument 1 still returns 72 bytes. A binding checks each optional Session
  slot against its own end offset (80 for `run_input_constrained`, 88 for
  `abort_shell`), not against the size of its own struct, and treats a null
  slot as unavailable.
- `ModelCapabilityV1`'s two reserved words are now `profile` (offset 24) and
  `reserved1` (offset 32). A Host that zero-fills the entry, or names
  `reserved` only to zero it, compiles against the new header by dropping that
  name; nothing else changes until it sets `profile`. A Host built against the
  `zogien/agent` fork's 0.20.0-fork.1 header uses the same layout, but that
  header says revision 31: it moves to a revision-32 bundle (header, SDK and
  library together) and keeps its code. A Host that kept `models.toml` empty
  so that its declarations would apply no longer needs to.
- A Host that starts with no chosen model binds the first offer whose
  `start_candidate` is true instead of the first offer, and reads a missing
  `start_candidate` as true. The compiled Metask
  Claude offers are no longer a start's model unless the user names one, or
  names the `anthropic` alias rather than `metask`.
- The extension-profile Session Control table is 176 bytes and appends
  `export_increment` at offset 168 after `rollback_for_retry` (160); discovery
  argument 1 still returns 144 bytes. A binding checks it against its own end
  offset (176), as for the Session table's optional slots. A restore of an
  incremental save (metadata, the committed message stream, then the 32-byte
  digest) takes `run_control_flags` like any other restore and continues the
  same message stream; a `rewind_to_user_message`, a compaction or changed
  limits since the last published save make the next `export_increment` a new
  baseline (`reused_bytes` 0), so a Host must not keep the old stream past it.
- A connector that answers `MCP_EXCHANGE_AUTH_ERROR`, `MCP_EXCHANGE_CHILD_EXIT`,
  `MCP_EXCHANGE_INDETERMINATE` or `MCP_EXCHANGE_FATAL` for a condition that
  clears by itself now ends the Run after the third such answer. Answer
  `MCP_EXCHANGE_TIMEOUT`, `MCP_EXCHANGE_NETWORK_ERROR` or
  `MCP_EXCHANGE_SERVER_ERROR` for a transient failure. A Host that restarts a
  server publishes the replacement through a catalog refresh or Apply (#1319).
- A Windows x64 Host fetches
  `metask-agentcore-<version>-x86_64-windows-msvc.zip` and names
  `x86_64-windows-msvc` as its lock's `target`; no `x86_64-windows-gnu` SDK
  archive is published from this release on. A Host that links
  `lib/metask_agentcore.lib` builds for the MSVC ABI: the Rust crate's build
  script refuses a Cargo `TARGET` other than `x86_64-pc-windows-msvc`, and
  the Zig package refuses a consumer that is not `x86_64-windows-msvc`. A
  Host that loads `lib/metask_agentcore.dll` keeps its code, and its process
  must be able to load `VCRUNTIME140.dll`: Python ships it, and another Host
  needs the Visual C++ Redistributable on the machine or its own copy of the
  DLL. An npm user keeps installing `@metask-labs/agentcore`; the Node
  process loads the same DLL, so the same requirement holds for it (#1341).
- A Host that sets `METACODES_HOME` and no `RuntimeSettingsV1.state_dir` finds
  its per-Session files under `METACODES_HOME` after this release. Files it
  wrote earlier under `<workspace_home>/.metacodes` are not read. To keep the
  old location, set `RuntimeSettingsV1.state_dir` to `<workspace_home>/.metacodes`.
- A Host whose `METACODES_HOME` is relative, or a Windows verbatim path, and
  that sets no `state_dir`, gets `STATUS_INVALID_STATE` from session creation
  and restore. Make the variable an absolute, plain path, or set `state_dir`.

## 0.21.1 — 2026-12-09

### Changed

- `packages/runner` adds `metacodes feedback send` and `export` subcommands
  reusing the core feedback and bundle implementation. The AgentCore C ABI
  is unchanged (ABI v1 revision 31).

### Fixed

- `0.21.0` was published as a GitHub Release without its npm packages because
  the release workflow's `npm-stage`, `publish` and `npm` jobs were skipped
  alongside the unrelated `tui-windows` job on `agentcore-v*` tags. This
  release republishes ABI revision 31 through the repaired release workflow so
  `@metask-labs/agentcore` and all five platform packages (including
  `@metask-labs/agentcore-win32-x64`) are published to npm.

## 0.21.0 — 2026-12-08

### Added

- `on_ui_request` may answer `METASK_AGENTCORE_UI_UNRENDERABLE` (4) with an
  empty response when the Host's frontend is connected but has declared that
  it does not render this kind of request. The model then reads that the
  frontend cannot render the question or the permission prompt and that the
  user never saw it, instead of the `METASK_AGENTCORE_UI_UNAVAILABLE` wording
  for a Host with no way to ask. The Session stays usable, and
  `permission_provenance` records the outcome as `unavailable`.
- The run policy adds `host_command`, the command name the user runs the
  Host by. Given, the Session's main system prompt carries the CLI's lines
  naming that command for help and for managing MCP servers; absent or empty,
  the prompt is unchanged. `set_run_policy` reports it, `null` when absent.
- A Session whose workspace is a git worktree of another checkout's
  repository can bind that checkout's Skill catalog (`bind_policy`); any other
  workspace's catalog is still refused. `set_run_policy` `configured_mcp`
  still requires the Session's workspace root to be the one the servers were
  connected for, another checkout of the same repository included.
- `session_control->update_permission_mode` is accepted during a Run, from any
  thread including the Run's callbacks, as the CLI's Shift+Tab is: the next
  Tool call the Run decides uses the new mode, under a new policy generation
  with the Session grants revoked; a call already decided finishes under its
  decision. It was `BUSY` during a Run.
- `describe` has a `context` object, `{"estimated_tokens","window_tokens","manual_compact_threshold"}`,
  and `CompactResultV1` reports `window_tokens` and `manual_compact_threshold`
  (from two reserved words; the struct stays 88 bytes). `session_compact`
  acts only past the threshold, half the model's input window, as the CLI's
  `/compact` does; below it the outcome is `COMPACT_NO_CHANGE` with no
  provider request. A Runtime reads the model windows from
  `<state root>/models.toml`, as the CLI does. After `set_model` moves to a
  model with a smaller window, the next Run compacts with the previous model
  before its first request when the context is past the new model's
  automatic threshold, as the CLI does; after `set_route` it compacts on the
  previous route with the previous credential. A Host no longer calls
  `compact` before `set_model` or `set_route`.
- `team->poll` takes a member's mail too: the lead's and other members' plain
  messages, the lead's first, as the input for the member's next Run, marked
  read; a Host polls an idle member and runs it when there is input. The lead
  may `SendMessage` (or `deliver_message`) to a name it has asked for and that
  has not joined yet; the member takes it once it joins.
- `mcp->connect_configured` takes `"mode":"auto"`, the CLI's per-request
  MCP follow-up for a Host to call before each Run: nothing changed returns
  at once; servers added or changed outside the working directories, and ones
  whose login is now stored, connect; ones added or changed inside them
  (`workspace_root`, `cwd`, `additional_directories`) wait for an explicit
  reconnect; removed ones are closed; a `tools/list_changed` server is listed
  again over its connection. The next Run of each Session is told, in the
  CLI's words, with the Host's `reconnect_command`.
- `SkillPolicyV1.granted_skill_states` (offset 24, from a reserved word; the
  struct stays 56 bytes): one `SKILL_STATE_*` per granted Skill, the CLI's
  `skillOverrides` states. `name_only` lists a Skill's name without its
  description, `user_invocable_only` hides it from the model and runs it only
  as `RUN_INPUT_SKILL`, `off` runs it neither way. Null keeps today's behavior.
- `SkillSourceV1.skill_namespace` (offset 48, from the last two reserved
  words; the struct stays 64 bytes): a namespaced source publishes its Skills
  as `<namespace>:<name>`, as the CLI names a plugin's Skills, so same-named
  Skills from different plugins and the Workspace coexist. Empty keeps today's
  names.
- `run_state` has a `waiting` phase and a `waiting_for` field (null outside
  it): a Run that waits before its first request for the Session's TinyKG
  probe says `waiting_for: "knowledge_graph"`, and `session_abort` ends that
  wait at once, the Run `aborted` with no request made.
- The Team table (48 bytes, Revision 31) adds `take_spawn`: the Host takes the
  lead's oldest pending spawn request and the kernel forgets it, so
  `describe` stops listing a teammate the Host already started, and a later
  request for that name is a new one. A spawn request carries `model`, the
  model `Task(model=…)` resolved to (null inherits the lead's).
- Permission responses `allow_tool` and `deny_tool` answer for the whole
  Tool: every later call of that Tool in the Session, the same Run and its
  background sub-agents included. A request lists them after the other
  responses when they may be given (built-in and Host Tools; `allow_tool`
  only where `allow_session` is offered). They echo no `rule_id`, survive
  `update_permission_rules` and `update_permission_mode`, and are not
  checkpointed. `deny_tool` holds under every mode; `allow_tool` ranks below
  explicit deny, Core safety, active Skill narrowing and explicit ask. The
  Zig protocol, Python (`allow_tool()`, `deny_tool()`) and Node
  (`allowTool()`, `denyTool()`) helpers speak them.
- ABI revision 31. The Transcript table grows from 40 to 48 bytes and appends
  `delete_session` (offset 40), which removes a saved session directory for
  `{"cwd","session_id"}` using the same strict 24-hex id validation as
  `read_messages`, refuses symlinks without following them, and rejects
  deletion of a session currently open in the Runtime with
  `LOGICAL_SESSION_CONFLICT` (`session_open`).
- The Transcript table grows to 56 bytes with `export_session` (offset 48),
  which writes a saved session's `transcript.jsonl`, `meta.json` and
  `spans.jsonl` into `{"cwd","session_id","dest_dir"}` with secrets masked,
  the bytes the CLI's `/bug` attaches, and returns each file's name, size and
  masked lines. It never replaces a file: a `dest_dir` that already holds one
  of the three names is refused as `dest_dir_occupied`.
- `transcript->import_session` takes the source `metacodes` with an optional
  `report_id`: it restores a `transcript.jsonl` that `export_session` or
  `/bug` wrote (and the `meta.json` beside it) as a new session with its
  compaction state, titled `[<report_id>] <title>`.
- `RunResultV1` (offsets 48/52), `CompactResultV1` (offsets 72/76) and
  `session_control->describe`'s `transcript` object report each transcript
  flush's outcome (`written`/`failed`) and error category
  (`permission_denied`, `no_space`, `path_not_found`, `path_too_long`,
  `lock_busy`, `out_of_memory`, `io_error`), covering `run_input`,
  `run_input_constrained`, `compact`, `rewind_to_user_message`,
  `rollback_for_retry`, `append_input`, `run_shell`, and `initialize`.

### Changed

- A saved Session (`persist_transcript = 1`) with a durable journal keeps the
  journal and its Run lease in the saved session's directory,
  `projects/<hash>/<session_id>/`, where the CLI and `metacodes -p` keep
  theirs, instead of `agentcore/sessions/<session_id>/`. Two processes running
  the same saved session now see each other's lease. A journal left at the
  old location is settled and renamed aside before the next Run.
- A Run lease another process holds refuses only that Run with `STATUS_BUSY`
  and the CLI's message naming that process's pid; the Session stays usable.
  It used to poison the Session.
- An inline Skill's body record now starts with `Base directory for this
  skill: <dir>` and a blank line, as the CLI's does, so relative paths in a
  Skill resolve.

### Fixed

- A Session whose `base_url` is the model gateway of the stored Metask
  sign-in (`<state root>/oauth/metask.json`) and whose credential is that
  sign-in's access token keeps it valid through a Run, as the CLI does. Before
  each model request, of the Session, its subagents and its tools alike, a
  token within two minutes of its expiry is renewed through the stored
  sign-in, and a pre-stream `401` whose error code is `token_expired`,
  `invalid_api_key` or `invalid_token` refreshes it once and replays the
  request. The renewed pair is saved to the store. This holds for a route
  given at `create` and for one given by `set_route`. A credential that is not
  the stored sign-in's token, such as a key the Host passed, is never replaced,
  and a Session on any other endpoint renews nothing. Before, the Session sent
  the token it was created with for the whole Run.

### Migration

- ABI revision 31. Revision 30 shipped in 0.19.0 and 0.20.0; a 0.20.0
  library rejects the new `SkillPolicyV1` and `SkillSourceV1` fields as
  nonzero reserved words, and its Team table is 8 bytes and its Transcript
  table 16 bytes shorter. A hand-written Transcript table declaration expects
  56 bytes and appends `delete_session` at offset 40 and `export_session` at
  offset 48. `RunResultV1` (72 bytes) and
  `CompactResultV1` (88 bytes) keep their sizes and replace reserved words
  with `transcript_outcome_code` and `transcript_error_code` (offsets 48/52 in
  `RunResultV1` and 72/76 in `CompactResultV1`, after `window_tokens` and
  `manual_compact_threshold` at offsets 56/64). A Host that
  fulfils spawn requests calls `take_spawn` for each one it starts instead of
  deduplicating `describe` itself. Rebuild against the header, SDK and library of one
  revision-31 bundle and update the lock together.
- Model-visible bytes change for inline Skills: the body record gains the
  base-directory line. A Host that compared or cached that record re-baselines
  it; nothing else changes.

## 0.20.0 — 2026-12-05

### Fixed

- 0.19.0 was never released. Its tag, `agentcore-v0.19.0`, is on a commit
  whose AgentCore inputs differ from what the ledger records for 0.19.0: a
  change merged between the cut and the merge of its release PR, so the
  release workflow refused to draft it. This release carries the changes
  listed under 0.19.0 together with the later ones; a Host moving from 0.18.0
  follows the 0.19.0 notes, migration included.

## 0.19.0 — 2026-12-05

### Added

- `PROVIDER_BEDROCK` (4): a Session, a restored one and `set_route` can use
  Amazon Bedrock with a Bedrock API key, as the CLI does. The Python and Node
  clients take `provider="bedrock"` and read `AWS_BEARER_TOKEN_BEDROCK`.
- The run policy takes `request_overrides` (`temperature`, `top_p`,
  `max_tokens`, `prompt_cache_key`, `parallel_tool_calls`,
  `response_format`), the CLI's request parameter flags.
- `set_route` takes `auth_scheme` and `dialect`: a route's credential can be
  presented in a named header and its vendor dialect declared; a request
  without them is unchanged. `buffer_release` zeroes what it frees.

- Agent job list, describe and cancel project the registry's bounded
  `current_tool` and `current_tool_input` snapshots. New libraries distinguish
  known empty strings from fields missing in old libraries; SDK consumers
  preserve missing fields as unknown. Finished jobs retain their last action.

- The Session Control table (168 bytes in the negotiated extension profile)
  adds optional `initialize`, `export_state` and `rollback_for_retry` slots;
  the last is `/retry`'s history step (keep the last user record, drop what
  follows) before a `RUN_INPUT_CONTINUE_HISTORY` Run. A strict, independent
  48-byte initialization descriptor reuses creation/restoration and accepts a
  complete canonical Goal document. Full-state export preserves raw history
  and compact/rewind positions in schema 2; optional restored recording binds
  that state to the existing transcript service. Default discovery keeps the
  144-byte Control table, the original restore config stays 64 bytes, and
  default restore still writes no transcript. Schema-1 exports remain unchanged
  and cannot be used to bind recording because their hidden history is absent.

- Revision 30 optional `session.run_input_constrained` tail and independent
  72-byte constraints descriptor: Run-local gate overlays, tool ceilings and a
  leased request-boundary callback inherited by background children. Zig, Rust,
  Python and Node own the callback context; Node adds asynchronous stop/close.

- Revision 30 admits `ListMcpResourcesTool` and `ReadMcpResourceTool` through
  `builtin_tools` and `allowed_tools`. Host-connector Sessions read resources
  only from selected MCP servers, using the shared CLI implementation.

- Python `Session(new_session_id=...)` and Node `SessionOptions.newSessionId`
  pass the Host's chosen id to `SessionCreateConfigV1.new_session_id`; an empty
  string keeps generated ids, and persistence remains off in these wrappers.
- Bundles include the same-commit headless runner with the release layout,
  validated TinyKG client/daemon and receipts, licenses, and the existing
  BusyBox runtime on Linux/Windows. These payloads are covered by the
  manifest, source-free consumer checks and archive digest.

- Zig SDK provider and MCP refusal decoders expose typed reason enums and
  diagnostic fields. Unknown reasons fail decoding; wire JSON and ABI revision
  are unchanged.
- Metask completion now shares transactional storage and byte-preserving rollback
  with the runner. The optional `complete_login` JSON `action` (`store`, `finish`,
  `rollback`) lets a host bind its session before revoking the previous one;
  omitting it preserves single-call completion. No C layout or revision change.
  Auth-file symlinks keep their target and link on rollback. A delayed rollback
  or finish refuses superseded credentials with `SignInChanged`, preserving a
  later key login, token import or logout.

- `RuntimeConfigV1.progress_updates` (offset 80, Revision 30, #1046): 1 sends
  a Run whose tool rounds stay silent the bounded progress-update reminder;
  0, the default, never does. Other values are `INVALID_ARGUMENT`.
- `RuntimeConfigV1.settings` (offset 88, Revision 30) points at a nullable
  `RuntimeSettingsV1` (120 bytes): log level, module filter, log file and
  stderr policy, state root, model prices (`ModelPriceV1`, 72 bytes), install
  layout and SIGPIPE policy. The library applies them to its own process state
  on the first `runtime->create` that passes them and writes one
  `runtime settings applied` info line; a later create may pass equal settings,
  different ones are `INVALID_ARGUMENT`.
- The Runtime table (40 bytes, Revision 30) ends with `lock_process_spawn` and
  `unlock_process_spawn`: the library's process-wide child-process serial
  lock, which a Host takes while it creates its own children's pipes or
  inheritable handles so neither side forks into the other's window. The Zig
  SDK exposes them as `RuntimeApi.lockProcessSpawn`/`unlockProcessSpawn`,
  Rust as `RuntimeApi::lock_process_spawn`/`unlock_process_spawn`. The
  library's Windows stdin pipe names now include the address of their
  counter, so two copies of `base` in one process never collide.
- The Auth table (80 bytes, Revision 30), the root's eighth: `status`,
  `begin_login`, `poll_login`, `submit_login_input`, `complete_login`,
  `cancel_login`, `release_login`, `logout` and `import_token_response` sign
  the user in to Metask or another provider (browser with PKCE, device code,
  or a pasted key), report what the state root stores and sign out, with JSON
  requests and results that never carry a secret. A sign-in runs on a library
  thread behind a `metask_agentcore_login` handle the Host polls. `status`
  says how each provider signs in (`oauth`, `key_grant`, `key_setup` with its
  key pages) and what the provider said about a stored key; a sign-in the
  provider's declaration cannot start is `failed` at once with the reason in
  `failure`; `check` false stores a pasted key unchecked, `paste_prompt` adds
  the paste prompt to the transcript, and a key-grant provider's
  `device_code` waits for the code shown at `verification_uri`. A Metask
  sign-in lists its models in `models`, names a failure's `failure_step`,
  takes `timeout_ms`, `progress`, a token response (`token_response`) or a
  key (`api_key`), and `complete_login` without a model stores the session
  alone; its refusals name the `error` and `step`.
  `MAX_AUTH_REQUEST_BYTES_V1` (4 KiB) bounds a request. The Zig SDK exposes it
  as `Api.auth()`, Rust as `Api::auth()`.
- The Provider table (56 bytes, Revision 30), the root's ninth: `list`,
  `describe`, `add_custom`, `remove_custom`, `set_default` and `probe` list the
  providers the state root offers, add, change and remove the user's own
  (`custom_providers` in `config.json`, with the key), store the `/model`
  default and ask an endpoint which models it serves, with JSON requests and
  results that never carry a key; `sdk/fixtures/agentcore-json-tables-v1.json` holds
  their schema. A provider is named by its id. A write that passes
  `expected_revision` returns the new status `CONFIG_CONFLICT` (34) when
  `config.json` moved past it, and writes nothing.
  `MAX_JSON_REQUEST_BYTES_V1` (64 KiB) bounds a request of this and the
  tables below. The Zig SDK exposes it as `Api.provider()`, Rust as
  `Api::provider()`.
- The Models table (40 bytes, Revision 30), the root's tenth:
  `list_offers` lists the model offers of the state root's catalog (filter by
  provider, search, protocol or capability, paged; `refresh` asks Metask's
  gateway first), `validate_selection` checks a model and reasoning effort as
  a commit would, `resolve_selection` turns what a user typed (an offer id,
  `provider/model`, a model id or a tier name) into offers, and `usage_quota`
  reads a Codex usage refusal. The Zig SDK exposes it as `Api.models()`, Rust
  as `Api::models()`.
- The Agents table (16 bytes, Revision 30), the root's eleventh: `list`
  names the built-in, user and project agents with their origin.
- The MCP table (112 bytes, Revision 30) adds `list_configuration`,
  `edit_configuration` (`metacodes mcp add`/`remove` on `config.json`),
  `begin_login`, `poll_login`, `submit_login_input`, `cancel_login`,
  `release_login` (an MCP server's OAuth login behind a
  `metask_agentcore_mcp_login` handle the Host polls) and `logout`; the
  header names the tool-name prefix and separator
  (`METASK_AGENTCORE_MCP_TOOL_PREFIX`, `METASK_AGENTCORE_MCP_TOOL_SEPARATOR`).
  `connect_configured` connects the servers of the configuration files as
  the CLI does at start; `describe` reports their progress and outcome under
  `configured`, and the run policy `configured_mcp` offers their tools to a
  Session with the CLI's names. The Zig SDK exposes it as
  `McpApi.connectConfigured`, Rust as `McpApi::connect_configured`.
  Subsequent calls reread and retry configuration; optional `server` forces a
  named reconnect, and a concurrent connect is `BUSY`. Runs and background
  agents retain connection snapshots until they finish. Session grants bind
  to the endpoint and schema, and checkpoint restore invalidates configured
  MCP grants.
- The Skill table (40 bytes, Revision 30) adds `set_overrides`, Claude Code's
  per-Skill visibility in the project's local settings. Each Skill catalog
  descriptor entry now carries `argument_hint` and `user_invocable`, which a
  Host's `/` completion needs.
- The Transcript table (40 bytes, Revision 30), the root's twelfth:
  `list_sessions`, `resolve_session_id` and `read_messages` list the sessions
  saved for a working directory, resolve an id prefix as `--resume` does and
  read a session's messages a page at a time, each text block marked
  `host_injected` when the Host or the harness added it; `import_session`
  saves a Claude Code, Codex, WorkBuddy or DSH session file as a new session
  of the directory. The Zig SDK exposes it as `Api.transcript()`, Rust as
  `Api::transcript()`.
- `SessionCreateConfigV1.persist_transcript` (offset 40, Revision 30): 1 saves
  the Session's conversation where `transcript` lists it and the CLI resumes
  it. `saved_session_id` (offset 48) opens a saved session, the CLI's, a
  Host's or an imported one, and continues it. Both take the last three
  reserved words; a Host that zeroes the config keeps today's behavior.
  `new_session_id` (offset 64, making the config 80 bytes) creates a fresh
  Session under the Host's id; with persistence enabled, an id with a saved
  transcript is refused. Once no live Session holds that id, exactly one of
  the two succeeds.
- `jobs.stop_all` stops and joins background work while keeping the Session,
  conversation, local task ledger and job records readable until destroy. It
  appends a status-only slot at offset 48; the Jobs table is now 56 bytes.
  It is idle-only, idempotent and also permits cleanup after a poisoned Run.
  Zig exposes `stopAll`, Rust `stop_all`, Python `stop_background_work`, and
  Node `stopBackgroundWork`.
- The Jobs table (56 bytes, Revision 30), the root's thirteenth: `list`,
  `describe` and `cancel` take the Session handle and list, read the output
  of and stop its background shell commands and cron jobs; `take_due` hands
  the Host the cron prompts due now, to run as Runs. Naming a cron tool in
  `builtin_tools` admits `CronCreate`, `CronDelete`, `CronList` and
  `ScheduleWakeup`; `list` returns a
  `revision` and, given the last one in `if_changed_from`, says whether
  anything changed. The Zig SDK exposes it as `Api.jobs()`, Rust as
  `Api::jobs()`. `list_tasks` takes `{}` and returns the Session's local task
  ledger with progress, claim and completion metadata. It is safe during a Run
  and from its callbacks, and is exposed by all four SDKs. Python and Node also
  accept explicit selections of `TaskCreate`, `TaskUpdate`, `TaskList`,
  `TaskGet` and `TaskStop`.
- `TaskUpdate` copies updated text fields into the task store's allocator
  under its lock. A tool worker's temporary arena no longer owns the task's
  subject, description, activity or owner, so later ledger reads and Runs
  retain the values after that worker returns. The existing move-based
  `TaskStore.update` entry keeps its ownership contract.
- The Kg table (32 bytes, Revision 30), the root's fourteenth: `status`,
  `plan_view` and `sync` report the project's TinyKG with the reason and fix
  when it cannot be reached, render its plan and re-import auto-memory, as
  `/kg`, `/kg plan` and `/kg sync` do. The Zig SDK exposes it as `Api.kg()`,
  Rust as `Api::kg()`.
- The Revision 30 Team table (40 bytes) adds `deliver_message`, which sends a
  teammate mail the way `SendMessage` does, and `read_inbox`, which reads a
  Session's unread mail without taking it.
- `metask_agentcore_session_json_request_fn_v1` is the slot type of the Jobs
  table and the new Team slots: a JSON request on a Session handle.
- A Runtime may name `KgRemember`, `KgRecall`, `KgContext` and
  `FormalAuditTask` in `builtin_tools`; a Session that selects one opens the
  project's knowledge graph (it starts no TinyKG service) and its Runs carry
  the graph's summary, the auto-memory index and recalled memories.
- The run policy adds `session_start_date` (the Session's start date in the
  first message and a notice on a later day, as the CLI does; no `currentDate`
  block per Run), `defer_mcp_tools` (MCP tools beyond 30 deferred behind
  `ToolSearch` and `CallTool`, which a Runtime may now name), and `harnessmm`,
  `rsi` and `rsi_policy` (the CLI's `--harnessmm`, `--rsi`, `--rsi-policy`).
- A Session that offers `Task`, `Agent` or `TaskBatch` loads the CLI's custom
  agents; its system prompt lists them under `# Available subagents` and
  `subagent_type` names one.
- A Runtime may name `ApplyPatch`, `NotebookEdit`, `Monitor`, `CodeMap` and
  `FindSymbol` in `builtin_tools`. `ApplyPatch` asks for each file it writes as
  `Write`; a Session that selects `CodeMap` or `FindSymbol` runs its own
  language-server service.
- `RuntimeSettingsV1.telemetry_code` (offset 84, the former `reserved0`):
  `TELEMETRY_ON` records each Run's spans in a persisted Session's transcript
  directory and starts the `OTEL_*` exporter, as the CLI does; `TELEMETRY_OFF`
  (0) records nothing. `RuntimeSettingsV1.kg_service_executable` (offset 88,
  taking the first 16 bytes of `reserved`, which is now `reserved[2]` at 104):
  an absolute executable a Session starts the TinyKG service with
  (`<exe> --state-dir <root> kgd`); empty starts none. The struct stays 120
  bytes.
- The run policy adds `project_instructions` (the `CLAUDE.md` chain in the
  first message, off by default) and `model_tiers` (what `low`, `mid` and
  `high` name for a sub-agent; null keeps the parent's model).
- A Session whose `base_url` is under the Metask model gateway appends each
  request to the Metask ledger, as a Metask CLI session does.
- A Runtime may name `Task`, `Agent`, `TaskBatch`, `TaskOutput`, `TaskStop`,
  `TaskCreate`, `TaskGet`, `TaskList` and `TaskUpdate` in `builtin_tools`; the
  Session runs sub-agents on its own route and credential and keeps a task
  ledger. The `jobs` table lists, describes and cancels background sub-agents
  as kind `agent`. The run policy adds `background_job_notifications` (off by
  default). A background or `TaskBatch` sub-agent never calls
  `on_ui_request`; a tool call it would have to ask about is denied. While a
  background sub-agent runs, `set_model`, changing the route,
  `update_permission_rules` and `reload_hooks` are BUSY.
- Session callbacks append `flags` at offset 72 and are now 88 bytes.
  `CALLBACK_FLAG_DIAGNOSTIC_EVENTS` and `CALLBACK_FLAG_EXTENDED_EVENTS` opt into
  diagnostics and extended observations independently. Zero preserves the
  existing event kinds and bytes. The public event DTOs include all CoreEvent
  kinds, with wire-compatible payloads; `stream_done` keeps its legacy `{}`.
  Python and Node expose two boolean Session options for the flags.
- Session callbacks append optional `on_pending_input` at offset 80. It peeks
  at Host input during the synchronous Run's job wait, without a lifecycle
  lock. Return 0/1; any other value is a fatal callback failure. It neither
  consumes commands nor counts adoption. Python and Node expose synchronous
  boolean probes carrying Session/Run identity, with the default unset.
- The original 144-byte Session Control prefix adds `append_input` at
  offset 136 for one idle text/multimodal user record, with ordinary validation,
  image capability checks, budget admission and optional transcript saving.
  `RUN_INPUT_CONTINUE_HISTORY` (5) runs existing history without appending input,
  using the ordinary Run pipeline. Empty/uncontinuable history is refused
  before admission without poisoning or consuming an ID. Python/Node add
  append/continue methods and bindings for the existing run-policy setter.
  Successful shell records are saved after budget acceptance; rejected records
  are removed before saving. Shared Writer I/O failures retain warning/repair
  semantics; paged transcript reads may lag until the next successful repair.
- The original 144-byte Session Control prefix adds `poll_events`
  at offset 128. The Host pumps it while idle to receive completed-agent and
  coalesced task-ledger observations. Idle observations pass a null RunContext;
  mode changes emit during the mode mutation. A rejected observation poisons
  the Session and fails the mutation or poll after any mode publication.
- The original 144-byte Session Control prefix adds `set_run_policy`
  (the check gate, isolated verifier, learning turn, test-integrity, stall and
  delivery-cadence gates and a cost budget for every later Run),
  `reload_hooks` (the project's and user's Claude Code hooks, off until the
  Host calls it), `set_reasoning_effort`, `set_route` (provider, protocol,
  endpoint, credential and model at once, keeping the conversation, task
  ledger, grants and background jobs) and `set_additional_directories`.
- `SessionCreateConfigV1.run_control_flags` (offset 44, the former
  `reserved1`): `RUN_CONTROL_RECORD_ABANDONED` closes a Run whose process
  died as abandoned and goes on, with its description in `describe`'s
  `run_control.abandoned_notice`; `RUN_CONTROL_ENFORCE_PROJECT_RULES` gates
  Runs by the project's rule bundle. Either needs a durable Run journal.
- The Session table (80 bytes, Revision 30) adds `run_shell` (the CLI's
  `!command`, recorded in the Conversation) and `request_background` (ends the
  named Run at its next turn).
- New stop reasons `STOP_BUDGET` (9) and `STOP_BACKGROUNDED` (10); a Run that
  ends with either leaves the Session usable.
- Permission requests carry `hard_to_undo`. The header names the
  AskUserQuestion limit and chat answer (`MAX_ASK_QUESTIONS_V1`,
  `ASK_CHAT_SENTINEL`, `ASK_CHAT_SENTINEL_BYTES`). `describe` reports
  `run_control` (`project_rules`, `abandoned_run`).
- The original Teamwork table (40 bytes, Revision 30), the root's fifteenth:
  `snapshot` reads a Teamwork run's state as `metacodes teamwork status`
  prints it; `prepare`, `interview` and `start` take a Session through the
  CLI's `/teamwork` steps (draft, approve or reject, start in the
  background), and the Session owns the started run. The Zig SDK exposes it as `Api.teamwork()`, Rust as
  `Api::teamwork()`.
- `sdk/fixtures/agentcore-json-tables-v1.json` holds one result of every slot
  of these tables and the fields of every refusal.
- The Provider table's `add_custom` dry run reports `max_models` and the
  dialect each requested model's name implies (`inferred_dialects`); the MCP
  table's requests take a `cwd` beside `workspace_root`, `list_configuration`
  reports each server's `credentials` and stored `login`, an MCP login's
  `transcript` carries the paste prompt and a refused paste's reason, and
  `config_invalid` names its `cause`. `metacodes providers` and `metacodes
  mcp` go through these tables.
- The header names each permission mode's spellings; the Zig SDK's
  `PermissionMode` (`parseName`, `canonicalName`, `fromCode`), Python's
  `permission_mode_code`, Node's `permissionModeCode` and Rust's
  `permission_mode_code` parse them.

### Changed

- AgentCore is released on its own, under `agentcore-vX.Y.Z` tags: the GitHub
  release of that tag carries the `metask-agentcore-X.Y.Z-*` archives (the C ABI
  library, `metask/agentcore.h`, the Zig and Rust bindings), the Python wheels
  and the Node packages, and the metacodes `X.Y.Z` releases no longer do.
  `agentcore_release.py lock --version` and `fetch-bundle` find each version
  at the tag the ledger names, so a lock on 0.13.0 to 0.18.0 keeps working.
- Python and Node Session creation and mode updates accept the canonical,
  underscore, hyphenated and historical names their public permission lookup
  accepts, preserving `full_access`. Shared permission cases cover all SDKs,
  and Python's constants and ctypes layouts are checked against the ABI snapshot.

- ABI revision 30. `RuntimeConfigV1.preview` is a set of `PREVIEW_*` bits,
  one per preview feature (`EXECUTE_CODE` 1, `TEAMWORK` 2, `COMMENT_GUARD` 4,
  `BACKGROUND_WATCHDOG` 8, `MONITOR_EVENTS` 16, `PREVIEW_ALL` 31), instead of
  0 or 1 for every feature. A bit outside `PREVIEW_ALL` is
  `INVALID_ARGUMENT`. Python `Runtime(preview=True)` and Node.js
  `new Runtime({preview: true})` still enable every feature.

### Fixed

- Native bundle creation accepts a relative installation prefix, including
  the macOS static-library repack and source-free consumer checks.

- `session_control.describe`, `goal.get` and `team.describe` can read an idle
  Session while a background shell is running. The reads leave the job running;
  checkpoint export still returns
  `BUSY` until the job finishes or is stopped. Active foreground operations and
  provider cancellation retain their existing admission checks.

- An explicit `RuntimeSettingsV1.state_dir` now also selects the Session
  workspace's state root. Team files and workspace-scoped durable stores no
  longer fall back to `workspace_home/.metacodes` when that override is set.
  New and restored Sessions share the fix; C layouts and revision are unchanged.

### Migration

- Request the explicit extension discovery profile and probe the optional
  Control tail before using `initialize` or `export_state`. Hosts that bind
  restored recording must save with `export_state`; the original projected
  export lacks hidden history and is refused for this purpose. Supply canonical
  Goal state after converting old product files, keeping file formats in the
  Host. Default discovery and non-recording restore remain compatible.

- Discover `run_input_constrained` only when the Session table has 80 bytes;
  its required prefix remains 72. Existing RunOptions (40) and callbacks (88)
  are unchanged. Existing calls keep their defaults. Node Hosts using leased
  background request callbacks must await asynchronous stop/close before
  closing the Runtime. No Host source enum or default entry switches.

- Configuration MCP is opt-in and cannot be combined with a catalog MCP
  selection or used from a different workspace. `connect_configured` accepts
  repeated calls and optional `server`; pending work returns `BUSY`.
  Sessions in one Runtime share server state. Checkpoint restore invalidates
  configured MCP grants before the Host reconnects and enables the policy.
  Worktree tools now switch only their Session's root. Background and
  `TaskBatch` approvals still fail closed, and Teamwork interviews still
  require waiting for their return; neither difference is an asynchronous UI
  or cancellation API.
- Resource tools need no new C layout or SDK method: name them in the existing
  tool lists and select an MCP tool from each catalog server they may reach.
  A direct call to an unoffered tool, including `Write` when only `ApplyPatch`
  is offered, now returns `unknown_tool` without asking the Host.
- A Host using `RuntimeSettingsV1.state_dir` needs no new field; its Session
  workspace now writes state below that directory too.

- Existing `complete_login` callers need no change. A Host that needs live-session
  rollback may use `action: "store"`, bind its session, then explicitly finish or
  roll back the pending login.
- Pin the revision-30 library, manifest, header and SDK together; a
  revision-29 consumer is refused at discovery.
- A hand-written Session callback descriptor expects 88 bytes and appends
  `flags` at offset 72. Leave it zero for the existing event set; idle extended
  observations use a null RunContext. The Session Control table appends
  `poll_events` at offset 128 and `append_input` at offset 136. The optional
  `on_pending_input` callback at offset 80 defaults to null. Continue-history
  input kind 5 carries no payload or context blocks.
- A hand-written `SessionCreateConfigV1` expects 80 bytes and the
  `new_session_id` view at offset 64; leave it empty to generate an id.
- A hand-written Jobs table declaration appends `list_tasks` at offset 40,
  `stop_all` at offset 48, and
  expects 56 bytes with all six slots non-null. The library returns an owned
  JSON task snapshot; release it with `buffer_release` as for the other calls.
- Initialize `RuntimeConfigV1.progress_updates` to 0 and `settings` to null
  (or zero the struct) unless you use them; `RuntimeConfigV1` keeps its 96
  bytes and has no reserved word left.
- A Session that names `Task`, `Agent` or `TaskBatch` now lists the custom
  agents under `# Available subagents` in its system prompt, as the CLI does.
  A Host that already names them sees that section added once on upgrading;
  it does not change within a Session, so the prompt cache holds across the
  Session's Runs. There is no switch to leave it out.
- A Windows consumer of the static library links `ws2_32` too: the sign-in's
  loopback callback server uses Winsock. The manifest's
  `link.system_libraries` lists it, so a build that reads them (the Zig SDK's
  `build.zig`, the Rust crate) needs no change.
- A hand-written root validator expects 144 bytes, a non-null 80-byte `auth`
  table at offset 80 with all nine slots, a 56-byte `provider` table at 88
  with all six, a 40-byte `models` table at 96, a 16-byte `agents` table at
  104, 32-byte `transcript`, `jobs` and `kg` tables at 112, 120 and 128 with
  three slots each and a 16-byte `teamwork` table at 136, a 72-byte Session
  table with eight slots, a 104-byte Session Control table with twelve, a
  112-byte MCP table with thirteen slots, a 40-byte Skill table with four and a
  104, a 40-byte `transcript` table at 112, a 48-byte `jobs` table at 120,
  104, a 40-byte `transcript` table at 112, a 56-byte `jobs` table at 120,
  a 32-byte `kg` table at 128 and a 40-byte `teamwork` table at 136, a 72-byte Session
  table with eight slots, a 144-byte Session Control table with seventeen, a
  104-byte MCP table with twelve slots, a 40-byte Skill table with four and a
  40-byte Team table with four; the header's
  `metask_agentcore_api_v1_is_compatible` and every SDK do so already.
- A Host that switches exhaustively over stop reasons adds `budget` (9) and
  `backgrounded` (10); one that decodes `describe` strictly accepts
  `run_control`, and one that decodes permission requests strictly accepts
  `hard_to_undo`.
- A consumer that decodes the Skill catalog descriptor strictly accepts the
  new `argument_hint` and `user_invocable` fields; the Zig SDK's
  `SkillDescriptor` has them.
- A Host that maps status codes to names adds `CONFIG_CONFLICT` (34).
- A hand-written Runtime table or validator expects 40 bytes and the two
  lock slots; the header's `metask_agentcore_api_v1_is_compatible` and every
  SDK do so already.
- A Host that set `preview = 1` to enable every preview feature sets
  `METASK_AGENTCORE_PREVIEW_ALL`; `1` now enables only `ExecuteCode`.
- A Host that set the library's state root, log or prices through the
  environment keeps working; one that links the library beside its own copy
  of `packages/base` passes them in `RuntimeSettingsV1` instead.

## 0.18.0 — 2026-12-01

### Fixed

- No change a Host can see. `JobRegistry.stopWithGrace` now completes its
  synchronous `TERM` → grace wait → `forceKillAndReap` sequence without
  publishing `kill_at_ms` to the background deadline sweeper, eliminating a
  race that could intermittently drop `.time_limit` exit events. ABI
  revision 29 is unchanged.

## 0.17.0 — 2026-11-28

### Changed

- No change a Host can see. The inputs moved for configured model prices:
  `pricing.effectiveRates` (a table installed with
  `pricing.installConfigured`, else the built-in rates) now feeds the
  session, evaluation, isolated-verifier and Teamwork cost meters. Only the
  CLI App installs a table, from `config.json` `model_prices`; without one
  every rate is the built-in one, as before.
- No change a Host can see. The inputs moved for Teamwork progress (#524):
  a Zig host's `teamwork_runtime.Deps.observer` gets every seat status and
  phase change with a `teamwork_progress.Snapshot`, and `metacodes teamwork
  run|resume --events` writes `teamwork.snapshot` / `teamwork.event` wire
  lines. ABI revision 29 has no teamwork entry point and carries none of
  these events.
- No change a Host can see. The inputs moved for Teamwork parallel
  candidates (#525): `teamwork_judge` joins the library's Zig exports, and a
  Zig host's `teamwork_runtime.Run.runCandidates` runs the configured
  candidates and the judge. ABI revision 29 has no teamwork entry point.
- No change a Host can see. The inputs moved for the Teamwork launched
  Manager (#545): a Zig host's `teamwork_runtime.BudgetSnapshot` gains
  `held_usd` and `manager`, `Deps.manager_outside_ledger` marks a run served
  to an MCP client, and `teamwork_ledger.Ledger.hold` keeps a concurrent
  seat's allowance. ABI revision 29 has no teamwork entry point.

## 0.16.0 — 2026-11-20

### Changed

- The Teamwork CLI/Manager consumer fixture explicitly opts in with `--preview`;
  saved root `preview: true` is equivalent and `--no-preview` overrides it.
  Direct Zig Teamwork hosts supply current `Deps.preview` separately from saved
  run data. Task approval and budget remain required. This integration adds no
  ABI field or offset beyond the shared revision-29 preview setting below.
- ABI revision 29 adds `RuntimeConfigV1.preview` at offset 72 (0 or 1,
  default 0), consuming one reserved word without changing the 96-byte struct.
  Preview built-ins are excluded unless enabled; selecting `ExecuteCode`
  without opt-in returns `INVALID_ARGUMENT`. Python `Runtime(preview=True)`
  and Node.js `new Runtime({preview: true})` enable JavaScript orchestration.

- An explicit Skill invocation Run (`RUN_INPUT_SKILL`, `session->run_skill`)
  takes `RunOptionsV1.context_blocks` (#534). It used to refuse any block with
  `INVALID_ARGUMENT` ("context blocks are not accepted with SkillInvocation
  input"). The blocks are validated as for a Text Run and rendered into the
  same `<system-reminder>` text part, which leads the Skill's invocation
  record, so the Skill's first request carries them before the Skill body; a
  `context: fork` Skill's child gets them leading its one user record, before
  the body. The Session Conversation and its checkpoints keep them, as for a
  Text Run. The time context now applies to a Skill invocation too: under the
  default `TIME_CONTEXT_SYSTEM` its first request names the date, and
  `TIME_CONTEXT_UTC_OFFSET`, once refused for it, is accepted. ABI revision 28
  is unchanged: no struct, slot or status moves, and input that used to be
  refused is now accepted.

- No change a Host can see. The inputs moved for the Zig `SessionHost`'s model
  resolution and submission journal (#445: tier names and the provider guard
  through `Options.models`, `config_changed` lines, a worded
  `message_rejected`), which the main project's daemon and network Hosts use
  and ABI revision 28 does not expose; the CLI's `/model` and the daemon's
  messages now share that rule (`api/model_availability.zig`).
- No change a Host can see. The Zig `SessionHost` now journals
  `config_changed` for its accepted configuration commands, as the daemon's
  config sink does (#445); ABI revision 28 does not expose `SessionHost`.
- No change a Host can see. The Zig `RuntimeConfig.enable_cron` admits the
  cron tools into a Zig Runtime, and the Zig `SessionHost` fires their
  prompts as Runs (#445); `RuntimeConfigV1` has no such flag, and the cron
  tools stay out of the tools an ABI Runtime admits.
- No change a Host can see. The Zig `SessionHost` reports a Session's cron
  jobs in its `Snapshot`, cancels them by command, and keeps fired cron
  prompts within `max_queued` (#493); ABI revision 28 exposes neither
  `SessionHost` nor the cron tools.
- No change a Host can see. The Zig `SessionConfig.run_control` gives an
  embedded Session's Runs the daemon's project rule gate and abandoned-Run
  policy (#445); `SessionConfigV1` has no such field, and an ABI Session's
  Runs open the journal as before.
- No change a Host can see. The Zig `SessionHost` takes a `set_route`
  command that moves a Session onto another provider route (the new Zig
  `AgentSession.setRoute`) and journals it as `config_changed{route}` (issue
  #16, #445); ABI revision 28 exposes neither `SessionHost` nor `setRoute`,
  and an ABI Session's `auth_scheme` is now copied at create with the same
  bytes on the wire.
- No change a Host can see. A Zig `SessionHost` member opened through
  `InheritLead` now decides each tool call with its lead's current
  permission rules and directories (#445,
  `AgentSession.inheritPermissions`); ABI revision 28 exposes neither
  `SessionHost` nor that call, and an ABI Session's
  `update_permission_rules` never meets `PermissionsInherited`.
- No change a Host can see. The Zig `SessionHost.setModelCatalog` replaces
  the catalog `Options.models` resolves model names against while the Host
  runs (#445); ABI revision 28 exposes neither `SessionHost` nor
  `ModelPolicy`.
- No change a Host can see. A Zig Session whose `run_control` enforces
  project rules now fails only the Run those rules refuse, leaving the
  Session idle instead of poisoned, as the daemon does (#445);
  `SessionConfigV1` has no `run_control`, so an ABI Session never opens the
  gate.
- No change a Host can see. A Zig `SessionHost` whose project rules refuse
  the resumption of a suspended Run now keeps the suspension and announces
  its request again under the same id instead of poisoning the Session
  (#445); ABI revision 28 exposes neither `SessionHost` nor `run_control`.

### Fixed

- A Session idling in `Open.Idle` after a streaming Run costs far less on
  Windows (#503): about 4 MB of private commit and 2 threads instead of about
  50 MB and 3. Each of its threads used to commit Zig's 16 MiB default stack;
  the provider's connection workers now commit 2 MiB each, and the stream
  liveness monitor exits while no request is in flight and starts again with
  the next one. Nothing changes in the ABI, and a Host needs no new
  configuration; closing a Session still releases everything it held.
- A `model_error` for a non-2xx answer whose body reached the provider client
  in more than one read (several chunks, or a `Content-Length` body whose bytes
  came in apart) now carries what the provider said (#565). The body used to be
  read scrambled, each later piece over the start of what had been read, and
  `message` and `code` were taken from that text; a context-limit message cut
  up that way could also miss `context_window`. No ABI change.
- A tool call whose arguments name a key twice (#494), such as `Grep` with
  `"-i"` twice or `Read` with `file_path` twice, no longer ends as
  `permission_denied` (`safety`, `recoverable: false`) in every permission
  mode. It runs nothing and its result is `invalid_args` (`user_error`,
  `recoverable: true`), as are arguments that are not one JSON object; the
  Host's permission callback is not called for it. Whitespace around a
  colon (`"path" : "target.ts"`) now names the same argument for the tool
  as for the permission check: `Grep` searched the whole Workspace for
  that spelling. A key that appears only inside another value, or inside
  an escaped key, is no longer read as a built-in tool's argument, so a
  `Write`/`Edit` call spelled that way now gets the `file_target`
  candidate for the file it really writes.
- A Run on `kimi-for-coding` (the Kimi Code subscription's K2.8 Preview) over
  the OpenAI chat wire sends the thinking parameter Kimi Code documents
  (#487): an active reasoning effort goes out as the top-level
  `reasoning_effort` in Kimi's `low` / `high` / `max`, and no effort, `none`
  or `minimal` sends nothing, so the server's own default applies. It used to
  send K2.7-code's `"thinking":{"type":"enabled","keep":"all"}` and no
  effort. `kimi-for-coding-highspeed` and the Moonshot open platform's
  models send the bytes they did. No ABI change.

### Migration

- Pin the revision-29 library, manifest, header and SDK together. Initialize
  `RuntimeConfigV1.preview` to 0 for stable behavior, or 1 to admit preview
  features. The remaining `reserved[2]` must stay zero; a revision-28 binary
  cannot consume this setting despite the unchanged struct size.

## 0.15.0 — 2026-11-13

### Added

- Edit and rerun (#441): `session_control->rewind_to_user_message(session,
  position, out_error)`, idle-only. It drops the user message at the 1-based
  `position` (counted over the full history, as `describe`'s
  `conversation.message_count` counts; a Run's own message is `message_count +
  1` read just before it) and everything after it: later prompts, replies,
  tool calls and tool results. The next Run's input takes its place after
  exactly the context before it, so its request is a prefix of the earlier ones
  plus the new input. Only the Conversation changes: files and other effects of
  the dropped turns stay, and model, permission policy, grants, Skill, MCP,
  goal and prompt profile are untouched. A checkpoint exported afterwards holds
  the edited Conversation, and a restored Session continues from it.
- Statuses 31 `MESSAGE_POSITION_OUT_OF_RANGE`, 32 `NOT_USER_MESSAGE` (an
  assistant reply, a tool result or runtime-written text) and 33
  `MESSAGE_POSITION_COMPACTED` (behind the compact boundary) refuse a position
  and change nothing; zero is `INVALID_ARGUMENT`, a Run or other facade call in
  progress `BUSY`.
- Python `Session.rewind_to_user_message(position)` and Node
  `Session.rewindToUserMessage(position)`.
- A stream retry budget (#452): `RunOptionsV1.stream_retry_budget`, 0 to
  `MAX_STREAM_RETRY_BUDGET_V1` (8), default 0. A Run may send the same request
  again that many times when its accepted stream broke off without an answer
  (a stall, a dropped connection, a stream that ended before its stop report),
  after it had already shown output too; an error the server declared in the
  stream and a local decode failure are never re-sent. The budget is the
  Run's, across its turns, and comes on top of each request's own re-send
  (see Changed).
  A value above 8 is `RESOURCE_LIMIT`, a nonzero `reserved0` beside it
  `INVALID_ARGUMENT`, both before admission. A re-sent attempt never finds the
  abandoned attempt's speculative tool results: a call it repeats runs, even
  under the same id.
- The `thinking_discarded` observation event: `{index, turn, group, bytes}`
  names the thinking a re-sent attempt showed while segment `index` was open,
  for the Host to take back as it drops that segment's `discarded` text. Each
  such re-send also emits `retry_notice` (`attempt` = this request's streams
  broken off so far, `max` = the most attempts the request may make,
  `delay_ms` = the backoff before the re-send) and the `retrying` RunState
  phase. `model_error.attempts` counts re-sends like connection retries.
- Python `Session.run(..., stream_retry_budget=)` / `stream(...)` and Node
  `run(prompt, { streamRetryBudget })` / `stream(...)`.

### Changed

- Every model request is sent once more by itself after a transient stream
  interruption, with no budget set (#461). When an accepted stream broke off
  without an answer (a stall, a dropped connection, a stream that ended before
  its stop report) and the failed response had not started a tool call, not
  even one whose arguments were still streaming, the Run discards everything
  the attempt produced, text and thinking alike, and sends the identical
  request again. The allowance is the request's, not the Run's: an earlier
  turn's re-send never uses up a later one's, and it replaces the one re-send
  per Run an attempt that showed nothing used to get. A re-send of an attempt
  that showed output is announced like a budgeted one (`discarded` segment,
  `thinking_discarded`, `retry_notice`) and waits a short backoff (500 ms,
  `retry_notice.delay_ms`), during which an abort ends the Run `aborted`
  without sending it. Before, a zeroed `RunOptionsV1` ended such a Run with
  `api_error` and `attempts: 1`; when the re-send is cut too, `attempts` is
  now 2. An error the server declared, a local decode failure and a cut
  during a tool call are still sent once. Budgeted re-sends now wait the same
  backoff, and their `retry_notice` counts this request's streams.

### Fixed

- A Run whose accepted stream ended cleanly before it said how it stopped (no
  stop reason, finish reason or terminal event) now delivers `model_error` with
  `category` `stream_interrupted` and `retry` `retryable`, that response's
  `http_status` and `request_id`, and the message "The response stream ended
  before it reported how it stopped." (#451). It used to be `unknown` /
  `unknown` with "The response stream could not be read: StreamIncomplete."
  The same-turn resend when nothing had been shown, `attempts`, and the absence
  of a `model_error` after a resend that succeeds are unchanged. No ABI change.

### Migration

- ABI revision 27. The Session Control table grows from 80 to 88 bytes with
  `rewind_to_user_message` as its last slot, and discovery requires it, so a
  Host built for revision 26 is refused at the revision check. Rebuild against
  the revision 27 header and bindings; nothing else changes for a Host that
  does not call the new slot.
- ABI revision 28. `RunOptionsV1` stays 40 bytes; its last reserved word is now
  `uint32_t stream_retry_budget` (offset 32) and a zero `uint32_t reserved0`
  (offset 36). A Host built for revision 27 is refused at the revision check;
  rebuild against the revision 28 header and bindings. A Host that does not
  set the budget still sees `thinking_discarded` and `retry_notice` when a
  request's own re-send (#461) withdraws an attempt that showed output; drop
  the `discarded` segment's text and the thinking `thinking_discarded` names.

## 0.14.0 — 2026-11-06

### Changed

- A Run now compacts its own Conversation and continues under the same Run ID
  when context pressure would otherwise stop it (#430): the model's input
  window, a provider's context-window refusal, and checkpoint capacity
  (`soft_bytes`, or a request that would not fit under `hard_bytes`). The
  summary request is budgeted and accounted like any request; the replacement
  commits only if its checkpoint fits beside every live reservation. Recovery is
  bounded and stops with `STOP_API_ERROR` (`model_error` category
  `context_window`) or the checkpoint budget terminal, whose terminal
  `run_state` phase is `failed` (only a cancellation is `aborted`). Committed
  tool results are never cleared or truncated in place. `auto_compact` reports
  the new causes `durable_capacity_threshold` and `durable_capacity_recovery`.
- No change a Host can see. The inputs moved for a fix in the CLI's plain headless
  output (#417), which AgentCore does not use.
- The library is rebuilt from a kernel that can edit a user message and rerun
  from it (#432): the shared Conversation gains a rewind that drops a user
  message and everything after it. ABI revision 26 does not expose it, so no
  Host-visible behaviour, layout or status changes; a Session's checkpoint and
  Runs are as before.
- No change a Host can see. The inputs moved for the native Amazon Bedrock
  transport (#423), which ABI revision 26 does not expose: `provider` never
  reports it, and Runs on the exposed wires send the bytes they did.

### Fixed

- A Run on MiniMax, Kimi or DeepSeek over the OpenAI chat wire sends the thinking
  parameters those vendors document today (2026-11): MiniMax M3 `thinking.type`
  `adaptive` instead of `enabled`, M3.1 its `reasoning_effort`, every MiniMax
  model `reasoning_split`; no `effort` inside Kimi K2.6's `thinking` object, and
  never `disabled` to K2.7-code; DeepSeek `low` as `low`. A Run on Kimi K2 with no
  reasoning effort set no longer crashes. Other models' requests are unchanged.
  No ABI change.
- A Run on DeepSeek, Kimi or MiniMax M3 and later sends the model's earlier
  reasoning back (#421). The request after a tool call used to drop it, so
  DeepSeek in thinking mode answered HTTP 400 and Kimi and MiniMax lost their
  reasoning. On OpenAI chat they now get `reasoning_content` on assistant
  messages; a route declaring DeepSeek on the Anthropic wire gets its thinking
  blocks. Other models' requests are unchanged, and Claude is never sent an
  unsigned thinking block. No ABI change.
- A Run on a Mistral model over the OpenAI chat wire asks for reasoning in the
  model's `reasoning_effort` vocabulary (Small 2603 and Medium 3.5 `none` /
  `high`, Large 4 `low` / `medium` / `high`), streams its ThinkChunks as thinking
  instead of dropping them and the first answer text that arrives with them, and
  sends earlier reasoning back as ThinkChunks (#437). Other models' requests are
  unchanged. No ABI change.
- OpenAI Chat Completions, OpenAI Responses and Gemini Runs now retry a
  transient connect failure, a 429 or a 500/502/503 before the response head,
  as Anthropic Messages Runs did: the same request, the same attempt limit and
  backoff, and the same `retry_notice` events (#434).
- A Run cancelled while the response head is awaited stops as cancelled on every
  provider, and an HTTP context-limit rejection from OpenAI or Gemini goes
  through the same context recovery as on Anthropic, so a Run that can shrink
  its request continues instead of stopping with `model_error`
  `context_window` (#434). No ABI or configuration change.

### Migration

- A Host that compacted and replayed the instruction after a context-window
  stop no longer needs to; it should accept `auto_compact` events (and the
  `compacting` RunState phase) inside a Run and causes it does not know.

## 0.13.0 — 2026-10-31

### Added

- First formal AgentCore release. The Python and Node packages, the native
  libraries, the header and the Zig and Rust bindings now ship with every
  metacodes release under one final AgentCore version.

### Migration

- Release assets are now named `metask-agentcore-<version>-<target>` with a final
  `<version>`, no longer `<version>-dev+<commit>`. A Host that matched the old
  shape updates its pattern. The ABI's exact-revision rule is unchanged.
