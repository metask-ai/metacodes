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
  The ABI's structures and revision do not change
  ([#1741](https://github.com/metask-ai/metacodes/issues/1741)).
