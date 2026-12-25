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
