const std = @import("std");
const launch = @import("metacodes-base").app.startup;
const kernel_commands = @import("kernel_commands.zig");

pub const help =
    \\metacodes runner: run one prompt without a terminal UI, then exit.
    \\
    \\Usage:
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] -p <prompt>
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] - < <prompt-file>
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] [options] --resume-response <json>
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] --preview=teamwork teamwork run --request-file <file> --approve [...]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] teamwork status <id> [--json] | teamwork resume <id> --approve
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] doctor [--json | --plain] [--strict]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] feedback reproduce <FB-id | report.zip>
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] feedback send | export [...]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] import <claude-code|codex|workbuddy|dsh> <session-file>
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] kg install [--config <path>] [--store <path>] [--port <port>]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] kgd [--config <path>] [--store <path>]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] lean <status|install|remove> [options]
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] ledger metask
    \\  metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] sealed <install|list|bind|unbind|ledger|serve> [...]
    \\  metacodes runner --version [--verbose | --json]
    \\
    \\It takes the print-mode options of `metacodes`, among them --provider,
    \\--model, --permission, --preview, --no-theme, --timeout, --json and
    \\--stream-json (`metacodes --help` lists them all), and prints the same
    \\output: with --json --stream-json, one NDJSON event per line on stdout.
    \\
    \\doctor, feedback, import, kg, kgd, lean, ledger, sealed and teamwork take the same arguments and
    \\print the same output as the `metacodes` subcommands of the same name.
    \\
    \\An interactive session and serve belong to `metacodes`; so do
    \\login, logout, install, update, mcp, providers and terminal-setup.
    \\
;

pub fn printHelp() void {
    launch.dumpWrite(help);
}

pub fn unsupportedSession(mode: launch.SessionMode) []const u8 {
    return switch (mode) {
        .serve => "serve belongs to `metacodes`; metacodes runner runs one prompt",
        .interactive => "no prompt: pass -p <prompt>, `-` to read it from stdin, or --resume-response <json> (an interactive session belongs to `metacodes`)",
    };
}

pub fn frontend() launch.Frontend {
    return .{
        .printHelp = printHelp,
        .printHelpAll = printHelp,
        .host = .{ .headless = .{
            .command = kernel_commands.run,
            .unsupportedSession = unsupportedSession,
        } },
    };
}

test "runner help lists every kernel subcommand under metacodes runner and drops the old prefix" {
    try std.testing.expect(std.mem.indexOf(u8, help, "metacodes-runner") == null);
    try std.testing.expect(std.mem.indexOf(u8, unsupportedSession(.serve), "metacodes-runner") == null);
    try std.testing.expect(std.mem.indexOf(u8, unsupportedSession(.serve), "metacodes runner") != null);
    for (std.enums.values(@import("metacodes-base").kernel_command.KernelCommand)) |command| {
        var buf: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "metacodes runner [--state-dir <dir>] [--sessions-dir <dir>] {s} ", .{@tagName(command)});
        try std.testing.expect(std.mem.indexOf(u8, help, line) != null);
    }
}
