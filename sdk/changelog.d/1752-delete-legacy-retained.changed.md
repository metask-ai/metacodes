- `transcript->delete_session` now removes a session's legacy original under
  the merged legacy state root together with its shared copy, and refuses with
  `session_open` while another process holds the legacy original open. When
  the legacy original cannot be removed, the result adds an optional
  `"legacy_retained"` key with its path and a deletion marker hides it from
  listing, reading and resume; otherwise the result is byte-for-byte
  `{"session_id","deleted":true}` as before. Hosts that ignore unknown keys
  need no change.
