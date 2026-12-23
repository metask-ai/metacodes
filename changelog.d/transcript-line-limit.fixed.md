- **Sessions that hold large images open:** a transcript line may now be as
  long as the 128 MiB transcript itself, and a string inside it as long as the
  line. Four 3.75 MB images attached with `--image`, or several screenshots
  the model reads in one turn, no longer make `--resume`, `--session`,
  AgentCore restore and `read_messages` fail with `TranscriptLineTooLarge`,
  and one image above about 3 MiB that the model read with `Read` no longer
  fails them with `ValueTooLong`. Sessions that earlier versions could not
  open this way open unchanged. Restoring an exported session takes messages up
  to the same 128 MiB. `metacodes import` takes a message up to 128 MiB too,
  but still refuses one whose single text, tool input or tool result passes
  16 MiB, which the terminal interface could not open.
