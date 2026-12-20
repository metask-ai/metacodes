- A tool call whose `tool_call_id` is empty or longer than 1024 bytes is now
  rejected at admission before any permission check, Permission callback,
  `policy_decision` event, `permission_provenance` event, or speculative
  prefetch (#1585). The model receives the recoverable tool error
  `invalid_args` (`category` `user_error`, `recoverable` true, `detail` naming
  `InvalidToolCallId`), and the Run and Session continue normally with no
  `STATUS_INTERNAL_ERROR` or `STATUS_INVALID_STATE`. An `ExecuteCode` inner
  call whose derived `<id>/js/<index>` exceeds 1024 bytes is rejected the same
  way. Valid `tool_call_id` values of 1 to 1024 bytes keep the existing
  permission checks and audit records. No C layout, status code, or ABI
  revision change (stays in unreleased revision 36).
