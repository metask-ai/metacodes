const std = @import("std");
const startup = @import("startup.zig");
const app_mod = @import("app.zig");
const kernel_commands = @import("kernel_commands.zig");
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
    \\  metacodes-runner [--state-dir <dir>] teamwork status <id> [--json] | teamwork resume <id> --approve
    \\  metacodes-runner [--state-dir <dir>] doctor [--json | --plain] [--strict]
    \\  metacodes-runner [--state-dir <dir>] feedback reproduce <FB-id | report.zip>
    \\  metacodes-runner [--state-dir <dir>] import <claude-code|codex|workbuddy|dsh> <session-file>
    \\  metacodes-runner [--state-dir <dir>] kg install [--config <path>] [--store <path>] [--port <port>]
    \\  metacodes-runner [--state-dir <dir>] kgd [--config <path>] [--store <path>]
    \\  metacodes-runner [--state-dir <dir>] ledger metask
    \\  metacodes-runner [--state-dir <dir>] sealed <install|list|bind|unbind|ledger|serve> [...]
    \\  metacodes-runner --version [--json]
    \\
    \\It takes the print-mode options of `metacodes`, among them --provider,
    \\--model, --permission, --preview, --no-theme, --json and --stream-json
    \\(`metacodes --help` lists them all), and prints the same output: with
    \\--json --stream-json, one NDJSON event per line on stdout.
    \\
    \\doctor, feedback, import, kg, kgd, ledger, sealed and teamwork take the same arguments and
    \\print the same output as the `metacodes` subcommands of the same name.
    \\
    \\An interactive session, --web and serve belong to `metacodes`; so do
    \\login, logout, install, update, mcp, providers and terminal-setup.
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
    startup.recordForwardedCommand(allocator);
    const leading_state_dir = startup.begin(init, allocator);
    if (kernel_commands.run(init, allocator, leading_state_dir.consumed, startKernelForCommand)) |code| {
        std.process.exit(code);
    }
    var headless: Headless = .{};
    try startup.start(init, leading_state_dir, headless.frontend());
}

fn startKernelForCommand(state_dir: []const u8) bool {
    if (state_dir.len > 0) @import("metacodes-internal").core.context_caps.configureStateRoot(state_dir);
    return true;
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
