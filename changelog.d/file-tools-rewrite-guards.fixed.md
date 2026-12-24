- When ApplyPatch matches context lines only after ignoring whitespace or
  punctuation, it keeps those lines as they are in the file (tabs, trailing
  spaces, curly quotes) instead of rewriting them with the patch's spelling.
  The lines the patch adds are written as the patch gives them.
- Read says when a file is not valid UTF-8, and Write refuses to write
  U+FFFD over such a file (the result of writing Read's text of a GBK file
  back), so the original bytes are kept. Edit keeps the bytes outside the
  replaced text.
- Edit's smart-quote fallback refuses several matches unless `replace_all` is
  set, replaces each match with `replace_all`, and keeps the file's curly
  quotes outside the part that changes.
