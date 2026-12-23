- **Gemini models reached through the Metask gateway work again.** Every
  request failed on the first message with `400 invalid request body`, because
  three built-in tool schemas declared arrays without an element type
  (`WebSearch` `allowed_domains` and `blocked_domains`, `TaskBatch` `items`)
  and Gemini rejects an array that has no `items`. Every array in a built-in
  tool schema now declares its `items`.
