- ApplyPatch no longer deletes a file when `Move to` names that same file: a
  case-only rename (`readme.md` to `README.md`, also when only a directory
  differs in case) renames it, a destination spelled as the source (`./a.txt`)
  edits it in place, and a destination that is a symbolic link back to the
  source is refused with nothing changed. Before deleting a moved file's old
  name, ApplyPatch now checks that the new name holds the written contents and
  is not the same file.
- ApplyPatch refuses a `Move to` onto another existing file that has not been
  read (or changed since it was read) instead of replacing it, and a moved file
  keeps its permission bits, so an executable script stays executable.
- ApplyPatch applies several `Update File` sections for one file in order, each
  on the result of the one before. A patch whose sections cannot be applied in
  order (a file used after it was deleted or moved away, a file added twice,
  two moves onto one name) is refused whole instead of keeping only the last
  section.
- Read without a range that stops at the 2000-line default now ends with a line
  that says which lines it showed, how many the file has and which `offset`
  reads on. Output that reaches the end of the file is unchanged.
- Write refuses to replace an existing file that was only partly read, and
  names the lines not read yet. Reading the rest in further Reads lifts the
  refusal; new files and Edit are unaffected.
- Read, Write, Edit, ApplyPatch, NotebookEdit and `-p --image` refuse character
  and block devices, FIFOs and sockets, judged on the opened handle (a
  workspace link to `/dev/zero` included), and open files without waiting, so
  a FIFO no longer hangs the tool and a device no longer fills memory.
