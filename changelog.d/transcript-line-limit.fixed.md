- **Sessions that hold large images open:** a transcript line may now be as
  long as the 128 MiB transcript itself, and a string inside it as long as the
  line. Four 3.75 MB images attached with `--image`, or several screenshots
  the model reads in one turn, no longer make `--resume`, `--session`,
  AgentCore restore and `read_messages` fail with `TranscriptLineTooLarge`,
  and one image above about 3 MiB that the model read with `Read` no longer
  fails them with `ValueTooLong`. Sessions that earlier versions could not
  open this way open unchanged. `metacodes import` and restoring an exported
  session take messages up to the same 128 MiB; the separate 16 MiB limit
  per message is gone.
