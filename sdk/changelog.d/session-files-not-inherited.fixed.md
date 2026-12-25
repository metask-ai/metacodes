- On Windows, files AgentCore opens are never inherited by a process the Host
  starts. A process started while a conversation was being saved kept the
  session's files open, and saving failed until it ended.
