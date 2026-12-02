const std = @import("std");
const startup = @import("startup.zig");
const app_mod = @import("app.zig");
const types = @import("metacodes-internal").types;
const platform_signal = @import("metacodes-internal").platform.signal;
const platform_term = @import("metacodes-internal").platform.terminal;
const build_options = @import("build_info");

pub const std_options = startup.std_options;

const help =
    \\metacodes-runner: run one prompt without a terminal UI, then exit.
    \\
    \\Usage:
    \\  metacodes-runner [--state-dir <dir>] [options] -p <prompt>
    \\  metacodes-runner [--state-dir <dir>] [options] - < <prompt-file>
    \\  metacodes-runner [--state-dir <dir>] [options] --resume-response <json>
    \\  metacodes-runner [--state-dir <dir>] --preview=teamwork teamwork run --request-file <file> --approve [...]
    \\  metacodes-runner --version [--json]
    \\
    \\It takes the print-mode options of `metacodes`, among them --provider,
    \\--model, --permission, --preview, --no-theme, --json and --stream-json
    \\(`metacodes --help` lists them all), and prints the same output: with
    \\--json --stream-json, one NDJSON event per line on stdout.
    \\
    \\An interactive session, --web and serve belong to `metacodes`; so do
    \\login, install and the other subcommands.
    \\
;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    platform_signal.ignoreBrokenPipe();
    platform_term.initConsoleUtf8();
    defer platform_term.restoreConsoleCp();
    @import("metacodes-internal").util.toolchain.setLayout(if (build_options.release_layout) .release else .development);
    if (startup.helpRequestedFirst(init)) {
        printHelp();
        std.process.exit(0);
    }
    const leading_state_dir = startup.begin(init, allocator);
    var headless: Headless = .{};
    try startup.start(init, leading_state_dir, headless.frontend());
}

fn printHelp() void {
    startup.dumpWrite(help);
}

const Headless = struct {
    fn frontend(self: *Headless) startup.Frontend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: startup.Frontend.VTable = .{
        .printHelp = printHelp,
        .refuse = refuse,
        .offerUpdate = offerUpdate,
        .startKernel = startKernel,
        .beforeApp = beforeApp,
        .afterApp = afterApp,
        .abandon = abandon,
        .host = host,
        .interact = interact,
    };

    fn refuse(config: *const types.Config) ?[]const u8 {
        if (config.serve_port != null) return "serve belongs to `metacodes`; metacodes-runner runs one prompt";
        if (config.web_port != null) return "--web belongs to `metacodes`; metacodes-runner runs one prompt";
        if (startup.interactiveRepl(config.*)) return "no prompt: pass -p <prompt>, `-` to read it from stdin, or --resume-response <json> (an interactive session belongs to `metacodes`)";
        return null;
    }

    fn offerUpdate(_: std.process.Init, _: std.mem.Allocator, _: []const u8) void {}

    fn startKernel(_: std.mem.Allocator, config: *const types.Config, _: bool) void {
        if (config.state_root.len > 0) @import("metacodes-internal").core.context_caps.configureStateRoot(config.state_root);
    }

    fn beforeApp(_: *anyopaque, _: std.mem.Allocator, _: std.mem.Allocator, _: *const types.Config, _: bool) void {}

    fn afterApp(_: *anyopaque, _: std.mem.Allocator, _: *app_mod.App, _: *const types.Config) void {}

    fn abandon(_: *anyopaque) void {}

    fn host(_: *anyopaque, _: *app_mod.App, _: std.mem.Allocator, _: *const types.Config, _: []const u8, _: []const u8) void {}

    fn interact(_: *anyopaque, _: *app_mod.App, _: std.mem.Allocator, _: *const types.Config) !void {
        return error.NoPrompt;
    }
};
