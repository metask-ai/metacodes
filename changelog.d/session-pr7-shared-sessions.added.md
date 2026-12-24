- Saved sessions can be used by several applications on one computer: the
  session lock now says which application has a session and whether it is busy,
  an application can ask the holder to pass a session on while it is idle, and
  a session is never changed by an application that has not shown its newest
  content. Older versions keep working next to this one; they still report the
  process that has a session open. The interface of this version does not offer
  the hand-over yet.
- `metacodes doctor` shows the directory saved sessions are kept in and where
  that choice comes from, and names the directory really used when the shared
  one cannot be written.
