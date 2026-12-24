- A Session's PreToolUse hooks (loaded with `reload_hooks`) refuse the tool
  call when the hook gives no complete verdict: it times out, the call's hooks
  use up their shared time, its shell cannot be started, its output passes
  4 KB and is cut off, or the Run is stopped while it runs. Before, the call
  went ahead. `on_event` then receives a `notification` that names the hook
  and the cause. A hook's time limit now starts when its command starts, so a
  slow PowerShell start on Windows no longer uses it up.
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
- `set_route` now zeroes its JSON parsing arena with `std.crypto.secureZero`
  before freeing it, so copies of the route's `api_key` and `web_search`
  backend `api_key` decoded into the arena are not left in freed memory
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
