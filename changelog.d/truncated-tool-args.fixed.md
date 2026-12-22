- **A tool call the output token limit cut off no longer runs with the
  arguments that happened to arrive** ([#1745](https://github.com/metask-ai/metacodes/issues/1745)).
  The model is told that its call was cut off and did not run, so it can send a
  shorter one; complete calls in the same turn still run. Before, a call cut
  inside a text argument ran with no arguments at all and failed with a
  misleading error, and one cut between arguments ran without the rest, such as
  a command with a shortened timeout. After four such turns in a row the run
  stops and says why.
- **A context limit learned while `--max-tokens` was large no longer sticks
  after the flag is lowered or removed**
  ([#1749](https://github.com/metask-ai/metacodes/issues/1749)). What the
  provider states about its whole window is now remembered as such, and
  entries earlier versions wrote to `context_caps.json` are read but no longer
  applied. When the output limit fills the window, the error says so and what
  to change, and the conversation is not compacted for it.
- An output limit larger than the model allows, or as large as its window, is
  sent as given on every route, and the provider's own message is shown. On the
  Messages and Bedrock routes such a limit used to block every message locally
  without naming the cause.
- `--max-tokens 0` is refused at startup.
