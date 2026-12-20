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
