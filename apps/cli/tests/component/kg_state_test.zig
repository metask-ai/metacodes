//! L2: a degraded TinyKG is diagnosable and recoverable (2026-09-19 finding:
//! every session had been silently degraded since 2026-08-13).
//!
//! Covers the kind classification behind `KgClient.degradedKind`, the probe
//! schedule, configuration re-read on retry, the read-only doctor probe, the
//! daemon readiness probe, the tool envelope and the doctor report.

const std = @import("std");
const core = @import("test_core");
const platform = @import("platform");
const pfs = platform.fs;
const paths = platform.paths;
const KgClient = core.kg_client.KgClient;
const kgDiagnosis = @import("metacodes-runner").kernel_commands.kgDiagnosis;
const BUILD_ID = "sha256:" ++ ("a" ** 64);
/// None of these may leak from the developer's shell into a classification test.
fn clearKgEnv() void {
    paths.unsetEnv("METACODES_KG_CONFIG");
    paths.unsetEnv("METACODES_KG_URL");
    paths.unsetEnv("METACODES_KG_API_KEY");
    paths.unsetEnv("METACODES_KG_EXPECTED_BUILD_ID");
    paths.unsetEnv("METACODES_KG_EXPECTED_SCHEMA_DIGEST");
    paths.unsetEnv("METACODES_KG_TRANSPORT");
    paths.unsetEnv("METACODES_KG_BIN");
    paths.unsetEnv("METACODES_KG_STORE");
}

const Home = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init() !Home {
        var h = Home{ .tmp = std.testing.tmpDir(.{}) };
        errdefer h.tmp.cleanup();
        try h.tmp.dir.createDirPath(std.testing.io, "kg"); // the temp dir is the state root
        h.root_len = try h.tmp.dir.realPath(std.testing.io, &h.root_buf);
        return h;
    }
    fn deinit(self: *Home) void {
        self.tmp.cleanup();
    }
    fn root(self: *const Home) []const u8 {
        return self.root_buf[0..self.root_len];
    }
    /// Writes `<root>/kg/daemon.json` (root = state root) with the given mode and returns its path.
    fn writeConfig(self: *const Home, allocator: std.mem.Allocator, content: []const u8, mode: u16) ![]u8 {
        const path = try std.fmt.allocPrint(allocator, "{s}/kg/daemon.json", .{self.root()});
        errdefer allocator.free(path);
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd < 0) return error.ConfigWriteFailed;
        defer _ = pfs.close(fd);
        if (pfs.write(fd, content) != @as(isize, @intCast(content.len))) return error.ConfigWriteFailed;
        if (pfs.chmod(path_z.ptr, mode) != 0) return error.ConfigChmodFailed;
        return path;
    }
};

fn initClient(allocator: std.mem.Allocator, home: []const u8) !KgClient {
    return KgClient.init(allocator, .{ .state_root = home, .domain = "kgstate", .io = std.testing.io });
}

test "KgState: doctor names the configuration source and shares the repair hint" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    clearKgEnv();
    const a = std.testing.allocator;
    var home = try Home.init();
    defer home.deinit();

    // No client at all (App could not build one): still a hint, never "-".
    const none = (try kgDiagnosis(a, null, home.root())).?;
    defer none.deinit(a);
    try std.testing.expectEqualStrings("unconfigured", none.state);
    try std.testing.expectEqualStrings(KgClient.hintFor(.unconfigured), none.hint);

    // Default path: reported even though the file does not exist yet.
    var plain = try initClient(a, home.root());
    defer plain.deinit();
    const plain_diag = (try kgDiagnosis(a, &plain, home.root())).?;
    defer plain_diag.deinit(a);
    const default_path = try std.fmt.allocPrint(a, "{s}/kg/daemon.json", .{home.root()});
    defer a.free(default_path);
    try std.testing.expectEqualStrings("unconfigured", plain_diag.state);
    try std.testing.expectEqualStrings(default_path, plain_diag.config);
    try std.testing.expectEqualStrings(KgClient.hintFor(.unconfigured), plain_diag.hint);

    // METACODES_KG_CONFIG names the file the binding was read from.
    const missing_path = try std.fmt.allocPrint(a, "{s}/explicit.json", .{home.root()});
    defer a.free(missing_path);
    const missing = try a.dupeZ(u8, missing_path);
    defer a.free(missing);
    paths.setEnv("METACODES_KG_CONFIG", missing.ptr);
    defer paths.unsetEnv("METACODES_KG_CONFIG");
    var explicit = try initClient(a, home.root());
    defer explicit.deinit();
    const explicit_diag = (try kgDiagnosis(a, &explicit, home.root())).?;
    defer explicit_diag.deinit(a);
    try std.testing.expectEqualStrings("config_invalid", explicit_diag.state);
    try std.testing.expectEqualStrings(missing_path, explicit_diag.config);
    try std.testing.expectEqualStrings(KgClient.hintFor(.config_invalid), explicit_diag.hint);

    // The METACODES_KG_* triple wins over the file and is reported as "env".
    paths.setEnv("METACODES_KG_URL", "http://127.0.0.1:1");
    defer paths.unsetEnv("METACODES_KG_URL");
    paths.setEnv("METACODES_KG_API_KEY", "k");
    defer paths.unsetEnv("METACODES_KG_API_KEY");
    paths.setEnv("METACODES_KG_EXPECTED_BUILD_ID", BUILD_ID);
    defer paths.unsetEnv("METACODES_KG_EXPECTED_BUILD_ID");
    var env_client = try initClient(a, home.root());
    defer env_client.deinit();
    const env_diag = (try kgDiagnosis(a, &env_client, home.root())).?;
    defer env_diag.deinit(a);
    try std.testing.expectEqualStrings("daemon_unreachable", env_diag.state);
    try std.testing.expectEqualStrings("daemon", env_diag.transport);
    try std.testing.expectEqualStrings("env", env_diag.config);
}
