- A Run whose conversation holds images close to 16 MiB no longer ends with
  `STOP_CHECKPOINT_BUDGET_EXHAUSTED` because the request, with its system
  prompt, tool definitions and text, passes the default 16 MiB
  `provider_request_cap_bytes`. The images a request carries are held to the
  16 MiB less the rest of the request, with room to spare; the oldest images
  the model has already seen give way to a placeholder first, and a new
  tool result image that would not fit is kept as an artifact. A Session that
  failed this way continues with its next Run. A Host that sets
  `provider_request_cap_bytes` below 16 MiB is not covered: the image
  allowance is still measured against 16 MiB. Not an ABI change: the ABI
  revision is unchanged, and a Host needs no migration.
