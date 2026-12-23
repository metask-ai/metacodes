- Opening, renaming, archiving or deleting a saved session waits up to 200 ms
  for a lock another process holds only for a moment, instead of failing at
  once.
- A conversation that was rewound in another application no longer gets the
  removed turns back when it is reopened from a checkpoint. `metacodes serve`
  opens such a conversation from disk, keeps the old checkpoint beside it and
  brings its goal back paused.
- A copy of a saved session keeps the long tool outputs its conversation refers
  to, so they can still be opened there.
- A session deleted in one application no longer comes back from the copy an
  older version left in another application's own directory. Deleting leaves a
  small marker with the session's id and the time in the shared sessions
  directory; listing, resuming and moving sessions respect it.
