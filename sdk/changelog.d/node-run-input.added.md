- Node: `session.run()` and `session.stream()` take `contextBlocks`, up to 32
  `{ label, text }` facts that lead the Run's user message.
- Node: a Run's result has `runId`, `checkpointOutcome`,
  `compactionRecommended`, `durableUsageBytes` and `requiredCheckpointBytes`;
  the id and the two sizes are `bigint`.
