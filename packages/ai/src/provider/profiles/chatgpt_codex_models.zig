pub const Entry = struct {
    request_model_id: []const u8,
    display_name: []const u8,
    context_window: u32,
};

pub const source_commit: []const u8 = "219674a394f68f29af6b2a10225c5bd176c9b74c";

pub const entries = [_]Entry{
    .{ .request_model_id = "gpt-6.3-astra", .display_name = "GPT-6.3 Astra", .context_window = 272_000 },
    .{ .request_model_id = "gpt-6.2-sol", .display_name = "GPT-6.2 Sol", .context_window = 500_000 },
    .{ .request_model_id = "gpt-6.2-astra", .display_name = "GPT-6.2 Astra", .context_window = 272_000 },
    .{ .request_model_id = "gpt-6.1-terra", .display_name = "GPT-6.1 Terra", .context_window = 500_000 },
    .{ .request_model_id = "gpt-6.1-sol", .display_name = "GPT-6.1 Sol", .context_window = 500_000 },
    .{ .request_model_id = "gpt-6-astra", .display_name = "GPT-6 Astra", .context_window = 272_000 },
    .{ .request_model_id = "gpt-6-sol", .display_name = "GPT-6 Sol", .context_window = 272_000 },
    .{ .request_model_id = "gpt-6-luna", .display_name = "GPT-6 Luna", .context_window = 272_000 },
    .{ .request_model_id = "gpt-5.6-sol", .display_name = "GPT-5.6 Sol", .context_window = 272_000 },
    .{ .request_model_id = "gpt-5.6-terra", .display_name = "GPT-5.6 Terra", .context_window = 272_000 },
    .{ .request_model_id = "gpt-5.6-luna", .display_name = "GPT-5.6 Luna", .context_window = 272_000 },
};
