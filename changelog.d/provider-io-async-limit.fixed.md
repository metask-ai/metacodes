- **A model request no longer waits for an unreachable address before it
  starts:** when the provider's host name resolved to more than one
  address and the first did not answer (most often an IPv6 address on a
  machine without IPv6 access), a request on a machine with two to four
  logical cores, or several requests at once on one provider, tried the
  addresses one after another and waited for the system connect timeout
  (about 75 seconds on macOS, about 2 minutes on Linux) before using the
  next one. Across interactive sessions, child agents, `metacodes -p`,
  `metacodes serve` and Teamwork hosts, the provider's request threads no
  longer depend on the number of cores, so the addresses are tried at the
  same time and the request starts on the first one that answers. Esc still
  stops a request at once.
