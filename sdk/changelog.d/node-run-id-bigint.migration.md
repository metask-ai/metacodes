- Node: `runId` is a `bigint`, the ABI's `uint64_t`, where it was a number: in a
  tool handler's `context`, in `hasPendingInput` and in `requestGate`. Compare it
  with a `bigint` such as `1n`, or convert it with `Number(runId)`. A handler that
  returns it inside an object converts it first, since JSON has no `bigint`. The
  Run id inside events and `result.modelError` stays a number.
- Node: a Run's result holds `bigint` fields, so `JSON.stringify(result)` throws
  without a replacer that converts them.
