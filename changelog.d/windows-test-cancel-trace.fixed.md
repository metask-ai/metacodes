- **The Windows test suites no longer stall when a test cancels a request
  that is waiting for the provider:** the test runners no longer print a
  symbolized stack trace for each `error.Unexpected` network status on
  Windows, so the cancelled read returns at once and a session's destroy stays
  within its 5-second bound. Test readers on Windows retry a receive only after
  a receive timeout, so a reader whose connection was shut down stops at once
  instead of retrying until its deadline.
