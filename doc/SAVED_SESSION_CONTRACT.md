# Saved Session Cross-Version Contract

Status: normative contract for persisted sessions (`meta.json` and `transcript.jsonl`) shared across MetaCodes CLI, daemon/TUI, and AgentCore ABI hosts.

## 1. Scope and Storage Layout

A persisted session lives under `<sessions root>/projects/<cwd hash>/<session id>/` and contains:

- `<sessions root>/projects/<cwd hash>/folder.json` — optional project-level folder identity record (`{"schema_version":"metacodes.project_folder.v1","path":"<canonical path>"}`) written atomically via temp file + rename when saving or backfilling an existing project directory. Readers re-hash `path` in memory and treat any missing, corrupted, symlinked, or hash-mismatched file as `unknown`. Never stored in `meta.json` so older binaries rewriting `meta.json` cannot drop it.
- `meta.json` — session metadata, compaction state, and format/writer provenance.
- `transcript.jsonl` — newline-delimited JSON records, one `Message` per line.
- `session.lock` — advisory exclusive lock held only while a writable session or delete holds the directory (never created by read-only operations or refused higher-version opens).
- `tool-results/sha256/<hex>.blob` — content-addressed tool-result artifacts for that session (`ReadArtifact` and `Grep` resolve from the active session directory under `<sessions root>`, with a read-only fallback to `<state root>/agentcore/sessions/<session id>/tool-results/sha256/<hex>.blob` on `ArtifactNotFound` for same-`state_dir` upgrades from ABI revision `<= 33`).
- An `image_ref` member on a `text` or `tool_result` block names an image by the `artifact_id` of such a file (`sha256:<hex>`). A reader that does not know it, or finds it malformed, treats the block as the text it also carries and keeps the member as it is.
- `copy.incomplete` — there while `transcript->import_session` makes this session as a copy of another. Without a `meta.json` beside it and with `session.lock` free, the directory is what a crash left, and the next copy or move removes it.
- `spans.jsonl` and active-run journal files (when enabled for the persisted session).

The files of a session directory belong to MetaCodes. The model's file tools (`Write`, `Edit`, `NotebookEdit`, `ApplyPatch`) are refused, in every permission mode and over any allow rule, when the target is one of them: `folder.json` (and its `.tmp` files under `<sessions root>/projects/<cwd hash>/`), `transcript.jsonl`, `meta.json`, `session.lock`, `handoff.request`, `handoff.reply`, `copy.incomplete`, `tool-observations.jsonl` and its numbered, `.moved` and `.rotated` parts, `tool-observations.lock`, `agentcore.checkpoint`, `goal.json`, `goal.anchor`, `spans.jsonl`, `ui_requests.json`, `suspend.json`, `runtime-selection.json`, `idempotency.jsonl`, `harnessmm.jsonl`, rule receipts (`<kind>-<sha256>.json`), the temporary, lock and backup files named after any of these, and everything under `tool-results/`. Names are compared the way the file system does. Reading is not affected, and neither are the project's `memory/` directory beside the sessions and files of other names. The earlier sessions root under `<state root>`, including `<state root>/agentcore/sessions/<session id>/`, has the same protection as the shared one, and so do `.migration-state`, `.migration.lock`, `projects/.migration-probe` and everything under `.deleted-sessions/` in either root. MetaCodes itself, an older version included, is not affected.

`<sessions root>` is resolved independently from `<state root>` using the precedence:

1. Explicit runtime/CLI override (`--sessions-dir <dir>` or `RuntimeSettingsV1.sessions_dir`).
2. Environment variable `METACODES_SESSIONS_DIR`.
3. Environment variable `METASK_HOME` (resolves to `$METASK_HOME/sessions`; must be an absolute path and rejects unsupported Windows verbatim paths).
4. Explicit `--state-dir` / `RuntimeSettingsV1.state_dir` or `METACODES_HOME` (keeps sessions under `<state root>` so explicit isolated state roots remain self-contained).
5. Unset default (including default `~/.metacodes` and `install.json` installs without explicit `--state-dir`/`METACODES_HOME`): `~/.metask/sessions` on POSIX (`$HOME/.metask/sessions`) or `%USERPROFILE%\.metask\sessions` on Windows.

On first startup under the default shared root `~/.metask/sessions` (and under `$METASK_HOME/sessions` when neither `--state-dir` nor `METACODES_HOME` is explicit; `METASK_HOME` only relocates the shared root, so tests and scripts must isolate `HOME` (`USERPROFILE` on Windows) too, or the real `~/.metacodes` sessions are migrated), MetaCodes runs an idempotent, read-only copy migration (`session_migrate`) from `<state root>/projects/` and legacy rev `<= 33` `<state root>/agentcore/sessions/` blobs into `<sessions root>/projects/`:

- Migration never moves or deletes source directories; empty and lock-only directories are skipped, while non-empty directories missing both `meta.json` and `transcript.jsonl` are preserved in place. Sessions that cannot be copied (symbolic links, hard-linked files, such directories) are summed up once in a single `note:` line with their count and reasons.
- A target directory counts as migrated only when it holds `meta.json` or `transcript.jsonl`; one without them (left by an earlier build) is rebuilt from the source, keeping its tool-result blobs. Legacy rev `<= 33` blobs are merged only into target sessions that already hold those files.
- Files are cloned copy-on-write where the filesystem supports it (`clonefile` on macOS, `FICLONE` on Linux) and copied byte by byte otherwise; both paths verify size and SHA-256 and `fsync` the same way. A migration that runs longer than about a second reports `Moving saved sessions… n/m` on stderr. A completed migration is recorded in `<sessions root>/.migration-state` per legacy `<state root>` (retaining recent legacy roots independently) with a fingerprint of its legacy session directories and notice digests, so alternating between legacy roots skips unchanged rescans and does not repeat notices.
- When the legacy copy of a migrated session is a line-for-line extension of the shared copy (an older binary kept writing it), the next start replaces the shared files from it through staged files and atomic renames (including a newer `goal.json`, which is also refreshed when edited in place during a downgrade while `transcript.jsonl` is unchanged); when both copies changed, neither is modified and one `note:` line names the legacy copy. An older binary that compacts or retries rewrites its whole `transcript.jsonl`, so its copy no longer extends the shared one; such a session is reported as diverged, both copies stay, and the note names the legacy copy.
- Copy staging uses a same-volume sibling `.migrating-*` directory under an exclusive non-blocking `<sessions root>/.migration.lock`, rejects symlinks and hardlinks, verifies sizes and SHA-256 digests, and uses no-replace directory rename (with bounded Windows retry on sharing/access/lock violations). Once it holds the lock, startup creates and removes `<sessions root>/projects/.migration-probe` to check that the root can hold sessions; a root where that fails is treated as unwritable. Readers ignore entries under `projects/` that are not directories.
- Listing and read-only operations perform transitional dual-directory merging across `<sessions root>` (canonical and legacy CWD hash) and `<state root>`, with `<sessions root>` always winning on duplicate session IDs; resuming a legacy-only session atomically migrates it before writing. While another process holds `.migration.lock`, the resume looks again every 100 ms and uses the shared copy as soon as there is one; if the lock is still held after 10 seconds (`-p`, `serve`, `SessionHost`) or 2 seconds (AgentCore) it is refused and neither copy is written, never continued in `<state root>`. During the transition period, rename and archive never modify legacy source originals: renaming or archiving a legacy-only session first migrates it into `<sessions root>` and changes the migrated copy, and a failed move is reported with the existing error and its reason. Deleting a session first writes the marker `<sessions root>/.deleted-sessions/<session id>` (`{"schema_version":"metacodes.deleted_session.v1","session_id","deleted_at_ms"}`; an empty one counts too: it is what a full disk leaves room for), then removes its shared copy and the deleting application's own legacy original. The marker hides any legacy original that stays, in the `<state root>` of whichever application has it, from listing, resume and migration. It does not hide a session that is in `<sessions root>` under the canonical CWD hash, so a deletion cut off after the marker is finished by deleting again; a deletion that fails takes its marker back. When a copy cannot be removed after the first one is gone, `delete_session` reports its path in `legacy_retained`. Versions up to 0.18.2 do not read the marker and keep showing their own original; what is written there after the deletion stays in that directory and is not listed by later versions.
- If `~/.metask/sessions` is unwritable (permission denied or disk full), startup does not fail: it emits one warning and falls back to `<state root>`.
- Rollback note: before any new turn is written under `~/.metask/sessions`, switching back to the legacy path is lossless; once new turns are written under `~/.metask/sessions`, older binaries reading only `~/.metacodes/projects` see the pre-migration snapshot and continuing the same session ID there would diverge.
- Retention: the migration leaves `<state root>/projects/` in place and nothing cleans it up later. Keep it: releases up to and including 0.18.2 read saved sessions only from there, so a downgrade depends on it; removing it by hand is not recommended.

Product-specific configuration and state — credentials, OAuth sessions, `.env`, `config.json` (including MCP server configuration), `models.toml`, learned `context_caps.json`, TinyKG stores (`kg/` and per-project KG pointers), `memory/` (`memdir`), paste placeholders, logs, and teamwork state — remain under `<state root>` so two products with separate `<state root>` directories can share one `<sessions root>` without sharing configuration or credentials.

Current format constant: `FORMAT_VERSION = 1` (`packages/coding/src/core/transcript.zig`).

## 2. Same-Version Evolution Rules (`format_version = 1`)

Within the same `format_version`:

1. **Additive optional fields only.** New capabilities may only add optional fields to `meta.json`, message records, or block objects, or introduce new block `type` tags or `origin` values.
2. **Stable field semantics.** Existing fields keep their original wire names, types, and meanings. Breaking changes to an existing field's type or semantics require bumping `FORMAT_VERSION`.
3. **Legacy files without `format_version`.** Persisted sessions written before this contract lack `format_version`, `writer_product`, and `kernel_version` in `meta.json`. Readers treat missing `format_version` as `1`. When a contract-aware writer updates such a session, it populates `format_version: 1`, `writer_product`, and `kernel_version` while preserving all existing fields and history.

## 3. Metadata Provenance (`meta.json`)

Every contract-aware write records three provenance fields at the top level of `meta.json`:

| Field | Type | Contract |
|---|---|---|
| `format_version` | unsigned integer (`u32`) | Format generation of the session directory. Current value is `1`. Missing on disk means `1`. `0` is invalid. |
| `writer_product` | string | Identifier of the **last product that wrote** the session: `"metacodes"` for CLI/TUI/runner, `"metacodes-agentcore"` by default for AgentCore ABI hosts, or the host's configured `RuntimeSettingsV1.writer_product` (up to `METASK_AGENTCORE_MAX_WRITER_PRODUCT_BYTES_V1` = 128 bytes of UTF-8 without control characters). |
| `kernel_version` | string | SemVer of the MetaCodes kernel that last wrote the session (`packages/base/src/version.zig` / `build.zig.zon`). |
| `auto_title` | optional string | Concise LLM-generated session title written atomically under `Writer.flush_mutex` once after the first completed assistant turn when no `custom_title` exists (opted in via AgentCore ABI revision 37 `SessionCreateConfigV1.auto_title_code = ON`; `DEFAULT` (0) and `OFF` (2) leave auto-title off; `ON` remains governed by `METACODES_AUTO_TITLE`, `config.json` `"auto_title"`, `TTY_SKIP_MODEL=1`, budget gates, and the low-cost provider matrix). Never overwrites a non-empty `custom_title`. Effective title resolution order is `custom_title` > `auto_title` > `title_guess`, and clearing `custom_title` to `""` via `transcript->rename_session` or `session_control->rename_session` falls back to `auto_title` before `title_guess`. |

Listing and session resolution (`transcript->list_sessions`, `transcript->resolve_session_id`, `transcript.listSessions`) expose `display_label`, `title`, `title_guess`, `auto_title`, `custom_title`, `title_source`, `creator_product`, `created_at_ms`, `byte_size`, `archived`, `format_version`, `writer_product`, and `kernel_version` on each session entry (and `writer_product` / `kernel_version` may be empty strings for legacy files that predate this contract), and `transcript->list_sessions` also reports `diverged` (`bool`) when an unmerged legacy copy with different content remains on disk. `transcript->rename_session` and `transcript->set_archived` mutate inactive sessions under `session.lock`, `session_control->rename_session` mutates an active persistent session under `Writer.flush_mutex` and queues `session_title_updated`, and `transcript->migrate_sessions` runs lock-aware copy migration (with zero disk writes when `dry_run: true`).

## 4. Verbatim Preservation of Unknown Extensions

Contract-aware readers and writers MUST preserve extensions they do not recognize:

- **`meta.json` unknown fields:** Any top-level keys beyond the known metadata schema are retained as raw JSON entries and re-emitted verbatim whenever `meta.json` is rewritten.
- **`transcript.jsonl` unknown message fields:** Extra top-level keys on a message record (`Message.extra_json`) are retained in memory and re-emitted verbatim when rewriting the transcript.
- **Unknown `origin` values:** A message `origin` string outside the built-in set (`"participant"`, `"host"`) is preserved in `Message.unknown_origin` and written back unchanged instead of being collapsed to `"participant"`.
- **Unknown block types:** A block object whose `"type"` is not recognized by the reader is stored verbatim as `Block.unknown` (raw JSON object text) and re-emitted unchanged on rewrite and AgentCore checkpoint save/restore (checkpoint block tag `8`).
- **Unknown fields on known blocks:** Extra keys on a recognized block object (`Message.block_extras`) are preserved verbatim and re-emitted on that block when the message is rewritten.

### Model Projection and History Rewrites

- **Model projection filters unknown content.** Only recognizable blocks (`text`, `thinking`, `tool_use`, `tool_result`, `image`, `reasoning_item`) are sent to LLM providers (`packages/kernel/src/loop.zig:appendHistoryMessage`). `Block.unknown`, `Message.extra_json`, `Message.block_extras`, and unknown `origin` values are never forwarded in provider API requests.
- **Append, compaction, and rollback/rewind preserve retained extensions.**
  - Appending new turns never rewrites or strips earlier lines of `transcript.jsonl` and preserves unknown `meta.json` fields.
  - Compaction updates `compact_boundary` and `compact_summary` while preserving unknown `meta.json` fields and all retained `transcript.jsonl` extensions (including messages before and after the boundary).
  - Rollback/rewind rewrites `transcript.jsonl` and `meta.json` to the retained prefix without dropping any unknown meta fields, message fields, block fields, unknown origins, or unknown blocks belonging to retained messages.

### Who has a session: `session.lock`, `handoff.request`, `handoff.reply`

The operating system's exclusive lock on `session.lock` decides who may write. What the file says only describes the holder:

- **Bytes 0–255** are the record every released version reads and writes: schema `metacodes.session_lock.v1`, `pid`, `acquired_wall_ns`, padded with spaces. It is written once, when the lock is taken.
- **Bytes 256–511** are spaces.
- **Bytes 512–1023** (AgentCore ABI revision 38) hold a second record, `metacodes.session_lock_ext.v1`: `product`, `phase` and `busy_reason`, `phase_wall_ns`, `wakeups` and `handoff`, with the same `pid` and `acquired_wall_ns`. The holder rewrites these bytes alone while it works. A reader ignores a second record whose `pid` or time differs from the first.

A version without the second record truncates the file to 256 bytes when it takes the lock, so nothing of an earlier holder is left to misread. It is never asked for a hand-over.

`handoff.request` and `handoff.reply` carry one request to take over a session and its refusal. Both are at most 512 bytes and void after 15 seconds. Only the kernel reads and writes them; they are not exported, and a copy made by an earlier version's migration is void by then.

A conversation is compared by its content id, which is computed from `transcript.jsonl` and the compact state and stored in no file of the session ([AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#sharing-saved-sessions-between-applications)).

## 5. Handling Higher Format Versions (`format_version > FORMAT_VERSION`)

When a binary with `FORMAT_VERSION = N` encounters a saved session whose `meta.json` declares `format_version = M > N`:

### Read-Only Operations Succeed

- **Listing:** `transcript.listSessions`, `transcript->list_sessions`, and CLI `/resume` listing include the session and report its `format_version`, `writer_product`, and `kernel_version`.
- **ID resolution:** `transcript->resolve_session_id` resolves the session normally.
- **Read-only viewing:** `transcript.loadTranscript` and `transcript->read_messages` return the stored messages (preserving unknown blocks, extensions, and unrecognized future-format JSON object records in position as read-only payloads) without attempting repair or writes.
- **Export:** `session_bundle.exportSession` and `transcript->export_session` succeed so users can inspect, back up, or attach the session to a bug report.

### Writable, Resume, Restore, and Import Operations Fail Closed

Continuing writes or restoring a higher-version session returns a distinct upgrade error naming the detected `format_version`, the maximum supported version, and (when present) the `writer_product` and `kernel_version`:

- **Core Zig error:** `error.UnsupportedTranscriptFormat` (`transcript.FlushError.unsupported_format`).
- **AgentCore C ABI:**
  - Status code: `METASK_AGENTCORE_STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED` (`36`).
  - Transcript flush error code: `METASK_AGENTCORE_TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT` (`8`, reported in `RunResultV1.transcript_error_code`, `CompactResultV1.transcript_error_code`, and `session_control->describe` as `"unsupported_format"`).
  - Structured JSON error kind on `transcript->import_session` (for `source: "metacodes"`): `"unsupported_transcript_format"`, accompanied by `format_version`, `max_supported_format_version`, `writer_product`, and `kernel_version`.
- **CLI / Daemon / TUI:** `--resume`, `--session`, TUI `/resume`, daemon `POST /sessions/create` (returning HTTP `422 Unprocessable Content` with the upgrade diagnostic), and `metacodes feedback reproduce` exit/fail with an actionable message instructing the user to upgrade.

### Zero On-Disk Mutation Guarantee

Before acquiring or creating `<session_dir>/session.lock`, opening `transcript.jsonl` for write, backing up `.corrupt` files, or creating temporary files, writable paths inspect `meta.json` read-only. If `format_version > FORMAT_VERSION`, `format_version == 0`, or `meta.json` is unreadable, corrupted/truncated (checkpoint restore only permits rewriting a truncated `meta.json` that already contains a complete, delimited `"format_version": 1`), or exceeds the metadata size cap (`1 MiB`), or if rendering the final `meta.json` (including on bundle import with the actual message count) would exceed `1 MiB`:

- No `session.lock` or `transcript.jsonl.lock` file is created.
- No `.corrupt` backup or `.tmp` file is created.
- `meta.json` and `transcript.jsonl` remain byte-for-byte identical, and directory entry counts do not change.

## 6. Compatibility Boundary of Already-Released Old Binaries

Binaries released **before** this contract — specifically **MetaCodes CLI `<= 0.18.1`** and **AgentCore `<= 0.21.1` (and any pre-contract ABI v1 revision `<= 32`)** — do **not** implement sections 3–5 above. Their exact behavior against newer files is:

| Scenario | Old binary (`CLI <= 0.18.1`, `AgentCore <= 0.21.1` / ABI revision `<= 32`) behavior |
|---|---|
| Reading a `format_version = 1` session that only adds optional `meta.json` fields (`format_version`, `writer_product`, `kernel_version`, or other extra keys) | **Reads successfully** (`ignore_unknown_fields = true`), **but drops all unknown `meta.json` fields** (including `format_version`, `writer_product`, and `kernel_version`) the next time it rewrites `meta.json`. |
| Reading a `format_version = 1` session with extra fields on messages or known blocks | **Reads successfully**, **but drops those extra fields** if it rewrites `transcript.jsonl` (compaction, rollback/rewind, or `.corrupt` repair). |
| Reading a `format_version = 1` session with an unknown `origin` value | **Fails to parse** (`InvalidTranscript`) on load because the old parser only accepts `"participant"` and `"host"`; cannot resume the session. |
| Reading a `format_version = 1` session containing an **unknown block `type`** | **Fails to parse** (`InvalidTranscript`) on load; cannot resume the session. |
| Opening a **`format_version >= 2`** session for writing | **Does not check `format_version`:** attempts to parse and write as v1, risking parse failure, `.corrupt` rewrite, or silent loss of v2 fields. |

Conversely, contract-aware binaries (`CLI > 0.18.1`, `AgentCore` ABI v1 revision `>= 33`) are **fully backward-compatible** with sessions written by all released older binaries (`<= 0.18.1` / `<= 0.21.1` / ABI revision `<= 32`).

## 7. Minimum Conditions and Onboarding Prerequisites for Default Shared Session Directories

Multiple versions or products (such as MetaCodes CLI and MetaWork) may point their `<sessions root>` (`--sessions-dir`, `METACODES_SESSIONS_DIR`, or `RuntimeSettingsV1.sessions_dir`) at the same shared session directory **by default** while keeping separate `<state root>` directories only when **all** of the following kernel invariants and rollout prerequisites hold:

### Kernel Invariants

1. **Contract-aware floor:** Every binary sharing the directory implements this saved-session contract (**CLI `> 0.18.1`** and **AgentCore ABI v1 revision `>= 34`** for independent `sessions_dir`, or `>= 33` when sharing `state_dir`). Older binaries (`CLI <= 0.18.1`, `AgentCore <= 0.21.1`, or pre-contract ABI revision `<= 32`) must use a separate directory (or be upgraded first) before sharing a directory with binaries that emit v1 extensions or `format_version >= 2` sessions.
2. **Exclusive lock discipline:** Every writer respects the per-session `<session_dir>/session.lock` exclusive occupancy contract ([doc/AGENTCORE_BINARY_ABI.md](AGENTCORE_BINARY_ABI.md#saved-sessions)) so two processes or products never write the same session concurrently.
3. **Additive v1 evolution:** All writers targeting `format_version = 1` follow Section 2 (additive optional fields only, unchanged semantics for existing fields) and Section 4 (verbatim preservation on append, compact, and rewind; filtered model projection).
4. **Upgrade barrier for future format versions:** Any breaking storage change increments `FORMAT_VERSION`. Older contract-aware binaries may continue sharing the directory safely (listing, viewing, and exporting higher-version sessions without mutating them), while continuing writes to a `format_version >= 2` session requires upgrading that writer to a kernel supporting that `format_version`.

### Product Onboarding and Migration Prerequisites (MetaWork / Multi-Host Rollout)

Before switching a host product such as MetaWork to share `~/.metacodes` (or another common `<sessions root>`) by default with MetaCodes CLI, the product rollout must complete:

1. **Fork sync and AgentCore bundle release:** Sync the host's kernel fork with upstream changes carrying cross-process session occupancy (`session.lock`), the `format_version = 1` saved-session contract, and `RuntimeSettingsV1.sessions_dir` (ABI v1 revision `>= 34`), and publish the corresponding AgentCore bundle.
2. **Host upgrade:** Upgrade the host product to pin and ship that contract-aware AgentCore bundle, keeping its product-specific config, credentials, MCP settings, and auxiliary state in its own `state_dir` while configuring `RuntimeSettingsV1.sessions_dir` to the shared session root.
3. **Migrate existing new-format sessions and pre-rev-34 tool-result blobs:** Before enabling default sharing, verify no live `session.lock` is held, move or copy each existing saved session directory (`projects/<cwd hash>/<session id>/`, including `meta.json`, `transcript.jsonl`, `spans.jsonl`, and any `tool-results/`) from MetaWork's previous dedicated `state_dir` into `<shared sessions_dir>/projects/<cwd hash>/<session id>/` while preserving session IDs, **and** for each migrated `<session id>`, copy/merge any legacy pre-rev-34 AgentCore tool-result blobs from `<old state_dir>/agentcore/sessions/<session id>/tool-results/sha256/<hex>.blob` into `<shared sessions_dir>/projects/<cwd hash>/<session id>/tool-results/sha256/<hex>.blob` (keeping existing identical content-addressed blobs as regular single-link files without symlinks or hard links, and on POSIX preserving private permissions `0700` on `tool-results/` and `tool-results/sha256/` and `0600` on `<hex>.blob` so artifact security checks accept them). Without migrating those legacy blobs into the shared session directory, only the original product keeping `<old state_dir>` can reach them via its read-only fallback, whereas another product with a separate `state_dir` (such as MetaCodes CLI) resuming the migrated session would get `ArtifactNotFound` on `ReadArtifact` / `Grep`.
4. **Keep legacy Task checkpoints on MetaWork's original path:** Legacy MetaWork Task checkpoints and pre-shared task records are not converted by the kernel; they remain owned and managed under MetaWork's original storage path and product `state_dir`.

## 8. Sample Fixtures and Verification Matrix

Checked-in fixtures live under `tests/fixtures/saved_sessions/`:

- `tests/fixtures/saved_sessions/v1_legacy/` — pre-contract v1 session without `format_version`, `writer_product`, or `kernel_version`.
- `tests/fixtures/saved_sessions/v1_extensions/` — `format_version = 1` session containing unknown `meta.json` keys, unknown message fields, unknown `origin`, unknown block types (`audio_clip`, `citation_card`, `telemetry_badge`), and unknown fields on known blocks.
- `tests/fixtures/saved_sessions/v2_future/` — `format_version = 2` future session.

Each released format bump must add a new checked-in sample fixture directory under `tests/fixtures/saved_sessions/` and keep all prior fixtures intact.

Cross-version compatibility and shared-`sessions_dir` isolation are verified across four layers:

1. **Core transcript and loop projection:** `tests/component/transcript_roundtrip_test.zig` (`L2 saved-session ...`) — legacy restore, v1 extension preservation across append/compaction/rewind, provider projection filtering, and `v2_future` read-only vs refusal with zero disk mutations.
2. **Public AgentCore C ABI:** `tests/component/agentcore_abi_test.zig` (`L2 saved-session ...`, `L2 RuntimeSettingsV1.sessions_dir ...`, `L2 sessions_dir upgrade ...`, `L2 sessions_dir migration ...`) — `RuntimeSettingsV1.writer_product` and `RuntimeSettingsV1.sessions_dir` validation and propagation, legacy restore, v1 extension preservation across real `MockServer` run + `compact` + `rewind_to_user_message`, `v2_future` read-only vs fail-closed refusal, two distinct `state_dir` runtimes sharing one `sessions_dir` (bidirectional continuation, `ReadArtifact` access to shared tool-result blobs, config/auth/MCP isolation, and cross-runtime `session.lock` protection), same-`state_dir` read-only fallback for rev 33 blobs under `<state_dir>/agentcore/sessions/<id>/tool-results/`, and cross-product migration verifying that a second runtime with a different `state_dir` reads and greps migrated legacy rev 33 blobs under `<sessions_dir>/projects/<cwd hash>/<id>/tool-results/sha256/`.
3. **Compiled CLI binary:** `apps/cli/tests/component/session_occupancy_process_test.zig` (`L2 CLI saved-session ...`, `L2 CLI --sessions-dir ...`) — real `metacodes` processes sharing one `--sessions-dir` / `METACODES_SESSIONS_DIR` across separate `--state-dir` roots with bidirectional resume, config/credential isolation, cross-process `session.lock` protection, `v1_legacy` / `v1_extensions` resume, and `v2_future` refusal with zero disk mutations.
4. **Rust TUI and language SDK bindings:** `apps/cli/tui-rs/tests/{cli_args.rs,kernel_e2e.rs}`, `sdk/rust/src/lib.rs`, `sdk/python/tests/test_metacodes.py`, and `sdk/node/test/metacodes.test.js` — `--sessions-dir` forwarding and two-`state_dir` shared-`sessions_dir` resume.
