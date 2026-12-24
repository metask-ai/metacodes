- ApplyPatch writes the lines it changes and keeps the file's own bytes on
  context lines, so a fuzzy match no longer turns a Makefile's tabs into
  spaces or drops trailing spaces.
- Read says when a file is not valid UTF-8, and Write refuses to write
  U+FFFD over such a file (the result of writing Read's text of a GBK file
  back), so the original bytes are kept. Edit keeps the bytes outside the
  replaced text.
- Edit's smart-quote fallback refuses several matches unless `replace_all` is
  set, replaces each match with `replace_all`, and keeps the file's curly
  quotes outside the part that changes.
