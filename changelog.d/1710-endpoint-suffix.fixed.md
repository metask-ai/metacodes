- **Passing a full endpoint URL in `--base-url` together with `--provider` no
  longer appends the route suffix twice:** for any provider, `endpointFor` now
  strips the route's own trailing suffix (`/chat/completions`, `/responses`,
  `/v1/messages`, or a custom route's `path_suffix`) once before building the
  request URL, matching Metask's behavior from #1605 so both a base URL and a
  full endpoint URL work. `--provider anthropic` (Metask's alias) now also
  switches to `/v1/chat/completions` with `--openai-protocol chat_completions`
  and exits 2 with the Responses API refusal under `--openai-protocol
  responses` or `METACODES_OPENAI_PROTOCOL=responses`, matching `--provider
  metask` ([#1629](https://github.com/metask-ai/metacodes/issues/1629)).
