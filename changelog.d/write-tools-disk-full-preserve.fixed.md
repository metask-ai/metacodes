- **Write, Edit, ApplyPatch and NotebookEdit no longer empty a file when the
  disk is full:** a write that made a file larger on a full HFS+, exFAT or
  Linux file system used to cut the file to 0 bytes and answer only
  `WriteError`. The file is now extended first, and cut back to its old length
  with its content unchanged when there is no room. Only then are the existing
  bytes overwritten; if that fails the original content is written back, and if
  that fails too it is saved in the session directory and the error names the
  copy. The file keeps its inode, permissions, owner, hard links and extended
  attributes, and the error states the errno and what state the file is in.
