- Node: `session.abort()` and a stream's `abort()` take a reason,
  `ABORT_USER_REQUEST` (the default) or `ABORT_TIMEOUT`, and return the library's
  status, such as `'OK'` or `'TOO_LATE'`. Before, they returned nothing.
