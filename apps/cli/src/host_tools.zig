pub const builtin = [_][]const u8{
    "Agent",        "ApplyPatch",           "AskUserQuestion", "Bash",         "BashOutput",       "CallTool",
    "CodeMap",      "CronCreate",           "CronDelete",      "CronList",     "Edit",             "EnterWorktree",
    "ExitWorktree", "FindSymbol",           "FormalAuditTask", "KgContext",    "KgRecall",         "KgRemember",
    "KillShell",    "ListMcpResourcesTool", "Monitor",         "NotebookEdit", "PushNotification", "Read",
    "ReadArtifact", "ReadMcpResourceTool",  "Task",            "TaskBatch",    "TaskCreate",       "TaskGet",
    "TaskList",     "TaskOutput",           "TaskStop",        "TaskUpdate",   "ToolSearch",       "WebFetch",
    "WebSearch",    "Write",
};
