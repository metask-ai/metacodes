- **An explicit OpenAI protocol on a route that speaks Anthropic Messages is
  no longer ignored:** with `--openai-protocol` or `METACODES_OPENAI_PROTOCOL`,
  a provider whose route would be Messages (or another wire that is not
  OpenAI's) moves to its OpenAI route, and the start says so in one line
  naming the endpoint (`note: the OpenAI protocol chat_completions moves …`).
  A provider with no OpenAI route, or a `--channel` or `--offer` that names
  its Messages route, stops with exit code 2 and the reason before any request
  is sent. Metask keeps its own rule.
- **An explicit OpenAI protocol with no `--provider` is no longer ignored
  either:** a start that names no provider (the model name picks the wire,
  `--base-url` is the full endpoint) has no OpenAI route to move to. With
  `--openai-protocol` or `METACODES_OPENAI_PROTOCOL` and a model name that
  does not pick OpenAI, it now stops with exit code 2 before any request,
  with the same line, naming the endpoint (`error: the OpenAI protocol
  chat_completions … needs an OpenAI route, and <endpoint> has none: its
  route speaks Anthropic Messages. …`). It used to send the turn to the
  Messages or Gemini endpoint.
- **A Zig `SessionHost` refuses a `base_url` at another protocol's
  endpoint, as AgentCore does:** a `base_url` that ends in the endpoint path
  of another protocol than the route's `provider_kind` and `openai_protocol`
  select (for example `/chat/completions` with `openai_protocol =
  .responses`) is refused. `set_route` answers `command_result` with
  `error_name` `invalid_base_url` and a message naming both protocols, and
  the Session keeps its route; `open` is `error.InvalidBaseUrl`, fresh or
  resumed, with no Session and no request. Both used to be accepted, and the
  requests went to the wrong endpoint.
- **`--response-format` on an Anthropic Messages or Bedrock Converse route
  warns once instead of being dropped without a word:** neither has a
  `response_format` field, so the request still goes without it, and the
  session says so in one warning line that names the route (on stderr for
  `-p`, under the banner in the built-in interface).
- **`--response-format` on an Anthropic Messages route warns once instead of
  being dropped without a word:** Messages has no `response_format` field, so
  the request still goes without it, and the session says so in one warning
  line (on stderr for `-p`, under the banner in the built-in interface).
- **A Metask sign-in with no chosen model starts on DeepSeek:** instead of
  opening the model chooser, `metacodes-tui` starts on `deepseek-v4-pro` when
  the Metask gateway lists it, otherwise on the first listed model whose id
  starts with `deepseek` in any case (such as `DeepSeek-V3.2`). `-p`, `serve`
  and the other runs without a terminal do the same instead of stopping with
  `no chosen model`. The start says which model it took, once, in the TUI and
  on stderr: `No model was chosen; started on <model>. /model chooses
  another.` The model is not saved: `/model` or `--model` still choose
  another, and a gateway that lists no DeepSeek model keeps the earlier
  behavior (the chooser on a terminal, exit 2 without one).
- **`/resume` without an argument opens a session picker in
  `metacodes-tui`:** instead of printing a numbered list to retype, it shows
  the saved sessions of the directory, newest first, each with its title or
  first prompt, how long ago it was last used and its model. `↑`/`↓` and
  `Enter` resume the selected session, `Esc` closes the picker, and an empty
  directory says `No previous sessions in this project.` A session picked
  during a reply is resumed when the reply ends. Piped input and `TERM=dumb`
  still print the list, now with each session's age, and neither the picker
  nor the list shows session IDs or numbers. `/resume <text>` opens the same
  picker filtered by the text.

- **`metacodes-tui` continues a line only on a typed `\` at its end:** Enter
  right after a `\` you typed at the end of a line still starts a new line
  and drops the `\`, but a `\` in the middle of a line, as in `C:\dir` with
  the cursor after the `\`, now stays as typed and Enter sends the prompt.
  Pasted text keeps a `\` at the end of its lines, whether or not the
  terminal marks the paste.
- **`--permission` and `permissions.defaultMode` accept `full_access` and
  `full-access`** for `bypassPermissions`, the mode the Rust TUI shows as full
  access. The other names are unchanged
  ([#1618](https://github.com/metask-ai/metacodes/issues/1618)).
- **The Rust TUI's permission dialog for an MCP tool names its server:** it
  shows `mcp__<server>__<tool>`, the name the model calls, instead of the bare
  tool name. AgentCore permission requests carry the server as
  `tool.server` (ABI revision 36, [sdk/CHANGELOG.md](sdk/CHANGELOG.md)).
- **`metacodes-tui` sends a `/` line that names no command or Skill to the
  model:** a line such as `/你帮我查看一下这个电脑上有什么skill` or
  `/modle hello` used to stop at `Unknown command`. It now goes to the model
  exactly as typed, at the idle prompt and during a reply alike, and a note
  under it, shown only in the transcript, says it is not a registered command
  or skill and, when a command is close, names it (`Did you mean /model?`). Commands,
  Skills (Chinese names included) and a lone `/` work as before, and without
  a model the line is refused like any other prompt
  ([doc/API.md](doc/API.md#cli-surface)).
- **`metacodes-tui` takes `--openai-protocol`, `METACODES_OPENAI_PROTOCOL`
  and `--auth-precedence` itself:** each used to hand the session to the
  built-in interface with `note: metacodes-tui does not take ...` (or `does
  not read METACODES_OPENAI_PROTOCOL`). The full-screen and line-mode TUI now
  sends an OpenAI-wire route on the chosen protocol (`chat`,
  `chat_completions` or `responses`), taking the provider's route on that
  wire when it lists one and otherwise moving the route's endpoint to that
  wire, and puts a Metask sign-in before a Metask key under `oauth-first`.
  On a provider whose route speaks Anthropic Messages (or Gemini or Bedrock
  Converse), the protocol moves the session to that provider's OpenAI route
  and the start says so in one line (`the OpenAI protocol <p> moves
  <provider> from its <wire> route to its OpenAI route: <endpoint>`); a
  provider with no OpenAI route, or a `--channel` or `--offer` naming its
  other route, exits 2 with the reason before any request, with the same
  wording as `metacodes -p`.
  A bad flag value or a `METACODES_OPENAI_PROTOCOL` that is not one of those
  three words exits 2, Metask takes `chat_completions` only (`responses`
  exits 2 with `Metask exposes the OpenAI chat/completions route, not
  Responses API`), and a `/model` switch takes the protocol of the route it
  switches to. Under `oauth-first` the OAuth token in `auth.json` also comes
  before a Metask key from the shell, as it already did in `metacodes -p`
  ([doc/API.md](doc/API.md#cli-surface)).
- **`--openai-protocol` and `--auth-precedence` now win over
  `METACODES_OPENAI_PROTOCOL` and `METACODES_AUTH_PRECEDENCE`, in
  `metacodes -p`, the built-in interface and `metacodes-tui` alike.** The
  variables used to override the flags; they now apply only when the flag
  is not given. This changes only a start that sets both a flag and its
  variable to different values; a start that sets only one is unchanged,
  and so are the benchmark runs, which set only the variables. A
  `METACODES_OPENAI_PROTOCOL` outside `chat`, `chat_completions` and
  `responses` still exits 2 even when the flag is given.
- **`serve` sends a `/` line that names no command or Skill to the model, as
  `metacodes-tui` does:** `POST /command` (and the daemon's command op) with
  `/vim`, `/theme`, `/kg`, `/cost` or any other name `metacodes-tui` does not
  register used to be answered `CommandUnsupported` and run nothing. The line
  now goes to the model exactly as typed, and its `command_result` has
  `"ok":true` and the TUI's note as `message`: `/<name> is not a registered
  command or skill, so it was sent as a message.` A line whose name is not a
  command name, such as `/usr/local/bin/tool`, is plain text, answered like a
  prompt. A command `metacodes-tui` registers that `serve` cannot run, such as
  `/login`, `/status` or `/help`, and a Skill are still answered
  `CommandUnsupported`
  ([doc/WIRE_PROTOCOL.md](doc/WIRE_PROTOCOL.md#11-host-events)).
- **A route whose base URL ends in another protocol's endpoint is refused:**
  where a Session runs on AgentCore (the interactive CLI, `serve`,
  `metacodes-tui`, `/model`), a `--base-url` or route that ends in
  `/chat/completions`, `/responses` or `/messages` while the selected
  protocol is another one, such as `--openai-protocol responses` with
  `…/v1/chat/completions`, is refused with a message naming both protocols
  instead of sending the request there. A base URL without an endpoint path
  is used as before ([sdk/CHANGELOG.md](sdk/CHANGELOG.md)).
- **`GET /` on `serve` answers with a page that lists the session's
  endpoints:** the single-session `serve` (and `--web`) used to answer with the
  bundled browser UI. It now answers `200` with a page that lists `/health`,
  `/events`, `/message` and the other routes and links the trace view, as the
  multi-session `serve` already did with its sessions. Every other route,
  admission and the token rules are unchanged
  ([doc/API.md](doc/API.md#web-and-daemon-http-surface)).
